//! Lazy language tooling. The first file of a language runs the embedded
//! installer's --check on a worker; only an accepted prompt (or the explicit
//! "install language support" command) starts an install. Python, Go and the
//! Zig grammar keep using their dedicated workers; everything else is managed
//! by the shell installer. Only atomics and owned copies reach the frame loop.
const std = @import("std");
const builtin = @import("builtin");
const python_tools = @import("python_tools.zig");
const go_tools = @import("go_tools.zig");
const grammar_tools = @import("grammar_tools.zig");

pub const supported = builtin.os.tag == .linux;
pub const Status = enum(u8) { idle, checking, missing, system, installing, ready, failed };
const installer = @embedFile("language_support_install.sh");
const max_name = 48;
const max_names = 32;

const Name = struct {
    buf: [max_name]u8 = undefined,
    len: u8 = 0,

    fn init(text: []const u8) Name {
        var name = Name{};
        name.len = @intCast(@min(text.len, max_name));
        @memcpy(name.buf[0..name.len], text[0..name.len]);
        return name;
    }

    fn slice(self: *const Name) []const u8 {
        return self.buf[0..self.len];
    }
};

const NameList = struct {
    items: [max_names]Name = undefined,
    count: u8 = 0,

    fn find(self: *const NameList, text: []const u8) bool {
        for (self.items[0..@as(usize, self.count)]) |item| {
            if (std.mem.eql(u8, item.slice(), text)) return true;
        }
        return false;
    }

    fn add(self: *NameList, text: []const u8) void {
        if (self.find(text) or self.count == max_names) return;
        self.items[@as(usize, self.count)] = Name.init(text);
        self.count += 1;
    }
};

pub const Result = struct {
    language: []const u8,
    status: Status,
    explicit: bool,
    message: []const u8,
};

