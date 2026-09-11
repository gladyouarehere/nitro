//! Worker-side execution adapter for `remote_workspace.Workspace`.
//!
//! The workspace model owns only bounded request/response rings and validated
//! target metadata. This module owns the worker lifecycle and invokes explicit
//! operation callbacks with the argv produced by the model. A callback may do
//! blocking process or filesystem work, but it is never called by the frame
//! thread: `processOne` is for a caller-owned worker and `start` runs the loop
//! on a dedicated thread.

const std = @import("std");
const workspace_mod = @import("remote_workspace.zig");

const Allocator = std.mem.Allocator;

pub const max_response_message = workspace_mod.max_response_message;

pub const Error = error{
    AlreadyStarted,
    NotStarted,
    MissingCallback,
    CallbackMessageTooLong,
};

/// A callback receives borrowed request and argv storage. `message` is a
/// bounded output buffer owned by the adapter; return the number of bytes
/// written to it. Returning an error produces a bounded failed response.
///
/// The callback is the command-execution seam. A real implementation can pass
/// `argv` directly to `std.process.spawn`/`std.process.run`; it must not join
/// these elements into a shell command. The adapter itself retains no
/// credentials and performs no shell interpolation.
pub const Callback = *const fn (
    context: *anyopaque,
    request: *const workspace_mod.Request,
    argv: []const []const u8,
    message: []u8,
) anyerror!usize;

/// `executeFn` is a fallback for all operations. The operation-specific
/// callbacks are preferred, which lets a caller keep read/write/mkdir policy
/// explicit while still sharing a process runner for connect/disconnect.
pub const Callbacks = struct {
    context: *anyopaque,
    executeFn: ?Callback = null,
    connectFn: ?Callback = null,
    disconnectFn: ?Callback = null,
    reopenFn: ?Callback = null,
    readFn: ?Callback = null,
    writeFn: ?Callback = null,
    mkdirFn: ?Callback = null,
};

pub const Step = enum {
    idle,
    processed,
};

pub const Runtime = struct {
    allocator: Allocator,
    workspace: *workspace_mod.Workspace,
    callbacks: Callbacks,
    stop_requested: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    response_drops: u64 = 0,

    /// The returned value must reach its final address before `start`: the
    /// workspace wake seam and worker thread retain `self`.
    pub fn init(
        allocator: Allocator,
        workspace: *workspace_mod.Workspace,
        callbacks: Callbacks,
    ) Runtime {
        return .{
            .allocator = allocator,
            .workspace = workspace,
            .callbacks = callbacks,
        };
    }

    /// Starts the dedicated worker. No callback can run on the caller thread.
    pub fn start(self: *Runtime) !void {
        if (self.thread != null) return error.AlreadyStarted;
        self.stop_requested.store(false, .release);
        self.workspace.setAdapter(.{ .context = self, .wake = null });
        self.thread = std.Thread.spawn(.{}, workerMain, .{self}) catch |err| {
            self.workspace.setAdapter(null);
            return err;
        };
    }

    /// Requests termination without waiting. The worker observes this between
    /// bounded requests; a currently-running callback is allowed to finish.
    pub fn stop(self: *Runtime) void {
        self.stop_requested.store(true, .release);
    }

    /// Requests termination and joins the worker. It is safe to call when no
    /// worker was started, and is the required teardown before workspace or
    /// callback context storage is freed.
    pub fn join(self: *Runtime) void {
        self.stop();
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }

    pub fn deinit(self: *Runtime) void {
        self.join();
        if (self.workspace.adapter) |adapter| {
            if (adapter.context == @as(*anyopaque, @ptrCast(self))) self.workspace.setAdapter(null);
        }
        self.* = undefined;
    }

    pub fn isRunning(self: *const Runtime) bool {
        return self.thread != null;
    }

    /// Processes one queued request without waiting for work. This is the
    /// worker-owned, deterministic seam used by tests and by custom worker
    /// loops. Callback execution may block, but only the calling worker does.
    pub fn processOne(self: *Runtime) Step {
        const request = self.workspace.workerPopRequest() orelse return .idle;
        const response = self.execute(request);
        self.workspace.workerPushResponse(response) catch {
            // Never wait for a frame-thread consumer. Requests are bounded and
            // a full response ring is represented by this drop counter.
            self.response_drops +%= 1;
        };
        return .processed;
    }

    /// Runs until `stop` is requested. The short idle sleep prevents a worker
    /// from spinning while retaining a nonblocking request seam for callers.
    pub fn runLoop(self: *Runtime) void {
        while (!self.stop_requested.load(.acquire)) {
            if (self.processOne() == .idle) {
                sleepNs(std.time.ns_per_ms);
            }
        }
    }

    fn workerMain(self: *Runtime) void {
        self.runLoop();
    }

    fn execute(self: *Runtime, request: workspace_mod.Request) workspace_mod.Response {
        var command = workspace_mod.buildCommand(self.allocator, &self.workspace.target, request) catch |err| {
            return workspace_mod.Response.failed(request.id, @errorName(err));
        };
        defer command.deinit();

        const callback = self.callbackFor(request.kind) orelse
            return workspace_mod.Response.failed(request.id, @errorName(error.MissingCallback));

        var response = workspace_mod.Response{ .id = request.id, .kind = responseKind(request.kind) };
        const written = callback(
            self.callbacks.context,
            &request,
            command.argv,
            response.message[0..],
        ) catch |err| {
            return workspace_mod.Response.failed(request.id, @errorName(err));
        };
        if (written > response.message.len) {
            return workspace_mod.Response.failed(request.id, @errorName(error.CallbackMessageTooLong));
        }
        response.message_len = @intCast(written);
        return response;
    }

    fn callbackFor(self: *const Runtime, kind: workspace_mod.RequestKind) ?Callback {
        return switch (kind) {
            .connect => self.callbacks.connectFn orelse self.callbacks.executeFn,
            .disconnect => self.callbacks.disconnectFn orelse self.callbacks.executeFn,
            .reopen => self.callbacks.reopenFn orelse self.callbacks.executeFn,
            .read => self.callbacks.readFn orelse self.callbacks.executeFn,
            .write => self.callbacks.writeFn orelse self.callbacks.executeFn,
            .mkdir => self.callbacks.mkdirFn orelse self.callbacks.executeFn,
        };
    }
};

