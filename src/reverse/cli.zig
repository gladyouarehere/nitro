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
    \\nitro re rename SYMBOL NEW_NAME      rename a function/symbol live
    \\nitro re ctl '<json>'                send one raw JSON command
    \\
;

pub const Rename = struct { symbol: []const u8, name: []const u8 };

pub const Action = union(enum) {
    window: ui.Options,
    projects,
    open: []const u8,
    ctl: []const u8,
    status,
    symbols: []const u8,
    goto: []const u8,
    rename: Rename,
    help,
};

pub const ParseError = error{InvalidUsage};

pub fn runWindow(allocator: std.mem.Allocator, io: std.Io, options: ui.Options) !void {
    const stats = try ui.run(allocator, io, options);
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
    if (std.mem.eql(u8, first, "rename")) {
        if (args.len != 3) return error.InvalidUsage;
        return .{ .rename = .{ .symbol = args[1], .name = args[2] } };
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

pub fn handle(allocator: std.mem.Allocator, io: std.Io, args: *std.process.Args.Iterator) !void {
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(allocator);
    while (args.next()) |arg| list.append(allocator, arg) catch {
        std.debug.print("nitro re: out of memory\n", .{});
        return;
    };
    const action = parseArgs(list.items) catch {
        printUsage();
    };
    switch (action) {
        .window => |options| try runWindow(allocator, io, options),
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
        .rename => |rename| {
            const line = try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "rename", .symbol = rename.symbol, .name = rename.name }, .{});
            defer allocator.free(line);
            try sendAndPrint(allocator, io, line);
        },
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
        return;
    };
    defer allocator.free(response);
    try writeStdout(io, response);
    try writeStdout(io, "\n");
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
    const unknown = [_][]const u8{"decompile"};
    const unknown_flag = [_][]const u8{"--decompile"};
    for ([_][]const []const u8{
        &missing_value,
        &bad_number,
        &bad_window,
        &bad_window_shape,
        &extra,
        &missing_rename,
        &unknown,
        &unknown_flag,
    }) |args| {
        try std.testing.expectError(error.InvalidUsage, parseArgs(args));
    }
}

fn testingExpectString(expected: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(expected, actual);
}
