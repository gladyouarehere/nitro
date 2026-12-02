//! Crash-isolated real Jupyter kernel, with bounded JSON-lines worker IO.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const spsc = @import("../core/spsc.zig");
const lsp = @import("../lsp/client.zig");
const script = @embedFile("notebook_kernel.py");
pub const max_request_bytes = 2 * 1024 * 1024;
pub const max_event_bytes = 24 * 1024 * 1024;
pub const Tag = struct { buffer_id: u64 = 0, version: u64 = 0, cell_id: u64 = 0 };
pub const Kind = enum { ready, output, complete, status, failure, exited };
pub const Event = struct {
    kind: Kind,
    id: u64 = 0,
    session: u64 = 1,
    tag: Tag = .{},
    execution_count: ?i64 = null,
    duration_ms: u64 = 0,
    outputs_json: []u8,
    text: []u8,
    ok: bool = false,
};
pub fn freeEvent(allocator: Allocator, event: *const Event) void {
    allocator.free(event.outputs_json);
    allocator.free(event.text);
}
const Outbound = struct { data: []u8 };
pub const Client = struct {
    allocator: Allocator,
    io: std.Io,
    interpreter: []u8,
    project_root: []u8,
    environ: ?*const std.process.Environ.Map,
    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = .init(true),
    outbound: spsc.Spsc(Outbound, 16) = .{},
    inbound: spsc.Spsc(Event, 8) = .{},
    session: u64 = 1,
    next_id: u64 = 1,

    /// Only creates the worker here. Spawn and all pipe IO happen off-frame.
    /// io/environ must outlive this client. Explicit create never executes code.
    pub fn create(allocator: Allocator, io: std.Io, interpreter: []const u8, project_root: []const u8, environ: ?*const std.process.Environ.Map) !*Client {
        const self = try allocator.create(Client);
        errdefer allocator.destroy(self);
        const python = try allocator.dupe(u8, interpreter);
        errdefer allocator.free(python);
        const root = try allocator.dupe(u8, project_root);
        errdefer allocator.free(root);
        self.* = .{ .allocator = allocator, .io = io, .interpreter = python, .project_root = root, .environ = environ };
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        return self;
    }
    pub fn deinit(self: *Client) void {
        self.running.store(false, .release);
        if (self.thread) |thread| thread.join();
        while (self.outbound.pop()) |entry| self.allocator.free(entry.data);
        while (self.inbound.pop()) |event| freeEvent(self.allocator, &event);
        self.allocator.free(self.interpreter);
        self.allocator.free(self.project_root);
        self.allocator.destroy(self);
    }
    pub fn execute(self: *Client, source: []const u8, tag: Tag) !u64 {
        if (source.len > max_request_bytes) return error.RequestTooLarge;
        const id = self.next_id;
        try self.send(.{ .op = "execute", .id = id, .session = self.session, .tag = tag, .source = source });
        self.next_id += 1;
        return id;
    }
    pub fn interrupt(self: *Client, id: u64) !void {
        try self.send(.{ .op = "interrupt", .session = self.session, .id = id });
    }
    pub fn restart(self: *Client) !void {
        const session = self.session + 1;
        try self.send(.{ .op = "restart", .session = session });
        self.session = session;
    }
    fn send(self: *Client, value: anytype) !void {
        if (!self.running.load(.acquire)) return error.KernelExited;
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();
        try std.json.Stringify.value(value, .{}, &writer.writer);
        try writer.writer.writeByte('\n');
        if (writer.written().len > max_request_bytes) return error.RequestTooLarge;
        const data = try writer.toOwnedSlice();
        errdefer self.allocator.free(data);
        try self.outbound.push(.{ .data = data });
    }
    pub fn nextEvent(self: *Client) ?Event {
        while (self.inbound.pop()) |event| {
            if (event.session == self.session or event.kind == .exited) return event;
            freeEvent(self.allocator, &event);
        }
        return null;
    }
    fn push(self: *Client, event: Event) bool {
        while (self.running.load(.acquire)) {
            self.inbound.push(event) catch {
                sleepMs(2);
                continue;
            };
            return true;
        }
        freeEvent(self.allocator, &event);
        return false;
    }
    fn workerMain(self: *Client) void {
        var buf: [256]u8 = undefined;
        var text: []const u8 = "Jupyter bridge exited";
        const reported = self.runWorker() catch |err| reported: {
            text = if (err == error.FileNotFound)
                std.fmt.bufPrint(&buf, "Python executable not found: {s}. Check NITRO_PYTHON.", .{self.interpreter}) catch "Python executable not found. Check NITRO_PYTHON."
            else
                std.fmt.bufPrint(&buf, "Jupyter worker failed: {s}", .{@errorName(err)}) catch "Jupyter worker failed";
            break :reported false;
        };
        if (!reported and self.running.load(.acquire)) {
            if (makeEvent(self.allocator, .exited, text)) |event| {
                _ = self.push(event);
            } else |_| {}
        }
        self.running.store(false, .release);
    }

    fn sendQueued(self: *Client, pipe: *lsp.PipeTransport) !void {
        while (self.outbound.pop()) |entry| {
            defer self.allocator.free(entry.data);
            try self.writePipe(pipe, entry.data, false);
        }
    }

    // True when the bridge already supplied a terminal diagnostic.
    fn runWorker(self: *Client) !bool {
        var child = try std.process.spawn(self.io, .{
            .argv = &.{ self.interpreter, "-u", "-B", "-c", script },
            .cwd = .{ .path = self.project_root },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .environ_map = self.environ,
        });
        defer child.kill(self.io);
        const pipe = try lsp.PipeTransport.create(self.allocator, child.stdout.?.handle, child.stdin.?.handle);
        defer self.allocator.destroy(pipe);
        pipe.wait_ms = 10;
        const transport = pipe.transport();
        if (builtin.os.tag == .linux) {
            const fd = child.stdin.?.handle;
            const flags = std.os.linux.fcntl(fd, std.os.linux.F.GETFL, 0);
            if (std.os.linux.errno(flags) != .SUCCESS) return error.PipeSetupFailed;
            // O_NONBLOCK prevents shutdown joining a worker blocked on stdin.
            const rc = std.os.linux.fcntl(fd, std.os.linux.F.SETFL, flags | 0x800);
            if (std.os.linux.errno(rc) != .SUCCESS) return error.PipeSetupFailed;
        }
        defer self.shutdownBridge(pipe);
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);
        var bytes: [8192]u8 = undefined;
        var write_error: ?anyerror = null;
        while (self.running.load(.acquire)) {
            if (write_error == null) self.sendQueued(pipe) catch |err| {
                // A failed startup can close stdin with its reason still queued on stdout.
                write_error = err;
            };
            const n = transport.readFn(transport.ctx, &bytes) catch |err| {
                if (err == error.EndOfStream) return if (write_error) |failure_err| failure_err else false;
                return err;
            };
            if (n == 0) if (write_error) |err| return err;
            for (bytes[0..n]) |byte| {
                if (byte == '\n') {
                    const event = try parseEvent(self.allocator, line.items);
                    line.clearRetainingCapacity();
                    // Backpressure never discards meaningful output. While
                    // waiting for the consumer, controls still reach Python.
                    var delivered = false;
                    errdefer if (!delivered) freeEvent(self.allocator, &event);
                    while (self.running.load(.acquire)) {
                        self.inbound.push(event) catch {
                            if (write_error == null) self.sendQueued(pipe) catch |err| {
                                write_error = err;
                            };
                            sleepMs(2);
                            continue;
                        };
                        delivered = true;
                        break;
                    }
                    if (!delivered) {
                        freeEvent(self.allocator, &event);
                        break;
                    }
                    if (event.kind == .exited) return true;
                } else {
                    if (line.items.len >= max_event_bytes) return error.ProtocolLimitExceeded;
                    try line.append(self.allocator, byte);
                }
            }
        }
        return false;
    }
    fn shutdownBridge(self: *Client, pipe: *lsp.PipeTransport) void {
        self.writePipe(pipe, "{\"op\":\"shutdown\"}\n", true) catch {};
        var bytes: [8192]u8 = undefined;
        const transport = pipe.transport();
        // At most one second of pipe polls before forced reaping.
        var rounds: usize = 0;
        while (rounds < 100) : (rounds += 1) {
            _ = transport.readFn(transport.ctx, &bytes) catch break;
        }
    }
    fn writePipe(self: *Client, pipe: *lsp.PipeTransport, data: []const u8, shutdown: bool) !void {
        if (builtin.os.tag != .linux) return pipe.transport().writeFn(pipe, data);
        var offset: usize = 0;
        var waits: usize = 0;
        while (offset < data.len) {
            if (!shutdown and !self.running.load(.acquire)) return error.Cancelled;
            const rc = std.os.linux.write(pipe.out_fd, data[offset..].ptr, data.len - offset);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.BrokenPipe;
                    offset += rc;
                    waits = 0;
                },
                .INTR => continue,
                .AGAIN => {
                    waits += 1;
                    if (waits > 500) return error.PipeWriteTimeout;
                    sleepMs(2);
                },
                else => return error.BrokenPipe,
            }
        }
    }
};

