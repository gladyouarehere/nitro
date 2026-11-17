//! reverse/cli — `nitro re` entry point, window options, and agent commands.
const std = @import("std");
const ui = @import("ui.zig");
const projects = @import("projects.zig");
const control = @import("control.zig");

const usage =
    \\nitro re                              reverse-engineering project menu (the default nitro launch)
    \\nitro re --project PATH [options]     open a binary or existing project
    \\  --frames N --capture FILE [--capture-frame N] --window WxH --font PATH --font-px N --control PATH
    \\nitro re projects                    list saved projects as JSON
    \\nitro re open PATH|PROJECT           open a binary in the running reverse-engineering window
    \\nitro re status|symbols [FILTER]     inspect the running window
    \\nitro re ctl '{"cmd":"libraries"}'    list linked libraries and their symbol counts
    \\nitro re goto SYMBOL|ADDRESS         jump the running window
    \\nitro re decompile [SYMBOL]          print the Ghidra C for a function
    \\nitro re disassembly [SYMBOL]        print the current Intel disassembly
    \\nitro re rename SYMBOL NEW_NAME      rename a function/symbol live
    \\nitro re rename-var SYMBOL VAR NAME  rename a C local/parameter
    \\nitro re rename-batch                rename many: stdin lines "OLD NEW" (OLD = symbol or 0xADDRESS)
    \\nitro re callgraph [SYMBOL] [--up N] [--down N] [--open]
    \\                                     call tree (callers below, callees above) as text + JSON
    \\nitro re trace TARGET [--arg N | --ret | --const] [--depth N] [--open]
    \\                                     value trace: where data comes from (below) and flows to (above);
    \\                                     TARGET is a global/0xADDRESS, a function with --arg N / --ret,
    \\                                     or a number with --const
    \\nitro re view                        what the window shows: tab, function, C line, call tree
    \\nitro re ctl '<json>'                send one raw JSON command
    \\
;

pub const Rename = struct { symbol: []const u8, name: []const u8 };
pub const RenameVariable = struct { function: []const u8, variable: []const u8, name: []const u8 };
pub const CallGraph = struct { symbol: ?[]const u8 = null, up: ?u8 = null, down: ?u8 = null, open: bool = false };
pub const Trace = struct { target: []const u8 = "", arg: ?u8 = null, ret: bool = false, constant: bool = false, depth: ?u8 = null, open: bool = false };

pub const Action = union(enum) {
    window: ui.Options,
    projects,
    open: []const u8,
    ctl: []const u8,
    status,
    symbols: []const u8,
    goto: []const u8,
    decompile: []const u8,
    disassembly: []const u8,
    rename: Rename,
    rename_variable: RenameVariable,
    rename_batch,
    callgraph: CallGraph,
    trace: Trace,
    view,
    help,
};

pub const ParseError = error{InvalidUsage};

pub fn runWindow(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    options: ui.Options,
) !void {
    var with_env = options;
    with_env.environ = environ;
    const stats = try ui.run(allocator, io, with_env);
    var buf: [256]u8 = undefined;
    std.debug.print("{s}\n", .{ui.formatStatsLine(&buf, stats)});
}

