//! reverse/control — JSON-lines control socket for external agents and CLIs.
//!
//! The accept/read/write loop runs on a worker; the frame thread pops one
//! command per frame and hands back exactly one reply. A command is applied
//! before its reply is written, so a successful `rename` or `goto` reply is
//! the ordering guarantee that the next presented frame already shows it.
const std = @import("std");
const spsc = @import("../core/spsc.zig");

pub const max_command_bytes: usize = 16 * 1024;
pub const max_reply_bytes: usize = 6 * @import("model.zig").max_decompile_bytes + 1024 * 1024;

pub const Command = struct { id: u64, line: []u8 };
const Reply = struct { id: u64, bytes: []u8 };

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    listener: std.Io.net.Server,
    path_lock: std.Io.File,
    commands: spsc.Spsc(Command, 8) = .{},
    replies: spsc.Spsc(Reply, 8) = .{},
    next_id: u64 = 1,
    stop: std.atomic.Value(bool) = .init(false),
    group: std.Io.Group = .init,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !*Server {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidSocketPath;
        const address = try std.Io.net.UnixAddress.init(path);
        const owned = try allocator.dupe(u8, path);
        errdefer allocator.free(owned);
        // Hold this inode for the listener's lifetime, including stale cleanup.
        const lock_path = try std.fmt.allocPrint(allocator, "{s}.lock", .{path});
        defer allocator.free(lock_path);
        const cwd = std.Io.Dir.cwd();
        const path_lock = cwd.createFile(io, lock_path, .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .permissions = @import("projects.zig").filePermissions(),
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => try cwd.openFile(io, lock_path, .{
                .mode = .read_write,
                .follow_symlinks = false,
                .allow_directory = false,
                .lock = .exclusive,
                .lock_nonblocking = true,
            }),
            else => return err,
        };
        errdefer path_lock.close(io);
        if ((try path_lock.stat(io)).kind != .file) return error.InvalidSocketPath;
        var listener = address.listen(io, .{}) catch |err| blk: {
            if (err != error.AddressInUse) return err;
            const stat = try cwd.statFile(io, path, .{ .follow_symlinks = false });
            if (stat.kind != .unix_domain_socket) return error.AddressInUse;
            if (address.connect(io)) |stream| {
                stream.close(io);
                return error.AddressInUse;
            } else |connect_err| switch (connect_err) {
                error.ConnectionRefused => {},
                else => return connect_err,
            }
            try cwd.deleteFile(io, path);
            break :blk try address.listen(io, .{});
        };
        errdefer listener.deinit(io);
        errdefer cwd.deleteFile(io, path) catch {};
        // The parent directory is 0700 under XDG_RUNTIME_DIR, but /tmp is not.
        // Fail closed if the socket cannot be made owner-only.
        const path_z = try allocator.allocSentinel(u8, owned.len, 0);
        defer allocator.free(path_z);
        @memcpy(path_z[0..owned.len], owned);
        if (std.c.chmod(path_z.ptr, 0o600) != 0) return error.PermissionDenied;
        const self = try allocator.create(Server);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .path = owned, .listener = listener, .path_lock = path_lock };
        try self.group.concurrent(io, workerMain, .{self});
        return self;
    }

    pub fn destroy(self: *Server) void {
        self.stop.store(true, .release);
        self.group.cancel(self.io);
        self.listener.deinit(self.io);
        std.Io.Dir.cwd().deleteFile(self.io, self.path) catch {};
        self.path_lock.close(self.io);
        while (self.commands.pop()) |command| self.allocator.free(command.line);
        while (self.replies.pop()) |queued_reply| self.allocator.free(queued_reply.bytes);
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    pub fn poll(self: *Server) ?Command {
        return self.commands.pop();
    }

    /// Transfers ownership of `bytes`; a full reply ring drops it rather than
    /// stalling the frame.
    pub fn reply(self: *Server, id: u64, bytes: []u8) void {
        self.replies.push(.{ .id = id, .bytes = bytes }) catch self.allocator.free(bytes);
    }

    fn waitForReply(self: *Server, id: u64) ?[]u8 {
        while (!self.stop.load(.acquire)) {
            const queued_reply = self.replies.pop() orelse {
                std.Io.sleep(self.io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
                continue;
            };
            if (queued_reply.id != id) {
                self.allocator.free(queued_reply.bytes);
                continue;
            }
            return queued_reply.bytes;
        }
        return null;
    }

    fn handle(self: *Server, stream: std.Io.net.Stream) void {
        if (!sameUser(stream)) return;
        var read_buffer: [max_command_bytes + 1]u8 = undefined;
        const line = readCommand(self.io, stream, &read_buffer, 5 * std.time.ns_per_s) catch return;
        if (line.len == 0 or line.len > max_command_bytes) return;
        const copy = self.allocator.dupe(u8, line) catch return;
        const id = self.next_id;
        self.next_id +%= 1;
        self.commands.push(.{ .id = id, .line = copy }) catch {
            self.allocator.free(copy);
            var writer_buffer: [4096]u8 = undefined;
            var writer = stream.writer(self.io, &writer_buffer);
            writer.interface.writeAll("{\"ok\":false,\"error\":\"editor command queue full\"}\n") catch {};
            writer.interface.flush() catch {};
            return;
        };
        const reply_bytes = self.waitForReply(id) orelse return;
        defer self.allocator.free(reply_bytes);
        var writer_buffer: [8192]u8 = undefined;
        var writer = stream.writer(self.io, &writer_buffer);
        writer.interface.writeAll(reply_bytes) catch return;
        writer.interface.writeAll("\n") catch return;
        writer.interface.flush() catch {};
    }

    fn workerMain(self: *Server) std.Io.Cancelable!void {
        while (!self.stop.load(.acquire)) {
            var stream = self.listener.accept(self.io) catch |err| {
                if (self.stop.load(.acquire)) break;
                if (err == error.Canceled) return error.Canceled;
                if (err == error.SocketNotListening or err == error.ConnectionAborted) continue;
                try std.Io.sleep(self.io, .fromNanoseconds(10 * std.time.ns_per_ms), .awake);
                continue;
            };
            self.handle(stream);
            stream.close(self.io);
        }
    }

    fn readCommand(io: std.Io, stream: std.Io.net.Stream, buffer: []u8, timeout_ns: u64) ![]const u8 {
        const deadline = std.Io.Timeout{ .deadline = .fromNow(io, .{
            .raw = .fromNanoseconds(timeout_ns),
            .clock = .awake,
        }) };
        var used: usize = 0;
        while (used < buffer.len) {
            var slices = [_][]u8{buffer[used..]};
            const result = try io.operateTimeout(.{ .net_read = .{
                .socket_handle = stream.socket.handle,
                .data = &slices,
            } }, deadline);
            const n = (try result.net_read).data_len;
            if (n == 0) return error.EmptyCommand;
            if (std.mem.indexOfScalar(u8, buffer[used..][0..n], '\n')) |end| return buffer[0 .. used + end];
            used += n;
        }
        return error.CommandTooLarge;
    }
};

/// One blocking request/response for `nitro re ...` subcommands.
pub fn request(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    line: []const u8,
) ![]u8 {
    if (line.len > max_command_bytes) return error.CommandTooLarge;
    if (line.len == 0 or std.mem.indexOfScalar(u8, line, '\n') != null) return error.InvalidCommand;
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = try address.connect(io);
    defer stream.close(io);
    if (!sameUser(stream)) return error.PermissionDenied;
    var write_buffer: [max_command_bytes + 1]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.writeAll(line);
    try writer.interface.writeAll("\n");
    try writer.interface.flush();

    var read_buffer: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var reply: std.ArrayList(u8) = .empty;
    errdefer reply.deinit(allocator);
    try reader.interface.appendRemaining(allocator, &reply, .limited(max_reply_bytes + 1));
    if (reply.items.len == 0 or reply.items[reply.items.len - 1] != '\n') return error.EmptyReply;
    _ = reply.pop();
    return reply.toOwnedSlice(allocator);
}

fn sameUser(stream: std.Io.net.Stream) bool {
    if (@import("builtin").os.tag != .linux) return true;
    const linux = std.os.linux;
    var credentials: extern struct { pid: c_int, uid: u32, gid: u32 } = undefined;
    var size: std.c.socklen_t = @sizeOf(@TypeOf(credentials));
    return std.c.getsockopt(stream.socket.handle, linux.SOL.SOCKET, linux.SO.PEERCRED, &credentials, &size) == 0 and
        size == @sizeOf(@TypeOf(credentials)) and credentials.uid == linux.getuid();
}

const testing = std.testing;

test "control socket round-trips a command after the main side replies" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buffer);
    const socket_path = try std.fmt.allocPrint(testing.allocator, "{s}/control.sock", .{path_buffer[0..len]});
    defer testing.allocator.free(socket_path);
    var server = try Server.create(testing.allocator, io, socket_path);
    defer server.destroy();

    const Client = struct {
        fn run(allocator: std.mem.Allocator, io_: std.Io, path: []const u8, out: *?[]u8) void {
            out.* = request(allocator, io_, path, "{\"cmd\":\"status\"}") catch null;
        }
    };
    var response: ?[]u8 = null;
    const thread = try std.Thread.spawn(.{}, Client.run, .{ testing.allocator, io, socket_path, &response });
    var command: ?Command = null;
    for (0..5000) |_| {
        if (server.poll()) |value| {
            command = value;
            break;
        }
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    try testing.expect(command != null);
    defer testing.allocator.free(command.?.line);
    const padding = try testing.allocator.alloc(u8, 300_000);
    defer testing.allocator.free(padding);
    @memset(padding, 'x');
    const reply = try std.fmt.allocPrint(testing.allocator, "{{\"ok\":true,\"id\":{d},\"padding\":\"{s}\"}}", .{ command.?.id, padding });
    server.reply(command.?.id, reply);
    thread.join();
    try testing.expect(response != null);
    defer testing.allocator.free(response.?);
    try testing.expect(std.mem.indexOf(u8, response.?, "\"ok\":true") != null);
    try testing.expect(response.?.len > 256 * 1024);
}

