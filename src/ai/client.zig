//! ai/client — main-thread facade for the stdio sidecar.
//!
//! All pipe reads/writes and JSON allocation live on one worker thread. The
//! editor exchanges owned requests and fixed-size result events through the
//! shared lock-free SPSC primitive. `nextEvent` drops any result whose request
//! id is no longer the latest issued id; the editor's ghost layer performs the
//! independent document-generation/cursor guard.

const std = @import("std");
const Allocator = std.mem.Allocator;
const protocol = @import("protocol.zig");
const jsonlines = @import("jsonlines.zig");
const spsc = @import("../core/spsc.zig");
const lsp_client = @import("../lsp/client.zig");
// editor-tree only: imports ../lsp/client.zig and is deliberately NOT exported
// through src/ai/root.zig, which the sidecar shares — see root.zig's
// dependency promise.

pub const send_capacity = 16;
pub const recv_capacity = 64;
pub const max_chunk_bytes = 8 * 1024;
pub const context_bytes = 64 * 1024;

pub const ChunkEvent = struct {
    id: i64,
    seq: u32,
    len: u16,
    bytes: [max_chunk_bytes]u8 = undefined,

    pub fn text(self: *const ChunkEvent) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Event = union(enum) {
    ready,
    chunk: ChunkEvent,
    done: struct { id: i64, finish_reason: protocol.FinishReason },
    failure: struct { id: ?i64, code: protocol.ErrorCode },
    sidecar_exited,
};

const Outbound = union(enum) {
    hello,
    generate: protocol.Generate,
    cancel: protocol.Cancel,
    quit,

    fn deinit(self: Outbound, allocator: Allocator) void {
        switch (self) {
            .generate => |g_const| {
                var g = g_const;
                g.deinit(allocator);
            },
            else => {},
        }
    }
};

pub const Worker = struct {
    allocator: Allocator,
    transport: lsp_client.Transport,
    outbound: *spsc.Spsc(Outbound, send_capacity),
    inbound: *spsc.Spsc(Event, recv_capacity),
    reader: jsonlines.Reader,
    running: bool = true,
    read_buf: [8192]u8 = undefined,

    pub fn init(allocator: Allocator, transport: lsp_client.Transport, outbound: *spsc.Spsc(Outbound, send_capacity), inbound: *spsc.Spsc(Event, recv_capacity)) Worker {
        return .{
            .allocator = allocator,
            .transport = transport,
            .outbound = outbound,
            .inbound = inbound,
            .reader = jsonlines.Reader.init(allocator),
        };
    }

    pub fn deinit(self: *Worker) void {
        self.reader.deinit();
        self.transport.deinitFn(self.transport.ctx);
        self.* = undefined;
    }

    pub fn run(self: *Worker) void {
        while (self.running) {
            const active = self.pump() catch {
                self.push(.sidecar_exited);
                self.running = false;
                break;
            };
            if (!active) sleepMs(2);
        }
    }

    /// One non-blocking protocol cycle. Public for deterministic fake-pipe
    /// tests; production drives it only from the worker thread.
    pub fn pump(self: *Worker) !bool {
        const active = try self.drainOutbound();
        if (!self.running) return true;
        const n = try self.transport.readFn(self.transport.ctx, &self.read_buf);
        if (n == 0) return active;
        try self.reader.feed(self.read_buf[0..n]);
        while (self.reader.nextLine() catch return error.MalformedSidecarLine) |line| {
            var msg = protocol.parseServerMessage(self.allocator, line) catch continue;
            defer msg.deinit(self.allocator);
            self.dispatch(msg);
        }
        return true;
    }

    fn drainOutbound(self: *Worker) !bool {
        var active = false;
        while (self.outbound.pop()) |entry| {
            active = true;
            switch (entry) {
                .quit => {
                    self.running = false;
                    return true;
                },
                .hello => try self.writeMessage(.{ .hello = .{ .protocol_version = protocol.schema_version } }),
                .generate => |g_const| {
                    var g = g_const;
                    defer g.deinit(self.allocator);
                    try self.writeMessage(.{ .generate = g });
                },
                .cancel => |cancel| try self.writeMessage(.{ .cancel = cancel }),
            }
        }
        return active;
    }

    fn writeMessage(self: *Worker, msg: protocol.ClientMessage) !void {
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();
        try protocol.writeClientMessage(&writer.writer, msg);
        try writer.writer.writeByte('\n');
        try self.transport.writeFn(self.transport.ctx, writer.written());
    }

    fn dispatch(self: *Worker, msg: protocol.ServerMessage) void {
        switch (msg) {
            .ready => self.push(.ready),
            .chunk => |chunk| {
                if (chunk.text.len > max_chunk_bytes) {
                    self.push(.{ .failure = .{ .id = chunk.id, .code = .message_too_large } });
                    return;
                }
                var event: ChunkEvent = .{
                    .id = chunk.id,
                    .seq = chunk.seq,
                    .len = @intCast(chunk.text.len),
                };
                @memcpy(event.bytes[0..chunk.text.len], chunk.text);
                self.push(.{ .chunk = event });
            },
            .done => |done| self.push(.{ .done = .{ .id = done.id, .finish_reason = done.finish_reason } }),
            .failure => |failure| self.push(.{ .failure = .{ .id = failure.id, .code = failure.code } }),
        }
    }

    fn push(self: *Worker, event: Event) void {
        self.inbound.push(event) catch {};
    }
};

pub const Client = struct {
    allocator: Allocator,
    send_ring: spsc.Spsc(Outbound, send_capacity) = .{},
    recv_ring: spsc.Spsc(Event, recv_capacity) = .{},
    worker: ?*Worker = null,
    thread: ?std.Thread = null,
    child: ?std.process.Child = null,
    io_threaded: ?std.Io.Threaded = null,
    pipe: ?*lsp_client.PipeTransport = null,
    next_request_id: i64 = 1,
    latest_request_id: i64 = 0,
    ready: bool = false,
    server_alive: bool = true,
    stale_events_dropped: u64 = 0,

    pub fn init(allocator: Allocator) Client {
        return .{ .allocator = allocator };
    }

    /// Must be called only after the Client has reached its final address: the
    /// worker retains pointers into the embedded ring storage.
    pub fn attachWorker(self: *Client, transport: lsp_client.Transport, spawn_thread: bool) !void {
        const worker = try self.allocator.create(Worker);
        errdefer self.allocator.destroy(worker);
        worker.* = Worker.init(self.allocator, transport, &self.send_ring, &self.recv_ring);
        errdefer worker.deinit();
        self.worker = worker;
        errdefer self.worker = null;
        if (spawn_thread) self.thread = try std.Thread.spawn(.{}, workerMain, .{worker});
        try self.push(.hello);
    }

    pub fn spawn(self: *Client, argv: []const []const u8) !void {
        self.io_threaded = std.Io.Threaded.init(self.allocator, .{});
        errdefer {
            if (self.io_threaded) |*threaded| threaded.deinit();
            self.io_threaded = null;
        }
        var child = try std.process.spawn(self.io_threaded.?.io(), .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        errdefer child.kill(self.io_threaded.?.io());
        const pipe = try lsp_client.PipeTransport.create(
            self.allocator,
            child.stdout.?.handle,
            child.stdin.?.handle,
        );
        errdefer self.allocator.destroy(pipe);
        self.child = child;
        self.pipe = pipe;
        try self.attachWorker(pipe.transport(), true);
    }

    fn workerMain(worker: *Worker) void {
        worker.run();
    }

    /// Enqueues one completion request and returns its monotonically
    /// increasing id. Context is bounded before copying so a file cannot turn
    /// one idle completion into unbounded wire memory.
    pub fn requestCompletion(self: *Client, provider: protocol.Provider, model: []const u8, base_url: ?[]const u8, document: []const u8, cursor: usize) !i64 {
        const at = @min(cursor, document.len);
        const prefix_start = at -| context_bytes;
        const suffix_end = @min(document.len, at + context_bytes);
        const prompt = try std.fmt.allocPrint(
            self.allocator,
            "Complete the code at <CURSOR>. Return only the exact text to insert, with no markdown fences.\n\n{s}<CURSOR>{s}",
            .{ document[prefix_start..at], document[at..suffix_end] },
        );
        errdefer self.allocator.free(prompt);
        const model_copy = try self.allocator.dupe(u8, model);
        errdefer self.allocator.free(model_copy);
        const base_copy = if (base_url) |url| try self.allocator.dupe(u8, url) else null;
        errdefer if (base_copy) |url| self.allocator.free(url);
        const messages = try self.allocator.alloc(protocol.Message, 1);
        errdefer self.allocator.free(messages);
        messages[0] = .{ .role = .user, .content = prompt };
        const stop = try self.allocator.alloc([]u8, 0);
        errdefer self.allocator.free(stop);

        const id = self.next_request_id;
        self.next_request_id += 1;
        try self.push(.{ .generate = .{
            .id = id,
            .provider = provider,
            .model = model_copy,
            .base_url = base_copy,
            .messages = messages,
            .params = .{ .max_tokens = 512, .temperature = 0.0, .stop = stop },
            .stream = true,
        } });
        self.latest_request_id = id;
        return id;
    }

    pub fn cancel(self: *Client, id: i64) void {
        self.push(.{ .cancel = .{ .id = id } }) catch {};
    }

    /// Pops one current event. Old request ids are destroyed by comparison,
    /// not arrival order. Ready/death are session events and always survive.
    pub fn nextEvent(self: *Client) ?Event {
        while (self.recv_ring.pop()) |event| {
            switch (event) {
                .ready => {
                    self.ready = true;
                    return event;
                },
                .sidecar_exited => {
                    self.ready = false;
                    self.server_alive = false;
                    return event;
                },
                .chunk => |chunk| if (chunk.id != self.latest_request_id) {
                    self.stale_events_dropped += 1;
                    continue;
                },
                .done => |done| if (done.id != self.latest_request_id) {
                    self.stale_events_dropped += 1;
                    continue;
                },
                .failure => |failure| if (failure.id != null and failure.id.? != self.latest_request_id) {
                    self.stale_events_dropped += 1;
                    continue;
                },
            }
            return event;
        }
        return null;
    }

    pub fn shutdown(self: *Client) void {
        self.push(.quit) catch {};
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        if (self.worker) |worker| {
            worker.deinit();
            self.allocator.destroy(worker);
            self.worker = null;
        }
        self.pipe = null;
        if (self.child) |*child| {
            if (self.io_threaded) |*threaded| child.kill(threaded.io());
            self.child = null;
        }
        if (self.io_threaded) |*threaded| {
            threaded.deinit();
            self.io_threaded = null;
        }
    }

    pub fn deinit(self: *Client) void {
        self.shutdown();
        while (self.send_ring.pop()) |entry| entry.deinit(self.allocator);
        self.* = undefined;
    }

    fn push(self: *Client, outbound: Outbound) !void {
        try self.send_ring.push(outbound);
    }
};

fn sleepMs(ms: usize) void {
    var req: std.os.linux.timespec = .{
        .sec = @intCast(ms / std.time.ms_per_s),
        .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms),
    };
    var rem: std.os.linux.timespec = undefined;
    _ = std.os.linux.nanosleep(&req, &rem);
}

const testing = std.testing;

test "main-thread request guard drops superseded sidecar events" {
    var client = Client.init(testing.allocator);
    defer client.deinit();
    client.latest_request_id = 12;
    var old: ChunkEvent = .{ .id = 11, .seq = 0, .len = 3 };
    @memcpy(old.bytes[0..3], "old");
    var current: ChunkEvent = .{ .id = 12, .seq = 0, .len = 3 };
    @memcpy(current.bytes[0..3], "new");
    try client.recv_ring.push(.{ .chunk = old });
    try client.recv_ring.push(.{ .done = .{ .id = 11, .finish_reason = .stop } });
    try client.recv_ring.push(.{ .chunk = current });
    const got = client.nextEvent().?;
    try testing.expectEqualStrings("new", got.chunk.text());
    try testing.expectEqual(@as(u64, 2), client.stale_events_dropped);
}

test "worker parses hostile line boundaries into fixed allocation-free events" {
    const Memory = struct {
        allocator: Allocator,
        input: []const u8,
        offset: usize = 0,
        output: std.ArrayList(u8) = .empty,

        fn transport(self: *@This()) lsp_client.Transport {
            return .{ .ctx = self, .writeFn = write, .readFn = read, .deinitFn = deinit };
        }
        fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.output.appendSlice(self.allocator, bytes);
        }
        fn read(ctx: *anyopaque, buf: []u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.offset == self.input.len) return 0;
            const n = @min(@as(usize, 3), @min(buf.len, self.input.len - self.offset));
            @memcpy(buf[0..n], self.input[self.offset .. self.offset + n]);
            self.offset += n;
            return n;
        }
        fn deinit(_: *anyopaque) void {}
    };

    const wire =
        "{\"v\":1,\"type\":\"ready\",\"protocol_version\":1,\"providers\":[\"llama_cpp\"],\"capabilities\":{\"streaming\":true,\"cancel\":true,\"max_concurrent_requests\":8,\"authenticated\":[]}}\n" ++
        "{\"v\":1,\"type\":\"chunk\",\"id\":4,\"seq\":0,\"text\":\"a\\nb\"}\n" ++
        "{\"v\":1,\"type\":\"done\",\"id\":4,\"finish_reason\":\"stop\"}\n";
    var memory: Memory = .{ .allocator = testing.allocator, .input = wire };
    defer memory.output.deinit(testing.allocator);
    var outbound: spsc.Spsc(Outbound, send_capacity) = .{};
    var inbound: spsc.Spsc(Event, recv_capacity) = .{};
    var worker = Worker.init(testing.allocator, memory.transport(), &outbound, &inbound);
    defer worker.deinit();
    try outbound.push(.hello);
    while (memory.offset < wire.len) _ = try worker.pump();
    try testing.expectEqual(std.meta.Tag(Event).ready, std.meta.activeTag(inbound.pop().?));
    const chunk = inbound.pop().?.chunk;
    try testing.expectEqualStrings("a\nb", chunk.text());
    try testing.expectEqual(protocol.FinishReason.stop, inbound.pop().?.done.finish_reason);
    try testing.expect(std.mem.indexOf(u8, memory.output.items, "\"type\":\"hello\"") != null);
}