pub fn parseArgs(args: []const []const u8) ParseError!Action {
    if (args.len == 0) return .{ .window = .{} };
    const first = args[0];
    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h")) {
        if (args.len != 1) return error.InvalidUsage;
        return .help;
    }
    if (first.len != 0 and first[0] == '-') return .{ .window = try parseWindowOptions(args) };
    if (std.mem.eql(u8, first, "projects")) {
        if (args.len != 1) return error.InvalidUsage;
        return .projects;
    }
    if (std.mem.eql(u8, first, "open") or std.mem.eql(u8, first, "new")) {
        if (args.len != 2) return error.InvalidUsage;
        return .{ .open = args[1] };
    }
    if (std.mem.eql(u8, first, "ctl")) {
        if (args.len != 2) return error.InvalidUsage;
        return .{ .ctl = args[1] };
    }
    if (std.mem.eql(u8, first, "status")) {
        if (args.len != 1) return error.InvalidUsage;
        return .status;
    }
    if (std.mem.eql(u8, first, "symbols")) {
        if (args.len > 2) return error.InvalidUsage;
        return .{ .symbols = if (args.len == 2) args[1] else "" };
    }
    if (std.mem.eql(u8, first, "goto")) {
        if (args.len != 2) return error.InvalidUsage;
        return .{ .goto = args[1] };
    }
    if (std.mem.eql(u8, first, "decompile")) {
        if (args.len > 2) return error.InvalidUsage;
        return .{ .decompile = if (args.len == 2) args[1] else "" };
    }
    if (std.mem.eql(u8, first, "disassembly") or std.mem.eql(u8, first, "assembly")) {
        if (args.len > 2) return error.InvalidUsage;
        return .{ .disassembly = if (args.len == 2) args[1] else "" };
    }
    if (std.mem.eql(u8, first, "rename")) {
        if (args.len != 3) return error.InvalidUsage;
        return .{ .rename = .{ .symbol = args[1], .name = args[2] } };
    }
    if (std.mem.eql(u8, first, "rename-var")) {
        if (args.len != 4) return error.InvalidUsage;
        return .{ .rename_variable = .{ .function = args[1], .variable = args[2], .name = args[3] } };
    }
    if (std.mem.eql(u8, first, "rename-batch")) {
        if (args.len != 1) return error.InvalidUsage;
        return .rename_batch;
    }
    if (std.mem.eql(u8, first, "view")) {
        if (args.len != 1) return error.InvalidUsage;
        return .view;
    }
    if (std.mem.eql(u8, first, "callgraph")) {
        var graph: CallGraph = .{};
        var i: usize = 1;
        while (i < args.len) {
            const arg = args[i];
            i += 1;
            if (std.mem.eql(u8, arg, "--up") or std.mem.eql(u8, arg, "--down")) {
                const value = nextValue(args, &i) orelse return error.InvalidUsage;
                const depth = std.fmt.parseInt(u8, value, 10) catch return error.InvalidUsage;
                if (depth == 0) return error.InvalidUsage;
                if (arg[2] == 'u') graph.up = depth else graph.down = depth;
            } else if (std.mem.eql(u8, arg, "--open")) {
                graph.open = true;
            } else if (graph.symbol == null and !std.mem.startsWith(u8, arg, "--")) {
                graph.symbol = arg;
            } else return error.InvalidUsage;
        }
        return .{ .callgraph = graph };
    }
    if (std.mem.eql(u8, first, "trace")) {
        var trace: Trace = .{};
        var i: usize = 1;
        while (i < args.len) {
            const arg = args[i];
            i += 1;
            if (std.mem.eql(u8, arg, "--arg") or std.mem.eql(u8, arg, "--depth")) {
                const value = nextValue(args, &i) orelse return error.InvalidUsage;
                const number = std.fmt.parseInt(u8, value, 10) catch return error.InvalidUsage;
                if (number == 0) return error.InvalidUsage;
                if (arg[2] == 'a') {
                    if (number > 14) return error.InvalidUsage;
                    trace.arg = number;
                } else trace.depth = number;
            } else if (std.mem.eql(u8, arg, "--ret")) {
                trace.ret = true;
            } else if (std.mem.eql(u8, arg, "--const")) {
                trace.constant = true;
            } else if (std.mem.eql(u8, arg, "--open")) {
                trace.open = true;
            } else if (trace.target.len == 0 and !std.mem.startsWith(u8, arg, "--")) {
                trace.target = arg;
            } else return error.InvalidUsage;
        }
        const modes = @as(u8, @intFromBool(trace.arg != null)) + @intFromBool(trace.ret) + @intFromBool(trace.constant);
        if (trace.target.len == 0 or modes > 1) return error.InvalidUsage;
        return .{ .trace = trace };
    }
    if (std.mem.eql(u8, first, "help") or std.mem.eql(u8, first, "--help")) {
        if (args.len != 1) return error.InvalidUsage;
        return .help;
    }
    return error.InvalidUsage;
}

