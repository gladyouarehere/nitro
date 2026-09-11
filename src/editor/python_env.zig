//! Headless Python project/environment discovery.
//!
//! The model deliberately does not inspect the filesystem or spawn commands.
//! Callers gather those observations on their worker thread and pass them in as
//! `DiscoveryInput`; `discover` only combines explicit paths and subprocess
//! results into an owned description suitable for the editor owner thread.
const std = @import("std");

pub const SubprocessResult = struct {
    /// Zero is success. A non-zero result is an unavailable candidate, not a
    /// fatal discovery error: later candidates are still considered.
    exit_code: i32,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
};

pub const ProjectKind = enum {
    uv,
    venv,
    global,
};

pub const InterpreterSource = enum {
    explicit,
    uv,
    dot_venv,
    venv,
    global,
};

pub const LspServer = enum {
    pyright,
    pylsp,
};

pub const LspTransport = enum {
    stdio,
};

/// An executable and its complete argv tail. Both `program` and every `args`
/// item are owned by the containing `Environment`.
pub const LspCommand = struct {
    server: LspServer,
    transport: LspTransport = .stdio,
    program: []u8,
    args: [][]u8,

    pub fn deinit(self: *LspCommand, allocator: std.mem.Allocator) void {
        allocator.free(self.program);
        for (self.args) |arg| allocator.free(arg);
        allocator.free(self.args);
        self.* = undefined;
    }
};

/// Explicit observations supplied by the filesystem/process worker. Presence
/// bits mean the worker has already checked the corresponding path; they do
/// not cause this module to perform a check.
pub const DiscoveryInput = struct {
    /// Required. This is the project directory to which discovered roots are
    /// relative; it is never inferred by walking the filesystem.
    project_root: []const u8,

    /// Marker files observed in `project_root` (uv.lock and pyproject.toml).
    has_uv_lock: bool = false,
    has_pyproject: bool = false,

    /// Classical environment directories observed in `project_root`.
    has_dot_venv: bool = false,
    has_venv: bool = false,

    /// Highest-priority interpreter supplied by the caller. This is useful for
    /// an editor setting or an interpreter selected through a UI.
    explicit_interpreter: ?[]const u8 = null,

    /// Results are normally from `uv python find`, a venv probe, and PATH
    /// lookup respectively. Their stdout is interpreted as one executable
    /// path, after trimming surrounding whitespace.
    uv_python: ?SubprocessResult = null,
    dot_venv_python: ?SubprocessResult = null,
    venv_python: ?SubprocessResult = null,
    global_python: ?SubprocessResult = null,

    /// Optional explicit command paths take precedence over the corresponding
    /// PATH lookup result. The result seams above remain useful for callers
    /// that discover commands without giving this model any process access.
    pyright_path: ?[]const u8 = null,
    pylsp_path: ?[]const u8 = null,
    pyright: ?SubprocessResult = null,
    pylsp: ?SubprocessResult = null,
};

/// Fully owned result. No slice in this value borrows `DiscoveryInput`.
pub const Environment = struct {
    allocator: std.mem.Allocator,
    project_root: []u8,
    python_root: []u8,
    interpreter: []u8,
    project_kind: ProjectKind,
    interpreter_source: InterpreterSource,
    lsp_commands: []LspCommand,

    pub fn deinit(self: *Environment) void {
        self.allocator.free(self.project_root);
        self.allocator.free(self.python_root);
        self.allocator.free(self.interpreter);
        for (self.lsp_commands) |*command| command.deinit(self.allocator);
        self.allocator.free(self.lsp_commands);
        self.* = undefined;
    }

    pub fn hasLsp(self: *const Environment) bool {
        return self.lsp_commands.len != 0;
    }

    /// Returns the preferred language server, or an actionable error when the
    /// worker found neither supported executable.
    pub fn preferredLsp(self: *const Environment) !*const LspCommand {
        if (self.lsp_commands.len == 0) return error.NoLanguageServer;
        return &self.lsp_commands[0];
    }
};

pub const DiscoveryError = error{
    MissingProjectRoot,
    MissingInterpreter,
    InvalidInterpreterPath,
    NoLanguageServer,
};

