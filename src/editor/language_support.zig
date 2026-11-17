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
    result_pending: bool = false,
    running: std.atomic.Value(bool) = .init(true),
    result_name: Name = .{},
    result_explicit: bool = false,
    message_buf: [512]u8 = undefined,
    message_len: usize = 0,
    ready: NameList = .{},
    declined: NameList = .{},
    persisted: NameList = .{},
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
        const log_path = try std.fmt.allocPrint(allocator, "{s}/install.log", .{root});
        errdefer allocator.free(log_path);
        const declined_path = try std.fmt.allocPrint(allocator, "{s}/declined", .{root});
        errdefer allocator.free(declined_path);
        const message_path = try std.fmt.allocPrint(allocator, "{s}/last-message", .{root});
        errdefer allocator.free(message_path);
        var runtime = Runtime{
            .allocator = allocator,
            .io = io,
            .environ = environ,
            .python = python,
            .go = go,
            .grammar = grammar,
            .root = root,
            .log_path = log_path,
            .declined_path = declined_path,
            .message_path = message_path,
        };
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
        if (self.result_pending) return true;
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
        if (self.isBusy() or self.prompt_valid) return;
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
        if (self.prompt_valid and std.mem.eql(u8, self.prompt.slice(), language)) self.prompt_valid = false;
        if (self.ready.find(language)) {
            self.result_name = Name.init(language);
            self.setMessage("already installed");
            self.result_explicit = explicit;
            self.result_pending = true;
            self.state.store(.ready, .release);
            self.result_ready.store(true, .release);
            return true;
        }
        return self.start(.install, language, explicit);
    }

    pub fn decline(self: *Runtime, language: []const u8, persist: bool) void {
        self.handled.add(language);
        self.declined.add(language);
        if (self.prompt_valid and std.mem.eql(u8, self.prompt.slice(), language)) self.prompt_valid = false;
        if (!persist or !supported or self.persisted.find(language)) return;
        if (self.decline_thread) |thread| thread.join();
        self.decline_thread = std.Thread.spawn(.{}, writeDeclined, .{ self, Name.init(language) }) catch null;
        if (self.decline_thread != null) self.persisted.add(language);
    }

    /// Consumes one worker result. Frame thread only.
    pub fn poll(self: *Runtime) ?Result {
        if (!self.result_ready.swap(false, .acq_rel)) return null;
        self.result_pending = false;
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
        self.result_pending = true;
        self.result_name = Name.init(language);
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
        return self.runInstaller(language.slice(), .check);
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
        const shell = self.runInstaller(name, .install);
        if (shell.status != .ready) return shell;
        if (std.mem.eql(u8, name, "zig")) {
            // ZLS came from the installer; the Zig grammar keeps its own
            // managed worker because it can reload open buffers on arrival.
            if (!self.waitGrammar()) return .{ .status = .failed };
        }
        if (self.message_len == 0) self.setMessage("language support installed");
        return .{ .status = .ready };
    }

    fn runInstaller(self: *Runtime, language: []const u8, work: Work) Outcome {
        std.Io.Dir.cwd().createDirPath(self.io, self.root) catch {};
        const log = std.Io.Dir.cwd().createFile(self.io, self.log_path, .{
            .truncate = true,
            .permissions = .fromMode(0o600),
        }) catch {
            self.setMessage("could not create the language support log");
            return .{ .status = .failed };
        };
        defer log.close(self.io);
        self.message_len = 0;
        const exit_code = self.runScript(log, &.{ if (work == .check) "--check" else "--install", language }) orelse {
            self.setMessage("language support installer could not start");
            return .{ .status = .failed };
        };
        if (work == .install) self.readInstallerMessage();
        if (self.message_len == 0) {
            var buf: [4096]u8 = undefined;
            if (std.Io.Dir.cwd().readFile(self.io, self.log_path, &buf)) |bytes| {
                self.recordOutput(bytes, "");
            } else |_| {}
        }
        return .{ .status = switch (exit_code) {
            0 => .ready,
            1 => if (work == .check) .missing else .failed,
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
        tools.retry();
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
        tools.retry();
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
        tools.retry();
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
            if (name.len != 0) {
                self.declined.add(name);
                self.persisted.add(name);
            }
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
    if (env(environ, "XDG_DATA_HOME")) |root| {
        if (root.len != 0) return std.fmt.allocPrint(allocator, "{s}/nitro/language-support", .{root});
    }
    return std.fmt.allocPrint(allocator, "{s}/.local/share/nitro/language-support", .{env(environ, "HOME") orelse ""});
}

pub const GrammarPaths = struct { library: []u8, query: []u8 };

/// Resolve late managed installs without reloading the user's language catalog.
pub fn installedGrammar(
    allocator: std.mem.Allocator,
    io: std.Io,
    grammar: []const u8,
    environ: ?*const std.process.Environ.Map,
) !?GrammarPaths {
    if (!supported or !std.mem.startsWith(u8, grammar, "/usr/lib/libtree-sitter-") or
        !std.mem.endsWith(u8, grammar, ".so")) return null;
    const name = grammar["/usr/lib/libtree-sitter-".len .. grammar.len - ".so".len];
    const root = try dataRoot(allocator, environ);
    defer allocator.free(root);
    const data = std.fs.path.dirname(root).?;
    const library = try std.fmt.allocPrint(allocator, "{s}/tree-sitter/libtree-sitter-{s}.so", .{ data, name });
    errdefer allocator.free(library);
    const query = try std.fmt.allocPrint(allocator, "{s}/tree-sitter/queries/{s}/highlights.scm", .{ data, name });
    errdefer allocator.free(query);
    const cwd = std.Io.Dir.cwd();
    const available = blk: {
        cwd.access(io, library, .{}) catch break :blk false;
        cwd.access(io, query, .{}) catch break :blk false;
        break :blk true;
    };
    if (!available) {
        allocator.free(library);
        allocator.free(query);
        return null;
    }
    return .{ .library = library, .query = query };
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
        first.decline("scheme", false);
        first.decline("scheme", true);
        if (first.decline_thread) |thread| thread.join();
        first.decline_thread = null;
    }
    var second = try Runtime.init(testing.allocator, testing.io, &environment, null, null, null);
    defer second.deinit();
    try testing.expect(second.isDeclined("scheme"));
}

test "unread results and queued prompts survive observing another language" {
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
    runtime.script = "exit 1";
    runtime.observe("python");
    for (0..2000) |_| {
        if (runtime.result_ready.load(.acquire)) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(runtime.result_ready.load(.acquire));
    runtime.observe("go");
    try testing.expect(!runtime.handled.find("go"));
    try testing.expectEqualStrings("python", runtime.poll().?.language);
    runtime.observe("go");
    try testing.expect(!runtime.handled.find("go"));
    try testing.expectEqualStrings("python", runtime.takePrompt().?);
    runtime.decline("python", false);
    runtime.observe("go");
    try testing.expect(runtime.handled.find("go"));
}

test "first-open checker cancellation kills its subprocess group" {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("XDG_DATA_HOME", root);
    var runtime = try Runtime.init(testing.allocator, testing.io, &environment, null, null, null);
    runtime.script = "/bin/sleep 30";
    runtime.observe("python");
    for (0..2000) |_| {
        runtime.process_mutex.lockUncancelable(testing.io);
        const started = runtime.process_id != 0;
        runtime.process_mutex.unlock(testing.io);
        if (started) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    // This must kill sleep rather than wait for its thirty-second timeout.
    runtime.deinit();
}

test "late managed grammars override catalog system paths only when complete" {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("XDG_DATA_HOME", root);
    const grammar = "/usr/lib/libtree-sitter-javascript.so";
    try testing.expect(try installedGrammar(testing.allocator, testing.io, grammar, &environment) == null);
    try tmp.dir.createDirPath(testing.io, "nitro/tree-sitter/queries/javascript");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "nitro/tree-sitter/libtree-sitter-javascript.so", .data = "fixture" });
    try testing.expect(try installedGrammar(testing.allocator, testing.io, grammar, &environment) == null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "nitro/tree-sitter/queries/javascript/highlights.scm", .data = "(identifier) @variable" });
    const paths = (try installedGrammar(testing.allocator, testing.io, grammar, &environment)).?;
    defer testing.allocator.free(paths.library);
    defer testing.allocator.free(paths.query);
    try testing.expect(std.mem.endsWith(u8, paths.library, "/nitro/tree-sitter/libtree-sitter-javascript.so"));
    try testing.expect(std.mem.endsWith(u8, paths.query, "/nitro/tree-sitter/queries/javascript/highlights.scm"));
    try testing.expect(try installedGrammar(testing.allocator, testing.io, "/custom/grammar.so", &environment) == null);
}