fn nextValue(args: []const []const u8, index: *usize) ?[]const u8 {
    if (index.* >= args.len) return null;
    const value = args[index.*];
    index.* += 1;
    return value;
}

fn parseWindowOptions(args: []const []const u8) ParseError!ui.Options {
    var options: ui.Options = .{};
    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        i += 1;
        if (std.mem.eql(u8, arg, "--frames")) {
            const value = nextValue(args, &i) orelse return error.InvalidUsage;
            options.max_frames = std.fmt.parseInt(u64, value, 10) catch return error.InvalidUsage;
        } else if (std.mem.eql(u8, arg, "--capture")) {
            options.capture_path = nextValue(args, &i) orelse return error.InvalidUsage;
        } else if (std.mem.eql(u8, arg, "--capture-frame")) {
            const value = nextValue(args, &i) orelse return error.InvalidUsage;
            options.capture_frame = std.fmt.parseInt(u64, value, 10) catch return error.InvalidUsage;
        } else if (std.mem.eql(u8, arg, "--project")) {
            options.project = nextValue(args, &i) orelse return error.InvalidUsage;
        } else if (std.mem.eql(u8, arg, "--font")) {
            options.font_path = nextValue(args, &i) orelse return error.InvalidUsage;
        } else if (std.mem.eql(u8, arg, "--font-px")) {
            const value = nextValue(args, &i) orelse return error.InvalidUsage;
            options.font_px = std.fmt.parseInt(u32, value, 10) catch return error.InvalidUsage;
        } else if (std.mem.eql(u8, arg, "--control")) {
            options.control_path = nextValue(args, &i) orelse return error.InvalidUsage;
        } else if (std.mem.eql(u8, arg, "--window")) {
            const value = nextValue(args, &i) orelse return error.InvalidUsage;
            const x = std.mem.indexOfScalar(u8, value, 'x') orelse return error.InvalidUsage;
            const w = std.fmt.parseInt(u32, value[0..x], 10) catch return error.InvalidUsage;
            const h = std.fmt.parseInt(u32, value[x + 1 ..], 10) catch return error.InvalidUsage;
            if (w < 320 or h < 240 or w > 16384 or h > 16384) return error.InvalidUsage;
            options.window_size = .{ w, h };
        } else {
            return error.InvalidUsage;
        }
    }
    return options;
}

pub fn handle(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    args: *std.process.Args.Iterator,
) !void {
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(allocator);
    while (args.next()) |arg| list.append(allocator, arg) catch {
        std.debug.print("nitro re: out of memory\n", .{});
        return;
    };
    try handleArgs(allocator, io, environ, list.items);
}

