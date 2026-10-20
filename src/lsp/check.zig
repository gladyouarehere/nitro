//! Real-server integration gate using the same Client as the windowed editor.
const std = @import("std");
const extensions = @import("../editor/extensions.zig");
const client_mod = @import("client.zig");

extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;

pub fn run(allocator: std.mem.Allocator, io: std.Io, path: []const u8, expect_diagnostics: bool) !void {
    var runtime = try extensions.Runtime.initWithConfig(allocator, false);
    defer runtime.deinit();
    const language = runtime.language(path) orelse return error.NoLanguageConfiguration;
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var cwd = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer cwd.close(io);
    const length = try cwd.realPath(io, &directory);
    const absolute = try std.fs.path.resolve(allocator, &.{ directory[0..length], path });
    defer allocator.free(absolute);
    const notebook = @import("../editor/notebook.zig");
    const uri = try std.mem.concat(allocator, u8, if (notebook.isNotebook(path))
        &.{ "file://", absolute, ".nitro.py" }
    else
        &.{ "file://", absolute });
    defer allocator.free(uri);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024));
    const text = if (notebook.isNotebook(path)) blk: {
        defer allocator.free(raw);
        break :blk try notebook.toPython(allocator, raw);
    } else raw;
    defer allocator.free(text);
    const server = try allocator.dupe([]const u8, language.server);
    defer allocator.free(server);
    var managed: ?[:0]u8 = null;
    defer if (managed) |binary| allocator.free(binary);
    var go_server: ?[:0]u8 = null;
    defer if (go_server) |binary| allocator.free(binary);
    if (server.len == 1 and std.mem.eql(u8, server[0], "gopls")) {
        go_server = try @import("../editor/go_tools.zig").findServer(allocator);
        if (go_server) |binary| server[0] = binary;
    }
    if (server.len != 0 and runtime.server_bin.len != 0) {
        managed = try std.mem.concatWithSentinel(allocator, u8, &.{ runtime.server_bin, server[0] }, 0);
        if (std.c.access(managed.?, 1) == 0) server[0] = managed.?;
    }
    var client = try client_mod.Client.init(allocator, uri, language.name);
    defer client.deinit();
    if (go_server) |binary| client.path_prefix = try allocator.dupe(u8, std.fs.path.dirname(binary).?);
    client.server_stderr = true;
    try client.spawn(server);
    try client.initialize();
    var initialized = false;
    var got_feature = false;
    var changed = false;
    var cleared = false;
    // A bounded 20 second gate; failed startup/response/diagnostics fails the command.
    for (0..2000) |_| {
        try client.poll();
        if (!client.server_alive) return error.LanguageServerExited;
        while (client.nextFailure()) |item| {
            var failure = item;
            defer failure.deinit(allocator);
            std.debug.print("LSP failure: {any}: {s}\n", .{ failure.kind, failure.message });
            return error.LanguageServerRequestFailed;
        }
        while (client.nextResponse()) |item| {
            var response = item;
            defer response.deinit(allocator);
            if (response.kind == .initialize) {
                initialized = true;
                try client.openDocument(text);
                if (!expect_diagnostics) _ = try client.hover(0);
            } else if (response.kind == .hover) {
                got_feature = true;
                cleared = true;
            }
        }
        if (client.latestDiagnostics()) |diagnostics| {
            if (diagnostics.items.len > 0) got_feature = true;
            if (changed and diagnostics.items.len == 0) cleared = true;
        }
        if (expect_diagnostics and got_feature and !changed) {
            const corrected: []const u8 = if (std.mem.eql(u8, language.name, "go"))
                "package main\n\nfunc main() {}\n"
            else if (std.mem.eql(u8, language.name, "rust"))
                "fn main() {}\n"
            else
                "";
            try client.changeDocument(corrected);
            changed = true;
        }
        if (initialized and got_feature and cleared) {
            try client.closeDocument();
            std.debug.print("PASS {s}: initialize -> open -> {s} -> close\n", .{ language.name, if (expect_diagnostics) "diagnostics -> change -> diagnostics cleared" else "hover response" });
            return;
        }
        if (@import("builtin").os.tag == .windows) {
            Sleep(10);
        } else {
            var pause: std.os.linux.timespec = .{ .sec = 0, .nsec = 10_000_000 };
            _ = std.os.linux.nanosleep(&pause, null);
        }
    }
    std.debug.print("FAIL {s}: initialized={} feature={} cleared={}\n", .{ language.name, initialized, got_feature, cleared });
    return error.LanguageServerTimedOut;
}