fn installerSelfCheck(script: []const u8) !void {
    if (!supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const result = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/bash", "-c", script, "installer-test", installer, root },
        .stdout_limit = .limited(16384),
        .stderr_limit = .limited(16384),
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("installer self-check: {s}\n{s}\n", .{ result.stdout, result.stderr });
        return error.InstallerSelfCheckFailed;
    }
}

test "archive installs share a safe temporary root and stop on checksum failure" {
    try installerSelfCheck(
        \\set -euo pipefail
        \\export HOME="$2" XDG_DATA_HOME="$2/data space ' quoted"
        \\export TMPDIR="$2"
        \\export PATH=/usr/bin:/bin
        \\command() {
        \\  if [[ $1 == -v && ( $2 == zls || $2 == bb || $2 == lua-language-server ) ]]; then return 1; fi
        \\  builtin command "$@"
        \\}
        \\curl() { [[ $3 == "$TMPDIR"/tmp.*/* ]]; printf archive > "$3"; }
        \\sha256sum() { /bin/cat >/dev/null; [[ ${BAD_CHECKSUM:-0} == 0 ]]; }
        \\tar() {
        \\  local target=$4
        \\  mkdir -p "$target"
        \\  case "$2" in
        \\    */zls.tar.xz) printf '#!/bin/sh\nexit 0\n' > "$target/zls" ;;
        \\    */babashka-*) printf '#!/bin/sh\nexit 0\n' > "$target/bb" ;;
        \\    */lua.tar.gz) mkdir -p "$target/bin"; printf '#!/bin/sh\nexit 0\n' > "$target/bin/lua-language-server"; chmod +x "$target/bin/lua-language-server" ;;
        \\    *) mkdir -p "$target/tree-sitter-lua-0.5.0/src" "$target/tree-sitter-lua-0.5.0/queries"; touch "$target/tree-sitter-lua-0.5.0/src/parser.c" "$target/tree-sitter-lua-0.5.0/queries/highlights.scm" ;;
        \\  esac
        \\}
        \\cc() { printf library > "${@: -1}"; }
        \\export CC=cc
        \\uname() { if [[ $1 == -s ]]; then printf 'Linux\n'; else printf 'x86_64\n'; fi; }
        \\export -f command curl sha256sum tar cc uname
        \\/bin/bash -c "$1" nitro --install zig
        \\test -x "$XDG_DATA_HOME/nitro/lsp/node_modules/.bin/zls"
        \\/bin/bash -c "$1" nitro --install clojure
        \\test -x "$XDG_DATA_HOME/nitro/languages/bin/bb"
        \\/bin/bash -c "$1" nitro --install lua
        \\"$XDG_DATA_HOME/nitro/lsp/node_modules/.bin/lua-language-server"
        \\rm "$XDG_DATA_HOME/nitro/languages/bin/bb"
        \\export BAD_CHECKSUM=1
        \\if /bin/bash -c "$1" nitro --install clojure; then exit 1; fi
        \\test ! -e "$XDG_DATA_HOME/nitro/languages/bin/bb"
    );
}

