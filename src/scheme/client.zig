//! scheme/client — main-thread facade for the live Chez swank child.
//!
//! Same shape as the AI sidecar client: one worker thread owns the pipes and
//! line parsing; the editor exchanges requests and results through the
//! lock-free SPSC rings. The child is `scheme -q` (or petite) fed the
//! embedded swank script on stdin followed by one request per line. A crash
//! tears down only the child — `exited` events let the runner restart it on
//! the next command.

const std = @import("std");
const Allocator = std.mem.Allocator;
const protocol = @import("protocol.zig");
const spsc = @import("../core/spsc.zig");
const lsp_client = @import("../lsp/client.zig");
const language_tools = @import("../editor/language_tools.zig");

pub const send_capacity = 16;
pub const recv_capacity = 32;
const read_buf_bytes = 8192;

const swank_script = @embedFile("nitro-swank.scm");

/// Interpreter candidates, resolved against PATH in order. `scheme` and
/// `petite` are what Arch's Chez package installs.
const interpreter_candidates = [_][]const u8{ "scheme", "petite", "chez", "chezscheme" };

pub const Event = union(enum) {
    /// First pong after spawn: the swank loop is live.
    ready,
    result: Result,
    exited,
};

pub const Result = struct {
    id: i64,
    ok: bool,
    /// Owned by the receiver: allocated by the worker, freed with
    /// `freeResult`.
    value: []u8,
    output: []u8,
};

pub fn freeResult(allocator: Allocator, result: *const Result) void {
    allocator.free(result.value);
    if (result.output.len > 0) allocator.free(result.output);
}

const Outbound = struct {
    /// Owned bytes; freed by the worker after writing.
    data: []u8,
};