/// Same commands with the arguments already collected, so `main` can inspect
/// a window launch before deciding to host it.
pub fn handleArgs(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    argv: []const []const u8,
) !void {
    const action = parseArgs(argv) catch {
        printUsage();
    };
    switch (action) {
        .window => |options| try runWindow(allocator, io, environ, options),
        .projects => try printProjects(allocator, io),
        .open => |path| {
            const cwd = try std.process.currentPathAlloc(io, allocator);
            defer allocator.free(cwd);
            const absolute = try std.fs.path.resolve(allocator, &.{ cwd, path });
            defer allocator.free(absolute);
            const line = try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "open", .path = absolute }, .{});
            defer allocator.free(line);
            try sendAndPrint(allocator, io, line);
        },
        .ctl => |json| try sendAndPrint(allocator, io, json),
        .status => try sendAndPrint(allocator, io, "{\"cmd\":\"status\"}"),
        .symbols => |filter| {
            const line = try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "symbols", .filter = filter }, .{});
            defer allocator.free(line);
            try sendAndPrint(allocator, io, line);
        },
        .goto => |query| {
            const line = try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "goto", .symbol = query }, .{});
            defer allocator.free(line);
            try sendAndPrint(allocator, io, line);
        },
        .decompile => |symbol| {
            const first = if (symbol.len != 0)
                try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "decompile", .symbol = symbol }, .{})
            else
                try allocator.dupe(u8, "{\"cmd\":\"decompile\"}");
            defer allocator.free(first);
            try sendAndWait(allocator, io, first, "{\"cmd\":\"decompilation\"}", .decompilation);
        },
        .disassembly => |symbol| {
            const first: ?[]u8 = if (symbol.len != 0)
                try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "goto", .symbol = symbol }, .{})
            else
                null;
            defer if (first) |line| allocator.free(line);
            try sendAndWait(allocator, io, first, "{\"cmd\":\"assembly\"}", .assembly);
        },
        .rename_variable => |rename| {
            const line = try std.json.Stringify.valueAlloc(allocator, .{
                .cmd = "rename-variable",
                .function = rename.function,
                .variable = rename.variable,
                .name = rename.name,
            }, .{});
            defer allocator.free(line);
            try sendAndPrint(allocator, io, line);
        },
        .rename => |rename| {
            const line = try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "rename", .symbol = rename.symbol, .name = rename.name }, .{});
            defer allocator.free(line);
            try sendAndPrint(allocator, io, line);
        },
        .rename_batch => try renameBatch(allocator, io),
        .callgraph => |graph| {
            const Command = struct { cmd: []const u8 = "callgraph", symbol: ?[]const u8, up: ?u8, down: ?u8, open: ?bool = null };
            const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
            const poll = try std.json.Stringify.valueAlloc(allocator, Command{ .symbol = graph.symbol, .up = graph.up, .down = graph.down }, options);
            defer allocator.free(poll);
            const first: ?[]u8 = if (graph.open)
                try std.json.Stringify.valueAlloc(allocator, Command{ .symbol = graph.symbol, .up = graph.up, .down = graph.down, .open = true }, options)
            else
                null;
            defer if (first) |line| allocator.free(line);
            try sendAndWait(allocator, io, first, poll, .callgraph);
        },
        .trace => |trace| {
            const Command = struct {
                cmd: []const u8 = "trace",
                symbol: ?[]const u8 = null,
                @"const": ?[]const u8 = null,
                arg: ?u8 = null,
                ret: ?bool = null,
                depth: ?u8 = null,
                open: ?bool = null,
            };
            const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
            var command = Command{
                .symbol = if (trace.constant) null else trace.target,
                .@"const" = if (trace.constant) trace.target else null,
                .arg = trace.arg,
                .ret = if (trace.ret) true else null,
                .depth = trace.depth,
            };
            const poll = try std.json.Stringify.valueAlloc(allocator, command, options);
            defer allocator.free(poll);
            command.open = true;
            const first: ?[]u8 = if (trace.open) try std.json.Stringify.valueAlloc(allocator, command, options) else null;
            defer if (first) |line| allocator.free(line);
            try sendAndWait(allocator, io, first, poll, .callgraph);
        },
        .view => try sendAndPrint(allocator, io, "{\"cmd\":\"view\"}"),
        .help => try writeStdout(io, usage),
    }
}

fn printUsage() noreturn {
    std.debug.print("{s}", .{usage});
    std.process.exit(2);
}

fn sendAndPrint(allocator: std.mem.Allocator, io: std.Io, line: []const u8) !void {
    const path = try projects.defaultSocketPath(allocator);
    defer allocator.free(path);
    const response = control.request(allocator, io, path, line) catch |err| {
        std.debug.print("nitro re: no running reverse-engineering window ({s})\n", .{@errorName(err)});
        return err;
    };
    defer allocator.free(response);
    try writeStdout(io, response);
    try writeStdout(io, "\n");
    try requireSuccess(allocator, response);
}

const WaitKind = enum { decompilation, assembly, callgraph };