/// Session-owned teardown lane. Switching a buffer only enqueues ownership;
/// all process shutdown and joins occur on this worker. Drain at app shutdown.
pub const Retirer = struct {
    allocator: Allocator,
    queue: spsc.Spsc(*Client, 16) = .{},
    running: std.atomic.Value(bool) = .init(true),
    thread: ?std.Thread = null,
    pub fn create(allocator: Allocator) !*Retirer {
        const self = try allocator.create(Retirer);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    /// Ownership transfers only on success.
    pub fn retire(self: *Retirer, client: *Client) error{Full}!void {
        try self.queue.push(client);
    }
    pub fn deinit(self: *Retirer) void {
        self.running.store(false, .release);
        if (self.thread) |thread| thread.join();
        self.allocator.destroy(self);
    }
    fn run(self: *Retirer) void {
        while (self.running.load(.acquire) or self.queue.count() != 0) {
            if (self.queue.pop()) |client| client.deinit() else sleepMs(2);
        }
    }
};

fn makeEvent(allocator: Allocator, kind: Kind, text: []const u8) !Event {
    const message = try allocator.dupe(u8, text);
    errdefer allocator.free(message);
    const outputs = try allocator.dupe(u8, "[]");
    errdefer allocator.free(outputs);
    return .{ .kind = kind, .text = message, .outputs_json = outputs };
}

/// Public deterministic parser; it never evaluates cell source.
pub fn parseEvent(allocator: Allocator, line: []const u8) !Event {
    if (line.len > max_event_bytes) return error.ProtocolLimitExceeded;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{ .allocate = .alloc_always, .parse_numbers = false });
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidKernelEvent;
    const kind_value = root.object.get("kind") orelse return error.InvalidKernelEvent;
    if (kind_value != .string) return error.InvalidKernelEvent;
    const kind = std.meta.stringToEnum(Kind, kind_value.string) orelse return error.InvalidKernelEvent;
    const text = try allocator.dupe(u8, getString(root, "text") orelse "");
    errdefer allocator.free(text);
    const outputs = try allocator.dupe(u8, getString(root, "outputs_json") orelse "[]");
    errdefer allocator.free(outputs);
    var event: Event = .{ .kind = kind, .id = getUnsigned(root, "id") orelse 0, .session = getUnsigned(root, "session") orelse 1, .text = text, .outputs_json = outputs };
    if (root.object.get("ok")) |ok| {
        if (ok == .bool) event.ok = ok.bool;
    }
    event.execution_count = getSigned(root, "execution_count");
    event.duration_ms = getUnsigned(root, "duration_ms") orelse 0;
    if (root.object.get("tag")) |tag| {
        event.tag = .{ .buffer_id = getUnsigned(tag, "buffer_id") orelse 0, .version = getUnsigned(tag, "version") orelse 0, .cell_id = getUnsigned(tag, "cell_id") orelse 0 };
    }
    return event;
}
fn getString(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const item = value.object.get(key) orelse return null;
    return if (item == .string) item.string else null;
}
fn getUnsigned(value: std.json.Value, key: []const u8) ?u64 {
    if (value != .object) return null;
    const item = value.object.get(key) orelse return null;
    return switch (item) {
        .integer => |number| if (number >= 0) @intCast(number) else null,
        .number_string => |number| std.fmt.parseInt(u64, number, 10) catch null,
        else => null,
    };
}
fn getSigned(value: std.json.Value, key: []const u8) ?i64 {
    if (value != .object) return null;
    const item = value.object.get(key) orelse return null;
    return switch (item) {
        .integer => |number| number,
        .number_string => |number| std.fmt.parseInt(i64, number, 10) catch null,
        else => null,
    };
}
extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;
fn sleepMs(ms: u64) void {
    if (builtin.os.tag == .linux) {
        var request: std.os.linux.timespec = .{ .sec = @intCast(ms / std.time.ms_per_s), .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms) };
        var remaining: std.os.linux.timespec = undefined;
        _ = std.os.linux.nanosleep(&request, &remaining);
    } else {
        Sleep(@intCast(ms));
    }
}

