//! Linux worker-side PTY transport for `terminal.Adapter`.
//!
//! `Runtime` is the owner of every PTY master and child process. The callback
//! methods do bounded nonblocking IO; only `close`/`deinit` perform a blocking
//! reap, and those operations belong to the adapter's worker owner.
const std = @import("std");
const terminal = @import("terminal.zig");

const builtin = @import("builtin");
const c = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("errno.h");
    @cInclude("fcntl.h");
    @cInclude("signal.h");
    @cInclude("sys/ioctl.h");
    @cInclude("sys/wait.h");
    @cInclude("stdlib.h");
    @cInclude("unistd.h");
});

pub const max_processes: usize = 32;
pub const max_command_bytes: usize = 4096;
pub const max_arg_bytes: usize = 1024;
pub const max_argv: usize = 64;
pub const max_cwd_bytes: usize = 4096;
pub const max_read_bytes: usize = 4096;
pub const max_write_bytes: usize = 4096;

/// The TIOC* request constants exceed c_int; the ioctl parameter type is
/// unsigned long on glibc and int on musl, so coerce per libc at comptime.
fn ioctlReq(comptime v: c_uint) if (builtin.abi == .musl) c_int else c_ulong {
    return if (builtin.abi == .musl) @bitCast(v) else v;
}

pub const Error = error{
    UnsupportedPlatform,
    InvalidCommand,
    CommandTooLarge,
    TooManyArguments,
    ArgumentTooLarge,
    InvalidCwd,
    CwdTooLarge,
    TooManyProcesses,
    ProcessUnavailable,
    SystemCallFailed,
    ProcessExited,
};

/// A bounded, shell-free argv assembled from a terminal command string.
/// Quoting and backslash escaping are handled as command-line syntax; the
/// result is passed directly to execvp, never wrapped in a concatenated shell
/// command. Empty input intentionally starts the user's login shell.
pub const Argv = struct {
    args: [max_argv][]const u8 = undefined,
    count: usize = 0,
    storage: [max_command_bytes + max_argv]u8 = undefined,
    storage_len: usize = 0,

    pub fn slice(self: *const Argv) []const []const u8 {
        return self.args[0..self.count];
    }
};

/// Returns the user's configured interactive shell, with a conventional
/// installed-shell fallback when `$SHELL` is absent or stale.
pub fn defaultShell() []const u8 {
    if (c.getenv("SHELL")) |raw| {
        const shell = std.mem.span(raw);
        if (shell.len != 0 and c.access(raw, 1) == 0) return shell;
    }
    const candidates = [_][:0]const u8{ "/bin/bash", "/bin/zsh", "/bin/fish", "/bin/sh" };
    for (candidates) |shell| {
        if (c.access(shell, 1) == 0) return shell;
    }
    return "/bin/sh";
}

/// Parses one requested command into bounded argv elements. A blank command
/// uses the system's configured interactive shell and does not consult user text.
pub fn buildArgv(command: []const u8, out: *Argv) !void {
    out.* = .{};
    if (command.len > max_command_bytes) return Error.CommandTooLarge;
    if (command.len == 0) {
        out.args[0] = defaultShell();
        out.args[1] = "-i";
        out.count = 2;
        return;
    }

    var in_single = false;
    var in_double = false;
    var escaped = false;
    var have_arg = false;
    var arg_start: usize = 0;
    var arg_len: usize = 0;
    var i: usize = 0;

    while (i < command.len) : (i += 1) {
        if (!have_arg) arg_start = out.storage_len;
        const ch = command[i];
        if (ch == 0) return Error.InvalidCommand;
        if (escaped) {
            try appendArgByte(out, ch, &arg_len);
            escaped = false;
            have_arg = true;
            continue;
        }
        if (ch == '\\' and !in_single) {
            escaped = true;
            have_arg = true;
            continue;
        }
        if (ch == '\'' and !in_double) {
            in_single = !in_single;
            have_arg = true;
            continue;
        }
        if (ch == '"' and !in_single) {
            in_double = !in_double;
            have_arg = true;
            continue;
        }
        if (!in_single and !in_double and std.ascii.isWhitespace(ch)) {
            if (have_arg) {
                try finishArg(out, arg_start, arg_len);
                have_arg = false;
                arg_len = 0;
            }
            continue;
        }
        if (!have_arg) arg_start = out.storage_len;
        try appendArgByte(out, ch, &arg_len);
        have_arg = true;
    }
    if (escaped or in_single or in_double) return Error.InvalidCommand;
    if (have_arg) try finishArg(out, arg_start, arg_len);
    if (out.count == 0) return Error.InvalidCommand;
}