/// The window answers immediately after queueing; these commands then poll it
/// so an agent gets one complete JSON document instead of guessing when a
/// worker will finish.
fn sendAndWait(
    allocator: std.mem.Allocator,
    io: std.Io,
    first: ?[]const u8,
    poll_line: []const u8,
    kind: WaitKind,
) !void {
    const path = try projects.defaultSocketPath(allocator);
    defer allocator.free(path);
    var response = control.request(allocator, io, path, first orelse poll_line) catch |err| {
        std.debug.print("nitro re: no running reverse-engineering window ({s})\n", .{@errorName(err)});
        return err;
    };
    defer allocator.free(response);
    var initial = try parseReplyState(allocator, response);
    defer initial.deinit();
    var ready = false;
    for (0..2400) |_| {
        if (try replyReady(allocator, response, kind)) {
            ready = true;
            break;
        }
        std.Io.sleep(io, .fromNanoseconds(50 * std.time.ns_per_ms), .awake) catch {};
        const next = control.request(allocator, io, path, poll_line) catch |err| {
            std.debug.print("nitro re: window stopped responding ({s})\n", .{@errorName(err)});
            return err;
        };
        allocator.free(response);
        response = next;
    }
    if (!ready) return error.AnalysisTimedOut;
    var completed = try parseReplyState(allocator, response);
    defer completed.deinit();
    if (initial.value.ok and completed.value.ok and initial.value.address != null and
        (initial.value.address != completed.value.address or !sameLibrary(initial.value.library, completed.value.library)))
        return error.SelectionChanged;
    try writeStdout(io, response);
    try writeStdout(io, "\n");
    try requireSuccess(allocator, response);
}

fn replyReady(allocator: std.mem.Allocator, reply: []const u8, kind: WaitKind) !bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, reply, .{ .allocate = .alloc_always }) catch return error.InvalidReply;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidReply,
    };
    if (root.get("ok")) |value| switch (value) {
        .bool => |ok| if (!ok) return true,
        else => {},
    };
    if (root.get("error")) |value| switch (value) {
        .null => {},
        else => return true,
    };
    return switch (kind) {
        .decompilation => if (root.get("code")) |value| switch (value) {
            .string => true,
            else => return error.InvalidReply,
        } else false,
        .assembly => if (root.get("lines")) |value| switch (value) {
            .array => |lines| lines.items.len > 0,
            else => false,
        } else false,
        // The window answers `building: true` until the graph exists.
        .callgraph => root.get("tree") != null,
    };
}

/// Stdin `OLD NEW` lines become `rename-batch` commands, chunked under the
/// socket's command limit; one JSON reply per chunk is printed.
fn renameBatch(allocator: std.mem.Allocator, io: std.Io) !void {
    var buffer: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &buffer);
    const input = try reader.interface.allocRemaining(allocator, .limited(16 * 1024 * 1024));
    defer allocator.free(input);
    const Entry = struct { symbol: ?[]const u8 = null, address: ?[]const u8 = null, name: []const u8 };
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(allocator);
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const old = words.next() orelse continue;
        const name = words.next() orelse return error.InvalidUsage;
        if (words.next() != null) return error.InvalidUsage;
        const is_address = std.mem.startsWith(u8, old, "0x");
        try entries.append(allocator, .{ .symbol = if (is_address) null else old, .address = if (is_address) old else null, .name = name });
    }
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    var start: usize = 0;
    while (start < entries.items.len) {
        // Grow the chunk while it still fits one control command.
        var end = start + 1;
        var line = try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "rename-batch", .renames = entries.items[start..end] }, options);
        while (end < entries.items.len) {
            const next = try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "rename-batch", .renames = entries.items[start .. end + 1] }, options);
            if (next.len > control.max_command_bytes - 1) {
                allocator.free(next);
                break;
            }
            allocator.free(line);
            line = next;
            end += 1;
        }
        defer allocator.free(line);
        try sendAndPrint(allocator, io, line);
        start = end;
    }
}

const ReplyState = struct {
    ok: bool,
    address: ?u64 = null,
    library: ?[]const u8 = null,
};