test "kernel parser preserves full output snapshot and source tags" {
    const allocator = std.testing.allocator;
    const event = try parseEvent(allocator, "{\"kind\":\"complete\",\"session\":3,\"id\":9,\"tag\":{\"buffer_id\":2,\"version\":7,\"cell_id\":4},\"execution_count\":12,\"outputs_json\":\"[{\\\"output_type\\\":\\\"stream\\\",\\\"name\\\":\\\"stdout\\\",\\\"text\\\":\\\"hello\\\\n\\\"}]\",\"text\":\"hello\\n\",\"ok\":true}");
    defer freeEvent(allocator, &event);
    try std.testing.expectEqual(Kind.complete, event.kind);
    try std.testing.expectEqual(@as(u64, 3), event.session);
    try std.testing.expectEqual(@as(u64, 7), event.tag.version);
    try std.testing.expectEqual(@as(?i64, 12), event.execution_count);
    try std.testing.expectEqualStrings("hello\n", event.text);
    try std.testing.expect(std.mem.indexOf(u8, event.outputs_json, "stdout") != null);
}
test "kernel parser rejects malformed events and preserves unsigned identity boundaries" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidKernelEvent, parseEvent(allocator, "{\"kind\":\"unknown\"}"));
    const event = try parseEvent(allocator, "{\"kind\":\"complete\",\"id\":18446744073709551615,\"tag\":{\"buffer_id\":18446744073709551615,\"cell_id\":9223372036854775808,\"version\":7},\"execution_count\":1}");
    defer freeEvent(allocator, &event);
    try std.testing.expectEqual(std.math.maxInt(u64), event.id);
    try std.testing.expectEqual(std.math.maxInt(u64), event.tag.buffer_id);
    try std.testing.expectEqual(@as(u64, 9223372036854775808), event.tag.cell_id);
    try std.testing.expectEqual(@as(u64, 7), event.tag.version);
    try std.testing.expectEqual(@as(?i64, 1), event.execution_count);
}