/// Discovers an environment from worker-provided observations. Precedence is:
/// explicit interpreter, uv interpreter in a uv project, `.venv`, `venv`, then
/// the global interpreter. A successful command result must print a path; a
/// failed/empty result simply lets the next candidate win.
pub fn discover(allocator: std.mem.Allocator, input: DiscoveryInput) !Environment {
    if (input.project_root.len == 0) return error.MissingProjectRoot;

    const project_root = try allocator.dupe(u8, input.project_root);
    errdefer allocator.free(project_root);

    const is_uv = input.has_uv_lock or input.has_pyproject;
    var interpreter: []u8 = undefined;
    var source: InterpreterSource = undefined;
    var selected = false;

    if (nonEmptyPath(input.explicit_interpreter)) |path| {
        interpreter = try allocator.dupe(u8, path);
        source = .explicit;
        selected = true;
    }
    if (!selected and is_uv) {
        if (try resultPath(allocator, input.uv_python)) |path| {
            interpreter = path;
            source = .uv;
            selected = true;
        }
    }
    if (!selected and input.has_dot_venv) {
        interpreter = try venvInterpreter(allocator, input.dot_venv_python, input.project_root, ".venv");
        source = .dot_venv;
        selected = true;
    }
    if (!selected and input.has_venv) {
        interpreter = try venvInterpreter(allocator, input.venv_python, input.project_root, "venv");
        source = .venv;
        selected = true;
    }
    if (!selected) {
        if (try resultPath(allocator, input.global_python)) |path| {
            interpreter = path;
            source = .global;
            selected = true;
        }
    }
    if (!selected) return error.MissingInterpreter;
    errdefer allocator.free(interpreter);

    const python_root = try rootFromInterpreter(allocator, interpreter);
    errdefer allocator.free(python_root);

    const lsp_commands = try discoverLsp(allocator, input);
    errdefer {
        for (lsp_commands) |*command| command.deinit(allocator);
        allocator.free(lsp_commands);
    }

    return .{
        .allocator = allocator,
        .project_root = project_root,
        .python_root = python_root,
        .interpreter = interpreter,
        .project_kind = if (is_uv) .uv else if (input.has_dot_venv or input.has_venv) .venv else .global,
        .interpreter_source = source,
        .lsp_commands = lsp_commands,
    };
}

/// Descriptive alias for callers that prefer the operation's intent at the
/// call site.
pub const discoverEnvironment = discover;
pub const discoverPython = discover;

fn nonEmptyPath(path: ?[]const u8) ?[]const u8 {
    const value = path orelse return null;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return null;
    return trimmed;
}

fn resultPath(allocator: std.mem.Allocator, result: ?SubprocessResult) !?[]u8 {
    const observed = result orelse return null;
    if (observed.exit_code != 0) return null;
    const path = nonEmptyPath(observed.stdout) orelse return null;
    return try allocator.dupe(u8, path);
}

fn joinPath(allocator: std.mem.Allocator, left: []const u8, right: []const u8) ![]u8 {
    if (left.len == 0) return allocator.dupe(u8, right);
    const slash = if (left[left.len - 1] == '/') "" else "/";
    return std.mem.concat(allocator, u8, &.{ left, slash, right });
}

fn venvInterpreter(
    allocator: std.mem.Allocator,
    observed: ?SubprocessResult,
    project_root: []const u8,
    directory: []const u8,
) ![]u8 {
    if (try resultPath(allocator, observed)) |path| return path;
    const root = try joinPath(allocator, project_root, directory);
    defer allocator.free(root);
    return joinPath(allocator, root, "bin/python");
}

fn rootFromInterpreter(allocator: std.mem.Allocator, interpreter: []const u8) ![]u8 {
    const bin_end = std.mem.lastIndexOfScalar(u8, interpreter, '/') orelse
        return allocator.dupe(u8, ".");
    if (bin_end == 0) return allocator.dupe(u8, "/");
    const bin_dir = interpreter[0..bin_end];
    if (!std.mem.eql(u8, std.fs.path.basename(bin_dir), "bin"))
        return allocator.dupe(u8, bin_dir);
    const root_end = std.mem.lastIndexOfScalar(u8, bin_dir, '/') orelse
        return allocator.dupe(u8, ".");
    if (root_end == 0) return allocator.dupe(u8, "/");
    return allocator.dupe(u8, bin_dir[0..root_end]);
}

fn commandPath(
    allocator: std.mem.Allocator,
    explicit: ?[]const u8,
    observed: ?SubprocessResult,
) !?[]u8 {
    if (nonEmptyPath(explicit)) |path| return try allocator.dupe(u8, path);
    return resultPath(allocator, observed);
}

fn makeLsp(
    allocator: std.mem.Allocator,
    server: LspServer,
    program: []u8,
) !LspCommand {
    errdefer allocator.free(program);
    const args_len: usize = if (server == .pyright) 1 else 0;
    const args = allocator.alloc([]u8, args_len) catch |err| {
        return err;
    };
    for (args) |*arg| arg.* = &.{};
    errdefer {
        for (args) |arg| allocator.free(arg);
        allocator.free(args);
    }
    if (args_len == 1) args[0] = try allocator.dupe(u8, "--stdio");
    return .{ .server = server, .program = program, .args = args };
}

