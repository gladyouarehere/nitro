//! Global reverse-surface preferences. The RE project menu has no directory
//! session, so its font scale is stored once under `~/.config/nitro/re`.
const std = @import("std");
const projects = @import("projects.zig");

pub const version: u32 = 1;
pub const max_bytes: usize = 16 * 1024;

pub const Preferences = struct {
    version: u32 = version,
    font_scale: f32 = 1,
    /// Zero keeps the pane's automatic size.
    sidebar_width: f32 = 0,
    decomp_right_width: f32 = 0,
    decomp_bottom_height: f32 = 0,
};

fn validScale(scale: f32) bool {
    return std.math.isFinite(scale) and scale > 0 and scale <= 1024;
}

fn validExtent(extent: f32) bool {
    return std.math.isFinite(extent) and extent >= 0 and extent <= 100_000;
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Preferences {
    if (bytes.len > max_bytes) return error.PreferencesTooLarge;
    const parsed = try std.json.parseFromSlice(Preferences, allocator, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    if (parsed.value.version != version) return error.UnsupportedPreferencesVersion;
    if (!validScale(parsed.value.font_scale) or
        !validExtent(parsed.value.sidebar_width) or
        !validExtent(parsed.value.decomp_right_width) or
        !validExtent(parsed.value.decomp_bottom_height))
        return error.InvalidPreferences;
    return parsed.value;
}

pub fn defaultPath(allocator: std.mem.Allocator) ![]u8 {
    const root = try projects.configRoot(allocator);
    defer allocator.free(root);
    return std.fs.path.join(allocator, &.{ root, "ui.json" });
}

pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Preferences {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer allocator.free(bytes);
    return decode(allocator, bytes);
}

/// Temporary file plus same-directory rename: a crash never leaves a torn
/// preferences file behind.
pub fn save(allocator: std.mem.Allocator, io: std.Io, path: []const u8, preferences: Preferences) !void {
    if (!validScale(preferences.font_scale) or
        !validExtent(preferences.sidebar_width) or
        !validExtent(preferences.decomp_right_width) or
        !validExtent(preferences.decomp_bottom_height))
        return error.InvalidPreferences;
    const bytes = try std.json.Stringify.valueAlloc(allocator, preferences, .{ .whitespace = .indent_2 });
    defer allocator.free(bytes);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    var nonce: [8]u8 = undefined;
    try io.randomSecure(&nonce);
    const temporary = try std.fmt.allocPrint(allocator, "{s}.tmp-{s}", .{ path, std.fmt.bytesToHex(nonce, .lower) });
    defer allocator.free(temporary);
    defer cwd.deleteFile(io, temporary) catch {};
    var file = try cwd.createFile(io, temporary, .{ .exclusive = true });
    var open = true;
    defer if (open) file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    file.close(io);
    open = false;
    try cwd.rename(temporary, cwd, path, io);
}

const testing = std.testing;
const support = @import("test_support.zig");

test "preferences round-trip through an atomic global file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &dir_buffer);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/re/ui.json", .{dir_buffer[0..len]});
    defer testing.allocator.free(path);

    try testing.expectEqual(@as(f32, 1), (try load(testing.allocator, testing.io, path)).font_scale);
    try save(testing.allocator, testing.io, path, .{
        .font_scale = 1.5,
        .sidebar_width = 420,
        .decomp_right_width = 540,
    });
    const saved = try load(testing.allocator, testing.io, path);
    try testing.expectEqual(@as(f32, 1.5), saved.font_scale);
    try testing.expectEqual(@as(f32, 420), saved.sidebar_width);
    try testing.expectEqual(@as(f32, 540), saved.decomp_right_width);
    try testing.expectEqual(@as(f32, 0), saved.decomp_bottom_height);
}

test "invalid and future preferences are rejected" {
    try testing.expectError(error.UnsupportedPreferencesVersion, decode(testing.allocator, "{\"version\":2}"));
    try testing.expectError(error.InvalidPreferences, decode(testing.allocator, "{\"font_scale\":0}"));
    try testing.expectError(error.InvalidPreferences, decode(testing.allocator, "{\"font_scale\":-1}"));
    try testing.expectError(error.InvalidPreferences, decode(testing.allocator, "{\"sidebar_width\":-4}"));
    try testing.expectError(error.InvalidPreferences, decode(testing.allocator, "{\"decomp_bottom_height\":1e9}"));
    var oversized: [max_bytes + 1]u8 = @splat(' ');
    try testing.expectError(error.PreferencesTooLarge, decode(testing.allocator, &oversized));
}

test "default path lives under the RE config root" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &dir_buffer);
    support.setEnv("NITRO_RE_CONFIG", dir_buffer[0..len]);
    defer support.unsetEnv("NITRO_RE_CONFIG");
    const path = try defaultPath(testing.allocator);
    defer testing.allocator.free(path);
    try testing.expect(std.mem.endsWith(u8, path, "/ui.json"));
    try testing.expect(std.mem.startsWith(u8, path, dir_buffer[0..len]));
}
