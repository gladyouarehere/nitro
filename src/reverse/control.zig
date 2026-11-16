//! reverse/control — JSON-lines control socket for external agents and CLIs.
//!
//! The accept/read/write loop runs on a worker; the frame thread pops one
//! command per frame and hands back exactly one reply. A command is applied
//! before its reply is written, so a successful `rename` or `goto` reply is
//! the ordering guarantee that the next presented frame already shows it.
const std = @import("std");
const spsc = @import("../core/spsc.zig");

pub const max_command_bytes: usize = 16 * 1024;
pub const max_reply_bytes: usize = 256 * 1024;

pub const Command = struct { id: u64, line: []u8 };
const Reply = struct { id: u64, bytes: []u8 };

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    listener: std.Io.net.Server,
    commands: spsc.Spsc(Command, 8) = .{},
    replies: spsc.Spsc(Reply, 8) = .{},
    next_id: u64 = 1,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !*Server {
        const owned = try allocator.dupe(u8, path);
        errdefer allocator.free(owned);
        // A previous crash leaves the pathname behind; only this configured
        // endpoint is ours to replace.
        std.Io.Dir.cwd().deleteFile(io, owned) catch {};
        const address = try std.Io.net.UnixAddress.init(owned);
        var listener = try address.listen(io, .{});
        errdefer listener.deinit(io);
        // The parent directory is 0700 under XDG_RUNTIME_DIR, but /tmp is not.
        // Fail closed if the socket cannot be made owner-only.
        const path_z = try allocator.allocSentinel(u8, owned.len, 0);
        defer allocator.free(path_z);
        @memcpy(path_z[0..owned.len], owned);
        if (std.c.chmod(path_z.ptr, 0o600) != 0) return error.PermissionDenied;
        const self = try allocator.create(Server);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .path = owned, .listener = listener };
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        return self;
    }

    pub fn destroy(self: *Server) void {
        self.stop.store(true, .release);
        // Wake a blocked accept without touching the listener from another
        // thread. The resulting empty connection is ignored by the worker.
        if (std.Io.net.UnixAddress.init(self.path)) |address| {
            if (address.connect(self.io)) |stream| {
                stream.close(self.io);
            } else |_| {}
        } else |_| {}
        if (self.thread) |thread| thread.join();
        self.listener.deinit(self.io);
        std.Io.Dir.cwd().deleteFile(self.io, self.path) catch {};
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
        var read_buffer: [max_command_bytes]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        const line = reader.interface.takeDelimiter('\n') catch return orelse return;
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

    fn workerMain(self: *Server) void {
        while (!self.stop.load(.acquire)) {
            var stream = self.listener.accept(self.io) catch |err| {
                if (self.stop.load(.acquire)) break;
                if (err == error.SocketNotListening or err == error.ConnectionAborted) continue;
                std.Io.sleep(self.io, .fromNanoseconds(10 * std.time.ns_per_ms), .awake) catch {};
                continue;
            };
            self.handle(stream);
            stream.close(self.io);
        }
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
    const address = try std.Io.net.UnixAddress.init(path);
    const stream = try address.connect(io);
    defer stream.close(io);
    var write_buffer: [max_command_bytes + 1]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.writeAll(line);
    try writer.interface.writeAll("\n");
    try writer.interface.flush();

    var read_buffer: [max_reply_bytes]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const reply = (try reader.interface.takeDelimiter('\n')) orelse return error.EmptyReply;
    return allocator.dupe(u8, reply);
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
    const reply = try std.fmt.allocPrint(testing.allocator, "{{\"ok\":true,\"id\":{d}}}", .{command.?.id});
    server.reply(command.?.id, reply);
    thread.join();
    try testing.expect(response != null);
    defer testing.allocator.free(response.?);
    try testing.expect(std.mem.indexOf(u8, response.?, "\"ok\":true") != null);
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
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "stale" });
    var server = try Server.create(testing.allocator, io, path);
    defer server.destroy();
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    try testing.expect(stat.kind == .unix_domain_socket);
    // The stale regular file is gone and the new listener accepts a connection.
    const address = try std.Io.net.UnixAddress.init(path);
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