fn parseReplyState(allocator: std.mem.Allocator, reply: []const u8) !std.json.Parsed(ReplyState) {
    return std.json.parseFromSlice(ReplyState, allocator, reply, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch return error.InvalidReply;
}

fn requireSuccess(allocator: std.mem.Allocator, reply: []const u8) !void {
    var parsed = try parseReplyState(allocator, reply);
    defer parsed.deinit();
    if (!parsed.value.ok) return error.CommandFailed;
}

fn sameLibrary(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |name| return if (b) |other| std.mem.eql(u8, name, other) else false;
    return b == null;
}

fn printProjects(allocator: std.mem.Allocator, io: std.Io) !void {
    const entries = try projects.list(allocator, io);
    defer projects.freeEntries(allocator, entries);
    const Dto = struct { name: []const u8, binary: []const u8, json: []const u8 };
    var rows: std.ArrayList(Dto) = .empty;
    defer rows.deinit(allocator);
    for (entries) |entry| rows.append(allocator, .{ .name = entry.name, .binary = entry.binary, .json = entry.json_path }) catch {
        std.debug.print("nitro re: out of memory\n", .{});
        return;
    };
    const line = std.json.Stringify.valueAlloc(allocator, .{ .ok = true, .projects = rows.items }, .{ .whitespace = .indent_2 }) catch {
        std.debug.print("nitro re: out of memory\n", .{});
        return;
    };
    defer allocator.free(line);
    try writeStdout(io, line);
    try writeStdout(io, "\n");
}

fn writeStdout(io: std.Io, bytes: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, bytes);
}

test "usage text names the live control commands" {
    try std.testing.expect(std.mem.indexOf(u8, usage, "rename") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "goto") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "libraries") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "decompile") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "rename-var") != null);
}

test "CLI parser defaults to the project menu and accepts every window flag" {
    const empty = try parseArgs(&.{});
    try std.testing.expectEqual(Action.window, std.meta.activeTag(empty));

    const args = [_][]const u8{
        "--project",       "/bin/demo", "--frames",  "240",          "--capture", "/tmp/re.png",
        "--capture-frame", "200",       "--window",  "1280x800",     "--font",    "/tmp/font.ttf",
        "--font-px",       "18",        "--control", "/tmp/re.sock",
    };
    const action = try parseArgs(&args);
    try std.testing.expectEqual(Action.window, std.meta.activeTag(action));
    const options = action.window;
    try std.testing.expectEqualStrings("/bin/demo", options.project.?);
    try std.testing.expectEqual(@as(?u64, 240), options.max_frames);
    try std.testing.expectEqualStrings("/tmp/re.png", options.capture_path.?);
    try std.testing.expectEqual(@as(?u64, 200), options.capture_frame);
    try std.testing.expectEqual(@as(?[2]u32, .{ 1280, 800 }), options.window_size);
    try std.testing.expectEqualStrings("/tmp/font.ttf", options.font_path.?);
    try std.testing.expectEqual(@as(u32, 18), options.font_px);
    try std.testing.expectEqualStrings("/tmp/re.sock", options.control_path.?);
}