test "control socket is owner-only and its path is removed on destroy" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer testing.allocator.free(path);
    var server = try Server.create(testing.allocator, io, path);
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    server.destroy();
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, path, .{}));
}

test "a stale socket pathname is replaced and a fresh server becomes reachable" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer testing.allocator.free(path);
    const address = try std.Io.net.UnixAddress.init(path);
    var stale = try address.listen(io, .{});
    stale.deinit(io);
    var server = try Server.create(testing.allocator, io, path);
    defer server.destroy();
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    try testing.expect(stat.kind == .unix_domain_socket);
    // A stale socket is gone and the new listener accepts a connection.
    const stream = try address.connect(io);
    stream.close(io);
}

test "oversized commands are rejected before they reach a server" {
    const io = testing.io;
    const oversized = try testing.allocator.alloc(u8, max_command_bytes + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, 'x');
    try testing.expectError(error.CommandTooLarge, request(testing.allocator, io, "/tmp/does-not-matter.sock", oversized));
}

test "three sequential commands receive three replies in order" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer testing.allocator.free(path);
    var server = try Server.create(testing.allocator, io, path);
    defer server.destroy();

    const Client = struct {
        fn run(allocator: std.mem.Allocator, io_: std.Io, socket_path: []const u8, replies: *[3]?[]u8) void {
            for (0..3) |i| {
                var buf: [64]u8 = undefined;
                const line = std.fmt.bufPrint(&buf, "{{\"cmd\":\"step\",\"n\":{d}}}", .{i}) catch return;
                replies[i] = request(allocator, io_, socket_path, line) catch null;
                if (replies[i] == null) return;
            }
        }
    };
    var replies: [3]?[]u8 = .{ null, null, null };
    const thread = try std.Thread.spawn(.{}, Client.run, .{ testing.allocator, io, path, &replies });
    var handled: usize = 0;
    for (0..5000) |_| {
        while (server.poll()) |command| {
            const reply = try std.fmt.allocPrint(testing.allocator, "{{\"ok\":true,\"n\":{d}}}", .{handled});
            server.reply(command.id, reply);
            testing.allocator.free(command.line);
            handled += 1;
        }
        if (handled == 3) break;
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    thread.join();
    try testing.expectEqual(@as(usize, 3), handled);
    for (replies, 0..) |reply, i| {
        defer if (reply) |bytes| testing.allocator.free(bytes);
        try testing.expect(reply != null);
        var buf: [64]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buf, "{{\"ok\":true,\"n\":{d}}}", .{i});
        try testing.expectEqualStrings(expected, reply.?);
    }
}