/// Builds the argv for an editor shell command. Keeping the command as one
/// argument avoids a second parser and lets bash provide the expected pipes,
/// redirects, substitutions, and compound commands.
pub fn buildShellArgv(command: []const u8, out: *Argv) !void {
    out.* = .{};
    if (command.len == 0) return Error.InvalidCommand;
    if (command.len > max_command_bytes or command.len + 1 > out.storage.len) return Error.CommandTooLarge;
    @memcpy(out.storage[0..command.len], command);
    out.storage[command.len] = 0;
    out.args[0] = "bash";
    out.args[1] = "-lc";
    out.args[2] = out.storage[0..command.len];
    out.count = 3;
}

fn appendArgByte(out: *Argv, byte: u8, arg_len: *usize) !void {
    if (byte == 0) return Error.InvalidCommand;
    if (arg_len.* >= max_arg_bytes) return Error.ArgumentTooLarge;
    if (out.storage_len >= out.storage.len) return Error.CommandTooLarge;
    out.storage[out.storage_len] = byte;
    out.storage_len += 1;
    arg_len.* += 1;
}

fn finishArg(out: *Argv, start: usize, len: usize) !void {
    if (out.count == max_argv) return Error.TooManyArguments;
    if (out.storage_len >= out.storage.len) return Error.CommandTooLarge;
    out.storage[out.storage_len] = 0;
    out.storage_len += 1;
    out.args[out.count] = out.storage[start .. start + len];
    out.count += 1;
}

fn errnoValue() c_int {
    return c.__errno_location().*;
}

fn isWouldBlock(err: c_int) bool {
    return err == c.EAGAIN or err == c.EWOULDBLOCK;
}

/// Explicit errno-to-transport mapping seam. Keeping this pure makes the
/// normal would-block result independently testable without opening a PTY.
pub fn mapReadErr(err: c_int) !terminal.ReadResult {
    if (isWouldBlock(err) or err == c.EINTR) return .would_block;
    return Error.SystemCallFailed;
}

pub fn mapWriteErr(err: c_int) !terminal.WriteResult {
    if (isWouldBlock(err) or err == c.EINTR) return .would_block;
    return Error.SystemCallFailed;
}