const Work = enum { check, install };

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    python: ?*python_tools.Runtime,
    go: ?*go_tools.Runtime,
    grammar: ?*grammar_tools.Runtime,
    root: []u8,
    log_path: []u8,
    declined_path: []u8,
    message_path: []u8,
    script: []const u8 = installer,
    state: std.atomic.Value(Status) = .init(.idle),
    result_ready: std.atomic.Value(bool) = .init(false),
    running: std.atomic.Value(bool) = .init(true),
    result_name: Name = .{},
    result_explicit: bool = false,
    message_buf: [512]u8 = undefined,
    message_len: usize = 0,
    ready: NameList = .{},
    declined: NameList = .{},
    handled: NameList = .{},
    prompt: Name = .{},
    prompt_valid: bool = false,
    active_name: Name = .{},
    worker: ?std.Thread = null,
    decline_thread: ?std.Thread = null,
    process_mutex: std.Io.Mutex = .init,
    process_id: c_int = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: ?*const std.process.Environ.Map,
        python: ?*python_tools.Runtime,
        go: ?*go_tools.Runtime,
        grammar: ?*grammar_tools.Runtime,
    ) !Runtime {
        const root = try dataRoot(allocator, environ);
        errdefer allocator.free(root);
        var runtime = Runtime{
            .allocator = allocator,
            .io = io,
            .environ = environ,
            .python = python,
            .go = go,
            .grammar = grammar,
            .root = root,
            .log_path = try std.fmt.allocPrint(allocator, "{s}/install.log", .{root}),
            .declined_path = try std.fmt.allocPrint(allocator, "{s}/declined", .{root}),
            .message_path = try std.fmt.allocPrint(allocator, "{s}/last-message", .{root}),
        };
        errdefer {
            allocator.free(runtime.log_path);
            allocator.free(runtime.declined_path);
            allocator.free(runtime.message_path);
        }
        runtime.loadDeclined();
        return runtime;
    }

    pub fn deinit(self: *Runtime) void {
        self.running.store(false, .release);
        if (supported) {
            self.process_mutex.lockUncancelable(self.io);
            if (self.process_id != 0) _ = kill(-self.process_id, 9);
            self.process_mutex.unlock(self.io);
        }
        if (self.worker) |thread| thread.join();
        if (self.decline_thread) |thread| thread.join();
        self.allocator.free(self.root);
        self.allocator.free(self.log_path);
        self.allocator.free(self.declined_path);
        self.allocator.free(self.message_path);
        self.* = undefined;
    }

    pub fn status(self: *const Runtime) Status {
        return self.state.load(.acquire);
    }

    pub fn installing(self: *const Runtime) bool {
        return self.status() == .installing;
    }

    pub fn activeLanguage(self: *const Runtime) ?[]const u8 {
        if (!self.installing()) return null;
        return self.active_name.slice();
    }

    pub fn isBusy(self: *const Runtime) bool {
        return switch (self.status()) {
            .checking, .installing => true,
            else => false,
        };
    }

    pub fn isReady(self: *const Runtime, language: []const u8) bool {
        return self.ready.find(language);
    }

    pub fn isDeclined(self: *const Runtime, language: []const u8) bool {
        return self.declined.find(language);
    }

    /// Starts one check per language per session. A missing check result
    /// becomes a prompt; a session "No" or a persisted "Never" never asks
    /// again for that language.
    pub fn observe(self: *Runtime, language: []const u8) void {
        if (!supported or language.len == 0) return;
        if (self.handled.find(language)) return;
        if (self.declined.find(language)) {
            self.handled.add(language);
            return;
        }
        if (self.ready.find(language)) {
            self.handled.add(language);
            return;
        }
        if (self.isBusy()) return;
        self.handled.add(language);
        _ = self.start(.check, language, false);
    }

    /// Takes the pending first-open prompt, if any. Frame thread only.
    pub fn takePrompt(self: *Runtime) ?[]const u8 {
        if (!self.prompt_valid) return null;
        self.prompt_valid = false;
        return self.prompt.slice();
    }

    /// Starts installing; returns false when another install is already
    /// running. A ready language reports ready again without a worker.
    pub fn install(self: *Runtime, language: []const u8, explicit: bool) bool {
        if (!supported or language.len == 0) return false;
        if (self.isBusy()) return false;
        if (self.ready.find(language)) {
            self.result_name = Name.init(language);
            self.setMessage("already installed");
            self.result_explicit = explicit;
            self.state.store(.ready, .release);
            self.result_ready.store(true, .release);
            return true;
        }
        return self.start(.install, language, explicit);
    }

    pub fn decline(self: *Runtime, language: []const u8, persist: bool) void {
        const already = self.declined.find(language);
        self.handled.add(language);
        if (already) return;
        self.declined.add(language);
        if (!persist or !supported) return;
        if (self.decline_thread) |thread| thread.join();
        self.decline_thread = std.Thread.spawn(.{}, writeDeclined, .{ self, Name.init(language) }) catch null;
    }

    /// Consumes one worker result. Frame thread only.
    pub fn poll(self: *Runtime) ?Result {
        if (!self.result_ready.swap(false, .acq_rel)) return null;
        const result_status = self.state.load(.acquire);
        const language = self.result_name.slice();
        if (result_status == .ready) self.ready.add(language);
        if (result_status == .missing and !self.declined.find(language)) {
            self.prompt = self.result_name;
            self.prompt_valid = true;
        }
        return .{
            .language = language,
            .status = result_status,
            .explicit = self.result_explicit,
            .message = self.message_buf[0..self.message_len],
        };
    }

    fn start(self: *Runtime, work: Work, language: []const u8, explicit: bool) bool {
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
        self.result_ready.store(false, .release);
        self.result_explicit = explicit;
        if (work == .install) self.active_name = Name.init(language);
        self.state.store(if (work == .check) .checking else .installing, .release);
        self.worker = std.Thread.spawn(.{}, workerMain, .{ self, Name.init(language), work, explicit }) catch {
            self.state.store(.failed, .release);
            self.setMessage("could not start the language support worker");
            self.result_ready.store(true, .release);
            return false;
        };
        return true;
    }

    fn workerMain(self: *Runtime, language: Name, work: Work, explicit: bool) void {
        _ = explicit;
        const outcome = switch (work) {
            .check => self.runCheck(language),
            .install => self.runInstall(language),
        };
        self.result_name = language;
        self.state.store(outcome.status, .release);
        self.result_ready.store(true, .release);
    }

    const Outcome = struct { status: Status };

    fn runCheck(self: *Runtime, language: Name) Outcome {
        const result = std.process.run(self.allocator, self.io, .{
            .argv = &.{ "/bin/bash", "-c", self.script, "nitro-language-support", "--check", language.slice() },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
            .environ_map = self.environ,
        }) catch {
            self.setMessage("could not run the language support checker");
            return .{ .status = .failed };
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        self.recordOutput(result.stdout, result.stderr);
        return .{ .status = switch (result.term) {
            .exited => |code| switch (code) {
                0 => .ready,
                1 => .missing,
                2 => .system,
                else => .failed,
            },
            else => .failed,
        } };
    }

    fn runInstall(self: *Runtime, language: Name) Outcome {
        const name = language.slice();
        self.message_len = 0;
        if (std.mem.eql(u8, name, "python")) {
            if (!self.waitPython()) return .{ .status = .failed };
            self.setMessage("Python language support installed");
            return .{ .status = .ready };
        }
        if (std.mem.eql(u8, name, "go")) {
            if (!self.waitGo()) return .{ .status = .failed };
            self.setMessage("Go language support installed");
            return .{ .status = .ready };
        }
        const shell = self.runInstaller(name);
        if (shell.status != .ready) return shell;
        if (std.mem.eql(u8, name, "zig")) {
            // ZLS came from the installer; the Zig grammar keeps its own
            // managed worker because it can reload open buffers on arrival.
            if (!self.waitGrammar()) return .{ .status = .failed };
        }
        self.setMessage(if (self.message_len == 0) "language support installed" else self.message_buf[0..self.message_len]);
        return .{ .status = .ready };
    }

    fn runInstaller(self: *Runtime, language: []const u8) Outcome {
        std.Io.Dir.cwd().createDirPath(self.io, self.root) catch {};
        const log = std.Io.Dir.cwd().createFile(self.io, self.log_path, .{
            .truncate = true,
            .permissions = .fromMode(0o600),
        }) catch {
            self.setMessage("could not create the language support log");
            return .{ .status = .failed };
        };
        defer log.close(self.io);
        const exit_code = self.runScript(log, &.{ "--install", language }) orelse {
            self.setMessage("language support installer could not start");
            return .{ .status = .failed };
        };
        self.readInstallerMessage();
        return .{ .status = switch (exit_code) {
            0 => .ready,
            2 => .system,
            else => .failed,
        } };
    }

    fn readInstallerMessage(self: *Runtime) void {
        var buf: [512]u8 = undefined;
        const bytes = std.Io.Dir.cwd().readFile(self.io, self.message_path, &buf) catch return;
        self.setMessage(std.mem.trim(u8, bytes, " \t\r\n"));
    }

    fn waitPython(self: *Runtime) bool {
        const tools = self.python orelse {
            self.setMessage("Python tooling is unavailable");
            return false;
        };
        tools.ensure();
        while (self.running.load(.acquire)) {
            switch (tools.status()) {
                .ready => return true,
                .failed => {
                    self.setMessage("Python tools install failed — need uv, npm, and network");
                    return false;
                },
                else => {},
            }
            sleepMs(10);
        }
        return false;
    }

    fn waitGo(self: *Runtime) bool {
        const tools = self.go orelse {
            self.setMessage("Go tooling is unavailable");
            return false;
        };
        tools.ensure();
        while (self.running.load(.acquire)) {
            switch (tools.status()) {
                .ready => return true,
                .failed => {
                    self.setMessage("Go tools install failed — see nitro/go/install.log");
                    return false;
                },
                else => {},
            }
            sleepMs(10);
        }
        return false;
    }

    fn waitGrammar(self: *Runtime) bool {
        const tools = self.grammar orelse {
            self.setMessage("Zig grammar tooling is unavailable");
            return false;
        };
        tools.ensure();
        while (self.running.load(.acquire)) {
            switch (tools.status()) {
                .ready => return true,
                .failed => {
                    self.setMessage("Zig grammar install failed — see nitro/tree-sitter/zig-install.log");
                    return false;
                },
                else => {},
            }
            sleepMs(10);
        }
        return false;
    }

    fn setMessage(self: *Runtime, text: []const u8) void {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        self.message_len = @min(trimmed.len, self.message_buf.len);
        @memcpy(self.message_buf[0..self.message_len], trimmed[0..self.message_len]);
    }

    fn recordOutput(self: *Runtime, stdout: []const u8, stderr: []const u8) void {
        var buf: [512]u8 = undefined;
        var len: usize = 0;
        for ([_][]const u8{ stdout, stderr }) |stream| {
            const text = std.mem.trim(u8, stream, " \t\r\n");
            if (text.len == 0) continue;
            if (len != 0 and len < buf.len) {
                buf[len] = '\n';
                len += 1;
            }
            const space = buf.len - len;
            const take = @min(space, text.len);
            @memcpy(buf[len .. len + take], text[0..take]);
            len += take;
        }
        self.setMessage(buf[0..len]);
    }

    fn runScript(self: *Runtime, log: std.Io.File, args: []const []const u8) ?u8 {
        if (!supported) return null;
        var argv: [6][]const u8 = undefined;
        argv[0..4].* = .{ "/bin/bash", "-c", self.script, "nitro-language-support" };
        @memcpy(argv[4 .. 4 + args.len], args);
        self.process_mutex.lockUncancelable(self.io);
        if (!self.running.load(.acquire)) {
            self.process_mutex.unlock(self.io);
            return null;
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
            return null;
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
                if (!(reaped > 0 and std.os.linux.W.IFEXITED(status_bits))) return null;
                return @intCast(std.os.linux.W.EXITSTATUS(status_bits));
            }
            self.process_mutex.unlock(self.io);
            sleepMs(10);
        }
    }

    fn loadDeclined(self: *Runtime) void {
        if (!supported) return;
        var buf: [4096]u8 = undefined;
        const bytes = std.Io.Dir.cwd().readFile(self.io, self.declined_path, &buf) catch return;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const name = std.mem.trim(u8, line, " \r\t");
            if (name.len != 0) self.declined.add(name);
        }
    }

    fn writeDeclined(self: *Runtime, language: Name) void {
        var buf: [4096]u8 = undefined;
        const existing = std.Io.Dir.cwd().readFile(self.io, self.declined_path, &buf) catch "";
        var end = existing.len;
        if (end != 0 and existing[end - 1] != '\n') {
            if (end == buf.len) return;
            buf[end] = '\n';
            end += 1;
        }
        const take = @min(language.len, buf.len - end);
        @memcpy(buf[end .. end + take], language.buf[0..take]);
        end += take;
        if (end == buf.len) return;
        buf[end] = '\n';
        end += 1;
        std.Io.Dir.cwd().createDirPath(self.io, self.root) catch return;
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.declined_path, .data = buf[0..end] }) catch {};
    }
};