pub const Client = struct {
    allocator: Allocator,
    io_threaded: std.Io.Threaded,
    child: std.process.Child,
    pipe: *lsp_client.PipeTransport,
    worker: *Worker,
    thread: ?std.Thread = null,
    send_ring: spsc.Spsc(Outbound, send_capacity) = .{},
    recv_ring: spsc.Spsc(Event, recv_capacity) = .{},
    next_id: i64 = 1,
    /// Interpreter path for status display and respawn.
    interpreter: [:0]u8,

    /// The environment map must outlive the spawn call the way the sidecar's
    /// does (main.zig builds one for the run session).
    pub fn spawn(allocator: Allocator, child_environ: ?*const std.process.Environ.Map) !*Client {
        const interpreter = try findInterpreter(allocator);
        errdefer allocator.free(interpreter);

        const client = try allocator.create(Client);
        errdefer allocator.destroy(client);
        client.* = .{
            .allocator = allocator,
            .io_threaded = undefined,
            .child = undefined,
            .pipe = undefined,
            .worker = undefined,
            .interpreter = interpreter,
        };
        errdefer {
            if (client.thread) |thread| thread.join();
        }

        client.io_threaded = std.Io.Threaded.init(allocator, .{});
        errdefer client.io_threaded.deinit();

        client.child = try std.process.spawn(client.io_threaded.io(), .{
            .argv = &.{ interpreter, "-q" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            // The spawn layer hands children an EMPTY environment unless one
            // is installed explicitly (same posture as the sidecar).
            .environ_map = child_environ,
        });
        errdefer client.child.kill(client.io_threaded.io());

        client.pipe = try lsp_client.PipeTransport.create(
            allocator,
            client.child.stdout.?.handle,
            client.child.stdin.?.handle,
        );
        errdefer allocator.destroy(client.pipe);

        // The swank program precedes every request on the same stdin; a
        // single write is safe because the script is far below the pipe
        // buffer size.
        client.pipe.transport().writeFn(client.pipe, swank_script) catch |err| {
            return err;
        };

        client.worker = try allocator.create(Worker);
        errdefer allocator.destroy(client.worker);
        client.worker.* = Worker.init(allocator, client.pipe.transport(), &client.send_ring, &client.recv_ring);
        client.thread = try std.Thread.spawn(.{}, workerMain, .{client.worker});
        return client;
    }

    pub fn deinit(self: *Client) void {
        if (self.thread) |thread| {
            self.worker.running = false;
            thread.join();
        }
        while (self.send_ring.pop()) |outbound| self.allocator.free(outbound.data);
        while (self.recv_ring.pop()) |event| {
            switch (event) {
                .result => |result| freeResult(self.allocator, &result),
                .ready, .exited => {},
            }
        }
        self.worker.deinit();
        self.allocator.destroy(self.worker);
        self.child.kill(self.io_threaded.io());
        self.io_threaded.deinit();
        self.allocator.free(self.interpreter);
        self.allocator.destroy(self);
    }

    /// Queues `(ping N)`; the resulting pong surfaces as `.ready`.
    pub fn ping(self: *Client) !i64 {
        return self.request("ping", "");
    }

    pub fn eval(self: *Client, form: []const u8) !i64 {
        return self.request("eval", form);
    }

    pub fn expand(self: *Client, form: []const u8) !i64 {
        return self.request("expand", form);
    }

    pub fn complete(self: *Client, prefix: []const u8) !i64 {
        return self.request("complete", prefix);
    }

    pub fn describe(self: *Client, name: []const u8) !i64 {
        return self.request("describe", name);
    }

    pub fn loadFile(self: *Client, path: []const u8) !i64 {
        return self.request("load", path);
    }

    fn request(self: *Client, op: []const u8, arg: []const u8) !i64 {
        const id = self.next_id;
        self.next_id += 1;
        const data = try self.encodeRequest(op, id, arg);
        try self.send_ring.push(.{ .data = data });
        return id;
    }

    fn encodeRequest(self: *Client, op: []const u8, id: i64, arg: []const u8) ![]u8 {
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer writer.deinit();
        try protocol.writeRequest(&writer.writer, op, id, arg);
        return writer.toOwnedSlice();
    }

    /// Pops one event, if any. `.result` payloads are owned; free with
    /// `freeResult`.
    pub fn nextEvent(self: *Client) ?Event {
        return self.recv_ring.pop();
    }

    pub fn sawHandshake(self: *const Client) bool {
        return self.worker.saw_pong;
    }
};

/// Finds Nitro's managed Chez first, then a compatible PATH interpreter.
/// Returned string is owned.
pub fn findInterpreter(allocator: Allocator) ![:0]u8 {
    return language_tools.findRuntime(allocator, &interpreter_candidates);
}

pub const Worker = struct {
    allocator: Allocator,
    transport: lsp_client.Transport,
    outbound: *spsc.Spsc(Outbound, send_capacity),
    inbound: *spsc.Spsc(Event, recv_capacity),
    line: std.ArrayList(u8) = .empty,
    read_buf: [read_buf_bytes]u8 = undefined,
    running: bool = true,
    saw_pong: bool = false,

    pub fn init(allocator: Allocator, transport: lsp_client.Transport, outbound: *spsc.Spsc(Outbound, send_capacity), inbound: *spsc.Spsc(Event, recv_capacity)) Worker {
        return .{ .allocator = allocator, .transport = transport, .outbound = outbound, .inbound = inbound };
    }

    pub fn deinit(self: *Worker) void {
        self.line.deinit(self.allocator);
        self.transport.deinitFn(self.transport.ctx);
        self.* = undefined;
    }

    pub fn run(self: *Worker) void {
        while (self.running) {
            const active = self.pump() catch {
                self.push(.exited);
                self.running = false;
                break;
            };
            if (!active) sleepMs(2);
        }
    }

    /// One non-blocking protocol cycle; the worker thread drives it.
    fn pump(self: *Worker) !bool {
        var active = try self.drainOutbound();
        const n = try self.transport.readFn(self.transport.ctx, &self.read_buf);
        if (n == 0) return active;
        active = true;
        try self.feed(self.read_buf[0..n]);
        return active;
    }

    fn feed(self: *Worker, bytes: []const u8) !void {
        for (bytes) |c| {
            if (c == '\n') {
                self.dispatchLine(self.line.items) catch |err| {
                    if (err == error.OutOfMemory) return err;
                };
                self.line.clearRetainingCapacity();
            } else {
                try self.line.append(self.allocator, c);
            }
        }
    }

    fn dispatchLine(self: *Worker, line: []const u8) !void {
        const reply = (protocol.parseReply(line) catch null) orelse return;
        switch (reply.kind) {
            .pong => {
                self.saw_pong = true;
                self.push(.ready);
            },
            .ok, .err => {
                const value = try self.unescapeOwned(reply.value);
                const output = try self.unescapeOwned(reply.output);
                self.inbound.push(.{ .result = .{
                    .id = reply.id,
                    .ok = reply.kind == .ok,
                    .value = value,
                    .output = output,
                } }) catch {
                    self.allocator.free(value);
                    if (output.len > 0) self.allocator.free(output);
                };
            },
        }
    }

    fn unescapeOwned(self: *Worker, escaped: []const u8) ![]u8 {
        const out = try self.allocator.alloc(u8, escaped.len);
        const n = protocol.unescape(escaped, out);
        return self.allocator.realloc(out, n) catch out[0..n];
    }

    fn drainOutbound(self: *Worker) !bool {
        var active = false;
        while (self.outbound.pop()) |entry| {
            active = true;
            defer self.allocator.free(entry.data);
            try self.transport.writeFn(self.transport.ctx, entry.data);
        }
        return active;
    }

    fn push(self: *Worker, event: Event) void {
        self.inbound.push(event) catch {};
    }
};

fn workerMain(worker: *Worker) void {
    worker.run();
}

fn sleepMs(ms: u64) void {
    var request: std.os.linux.timespec = .{
        .sec = @intCast(ms / std.time.ms_per_s),
        .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms),
    };
    var remaining: std.os.linux.timespec = undefined;
    _ = std.os.linux.nanosleep(&request, &remaining);
}
