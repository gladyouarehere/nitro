//! Linux Go tooling: the same installer runs during setup and first file open.
//! Only atomics and an immutable, published server path reach the frame loop.
const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .linux;
pub const Status = enum(u8) { idle, checking, installing, ready, failed };
const installer = @embedFile("go_tools_install.sh");

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    root: []u8,
    server_path: [:0]u8,
    log_path: []u8,
    state: std.atomic.Value(Status) = .init(.idle),
    server_ready: std.atomic.Value(bool) = .init(false),
    running: std.atomic.Value(bool) = .init(true),
    worker: ?std.Thread = null,
    process_mutex: std.Io.Mutex = .init,
    process_id: c_int = 0,
    // Test seam for worker lifecycle checks without downloads or package builds.
    script: []const u8 = installer,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map) !Runtime {
        const root = try dataRoot(allocator, environ);
        errdefer allocator.free(root);
        const server = try std.fmt.allocPrintSentinel(allocator, "{s}/bin/gopls", .{root}, 0);
        errdefer allocator.free(server);
        return .{
            .allocator = allocator,
            .io = io,
            .environ = environ,
            .root = root,
            .server_path = server,
            .log_path = try std.fmt.allocPrint(allocator, "{s}/install.log", .{root}),
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.running.store(false, .release);
        if (supported) {
            self.process_mutex.lockUncancelable(self.io);
            if (self.process_id != 0) _ = kill(-self.process_id, 9);
            self.process_mutex.unlock(self.io);
        }
        if (self.worker) |thread| thread.join();
        self.allocator.free(self.root);
        self.allocator.free(self.server_path);
        self.allocator.free(self.log_path);
        self.* = undefined;
    }

    pub fn status(self: *const Runtime) Status {
        return self.state.load(.acquire);
    }

    pub fn serverPath(self: *const Runtime) ?[:0]const u8 {
        return if (self.server_ready.load(.acquire)) self.server_path else null;
    }

    pub fn ensure(self: *Runtime) void {
        if (!supported) return;
        if (self.state.cmpxchgStrong(.idle, .checking, .acq_rel, .acquire) != null) return;
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch {
            self.state.store(.failed, .release);
            return;
        };
    }

    /// Used by explicit LSP restart after a failed installation. Only joins an
    /// already completed worker; ordinary file opens never retry package builds.
    pub fn retry(self: *Runtime) void {
        if (self.status() != .failed) return self.ensure();
        if (self.worker) |thread| thread.join();
        self.worker = null;
        self.state.store(.idle, .release);
        self.ensure();
    }

    fn workerMain(self: *Runtime) void {
        const ok = self.install() catch false;
        self.state.store(if (ok) .ready else .failed, .release);
    }

    fn install(self: *Runtime) !bool {
        try std.Io.Dir.cwd().createDirPath(self.io, self.root);
        const log = try std.Io.Dir.cwd().createFile(self.io, self.log_path, .{ .permissions = .fromMode(0o600) });
        defer log.close(self.io);
        if (!self.runScript(log, &.{ "--check", "--lsp" })) self.state.store(.installing, .release);
        if (!self.runScript(log, &.{"--lsp"})) return false;
        self.server_ready.store(true, .release);
        if (self.runScript(log, &.{"--check"})) return true;
        self.state.store(.installing, .release);
        return self.runScript(log, &.{});
    }

    fn runScript(self: *Runtime, log: std.Io.File, args: []const []const u8) bool {
        if (!supported) return false;
        var argv: [7][]const u8 = undefined;
        argv[0..4].* = .{ "/bin/bash", "-c", self.script, "nitro-go-tools" };
        @memcpy(argv[4 .. 4 + args.len], args);
        self.process_mutex.lockUncancelable(self.io);
        if (!self.running.load(.acquire)) {
            self.process_mutex.unlock(self.io);
            return false;
        }
        var child = std.process.spawn(self.io, .{
            .argv = argv[0 .. 4 + args.len],
            .environ_map = self.environ,
            .pgid = 0,
            .stdin = .ignore,
            .stdout = .{ .file = log },
            .stderr = .{ .file = log },
        }) catch {
            self.process_mutex.unlock(self.io);
            return false;
        };
        self.process_id = child.id.?;
        self.process_mutex.unlock(self.io);
        while (true) {
            self.process_mutex.lockUncancelable(self.io);
            var result: c_int = 0;
            const reaped = waitpid(self.process_id, &result, 1); // WNOHANG
            if (reaped < 0 and std.posix.errno(reaped) == .INTR) {
                self.process_mutex.unlock(self.io);
                continue;
            }
            if (reaped != 0) {
                self.process_id = 0;
                child.id = null;
                self.process_mutex.unlock(self.io);
                const status_bits: u32 = @bitCast(result);
                return reaped > 0 and std.os.linux.W.IFEXITED(status_bits) and std.os.linux.W.EXITSTATUS(status_bits) == 0;
            }
            self.process_mutex.unlock(self.io);
            var pause: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = std.c.nanosleep(&pause, null);
        }
    }
};

