//! Shared helpers for reverse-engineering tests. Fixture binaries are built by
//! `tools/reverse/build-fixtures.sh` and their directory is supplied by the
//! build test step through `NITRO_RE_FIXTURES`; a missing directory skips the
//! fixture-dependent tests instead of failing on non-Linux hosts.
const std = @import("std");

pub const ToolResult = struct {
    stdout: []u8,
    stderr: []u8,
    success: bool,

    pub fn deinit(self: ToolResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }

    /// Output with trailing CR/LF removed, for line-oriented assertions.
    pub fn trimmed(self: ToolResult) []const u8 {
        return std.mem.trimRight(u8, self.stdout, "\r\n");
    }
};

pub fn fixtureDir(allocator: std.mem.Allocator) !?[]u8 {
    const configured = std.c.getenv("NITRO_RE_FIXTURES");
    const dir = if (configured) |path|
        try allocator.dupe(u8, std.mem.span(path))
    else blk: {
        const fallback = ".zig-cache/re-fixtures";
        const stat = std.Io.Dir.cwd().statFile(std.testing.io, fallback, .{}) catch return null;
        if (stat.kind != .directory) return null;
        break :blk try allocator.dupe(u8, fallback);
    };
    errdefer allocator.free(dir);
    const stat = std.Io.Dir.cwd().statFile(std.testing.io, dir, .{}) catch {
        allocator.free(dir);
        return null;
    };
    if (stat.kind != .directory) {
        allocator.free(dir);
        return null;
    }
    return dir;
}

pub fn fixture(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    const dir = try fixtureDir(allocator) orelse return null;
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    errdefer allocator.free(path);
    const stat = std.Io.Dir.cwd().statFile(std.testing.io, path, .{}) catch {
        allocator.free(path);
        return null;
    };
    if (stat.kind != .file) {
        allocator.free(path);
        return null;
    }
    return path;
}

pub fn requireFixture(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    return try fixture(allocator, name) orelse error.SkipZigTest;
}

/// Tests share one fixture directory, so a rename written by one test would
/// otherwise be loaded by the next. Delete the hidden overlay around a test.
pub fn clearLocalMeta(io: std.Io, allocator: std.mem.Allocator, binary: []const u8) void {
    const path = @import("projects.zig").localPath(allocator, binary) catch return;
    defer allocator.free(path);
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

/// Runs a tool and captures both streams. Bounded so a malformed fixture cannot
/// make the test process allocate without limit.
pub fn runTool(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    stdout_limit: usize,
) !ToolResult {
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromNanoseconds(30 * std.time.ns_per_s), .clock = .awake } },
    });
    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .success = result.term.success(),
    };
}

pub fn statPath(io: std.Io, path: []const u8) !std.Io.File.Stat {
    return std.Io.Dir.cwd().statFile(io, path, .{});
}

pub fn setEnv(name: []const u8, value: []const u8) void {
    if (comptime @import("builtin").os.tag == .windows) return;
    const key = std.heap.page_allocator.allocSentinel(u8, name.len, 0) catch return;
    defer std.heap.page_allocator.free(key);
    @memcpy(key[0..name.len], name);
    const val = std.heap.page_allocator.allocSentinel(u8, value.len, 0) catch return;
    defer std.heap.page_allocator.free(val);
    @memcpy(val[0..value.len], value);
    _ = setenv(key.ptr, val.ptr, 1);
}

pub fn unsetEnv(name: []const u8) void {
    if (comptime @import("builtin").os.tag == .windows) return;
    const key = std.heap.page_allocator.allocSentinel(u8, name.len, 0) catch return;
    defer std.heap.page_allocator.free(key);
    @memcpy(key[0..name.len], name);
    _ = unsetenv(key.ptr);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

pub fn waitForPath(io: std.Io, path: []const u8, timeout_ms: usize) !void {
    for (0..timeout_ms) |_| {
        _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch {
            std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
            continue;
        };
        return;
    }
    return error.TimedOut;
}
