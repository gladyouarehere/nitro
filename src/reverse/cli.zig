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

pub fn runWindow(allocator: std.mem.Allocator, io: std.Io, options: ui.Options) !void {
    const stats = try ui.run(allocator, io, options);
    var buf: [256]u8 = undefined;
    std.debug.print("{s}\n", .{ui.formatStatsLine(&buf, stats)});
}

pub fn handle(allocator: std.mem.Allocator, io: std.Io, args: *std.process.Args.Iterator) !void {
    const first = args.next() orelse {
        try runWindow(allocator, io, .{});
        return;
    };
    if (first.len != 0 and first[0] == '-') {
        try runWindowOptions(allocator, io, first, args);
        return;
    }
    if (std.mem.eql(u8, first, "projects")) {
        if (args.next() != null) {
            printUsage();
            return;
        }
        try printProjects(allocator, io);
        return;
    }
    if (std.mem.eql(u8, first, "open") or std.mem.eql(u8, first, "new")) {
        const path = args.next() orelse {
            printUsage();
            return;
        };
        if (args.next() != null) {
            printUsage();
            return;
        }
        const cwd = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);
        const absolute = try std.fs.path.resolve(allocator, &.{ cwd, path });
        defer allocator.free(absolute);
        const line = try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "open", .path = absolute }, .{});
        defer allocator.free(line);
        try sendAndPrint(allocator, io, line);
        return;
    }
    if (std.mem.eql(u8, first, "ctl")) {
        const json = args.next() orelse {
            printUsage();
            return;
        };
        if (args.next() != null) {
            printUsage();
            return;
        }
        try sendAndPrint(allocator, io, json);
        return;
    }
    if (std.mem.eql(u8, first, "status")) {
        if (args.next() != null) {
            printUsage();
            return;
        }
        try sendAndPrint(allocator, io, "{\"cmd\":\"status\"}");
        return;
    }
    if (std.mem.eql(u8, first, "symbols")) {
        const filter = args.next() orelse "";
        if (args.next() != null) {
            printUsage();
            return;
        }
        const line = try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "symbols", .filter = filter }, .{});
        defer allocator.free(line);
        try sendAndPrint(allocator, io, line);
        return;
    }
    if (std.mem.eql(u8, first, "goto")) {
        const query = args.next() orelse {
            printUsage();
            return;
        };
        if (args.next() != null) {
            printUsage();
            return;
        }
        const line = try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "goto", .symbol = query }, .{});
        defer allocator.free(line);
        try sendAndPrint(allocator, io, line);
        return;
    }
    if (std.mem.eql(u8, first, "rename")) {
        const symbol = args.next() orelse {
            printUsage();
            return;
        };
        const name = args.next() orelse {
            printUsage();
            return;
        };
        if (args.next() != null) {
            printUsage();
            return;
        }
        const line = try std.json.Stringify.valueAlloc(allocator, .{ .cmd = "rename", .symbol = symbol, .name = name }, .{});
        defer allocator.free(line);
        try sendAndPrint(allocator, io, line);
        return;
    }
    if (std.mem.eql(u8, first, "help") or std.mem.eql(u8, first, "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    printUsage();
}

fn runWindowOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    first: []const u8,
    args: *std.process.Args.Iterator,
) !void {
    var options: ui.Options = .{};
    var arg = first;
    while (true) {
        const nextValue = struct {
            fn get(iterator: *std.process.Args.Iterator) ?[]const u8 {
                return iterator.next();
            }
        }.get;
        if (std.mem.eql(u8, arg, "--frames")) {
            const value = nextValue(args) orelse return printUsage();
            options.max_frames = std.fmt.parseInt(u64, value, 10) catch return printUsage();
        } else if (std.mem.eql(u8, arg, "--capture")) {
            options.capture_path = nextValue(args) orelse return printUsage();
        } else if (std.mem.eql(u8, arg, "--capture-frame")) {
            const value = nextValue(args) orelse return printUsage();
            options.capture_frame = std.fmt.parseInt(u64, value, 10) catch return printUsage();
        } else if (std.mem.eql(u8, arg, "--project")) {
            options.project = nextValue(args) orelse return printUsage();
        } else if (std.mem.eql(u8, arg, "--font")) {
            options.font_path = nextValue(args) orelse return printUsage();
        } else if (std.mem.eql(u8, arg, "--font-px")) {
            const value = nextValue(args) orelse return printUsage();
            options.font_px = std.fmt.parseInt(u32, value, 10) catch return printUsage();
        } else if (std.mem.eql(u8, arg, "--control")) {
            options.control_path = nextValue(args) orelse return printUsage();
        } else if (std.mem.eql(u8, arg, "--window")) {
            const value = nextValue(args) orelse return printUsage();
            const x = std.mem.indexOfScalar(u8, value, 'x') orelse return printUsage();
            const w = std.fmt.parseInt(u32, value[0..x], 10) catch return printUsage();
            const h = std.fmt.parseInt(u32, value[x + 1 ..], 10) catch return printUsage();
            if (w < 320 or h < 240 or w > 16384 or h > 16384) return printUsage();
            options.window_size = .{ w, h };
        } else {
            return printUsage();
        }
        arg = args.next() orelse break;
    }
    try runWindow(allocator, io, options);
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
    std.debug.print("{s}\n", .{response});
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
    std.debug.print("{s}\n", .{line});
}

test "usage text names the live control commands" {
    try std.testing.expect(std.mem.indexOf(u8, usage, "rename") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "goto") != null);
}