const Child = struct {
    master_fd: c_int,
    pid: c_int,
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    slots: [max_processes]?Child = [_]?Child{null} ** max_processes,
    generations: [max_processes]u32 = [_]u32{0} ** max_processes,

    pub fn init(allocator: std.mem.Allocator) Runtime {
        return .{ .allocator = allocator };
    }

    /// Returns the callback table consumed by `terminal.Terminal`.
    pub fn adapter(self: *Runtime) terminal.Adapter {
        return .{
            .ctx = self,
            .spawnFn = spawnFn,
            .readFn = readFn,
            .writeFn = writeFn,
            .closeFn = closeFn,
        };
    }

    pub fn asAdapter(self: *Runtime) terminal.Adapter {
        return self.adapter();
    }

    pub fn deinit(self: *Runtime) void {
        for (self.slots, 0..) |slot, index| if (slot != null) {
            self.closeIndex(index);
        };
        self.* = undefined;
    }

    fn nextToken(self: *Runtime, index: usize) terminal.Process {
        self.generations[index] +%= 1;
        if (self.generations[index] == 0) self.generations[index] = 1;
        return (@as(u64, self.generations[index]) << 8) | @as(u64, index + 1);
    }

    fn indexFor(self: *Runtime, process: terminal.Process) ?usize {
        if (process == 0) return null;
        const encoded = process & 0xff;
        if (encoded == 0 or encoded > max_processes) return null;
        const index: usize = @intCast(encoded - 1);
        if (self.slots[index] == null) return null;
        if ((process >> 8) != self.generations[index]) return null;
        return index;
    }

    fn closeIndex(self: *Runtime, index: usize) void {
        const child = self.slots[index] orelse return;
        // Closing a PTY master sends SIGHUP to the controlling terminal's
        // foreground process group. Follow with escalating signals so a
        // process that ignores HUP cannot leave an unreaped child behind.
        signalChild(child.pid, c.SIGHUP);
        _ = c.close(child.master_fd);
        var status: c_int = 0;
        if (!waitNoHang(child.pid, &status)) {
            signalChild(child.pid, c.SIGTERM);
            if (!waitNoHang(child.pid, &status)) {
                signalChild(child.pid, c.SIGKILL);
                while (true) {
                    const result = c.waitpid(child.pid, &status, 0);
                    if (result == child.pid) break;
                    if (result < 0 and errnoValue() == c.EINTR) continue;
                    break;
                }
            }
        }
        self.slots[index] = null;
    }

    fn releaseExited(self: *Runtime, index: usize, status: i32) terminal.ReadResult {
        const child = self.slots[index] orelse return .{ .exited = status };
        _ = c.close(child.master_fd);
        self.slots[index] = null;
        return .{ .exited = status };
    }
};

/// Alias retained as the public concrete adapter object; `Runtime` is the
/// descriptive name used by callers that need to own its lifetime.
pub const LinuxAdapter = Runtime;
pub const Adapter = Runtime;

fn validateCwd(cwd: []const u8) !void {
    if (cwd.len == 0) return;
    if (cwd.len > max_cwd_bytes) return Error.CwdTooLarge;
    if (std.mem.indexOfScalar(u8, cwd, 0) != null) return Error.InvalidCwd;
}

fn validatePlatform() !void {
    if (builtin.os.tag != .linux) return Error.UnsupportedPlatform;
}

fn openCwd(cwd: []const u8) !void {
    if (cwd.len == 0) return;
    var path: [max_cwd_bytes + 1]u8 = undefined;
    @memcpy(path[0..cwd.len], cwd);
    path[cwd.len] = 0;
    const fd = c.open(&path, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC, @as(c_uint, 0));
    if (fd < 0) return Error.InvalidCwd;
    _ = c.close(fd);
}

fn spawnFn(ctx: *anyopaque, request: terminal.SpawnRequest) anyerror!terminal.Process {
    const self: *Runtime = @ptrCast(@alignCast(ctx));
    return spawn(self, request);
}