test "two concurrent clients are serialized without losing a reply" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer testing.allocator.free(path);
    var server = try Server.create(testing.allocator, io, path);
    defer server.destroy();

    const Client = struct {
        fn run(allocator: std.mem.Allocator, io_: std.Io, socket_path: []const u8, reply: *?[]u8) void {
            reply.* = request(allocator, io_, socket_path, "{\"cmd\":\"status\"}") catch null;
        }
    };
    var first: ?[]u8 = null;
    var second: ?[]u8 = null;
    const one = try std.Thread.spawn(.{}, Client.run, .{ testing.allocator, io, path, &first });
    const two = try std.Thread.spawn(.{}, Client.run, .{ testing.allocator, io, path, &second });
    var handled: usize = 0;
    for (0..5000) |_| {
        while (server.poll()) |command| {
            server.reply(command.id, try testing.allocator.dupe(u8, "{\"ok\":true}"));
            testing.allocator.free(command.line);
            handled += 1;
        }
        if (handled == 2) break;
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    one.join();
    two.join();
    try testing.expectEqual(@as(usize, 2), handled);
    defer if (first) |bytes| testing.allocator.free(bytes);
    defer if (second) |bytes| testing.allocator.free(bytes);
    try testing.expectEqualStrings("{\"ok\":true}", first.?);
    try testing.expectEqualStrings("{\"ok\":true}", second.?);
}