fn responseKind(kind: workspace_mod.RequestKind) workspace_mod.ResponseKind {
    return switch (kind) {
        .connect, .reopen => .connected,
        .disconnect => .disconnected,
        .read, .write, .mkdir => .completed,
    };
}

/// Clock sleep without an Io instance (worker-thread idle wait); the raw
/// syscall keeps the bounded worker loop nonblocking on Linux.
fn sleepNs(ns: u64) void {
    var request: std.os.linux.timespec = .{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    var remaining: std.os.linux.timespec = undefined;
    _ = std.os.linux.nanosleep(&request, &remaining);
}
test "runtime passes model argv as bounded callback elements" {
    const Fake = struct {
        calls: usize = 0,
        argc: usize = 0,
        hostile: bool = false,

        fn execute(
            context: *anyopaque,
            _: *const workspace_mod.Request,
            argv: []const []const u8,
            message: []u8,
        ) !usize {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            self.argc = argv.len;
            self.hostile = argv.len > 0 and std.mem.eql(u8, argv[argv.len - 1], "/work/a;echo pwned");
            @memcpy(message[0..2], "ok");
            return 2;
        }
    };

    const target = try workspace_mod.parseTarget(std.testing.allocator, "docker://dev/work");
    var workspace = workspace_mod.Workspace.init(std.testing.allocator, target);
    defer workspace.deinit();
    var fake: Fake = .{};
    var runtime = Runtime.init(std.testing.allocator, &workspace, .{
        .context = &fake,
        .executeFn = Fake.execute,
    });

    _ = try workspace.connect();
    try std.testing.expectEqual(Step.processed, runtime.processOne());
    const connected = (try workspace.pollResponse()).?;
    try std.testing.expectEqual(workspace_mod.ResponseKind.connected, connected.kind);
    try std.testing.expectEqualStrings("ok", connected.messageSlice());

    _ = try workspace.enqueueOperation(.read, "/work/a;echo pwned");
    try std.testing.expectEqual(Step.processed, runtime.processOne());
    const completed = (try workspace.pollResponse()).?;
    try std.testing.expectEqual(workspace_mod.ResponseKind.completed, completed.kind);
    try std.testing.expect(fake.hostile);
    try std.testing.expectEqual(@as(usize, 5), fake.argc);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
}

test "operation callbacks are explicit and response text is bounded" {
    const Fake = struct {
        calls: usize = 0,

        fn read(
            context: *anyopaque,
            _: *const workspace_mod.Request,
            argv: []const []const u8,
            message: []u8,
        ) !usize {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            try std.testing.expectEqualStrings("cat", argv[3]);
            @memcpy(message[0..3], "ok!");
            return 3;
        }
    };

    const target = try workspace_mod.parseTarget(std.testing.allocator, "docker://dev/work");
    var workspace = workspace_mod.Workspace.init(std.testing.allocator, target);
    defer workspace.deinit();
    var fake: Fake = .{};
    var runtime = Runtime.init(std.testing.allocator, &workspace, .{
        .context = &fake,
        .readFn = Fake.read,
    });

    _ = try workspace.connect();
    // The connection callback is intentionally absent: this response is
    // failed, then the model is put into its connected state for the seam.
    try std.testing.expectEqual(Step.processed, runtime.processOne());
    _ = try workspace.pollResponse();
    workspace.state = .connected;
    _ = try workspace.enqueueOperation(.read, "/work/file");
    try std.testing.expectEqual(Step.processed, runtime.processOne());
    const response = (try workspace.pollResponse()).?;
    try std.testing.expectEqual(workspace_mod.ResponseKind.completed, response.kind);
    try std.testing.expectEqualStrings("ok!", response.messageSlice());
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}