fn spawn(self: *Runtime, request: terminal.SpawnRequest) !terminal.Process {
    try validatePlatform();
    try validateCwd(request.cwd);
    var argv: Argv = .{};
    if (request.shell_command) try buildShellArgv(request.command, &argv) else try buildArgv(request.command, &argv);
    try openCwd(request.cwd);

    var index: ?usize = null;
    for (self.slots, 0..) |slot, i| if (slot == null) {
        index = i;
        break;
    };
    const slot_index = index orelse return Error.TooManyProcesses;

    const master = c.open("/dev/ptmx", c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC, @as(c_uint, 0));
    if (master < 0) return Error.SystemCallFailed;
    errdefer _ = c.close(master);

    var unlock: c_int = 0;
    // The TIOC* request constants exceed c_int; the ioctl parameter type is
    // unsigned long on glibc and int on musl, so coerce per libc.
    if (c.ioctl(master, ioctlReq(c.TIOCSPTLCK), &unlock) < 0) return Error.SystemCallFailed;
    var pty_number: c_uint = 0;
    if (c.ioctl(master, ioctlReq(c.TIOCGPTN), &pty_number) < 0) return Error.SystemCallFailed;

    var slave_path: [64]u8 = undefined;
    const path = std.fmt.bufPrint(slave_path[0 .. slave_path.len - 1], "/dev/pts/{d}", .{pty_number}) catch return Error.SystemCallFailed;
    slave_path[path.len] = 0;
    const slave = c.open(&slave_path, c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC, @as(c_uint, 0));
    if (slave < 0) return Error.SystemCallFailed;
    errdefer _ = c.close(slave);

    var child_argv: [max_argv + 1]?[*:0]u8 = [_]?[*:0]u8{null} ** (max_argv + 1);
    for (argv.slice(), 0..) |arg, i| child_argv[i] = @ptrCast(@constCast(arg.ptr));
    child_argv[argv.count] = null;

    const pid = c.fork();
    if (pid < 0) return Error.SystemCallFailed;
    if (pid == 0) {
        _ = c.close(master);
        if (c.setsid() < 0) c._exit(127);
        if (c.ioctl(slave, c.TIOCSCTTY, @as(c_int, 0)) < 0) c._exit(127);
        if (request.cwd.len != 0) {
            var cwd_path: [max_cwd_bytes + 1]u8 = undefined;
            @memcpy(cwd_path[0..request.cwd.len], request.cwd);
            cwd_path[request.cwd.len] = 0;
            if (c.chdir(&cwd_path) < 0) c._exit(127);
        }
        if (c.dup2(slave, 0) < 0 or c.dup2(slave, 1) < 0 or c.dup2(slave, 2) < 0) c._exit(127);
        if (slave > 2) _ = c.close(slave);
        _ = c.execvp(child_argv[0].?, @ptrCast(&child_argv));
        c._exit(127);
    }

    _ = c.close(slave);
    const flags = c.fcntl(master, c.F_GETFL);
    if (flags < 0 or c.fcntl(master, c.F_SETFL, flags | c.O_NONBLOCK) < 0) {
        signalChild(pid, c.SIGKILL);
        var status: c_int = 0;
        while (c.waitpid(pid, &status, 0) < 0 and errnoValue() == c.EINTR) {}
        return Error.SystemCallFailed;
    }
    self.slots[slot_index] = .{ .master_fd = master, .pid = pid };
    return self.nextToken(slot_index);
}

fn signalChild(pid: c_int, signal: c_int) void {
    // Each child creates a new session, so its PID is also its process-group
    // ID. Signal both group and leader to cover shells that have children.
    _ = c.kill(-pid, signal);
    _ = c.kill(pid, signal);
}

fn waitNoHang(pid: c_int, status: *c_int) bool {
    while (true) {
        const result = c.waitpid(pid, status, c.WNOHANG);
        if (result == pid) return true;
        if (result == 0) return false;
        if (errnoValue() == c.EINTR) continue;
        return errnoValue() == c.ECHILD;
    }
}

fn statusCode(status: c_int) i32 {
    if (c.WIFEXITED(status)) return @intCast(c.WEXITSTATUS(status));
    if (c.WIFSIGNALED(status)) return 128 + @as(i32, @intCast(c.WTERMSIG(status)));
    return 255;
}

