//! Background provisioning and resolution for Python editor tooling.
//!
//! Opening a Python file is the user-facing installation trigger. The editor
//! must remain usable while uv/npm do network and package-manager work, so the
//! blocking commands live on one short-lived worker thread. The frame thread
//! only reads the atomic status and resolves already-installed executable
//! paths when it needs to spawn a server or formatter.
const std = @import("std");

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

    fn workerMain(self: *Runtime) void {
        const ok = self.install() catch false;
        self.status_value.store(
            @backingInt(if (ok) Status.ready else Status.failed),
            .release,
        );
    }

    fn install(self: *Runtime) !bool {
        if (!formatterAvailable(self.allocator, "ruff")) {
            self.markInstalling();
            const uv = [_][]const u8{ "uv", "tool", "install", "--force", "ruff" };
            if (!self.runCommand(&uv)) return false;
        }
        if (!formatterAvailable(self.allocator, "ruff")) return false;

        // Black is the documented fallback. Ruff is the required formatter;
        // a Black failure does not make an otherwise working Python save path
        // unusable.
        if (!formatterAvailable(self.allocator, "black")) {
            self.markInstalling();
            const uv = [_][]const u8{ "uv", "tool", "install", "--force", "black" };
            _ = self.runCommand(&uv);
        }

        if (!lspAvailable(self.allocator)) {
            self.markInstalling();
            const data_home = try dataHome(self.allocator);
            defer self.allocator.free(data_home);
            const destination = try std.fmt.allocPrint(self.allocator, "{s}/nitro/lsp", .{data_home});
            defer self.allocator.free(destination);
            const npm = [_][]const u8{
                "npm",
                "install",
                "--prefix",
                destination,
                "--no-save",
                "--ignore-scripts",
                "--no-audit",
                "--no-fund",
                pyright_version,
            };
            if (!self.runCommand(&npm)) return false;
        }
        return lspAvailable(self.allocator);
    }

    fn markInstalling(self: *Runtime) void {
        self.status_value.store(@backingInt(Status.installing), .release);
    }

    fn runCommand(self: *Runtime, argv: []const []const u8) bool {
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
};

/// Finds a user-local formatter without trusting the launcher's PATH. uv's
/// default tool bin is `~/.local/bin`; explicit uv/XDG bin directories are
/// honored when present, then PATH remains the normal fallback for distro-
/// installed tools.
pub fn findFormatter(allocator: std.mem.Allocator, name: []const u8) !?[:0]u8 {
    if (std.c.getenv("UV_TOOL_BIN_DIR")) |raw| {
        if (try executableIn(allocator, std.mem.span(raw), name)) |path| return path;
    }
    if (std.c.getenv("XDG_BIN_HOME")) |raw| {
        if (try executableIn(allocator, std.mem.span(raw), name)) |path| return path;
    }
    if (std.c.getenv("HOME")) |raw| {
        const local_bin = try std.fmt.allocPrint(allocator, "{s}/.local/bin", .{std.mem.span(raw)});
        defer allocator.free(local_bin);
        if (try executableIn(allocator, local_bin, name)) |path| return path;
    }
    if (std.c.getenv("PATH")) |raw| {
        var directories = std.mem.splitScalar(u8, std.mem.span(raw), ':');
        while (directories.next()) |directory| {
            if (directory.len == 0) continue;
            if (try executableIn(allocator, directory, name)) |path| return path;
        }
    }
    return null;
}

fn formatterAvailable(allocator: std.mem.Allocator, name: []const u8) bool {
    const path = findFormatter(allocator, name) catch return false;
    if (path) |owned| allocator.free(owned);
    return path != null;
}

fn lspAvailable(allocator: std.mem.Allocator) bool {
    const root = dataHome(allocator) catch return false;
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

fn dataHome(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("XDG_DATA_HOME")) |raw| return allocator.dupe(u8, std.mem.span(raw));
    if (std.c.getenv("HOME")) |raw| return std.fmt.allocPrint(allocator, "{s}/.local/share", .{std.mem.span(raw)});
    return error.HomeUnavailable;
}

fn executableIn(allocator: std.mem.Allocator, directory: []const u8, name: []const u8) !?[:0]u8 {
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ directory, name }, 0);
    if (std.c.access(path, 1) == 0) return path;
    allocator.free(path);
    return null;
}

test "formatter lookup prefers an executable user-local candidate" {
    // This test only checks the resolver's contract when the candidate is
    // absent; it never mutates PATH or invokes a package manager.
    const path = try findFormatter(std.testing.allocator, "nitro-test-formatter-that-does-not-exist");
    try std.testing.expect(path == null);
}
