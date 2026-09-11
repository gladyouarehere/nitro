//! Resolution for language runtimes owned by Nitro's installer.
const std = @import("std");

/// Resolve the first candidate from Nitro's XDG data directory, then PATH.
/// Returned storage is owned by the caller.
pub fn findRuntime(allocator: std.mem.Allocator, candidates: []const []const u8) ![:0]u8 {
    var owned_data_home: ?[]u8 = null;
    defer if (owned_data_home) |data_home| allocator.free(data_home);

    const data_home: ?[]const u8 = if (std.c.getenv("XDG_DATA_HOME")) |raw|
        std.mem.span(raw)
    else if (std.c.getenv("HOME")) |raw| blk: {
        owned_data_home = try std.fmt.allocPrint(allocator, "{s}/.local/share", .{std.mem.span(raw)});
        break :blk owned_data_home.?;
    } else null;

    if (data_home) |root| {
        for (candidates) |name| {
            const candidate = try std.mem.concatWithSentinel(
                allocator,
                u8,
                &.{ root, "/nitro/languages/bin/", name },
                0,
            );
            if (std.c.access(candidate, 1) == 0) return candidate;
            allocator.free(candidate);
        }
    }

    const raw_path = std.c.getenv("PATH") orelse return error.InterpreterNotFound;
    var directories = std.mem.splitScalar(u8, std.mem.span(raw_path), ':');
    while (directories.next()) |directory| {
        if (directory.len == 0) continue;
        for (candidates) |name| {
            const candidate = try std.mem.concatWithSentinel(
                allocator,
                u8,
                &.{ directory, "/", name },
                0,
            );
            if (std.c.access(candidate, 1) == 0) return candidate;
            allocator.free(candidate);
        }
    }
    return error.InterpreterNotFound;
}
