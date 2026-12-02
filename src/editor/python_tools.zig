//! Background provisioning and resolution for Python editor tooling.
//!
//! Opening a Python file is the user-facing installation trigger. The editor
//! must remain usable while uv/npm do network and package-manager work, so the
//! blocking commands live on one short-lived worker thread. The frame thread
//! only reads the atomic status and resolves already-installed executable
//! paths when it needs to spawn a server or formatter.
const std = @import("std");
const builtin = @import("builtin");

pub const Status = enum(u8) {
    idle,
    checking,
    installing,
    ready,
    failed,
};

const allocator_limit: std.Io.Limit = .limited(256 * 1024);
const pyright_version = "pyright@1.1.413";

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: ?*const std.process.Environ.Map,
    status_value: std.atomic.Value(u8) = .init(@backingInt(Status.idle)),
    worker: ?std.Thread = null,
    running: std.atomic.Value(bool) = .init(true),
    process_mutex: std.Io.Mutex = .init,
    process_id: c_int = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        environ_map: ?*const std.process.Environ.Map,
    ) Runtime {
        return .{
            .allocator = allocator,
            .io = io,
            .environ_map = environ_map,
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.running.store(false, .release);
        if (builtin.os.tag == .linux) {
            self.process_mutex.lockUncancelable(self.io);
            if (self.process_id != 0) _ = kill(-self.process_id, 9);
            self.process_mutex.unlock(self.io);
        }
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
        self.* = undefined;
    }

    pub fn status(self: *const Runtime) Status {
        return @fromBackingInt(@intCast(self.status_value.load(.acquire)));
    }

    /// Starts provisioning once. Repeated Python opens while checking or
    /// installing share the same worker and never spawn a second package
    /// manager. `checking` is deliberately distinct from `installing`: the
    /// editor must not tell the user that it is installing until a package
    /// manager command is actually about to run.
    pub fn ensure(self: *Runtime) void {
        if (self.status_value.cmpxchgStrong(
            @backingInt(Status.idle),
            @backingInt(Status.checking),
            .acq_rel,
            .acquire,
        ) != null) return;
        const worker = std.Thread.spawn(.{}, workerMain, .{self}) catch {
            self.status_value.store(@backingInt(Status.failed), .release);
            return;
        };
        self.worker = worker;
    }

    pub fn retry(self: *Runtime) void {
        if (self.status() != .failed) return self.ensure();
        if (self.worker) |thread| thread.join();
        self.worker = null;
        self.status_value.store(@backingInt(Status.idle), .release);
        self.ensure();
    }

    fn workerMain(self: *Runtime) void {
        const ok = self.install() catch false;
        self.status_value.store(
            @backingInt(if (ok) Status.ready else Status.failed),
            .release,
        );
    }

    fn install(self: *Runtime) !bool {
        if (!formatterAvailable(self.allocator, self.environ_map, "ruff") and
            !formatterAvailable(self.allocator, self.environ_map, "black"))
        {
            self.markInstalling();
            const uv = [_][]const u8{ "uv", "tool", "install", "--force", "ruff" };
            if (!self.runCommand(&uv)) return false;
        }
        if (!formatterAvailable(self.allocator, self.environ_map, "ruff") and
            !formatterAvailable(self.allocator, self.environ_map, "black")) return false;

        if (!lspAvailable(self.allocator, self.environ_map)) {
            self.markInstalling();
            const data_home = try dataHome(self.allocator, self.environ_map);
            defer self.allocator.free(data_home);
            const destination = try std.fmt.allocPrint(self.allocator, "{s}/nitro/lsp", .{data_home});
            defer self.allocator.free(destination);
            const npm = [_][]const u8{
                "npm",
                "install",
                "--prefix",
                destination,
                "--save-exact",
                "--ignore-scripts",
                "--no-audit",
                "--no-fund",
                pyright_version,
            };
            if (!self.runCommand(&npm)) return false;
        }
        return lspAvailable(self.allocator, self.environ_map);
    }

    fn markInstalling(self: *Runtime) void {
        self.status_value.store(@backingInt(Status.installing), .release);
    }

    fn runCommand(self: *Runtime, argv: []const []const u8) bool {
        if (builtin.os.tag == .linux) return self.runCommandLinux(argv);
        const result = std.process.run(self.allocator, self.io, .{
            .argv = argv,
            .stdout_limit = allocator_limit,
            .stderr_limit = allocator_limit,
            .environ_map = self.environ_map,
        }) catch return false;
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        return switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
    }

    fn runCommandLinux(self: *Runtime, argv: []const []const u8) bool {
        self.process_mutex.lockUncancelable(self.io);
        if (!self.running.load(.acquire)) {
            self.process_mutex.unlock(self.io);
            return false;
        }
        var child = std.process.spawn(self.io, .{
            .argv = argv,
            .environ_map = self.environ_map,
            .pgid = 0,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch {
            self.process_mutex.unlock(self.io);
            return false;
        };
        self.process_id = child.id.?;
        self.process_mutex.unlock(self.io);
        while (true) {
            self.process_mutex.lockUncancelable(self.io);
            var result: c_int = 0;
            const reaped = waitpid(self.process_id, &result, 1);
            if (reaped < 0 and std.posix.errno(reaped) == .INTR) {
                self.process_mutex.unlock(self.io);
                continue;
            }
            if (reaped != 0) {
                self.process_id = 0;
                child.id = null;
                self.process_mutex.unlock(self.io);
                const bits: u32 = @bitCast(result);
                return reaped > 0 and std.os.linux.W.IFEXITED(bits) and std.os.linux.W.EXITSTATUS(bits) == 0;
            }
            self.process_mutex.unlock(self.io);
            const pause: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = std.c.nanosleep(&pause, null);
        }
    }
};

/// Finds a user-local formatter without trusting the launcher's PATH. uv's
/// default tool bin is `~/.local/bin`; explicit uv/XDG bin directories are
/// honored when present, then PATH remains the normal fallback for distro-
/// installed tools.
pub fn findFormatter(allocator: std.mem.Allocator, name: []const u8) !?[:0]u8 {
    return findFormatterIn(allocator, null, name);
}

fn findFormatterIn(allocator: std.mem.Allocator, environ: ?*const std.process.Environ.Map, name: []const u8) !?[:0]u8 {
    if (env(environ, "UV_TOOL_BIN_DIR")) |directory| {
        if (try executableIn(allocator, directory, name)) |path| return path;
    }
    if (env(environ, "XDG_BIN_HOME")) |directory| {
        if (try executableIn(allocator, directory, name)) |path| return path;
    }
    if (env(environ, "HOME")) |home| {
        const local_bin = try std.fmt.allocPrint(allocator, "{s}/.local/bin", .{home});
        defer allocator.free(local_bin);
        if (try executableIn(allocator, local_bin, name)) |path| return path;
    }
    return executableOnPath(allocator, environ, name);
}

fn executableOnPath(allocator: std.mem.Allocator, environ: ?*const std.process.Environ.Map, name: []const u8) !?[:0]u8 {
    if (env(environ, "PATH")) |path| {
        var directories = std.mem.splitScalar(u8, path, ':');
        while (directories.next()) |directory| {
            if (directory.len == 0) continue;
            if (try executableIn(allocator, directory, name)) |candidate| return candidate;
        }
    }
    return null;
}

fn formatterAvailable(allocator: std.mem.Allocator, environ: ?*const std.process.Environ.Map, name: []const u8) bool {
    const path = findFormatterIn(allocator, environ, name) catch return false;
    if (path) |owned| allocator.free(owned);
    return path != null;
}

fn lspAvailable(allocator: std.mem.Allocator, environ: ?*const std.process.Environ.Map) bool {
    if (executableOnPath(allocator, environ, "pyright-langserver") catch null) |path| {
        allocator.free(path);
        return true;
    }
    const root = dataHome(allocator, environ) catch return false;
    defer allocator.free(root);
    const path = std.fmt.allocPrintSentinel(
        allocator,
        "{s}/nitro/lsp/node_modules/.bin/pyright-langserver",
        .{root},
        0,
    ) catch return false;
    defer allocator.free(path);
    return std.c.access(path, 1) == 0;
}

fn env(environ: ?*const std.process.Environ.Map, name: [:0]const u8) ?[]const u8 {
    if (environ) |map| return map.get(name);
    return if (std.c.getenv(name)) |raw| std.mem.span(raw) else null;
}

fn dataHome(allocator: std.mem.Allocator, environ: ?*const std.process.Environ.Map) ![]u8 {
    if (env(environ, "XDG_DATA_HOME")) |root| {
        if (root.len != 0) return allocator.dupe(u8, root);
    }
    if (env(environ, "HOME")) |home| return std.fmt.allocPrint(allocator, "{s}/.local/share", .{home});
    return error.HomeUnavailable;
}

fn executableIn(allocator: std.mem.Allocator, directory: []const u8, name: []const u8) !?[:0]u8 {
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ directory, name }, 0);
    if (std.c.access(path, 1) == 0) return path;
    allocator.free(path);
    return null;
}

extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
extern "c" fn kill(pid: c_int, signal: c_int) c_int;

test "formatter lookup prefers an executable user-local candidate" {
    // This test only checks the resolver's contract when the candidate is
    // absent; it never mutates PATH or invokes a package manager.
    const path = try findFormatter(std.testing.allocator, "nitro-test-formatter-that-does-not-exist");
    try std.testing.expect(path == null);
}

test "accepted Python tooling retry reuses PATH server and Black without downloads" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    var environment = std.process.Environ.Map.init(t.allocator);
    defer environment.deinit();
    try environment.put("HOME", root);
    try environment.put("PATH", root);
    try environment.put("XDG_DATA_HOME", root);
    // Executable lookup follows the Io backend's environment, not the map.
    const block = try environment.createPosixBlock(t.allocator, .{});
    defer block.deinit(t.allocator);
    var threaded = std.Io.Threaded.init(t.allocator, .{ .environ = .{ .block = block } });
    defer threaded.deinit();
    var runtime = Runtime.init(t.allocator, threaded.io(), &environment);
    defer runtime.deinit();
    runtime.ensure();
    for (0..2000) |_| {
        if (runtime.status() == .failed) break;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expectEqual(Status.failed, runtime.status());
    for ([_][]const u8{ "black", "pyright-langserver" }) |name| {
        const file = try tmp.dir.createFile(t.io, name, .{ .permissions = .fromMode(0o755) });
        file.close(t.io);
    }
    runtime.retry();
    for (0..2000) |_| {
        if (runtime.status() == .ready) break;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expectEqual(Status.ready, runtime.status());
    try t.expect(!runtime.runCommand(&.{ "/bin/sh", "-c", "exit 7" }));
}

test "Python shutdown cancels package-manager descendants" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    const Worker = struct {
        fn run(runtime: *Runtime) void {
            _ = runtime.runCommand(&.{ "/bin/sh", "-c", "/bin/sleep 30" });
        }
    };
    var runtime = Runtime.init(t.allocator, t.io, null);
    runtime.worker = try std.Thread.spawn(.{}, Worker.run, .{&runtime});
    for (0..2000) |_| {
        runtime.process_mutex.lockUncancelable(t.io);
        const started = runtime.process_id != 0;
        runtime.process_mutex.unlock(t.io);
        if (started) break;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    runtime.deinit();
}
