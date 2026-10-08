//! One bundled, licensed TTF for every Nitro surface and platform.
const std = @import("std");
pub const bytes = @import("bundled_font").bytes;
pub const read_limit: std.Io.Limit = .limited(64 * 1024 * 1024);

pub fn read(allocator: std.mem.Allocator, io: std.Io, configured: ?[]const u8) ![]u8 {
    const path = configured orelse return allocator.dupe(u8, bytes);
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, read_limit) catch |err| switch (err) {
        error.FileNotFound => error.FontNotFound,
        else => err,
    };
}