fn readFn(ctx: *anyopaque, process: terminal.Process, dst: []u8) anyerror!terminal.ReadResult {
    const self: *Runtime = @ptrCast(@alignCast(ctx));
    const index = self.indexFor(process) orelse return Error.ProcessUnavailable;
    if (dst.len == 0) return .would_block;
    const child = self.slots[index].?;
    const n = c.read(child.master_fd, dst.ptr, @min(dst.len, max_read_bytes));
    if (n > 0) return .{ .bytes = @intCast(n) };
    if (n == 0) {
        var status: c_int = 0;
        if (waitNoHang(child.pid, &status)) return self.releaseExited(index, statusCode(status));
        return .would_block;
    }
    const err = errnoValue();
    if (isWouldBlock(err) or err == c.EINTR) {
        var status: c_int = 0;
        if (waitNoHang(child.pid, &status)) return self.releaseExited(index, statusCode(status));
        return .would_block;
    }
    // Linux reports EIO when the last PTY slave closes. It is an EOF only
    // after the child has been reaped; otherwise leave the slot retryable.
    if (err == c.EIO) {
        var status: c_int = 0;
        if (waitNoHang(child.pid, &status)) return self.releaseExited(index, statusCode(status));
        return .would_block;
    }
    return mapReadErr(err);
}

fn writeFn(ctx: *anyopaque, process: terminal.Process, bytes: []const u8) anyerror!terminal.WriteResult {
    const self: *Runtime = @ptrCast(@alignCast(ctx));
    const index = self.indexFor(process) orelse return Error.ProcessUnavailable;
    if (bytes.len == 0) return .{ .written = 0 };
    const child = self.slots[index].?;
    const n = c.write(child.master_fd, bytes.ptr, @min(bytes.len, max_write_bytes));
    if (n > 0) return .{ .written = @intCast(n) };
    if (n == 0) return .would_block;
    const err = errnoValue();
    if (isWouldBlock(err) or err == c.EINTR) return .would_block;
    if (err == c.EPIPE or err == c.EIO or err == c.EBADF) return Error.ProcessExited;
    return mapWriteErr(err);
}

fn closeFn(ctx: *anyopaque, process: terminal.Process) void {
    const self: *Runtime = @ptrCast(@alignCast(ctx));
    const index = self.indexFor(process) orelse return;
    self.closeIndex(index);
}

test "buildArgv keeps requested arguments separate and shell-free" {
    var argv: Argv = .{};
    try buildArgv("printf '%s\\n' \"hello world\"", &argv);
    try std.testing.expectEqual(@as(usize, 3), argv.count);
    try std.testing.expectEqualStrings("printf", argv.args[0]);
    try std.testing.expectEqualStrings("%s\\n", argv.args[1]);
    try std.testing.expectEqualStrings("hello world", argv.args[2]);
}

test "buildArgv uses the configured interactive shell only for blank command" {
    var argv: Argv = .{};
    try buildArgv("", &argv);
    try std.testing.expectEqualStrings(defaultShell(), argv.args[0]);
    try std.testing.expectEqualStrings("-i", argv.args[1]);
    try std.testing.expectError(Error.InvalidCommand, buildArgv("   ", &argv));
    try std.testing.expectError(Error.InvalidCommand, buildArgv("'unterminated", &argv));
}

test "buildShellArgv preserves shell syntax as one bash argument" {
    var argv: Argv = .{};
    try buildShellArgv("printf '%s\\n' \"$HOME\" | sed 's|/|_|g'", &argv);
    try std.testing.expectEqual(@as(usize, 3), argv.count);
    try std.testing.expectEqualStrings("bash", argv.args[0]);
    try std.testing.expectEqualStrings("-lc", argv.args[1]);
    try std.testing.expectEqualStrings("printf '%s\\n' \"$HOME\" | sed 's|/|_|g'", argv.args[2]);
}

test "would-block seams map transient errno without syscall" {
    try std.testing.expectEqual(terminal.ReadResult.would_block, try mapReadErr(c.EAGAIN));
    try std.testing.expectEqual(terminal.ReadResult.would_block, try mapReadErr(c.EINTR));
    try std.testing.expectEqual(terminal.WriteResult.would_block, try mapWriteErr(c.EWOULDBLOCK));
    try std.testing.expectError(Error.SystemCallFailed, mapReadErr(c.EBADF));
}