test "CLI parser accepts all commands and aliases" {
    {
        const args = [_][]const u8{"projects"};
        try std.testing.expectEqual(Action.projects, std.meta.activeTag(try parseArgs(&args)));
    }
    {
        const args = [_][]const u8{ "open", "./target" };
        const action = try parseArgs(&args);
        try testingExpectString("./target", action.open);
    }
    {
        const args = [_][]const u8{ "new", "./target" };
        const action = try parseArgs(&args);
        try testingExpectString("./target", action.open);
    }
    {
        const args = [_][]const u8{ "ctl", "{\"cmd\":\"status\"}" };
        try testingExpectString("{\"cmd\":\"status\"}", (try parseArgs(&args)).ctl);
    }
    {
        const args = [_][]const u8{"status"};
        try std.testing.expectEqual(Action.status, std.meta.activeTag(try parseArgs(&args)));
    }
    {
        const args = [_][]const u8{ "symbols", "packet" };
        try testingExpectString("packet", (try parseArgs(&args)).symbols);
    }
    {
        const args = [_][]const u8{"symbols"};
        try testingExpectString("", (try parseArgs(&args)).symbols);
    }
    {
        const args = [_][]const u8{ "goto", "0x401000" };
        try testingExpectString("0x401000", (try parseArgs(&args)).goto);
    }
    {
        const args = [_][]const u8{ "rename", "sub_401000", "inspect_packet" };
        const action = try parseArgs(&args);
        try testingExpectString("sub_401000", action.rename.symbol);
        try testingExpectString("inspect_packet", action.rename.name);
    }
    {
        const args = [_][]const u8{ "decompile", "main" };
        try testingExpectString("main", (try parseArgs(&args)).decompile);
    }
    {
        const args = [_][]const u8{"decompile"};
        try testingExpectString("", (try parseArgs(&args)).decompile);
    }
    {
        const args = [_][]const u8{ "disassembly", "packet_parse" };
        try testingExpectString("packet_parse", (try parseArgs(&args)).disassembly);
    }
    {
        const args = [_][]const u8{ "assembly", "packet_parse" };
        try testingExpectString("packet_parse", (try parseArgs(&args)).disassembly);
    }
    {
        const args = [_][]const u8{ "rename-var", "main", "value", "total" };
        const action = try parseArgs(&args);
        try testingExpectString("main", action.rename_variable.function);
        try testingExpectString("value", action.rename_variable.variable);
        try testingExpectString("total", action.rename_variable.name);
    }
    {
        const args = [_][]const u8{ "callgraph", "main", "--up", "5", "--open" };
        const graph = (try parseArgs(&args)).callgraph;
        try testingExpectString("main", graph.symbol.?);
        try std.testing.expectEqual(@as(?u8, 5), graph.up);
        try std.testing.expectEqual(@as(?u8, null), graph.down);
        try std.testing.expect(graph.open);
    }
    {
        const args = [_][]const u8{"help"};
        try std.testing.expectEqual(Action.help, std.meta.activeTag(try parseArgs(&args)));
    }
}

test "CLI parser rejects missing, extra and malformed arguments" {
    const missing_value = [_][]const u8{"--frames"};
    const bad_number = [_][]const u8{ "--frames", "many" };
    const bad_window = [_][]const u8{ "--window", "100x100" };
    const bad_window_shape = [_][]const u8{ "--window", "1280" };
    const extra = [_][]const u8{ "status", "now" };
    const missing_rename = [_][]const u8{ "rename", "one" };
    const unknown = [_][]const u8{"frobnicate"};
    const unknown_flag = [_][]const u8{"--decompile"};
    const zero_depth = [_][]const u8{ "callgraph", "--down", "0" };
    const two_symbols = [_][]const u8{ "callgraph", "main", "other" };
    for ([_][]const []const u8{
        &missing_value,
        &bad_number,
        &bad_window,
        &bad_window_shape,
        &extra,
        &missing_rename,
        &unknown,
        &unknown_flag,
        &zero_depth,
        &two_symbols,
    }) |args| {
        try std.testing.expectError(error.InvalidUsage, parseArgs(args));
    }
}

fn testingExpectString(expected: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(expected, actual);
}

test "cached decompile acknowledgement is not the final C payload" {
    const allocator = std.testing.allocator;
    try std.testing.expect(!(try replyReady(allocator, "{\"ok\":true,\"address\":4096,\"decompiling\":false}", .decompilation)));
    try std.testing.expect(!(try replyReady(allocator, "{\"ok\":true,\"decompiling\":true}", .decompilation)));
    try std.testing.expect(try replyReady(allocator, "{\"ok\":true,\"address\":4096,\"code\":\"int f() {}\"}", .decompilation));
    try std.testing.expect(try replyReady(allocator, "{\"ok\":false,\"error\":\"missing r2\"}", .decompilation));
    try std.testing.expectError(error.CommandFailed, requireSuccess(allocator, "{\"ok\":false,\"error\":\"symbol not found\"}"));
    try std.testing.expectError(error.InvalidReply, requireSuccess(allocator, "{broken"));
    try std.testing.expect(!sameLibrary(null, "libdemo.so"));
    try std.testing.expect(!sameLibrary("liba.so", "libb.so"));
}
