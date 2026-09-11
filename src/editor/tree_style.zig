//! Small, bounded primitives for the file sidebar. Uses the existing solid
//! batch; no textures, persistent allocations, or additional GPU pipelines.
const std = @import("std");
const ui = @import("../ui/batcher.zig");

pub const background: [4]u8 = .{ 23, 27, 35, 255 };
pub const surface: [4]u8 = .{ 32, 38, 49, 255 };
pub const border: [4]u8 = .{ 44, 52, 65, 255 };
pub const muted: [4]u8 = .{ 135, 148, 166, 255 };
pub const accent: [4]u8 = .{ 143, 180, 246, 255 };
pub const selected: [4]u8 = .{ 43, 58, 81, 255 };
pub const hover: [4]u8 = .{ 34, 42, 55, 255 };

pub const header_rows = 4;

pub fn rowHeight(font_px: u32) f32 {
    return @round(@as(f32, @floatFromInt(font_px)) * 1.4) + 8;
}

pub fn iconScale(font_px: f32) f32 {
    return font_px / 16;
}

pub fn indent(depth: usize, scale: f32) f32 {
    return 16 + @as(f32, @floatFromInt(depth -| 1)) * 22 * scale;
}

/// Six pairs of edge strips approximate a small rounded corner. All strips
/// are disjoint, so translucent colors never accumulate at the corners.
pub fn rounded(batch: *ui.Batcher, rect: ui.Rect, color: [4]u8) void {
    if (rect.w <= 0 or rect.h <= 0) return;
    const radius = @min(@as(f32, 6), @min(rect.w, rect.h) * 0.5);
    const step = radius / 6;
    for (0..6) |i| {
        const y = @as(f32, @floatFromInt(i)) * step;
        const dy = radius - y - step * 0.5;
        const inset = radius - @sqrt(radius * radius - dy * dy);
        batch.quad(.{ .x = rect.x + inset, .y = rect.y + y, .w = rect.w - 2 * inset, .h = step }, color);
        batch.quad(.{ .x = rect.x + inset, .y = rect.y + rect.h - y - step, .w = rect.w - 2 * inset, .h = step }, color);
    }
    batch.quad(.{ .x = rect.x, .y = rect.y + radius, .w = rect.w, .h = rect.h - 2 * radius }, color);
}

const Icon = struct {
    batch: *ui.Batcher,
    x: f32,
    y: f32,
    scale: f32,
    fn rect(self: Icon, r: ui.Rect) ui.Rect {
        return .{ .x = self.x + r.x * self.scale, .y = self.y + r.y * self.scale, .w = r.w * self.scale, .h = r.h * self.scale };
    }
    fn quad(self: Icon, r: ui.Rect, color: [4]u8) void {
        self.batch.quad(self.rect(r), color);
    }
    fn rounded(self: Icon, r: ui.Rect, color: [4]u8) void {
        roundedRect(self.batch, self.rect(r), color);
    }
};
const roundedRect = rounded;

pub fn folder(batch: *ui.Batcher, origin_x: f32, origin_y: f32, scale: f32, color: [4]u8) void {
    const icon = Icon{ .batch = batch, .x = origin_x, .y = origin_y, .scale = scale };
    const x: f32 = 0;
    const y: f32 = 0;
    icon.quad(.{ .x = x + 1, .y = y - 7, .w = 7, .h = 3 }, color);
    icon.rounded(.{ .x = x, .y = y - 5, .w = 17, .h = 12 }, color);
    icon.quad(.{ .x = x + 3, .y = y - 2, .w = 11, .h = 1 }, background);
}

pub fn page(batch: *ui.Batcher, origin_x: f32, origin_y: f32, scale: f32, color: [4]u8) void {
    const icon = Icon{ .batch = batch, .x = origin_x, .y = origin_y, .scale = scale };
    const x: f32 = 0;
    const y: f32 = 0;
    icon.quad(.{ .x = x + 2, .y = y - 8, .w = 10, .h = 1.5 }, color);
    icon.quad(.{ .x = x + 2, .y = y - 8, .w = 1.5, .h = 16 }, color);
    icon.quad(.{ .x = x + 2, .y = y + 6.5, .w = 13, .h = 1.5 }, color);
    icon.quad(.{ .x = x + 13.5, .y = y - 4, .w = 1.5, .h = 12 }, color);
    icon.quad(.{ .x = x + 10, .y = y - 8, .w = 1.5, .h = 5 }, color);
    icon.quad(.{ .x = x + 10, .y = y - 4.5, .w = 5, .h = 1.5 }, color);
    icon.quad(.{ .x = x + 5, .y = y + 1, .w = 6, .h = 1 }, color);
}

pub fn plus(batch: *ui.Batcher, origin_x: f32, origin_y: f32, scale: f32, color: [4]u8) void {
    const icon = Icon{ .batch = batch, .x = origin_x, .y = origin_y, .scale = scale };
    const x: f32 = 0;
    const y: f32 = 0;
    icon.quad(.{ .x = x - 3, .y = y - 0.75, .w = 7, .h = 1.5 }, color);
    icon.quad(.{ .x = x - 0.25, .y = y - 3.5, .w = 1.5, .h = 7 }, color);
}

pub fn chevron(batch: *ui.Batcher, origin_x: f32, origin_y: f32, scale: f32, expanded: bool, color: [4]u8) void {
    const icon = Icon{ .batch = batch, .x = origin_x, .y = origin_y, .scale = scale };
    const x: f32 = 0;
    const y: f32 = 0;
    for (0..4) |i| {
        const d: f32 = @floatFromInt(i);
        if (expanded) {
            icon.quad(.{ .x = x + d, .y = y - 2 + d, .w = 1.5, .h = 1.5 }, color);
            icon.quad(.{ .x = x + 6 - d, .y = y - 2 + d, .w = 1.5, .h = 1.5 }, color);
        } else {
            icon.quad(.{ .x = x + d, .y = y - 3 + d, .w = 1.5, .h = 1.5 }, color);
            icon.quad(.{ .x = x + d, .y = y + 3 - d, .w = 1.5, .h = 1.5 }, color);
        }
    }
}

pub fn fileColor(name: []const u8) [4]u8 {
    const ext = std.fs.path.extension(name);
    if (std.mem.eql(u8, ext, ".zig") or std.mem.eql(u8, ext, ".rs")) return .{ 218, 169, 116, 255 };
    if (std.mem.eql(u8, ext, ".py")) return .{ 218, 199, 133, 255 };
    if (std.mem.eql(u8, ext, ".md") or std.mem.eql(u8, ext, ".txt")) return .{ 144, 178, 182, 255 };
    if (std.mem.eql(u8, ext, ".json") or std.mem.eql(u8, ext, ".toml") or std.mem.eql(u8, ext, ".lua")) return .{ 177, 156, 208, 255 };
    return muted;
}