fn env(environ: ?*const std.process.Environ.Map, name: [:0]const u8) ?[]const u8 {
    if (environ) |map| return map.get(name);
    return if (std.c.getenv(name)) |value| std.mem.span(value) else null;
}

fn dataRoot(allocator: std.mem.Allocator, environ: ?*const std.process.Environ.Map) ![]u8 {
    if (env(environ, "XDG_DATA_HOME")) |root| return std.fmt.allocPrint(allocator, "{s}/nitro/language-support", .{root});
    return std.fmt.allocPrint(allocator, "{s}/.local/share/nitro/language-support", .{env(environ, "HOME") orelse ""});
}

fn sleepMs(ms: u32) void {
    if (builtin.os.tag == .windows) {
        Sleep(ms);
    } else {
        const request: std.c.timespec = .{ .sec = ms / 1000, .nsec = @as(i64, ms % 1000) * std.time.ns_per_ms };
        _ = std.c.nanosleep(&request, null);
    }
}

extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
extern "c" fn kill(pid: c_int, signal: c_int) c_int;
extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;

const testing = std.testing;

test "a missing check produces one prompt and a session decline stops rechecks" {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("XDG_DATA_HOME", root);
    var runtime = try Runtime.init(testing.allocator, testing.io, &environment, null, null, null);
    defer runtime.deinit();
    runtime.script = "case \"$1\" in --check) exit 1;; *) exit 0;; esac";
    runtime.observe("python");
    var result: ?Result = null;
    for (0..2000) |_| {
        if (runtime.poll()) |value| {
            result = value;
            break;
        }
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(Status.missing, result.?.status);
    const prompt = runtime.takePrompt() orelse return error.MissingPrompt;
    try testing.expectEqualStrings("python", prompt);
    runtime.decline("python", true);
    try testing.expect(runtime.isDeclined("python"));
    runtime.observe("python");
    try testing.expectEqual(Status.missing, runtime.status());
}

test "install success and system refusal each publish one result" {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("XDG_DATA_HOME", root);
    var runtime = try Runtime.init(testing.allocator, testing.io, &environment, null, null, null);
    defer runtime.deinit();
    runtime.script =
        \\case "$1:$2" in
        \\  --install:markdown) exit 0 ;;
        \\  --install:c) printf 'distribution clangd is required\n' > "$XDG_DATA_HOME/nitro/language-support/last-message"; exit 2 ;;
        \\  *) exit 1 ;;
        \\esac
    ;
    try testing.expect(runtime.install("markdown", true));
    var result: ?Result = null;
    for (0..2000) |_| {
        if (runtime.poll()) |value| {
            result = value;
            break;
        }
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(Status.ready, result.?.status);
    try testing.expect(runtime.isReady("markdown"));
    try testing.expect(runtime.install("c", true));
    result = null;
    for (0..2000) |_| {
        if (runtime.poll()) |value| {
            result = value;
            break;
        }
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(Status.system, result.?.status);
    try testing.expectEqualStrings("distribution clangd is required", result.?.message);
}

test "a persisted never-ask entry is loaded by the next session" {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("XDG_DATA_HOME", root);
    {
        var first = try Runtime.init(testing.allocator, testing.io, &environment, null, null, null);
        defer first.deinit();
        first.decline("scheme", true);
        if (first.decline_thread) |thread| thread.join();
        first.decline_thread = null;
    }
    var second = try Runtime.init(testing.allocator, testing.io, &environment, null, null, null);
    defer second.deinit();
    try testing.expect(second.isDeclined("scheme"));
}
