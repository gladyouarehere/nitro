//! Process startup and teardown never run on the editor's input thread.
//! A generation tags each startup; switching again cancels its ownership.
const std = @import("std");
const client_mod = @import("client.zig");
const Client = client_mod.Client;
const Spsc = @import("../core/spsc.zig").Spsc;

pub const Lifecycle = struct {
    allocator: std.mem.Allocator,
    requests: Spsc(Request, 64) = .{},
    results: Spsc(Result, 64) = .{},
    generation: std.atomic.Value(u64) = .init(0),
    running: std.atomic.Value(bool) = .init(true),
    thread: ?std.Thread = null,
    pending: bool = false, // editor thread only

    const Request = union(enum) {
        start: struct { generation: u64, client: *Client, argv: [][]const u8 },
        retire: *Client,
    };
    pub const Result = struct { generation: u64, client: ?*Client, err: ?anyerror = null };

    pub fn create(allocator: std.mem.Allocator) !*Lifecycle {
        const self = try allocator.create(Lifecycle);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn canQueue(self: *const Lifecycle, count: usize) bool {
        return self.requests.count() + count <= 64;
    }

    pub fn cancel(self: *Lifecycle) void {
        _ = self.generation.fetchAdd(1, .acq_rel);
        self.pending = false;
    }

    /// Transfers client ownership only on success; argv is copied because
    /// command resolution uses temporary strings on the editor thread.
    pub fn start(self: *Lifecycle, client: *Client, argv: []const []const u8) !void {
        const owned = try self.allocator.alloc([]const u8, argv.len);
        var copied: usize = 0;
        errdefer {
            for (owned[0..copied]) |arg| self.allocator.free(arg);
            self.allocator.free(owned);
        }
        for (argv, 0..) |arg, i| {
            owned[i] = try self.allocator.dupe(u8, arg);
            copied += 1;
        }
        const generation = self.generation.fetchAdd(1, .acq_rel) +% 1;
        try self.requests.push(.{ .start = .{ .generation = generation, .client = client, .argv = owned } });
        self.pending = true;
    }

    pub fn retire(self: *Lifecycle, client: *Client) error{Full}!void {
        try self.requests.push(.{ .retire = client });
    }

    /// Obsolete completions return to the lifecycle worker for cleanup.
    /// Queue pressure delays polling instead of making the UI join a child.
    pub fn poll(self: *Lifecycle) ?Result {
        while (self.canQueue(1)) {
            const result = self.results.pop() orelse return null;
            if (result.generation == self.generation.load(.acquire)) {
                self.pending = false;
                return result;
            }
            if (result.client) |client| self.retire(client) catch unreachable;
        }
        return null;
    }

    pub fn destroy(self: *Lifecycle) void {
        self.cancel();
        self.running.store(false, .release);
        if (self.thread) |thread| thread.join();
        while (self.results.pop()) |result| if (result.client) |client| self.destroyClient(client);
        self.allocator.destroy(self);
    }

    fn destroyClient(self: *Lifecycle, client: *Client) void {
        client.deinit();
        self.allocator.destroy(client);
    }

    fn process(self: *Lifecycle, request: Request) void {
        switch (request) {
            .retire => |client| self.destroyClient(client),
            .start => |start_request| {
                defer {
                    for (start_request.argv) |arg| self.allocator.free(arg);
                    self.allocator.free(start_request.argv);
                }
                const client = start_request.client;
                if (start_request.generation != self.generation.load(.acquire)) {
                    self.destroyClient(client);
                    return;
                }
                client.spawn(start_request.argv) catch |err| {
                    self.destroyClient(client);
                    self.results.push(.{ .generation = start_request.generation, .client = null, .err = err }) catch {};
                    return;
                };
                if (start_request.generation != self.generation.load(.acquire)) {
                    self.destroyClient(client);
                    return;
                }
                self.results.push(.{ .generation = start_request.generation, .client = client }) catch self.destroyClient(client);
            },
        }
    }

    fn run(self: *Lifecycle) void {
        while (self.running.load(.acquire) or self.requests.count() != 0) {
            if (self.requests.pop()) |request| self.process(request) else {
                sleepMs(1);
            }
        }
    }
};

fn sleepMs(ms: u32) void {
    if (@import("builtin").os.tag == .windows) {
        Sleep(ms);
    } else {
        const request: std.c.timespec = .{ .sec = ms / 1000, .nsec = @as(i64, ms % 1000) * std.time.ns_per_ms };
        _ = std.c.nanosleep(&request, null);
    }
}
extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;

test "slow client teardown cannot block subsequent editor lifecycle requests" {
    const Gate = struct {
        entered: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        fn write(_: *anyopaque, _: []const u8) !void {}
        fn read(_: *anyopaque, _: []u8) !usize {
            return 0;
        }
        fn destroy(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.entered.store(true, .release);
            while (!self.release.load(.acquire)) sleepMs(1);
        }
    };
    const a = std.testing.allocator;
    var gate: Gate = .{};
    const lifecycle = try Lifecycle.create(a);
    defer lifecycle.destroy();
    defer gate.release.store(true, .release);
    const old = try a.create(Client);
    old.* = try Client.init(a, "file:///old.cc", "cpp");
    try old.attachWorker(.{ .ctx = &gate, .writeFn = Gate.write, .readFn = Gate.read, .deinitFn = Gate.destroy }, .{}, false);
    try lifecycle.retire(old);
    for (0..2000) |_| {
        if (gate.entered.load(.acquire)) break;
        sleepMs(1);
    }
    try std.testing.expect(gate.entered.load(.acquire));
    const next = try a.create(Client);
    next.* = try Client.init(a, "file:///next.py", "python");
    try lifecycle.start(next, &.{"cancelled-before-spawn"});
    try std.testing.expect(lifecycle.pending);
    lifecycle.cancel();
    // The test thread reached here while teardown is still waiting on gate.
    try std.testing.expect(!gate.release.load(.acquire));
}

test "cancelled queued startup never spawns and releases its client and argv" {
    const a = std.testing.allocator;
    var lifecycle: Lifecycle = .{ .allocator = a };
    const client = try a.create(Client);
    client.* = try Client.init(a, "file:///cancelled.py", "python");
    try lifecycle.start(client, &.{"must-never-be-spawned"});
    try std.testing.expect(lifecycle.pending);
    lifecycle.cancel();
    lifecycle.process(lifecycle.requests.pop().?);
    try std.testing.expect(!lifecycle.pending);
    try std.testing.expect(lifecycle.poll() == null);
}

test "obsolete startup results are retired and only the current generation is adopted" {
    const a = std.testing.allocator;
    var lifecycle: Lifecycle = .{ .allocator = a };
    const old = try a.create(Client);
    old.* = try Client.init(a, "file:///old.c", "c");
    try lifecycle.results.push(.{ .generation = 0, .client = old });
    lifecycle.cancel();
    try lifecycle.results.push(.{ .generation = 1, .client = null, .err = error.FileNotFound });
    const current = lifecycle.poll().?;
    try std.testing.expectEqual(@as(u64, 1), current.generation);
    try std.testing.expectEqual(error.FileNotFound, current.err.?);
    lifecycle.process(lifecycle.requests.pop().?);
}