test "lazy npm installs persist requested dependencies and disable lifecycle scripts" {
    try installerSelfCheck(
        \\set -euo pipefail
        \\export HOME="$2" XDG_DATA_HOME="$2/data"
        \\export PATH=/usr/bin:/bin
        \\npm() {
        \\  [[ " $* " == *" --save-exact "* && " $* " == *" --ignore-scripts "* ]]
        \\  printf '%s\n' "${@: -1}" >> "$XDG_DATA_HOME/packages"
        \\}
        \\export -f npm
        \\/bin/bash -c "$1" nitro --install typescript
        \\/bin/bash -c "$1" nitro --install yaml
        \\grep -q '^typescript@' "$XDG_DATA_HOME/packages"
        \\grep -q '^yaml-language-server@' "$XDG_DATA_HOME/packages"
    );
}

test "checks recognize Chez aliases and rustup proxies without downloading" {
    try installerSelfCheck(
        \\set -euo pipefail
        \\export HOME="$2" XDG_DATA_HOME="$2/data"
        \\export PATH=/usr/bin:/bin
        \\command() {
        \\  if [[ $1 == -v && ( $2 == scheme || $2 == petite || $2 == chez ) ]]; then return 1; fi
        \\  builtin command "$@"
        \\}
        \\chezscheme() { exit 99; }
        \\curl() { exit 99; }
        \\export -f command chezscheme curl
        \\/bin/bash -c "$1" nitro --check scheme
        \\mkdir "$2/bin"
        \\printf '#!/bin/bash\n[[ "$1" == which ]] && exit 1\nexit 99\n' > "$2/bin/rustup"
        \\chmod +x "$2/bin/rustup"
        \\ln -s rustup "$2/bin/rust-analyzer"
        \\export PATH="$2/bin"
        \\code=0
        \\output=$(/bin/bash -c "$1" nitro --check rust 2>&1) || code=$?
        \\[[ $code == 1 && $output == *'[missing] rust-analyzer (rustup component)'* ]]
        \\test ! -e "$XDG_DATA_HOME"
    );
}

test "unsupported binary platforms refuse before downloading" {
    try installerSelfCheck(
        \\set -euo pipefail
        \\export HOME="$2" XDG_DATA_HOME="$2/data"
        \\export PATH=/usr/bin:/bin
        \\command() {
        \\  if [[ $1 == -v && $2 == zls ]]; then return 1; fi
        \\  builtin command "$@"
        \\}
        \\uname() { if [[ $1 == -s ]]; then printf 'Linux\n'; else printf 'aarch64\n'; fi; }
        \\curl() { touch "$HOME/download"; exit 99; }
        \\export -f command uname curl
        \\code=0
        \\/bin/bash -c "$1" nitro --install zig || code=$?
        \\[[ $code == 2 ]]
        \\test ! -e "$HOME/download"
    );
}
