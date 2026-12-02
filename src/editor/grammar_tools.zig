//! Linux managed tree-sitter grammars no distribution packages (Zig). The
//! same installer runs during setup and on the first matching file open; only
//! atomics reach the frame loop.
const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .linux;
pub const Status = enum(u8) { idle, installing, ready, failed };
const installer = @embedFile("zig_grammar_install.sh");

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    root: []u8,
    query_path: [:0]u8,
    log_path: []u8,
    state: std.atomic.Value(Status) = .init(.idle),
    /// Set when an install made a grammar that was missing appear; the frame
    /// loop consumes it once to rebuild open buffers' highlighters.
    reload: std.atomic.Value(bool) = .init(false),
    /// True while a missing grammar is being built (not for the quick
    /// "already current" check), so the editor shows its progress card.
    building: std.atomic.Value(bool) = .init(false),
    /// Installer stage 0..stage_count, polled from its stage file by the
    /// worker; see zig_grammar_install.sh.
    stage: std.atomic.Value(u8) = .init(0),
    stage_path: []u8,
    running: std.atomic.Value(bool) = .init(true),
    worker: ?std.Thread = null,
    process_mutex: std.Io.Mutex = .init,
    process_id: c_int = 0,
    // Test seam for worker lifecycle checks without downloads or compilers.
    script: []const u8 = installer,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map) !Runtime {
        const root = try dataRoot(allocator, environ);
        errdefer allocator.free(root);
        const query = try std.fmt.allocPrintSentinel(allocator, "{s}/queries/zig/highlights.scm", .{root}, 0);
        errdefer allocator.free(query);
        return .{
            .allocator = allocator,
            .io = io,
            .environ = environ,
            .root = root,
            .query_path = query,
            .log_path = try std.fmt.allocPrint(allocator, "{s}/zig-install.log", .{root}),
            .stage_path = try std.fmt.allocPrint(allocator, "{s}/.zig-install-stage", .{root}),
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
        self.allocator.free(self.query_path);
        self.allocator.free(self.log_path);
        self.allocator.free(self.stage_path);
        self.* = undefined;
    }

    pub fn status(self: *const Runtime) Status {
        return self.state.load(.acquire);
    }

    /// Starts the background check/install once per session. The installer
    /// returns immediately when the pinned grammar is already current.
    pub fn ensure(self: *Runtime) void {
        if (!supported) return;
        if (self.state.cmpxchgStrong(.idle, .installing, .acq_rel, .acquire) != null) return;
        const missing = std.c.access(self.query_path, 4) != 0; // R_OK
        self.building.store(missing, .release);
        self.worker = std.Thread.spawn(.{}, workerMain, .{ self, missing }) catch {
            self.state.store(.failed, .release);
            return;
        };
    }

    pub fn retry(self: *Runtime) void {
        if (self.status() != .failed) return self.ensure();
        if (self.worker) |thread| thread.join();
        self.worker = null;
        self.state.store(.idle, .release);
        self.ensure();
    }

    /// Whether a missing grammar is being built right now, and how far along.
    pub fn progress(self: *const Runtime) ?Progress {
        if (!self.building.load(.acquire) or self.status() != .installing) return null;
        return .{ .stage = self.stage.load(.acquire) };
    }

    /// True once after an install produced a grammar that was missing.
    pub fn takeReload(self: *Runtime) bool {
        return self.reload.swap(false, .acq_rel);
    }

    fn workerMain(self: *Runtime, missing: bool) void {
        const ok = self.install() catch false;
        if (ok and missing) self.reload.store(true, .release);
        self.state.store(if (ok) .ready else .failed, .release);
        self.building.store(false, .release);
    }

    fn install(self: *Runtime) !bool {
        try std.Io.Dir.cwd().createDirPath(self.io, self.root);
        const log = try std.Io.Dir.cwd().createFile(self.io, self.log_path, .{ .permissions = .fromMode(0o600) });
        defer log.close(self.io);
        return self.runScript(log);
    }

    /// Worker-thread only: reads the installer's one-number stage file.
    fn pollStage(self: *Runtime) void {
        var buf: [8]u8 = undefined;
        const bytes = std.Io.Dir.cwd().readFile(self.io, self.stage_path, &buf) catch return;
        const value = std.fmt.parseInt(u8, std.mem.trim(u8, bytes, " \n"), 10) catch return;
        self.stage.store(@min(value, stage_count), .release);
    }

    fn runScript(self: *Runtime, log: std.Io.File) bool {
        if (!supported) return false;
        const argv = [_][]const u8{ "/bin/bash", "-c", self.script, "nitro-zig-grammar" };
        self.process_mutex.lockUncancelable(self.io);
        if (!self.running.load(.acquire)) {
            self.process_mutex.unlock(self.io);
            return false;
        }
        var child = std.process.spawn(self.io, .{
            .argv = &argv,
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
            self.pollStage();
            var pause: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = std.c.nanosleep(&pause, null);
        }
    }
};

pub const stage_count: u8 = 4;

pub const Progress = struct {
    /// 0 before the installer reports, then 1 download, 2 verify,
    /// 3 compile, 4 install.
    stage: u8,

    pub fn label(self: Progress) []const u8 {
        return switch (self.stage) {
            0 => "Preparing…",
            1 => "Downloading grammar…",
            2 => "Verifying checksum…",
            3 => "Compiling grammar…",
            else => "Installing…",
        };
    }
};

/// Whether `path` names a file whose grammar this runtime provisions.
pub fn handles(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".zig");
}

fn env(environ: ?*const std.process.Environ.Map, name: [:0]const u8) ?[]const u8 {
    if (environ) |map| return map.get(name);
    return if (std.c.getenv(name)) |value| std.mem.span(value) else null;
}

fn dataRoot(allocator: std.mem.Allocator, environ: ?*const std.process.Environ.Map) ![]u8 {
    if (env(environ, "XDG_DATA_HOME")) |root| return std.fmt.allocPrint(allocator, "{s}/nitro/tree-sitter", .{root});
    return std.fmt.allocPrint(allocator, "{s}/.local/share/nitro/tree-sitter", .{env(environ, "HOME") orelse ""});
}

extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
extern "c" fn kill(pid: c_int, signal: c_int) c_int;

test "grammar install runs once, signals one reload, and cancels its subprocess" {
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
    runtime.script = "exit 0";
    runtime.ensure();
    const thread = runtime.worker;
    runtime.ensure();
    try t.expectEqual(thread, runtime.worker);
    for (0..2000) |_| {
        if (runtime.status() == .ready) break;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expectEqual(Status.ready, runtime.status());
    try t.expect(runtime.takeReload());
    try t.expect(!runtime.takeReload());
    runtime.deinit();

    var failing = try Runtime.init(t.allocator, t.io, &environment);
    failing.script = "exit 3";
    failing.ensure();
    for (0..2000) |_| {
        if (failing.status() == .failed) break;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expectEqual(Status.failed, failing.status());
    try t.expect(!failing.takeReload());
    failing.worker.?.join();
    failing.worker = null;
    failing.script = "exit 0";
    failing.retry();
    for (0..2000) |_| {
        if (failing.status() == .ready) break;
        try t.expect(failing.status() != .failed);
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expectEqual(Status.ready, failing.status());
    try t.expect(failing.takeReload());
    failing.deinit();

    var slow = try Runtime.init(t.allocator, t.io, &environment);
    slow.script = "/bin/sleep 30";
    slow.ensure();
    // deinit must kill the sleep and join promptly instead of waiting 30s.
    slow.deinit();
}