fn env(environ: ?*const std.process.Environ.Map, name: [:0]const u8) ?[]const u8 {
    if (environ) |map| return map.get(name);
    return if (std.c.getenv(name)) |value| std.mem.span(value) else null;
}

fn dataRoot(allocator: std.mem.Allocator, environ: ?*const std.process.Environ.Map) ![]u8 {
    if (env(environ, "XDG_DATA_HOME")) |root| return std.fmt.allocPrint(allocator, "{s}/nitro/go", .{root});
    return std.fmt.allocPrint(allocator, "{s}/.local/share/nitro/go", .{env(environ, "HOME") orelse ""});
}

/// Headless checks can resolve the managed server without provisioning it.
pub fn findServer(allocator: std.mem.Allocator) !?[:0]u8 {
    if (!supported) return null;
    const root = try dataRoot(allocator, null);
    defer allocator.free(root);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/bin/gopls", .{root}, 0);
    if (std.c.access(path, 1) == 0) return path;
    allocator.free(path);
    return null;
}

extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
extern "c" fn kill(pid: c_int, signal: c_int) c_int;

test "Go worker publishes LSP before optional tools finish and cancels its subprocess group" {
    if (!supported) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    var environment = std.process.Environ.Map.init(t.allocator);
    defer environment.deinit();
    try environment.put("XDG_DATA_HOME", root);
    var runtime = try Runtime.init(t.allocator, t.io, &environment);
    runtime.script = "case \"$1\" in --check) exit 1;; --lsp) exit 0;; *) /bin/sleep 30;; esac";
    runtime.ensure();
    const thread = runtime.worker;
    runtime.ensure();
    try t.expectEqual(thread, runtime.worker);
    for (0..2000) |_| {
        if (runtime.serverPath() != null and runtime.status() == .installing) break;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expect(runtime.serverPath() != null);
    try t.expectEqual(Status.installing, runtime.status());
    // deinit must cancel sleep and join promptly, rather than wait 30 seconds.
    runtime.deinit();
}

test "failed Go tooling can be retried without losing a working language server" {
    if (!supported) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    var environment = std.process.Environ.Map.init(t.allocator);
    defer environment.deinit();
    try environment.put("XDG_DATA_HOME", root);
    var runtime = try Runtime.init(t.allocator, t.io, &environment);
    defer runtime.deinit();
    runtime.script = "case \"$1\" in --lsp) exit 0;; *) exit 1;; esac";
    runtime.ensure();
    for (0..2000) |_| {
        if (runtime.status() == .failed) break;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expectEqual(Status.failed, runtime.status());
    try t.expect(runtime.serverPath() != null);
    runtime.worker.?.join();
    runtime.worker = null;
    runtime.script = "exit 0";
    runtime.retry();
    for (0..2000) |_| {
        if (runtime.status() == .ready) break;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expectEqual(Status.ready, runtime.status());
}