fn discoverLsp(allocator: std.mem.Allocator, input: DiscoveryInput) ![]LspCommand {
    var pyright = try commandPath(allocator, input.pyright_path, input.pyright);
    errdefer if (pyright) |path| allocator.free(path);
    var pylsp = try commandPath(allocator, input.pylsp_path, input.pylsp);
    errdefer if (pylsp) |path| allocator.free(path);

    const count: usize = (if (pyright != null) @as(usize, 1) else 0) +
        (if (pylsp != null) @as(usize, 1) else 0);
    const commands = try allocator.alloc(LspCommand, count);
    var built: usize = 0;
    errdefer {
        for (commands[0..built]) |*command| command.deinit(allocator);
        allocator.free(commands);
    }
    if (pyright) |path| {
        pyright = null;
        commands[built] = try makeLsp(allocator, .pyright, path);
        built += 1;
    }
    if (pylsp) |path| {
        pylsp = null;
        commands[built] = try makeLsp(allocator, .pylsp, path);
    }
    return commands;
}

const testing = std.testing;

test "uv project selects uv interpreter and pyright stdio" {
    const input = DiscoveryInput{
        .project_root = "/work/app",
        .has_uv_lock = true,
        .has_pyproject = true,
        .uv_python = .{ .exit_code = 0, .stdout = " /work/app/.venv/bin/python\n" },
        .global_python = .{ .exit_code = 0, .stdout = "/usr/bin/python3" },
        .pyright = .{ .exit_code = 0, .stdout = "/opt/bin/pyright-langserver\n" },
    };
    var environment = try discover(testing.allocator, input);
    defer environment.deinit();
    try testing.expectEqual(ProjectKind.uv, environment.project_kind);
    try testing.expectEqual(InterpreterSource.uv, environment.interpreter_source);
    try testing.expectEqualStrings("/work/app/.venv/bin/python", environment.interpreter);
    try testing.expectEqualStrings("/work/app/.venv", environment.python_root);
    try testing.expectEqual(@as(usize, 1), environment.lsp_commands.len);
    try testing.expectEqual(LspServer.pyright, environment.lsp_commands[0].server);
    try testing.expectEqualStrings("--stdio", environment.lsp_commands[0].args[0]);
}

test "dot venv is discovered without spawning a process" {
    var environment = try discover(testing.allocator, .{
        .project_root = "/work/app",
        .has_dot_venv = true,
        .pylsp_path = "/usr/bin/pylsp",
    });
    defer environment.deinit();
    try testing.expectEqual(ProjectKind.venv, environment.project_kind);
    try testing.expectEqual(InterpreterSource.dot_venv, environment.interpreter_source);
    try testing.expectEqualStrings("/work/app/.venv/bin/python", environment.interpreter);
    try testing.expectEqualStrings("/usr/bin/pylsp", environment.lsp_commands[0].program);
    try testing.expectEqual(@as(usize, 0), environment.lsp_commands[0].args.len);
}

test "global interpreter is the final fallback" {
    var environment = try discover(testing.allocator, .{
        .project_root = "/work/app",
        .global_python = .{ .exit_code = 0, .stdout = "/usr/local/bin/python3.13\n" },
    });
    defer environment.deinit();
    try testing.expectEqual(ProjectKind.global, environment.project_kind);
    try testing.expectEqual(InterpreterSource.global, environment.interpreter_source);
    try testing.expectEqualStrings("/usr/local", environment.python_root);
}

test "explicit interpreter wins over uv, venv, and global candidates" {
    var environment = try discover(testing.allocator, .{
        .project_root = "/work/app",
        .has_uv_lock = true,
        .has_dot_venv = true,
        .explicit_interpreter = " /custom/python \n",
        .uv_python = .{ .exit_code = 0, .stdout = "/uv/.venv/bin/python" },
        .global_python = .{ .exit_code = 0, .stdout = "/usr/bin/python3" },
    });
    defer environment.deinit();
    try testing.expectEqual(InterpreterSource.explicit, environment.interpreter_source);
    try testing.expectEqualStrings("/custom/python", environment.interpreter);
}

test "failed candidates produce an actionable missing interpreter error" {
    try testing.expectError(error.MissingInterpreter, discover(testing.allocator, .{
        .project_root = "/work/app",
        .has_uv_lock = true,
        .uv_python = .{ .exit_code = 1, .stderr = "uv unavailable" },
        .global_python = .{ .exit_code = 1 },
    }));
}

test "pyright and pylsp candidates are ordered and use stdio" {
    var environment = try discover(testing.allocator, .{
        .project_root = "/work/app",
        .global_python = .{ .exit_code = 0, .stdout = "/usr/bin/python3" },
        .pyright_path = "/usr/bin/pyright-langserver",
        .pylsp = .{ .exit_code = 0, .stdout = "/usr/bin/pylsp\n" },
    });
    defer environment.deinit();
    try testing.expectEqual(@as(usize, 2), environment.lsp_commands.len);
    try testing.expectEqual(LspServer.pyright, environment.lsp_commands[0].server);
    try testing.expectEqualStrings("--stdio", environment.lsp_commands[0].args[0]);
    try testing.expectEqual(LspServer.pylsp, environment.lsp_commands[1].server);
    try testing.expectEqual(@as(usize, 0), environment.lsp_commands[1].args.len);
}
