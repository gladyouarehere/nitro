const std = @import("std");
const FD_SETSIZE = 64;
const FdSet = extern struct {
    fd_count: u32,
    fd_array: [FD_SETSIZE]usize,
};
const Timeval = extern struct {
    sec: c_long,
    usec: c_long,
};
extern "ws2_32" fn select(nfds: c_int, read: ?*FdSet, write: ?*FdSet, except: ?*FdSet, timeout: ?*const Timeval) callconv(.winapi) c_int;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
test "select on std.Io listener" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var target = try std.Io.net.IpAddress.parseIp4("127.0.0.1", listener.socket.address.getPort());
    var client = try std.Io.net.IpAddress.connect(&target, io, .{ .mode = .stream });
    defer client.close(io);
    std.debug.print("client connected\n", .{});
    var set = FdSet{ .fd_count = 1, .fd_array = undefined };
    set.fd_array[0] = @intFromPtr(listener.socket.handle);
    const tv = Timeval{ .sec = 2, .usec = 0 };
    const rc = select(0, &set, null, null, &tv);
    std.debug.print("select rc={d} lasterr={d} count={d}\n", .{ rc, WSAGetLastError(), if (rc > 0) set.fd_count else 0 });
    try std.testing.expect(rc == 1);
    var server = try listener.accept(io);
    defer server.close(io);
    std.debug.print("accepted ok\n", .{});
}