test "second server cannot replace a live listener or an unrelated file" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/control.sock", .{buffer[0..len]});
    defer testing.allocator.free(path);
    const server = try Server.create(testing.allocator, io, path);
    try testing.expectError(error.WouldBlock, Server.create(testing.allocator, io, path));
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = try address.connect(io);
    stream.close(io);
    server.destroy();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "keep me" });
    try testing.expectError(error.AddressInUse, Server.create(testing.allocator, io, path));
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, .limited(32));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("keep me", bytes);
}

test "shutdown cancels a client that never finishes its command" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/control.sock", .{buffer[0..len]});
    defer testing.allocator.free(path);
    const server = try Server.create(testing.allocator, io, path);
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = try address.connect(io);
    defer stream.close(io);
    try std.Io.sleep(io, .fromNanoseconds(10 * std.time.ns_per_ms), .awake);
    server.destroy();
}

test "command framing accepts the exact limit and times out idle reads" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buffer);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/control.sock", .{buffer[0..len]});
    defer testing.allocator.free(path);
    const address = try std.Io.net.UnixAddress.init(path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try address.connect(io);
    defer client.close(io);
    const accepted = try listener.accept(io);
    defer accepted.close(io);
    var data: [max_command_bytes + 1]u8 = undefined;
    try testing.expectError(error.Timeout, Server.readCommand(io, accepted, &data, std.time.ns_per_ms));
    @memset(data[0..max_command_bytes], 'x');
    data[max_command_bytes] = '\n';
    var writer_buffer: [max_command_bytes + 1]u8 = undefined;
    var writer = client.writer(io, &writer_buffer);
    try writer.interface.writeAll(&data);
    try writer.interface.flush();
    const line = try Server.readCommand(io, accepted, &data, std.time.ns_per_s);
    try testing.expectEqual(max_command_bytes, line.len);
}

test "request rejects empty and multiline frames before connecting" {
    try testing.expectError(error.InvalidCommand, request(testing.allocator, testing.io, "/tmp/unused.sock", ""));
    try testing.expectError(error.InvalidCommand, request(testing.allocator, testing.io, "/tmp/unused.sock", "{}\n{}"));
}
