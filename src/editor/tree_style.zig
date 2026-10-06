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
pub const toolbar_surface: [4]u8 = .{ 30, 37, 48, 255 };
pub const toolbar_hover: [4]u8 = .{ 48, 61, 82, 255 };
pub const toolbar_shadow: [4]u8 = .{ 11, 14, 20, 255 };
pub const toolbar_disabled: [4]u8 = .{ 70, 78, 91, 255 };
pub const connection_surface: [4]u8 = .{ 36, 46, 63, 255 };
pub const connection_hover: [4]u8 = .{ 50, 67, 91, 255 };
pub const connection_active: [4]u8 = .{ 48, 68, 99, 255 };
pub const connection_selected: [4]u8 = .{ 60, 84, 122, 255 };
pub const connection_border: [4]u8 = .{ 105, 139, 190, 255 };
pub const focus_border: [4]u8 = .{ 103, 145, 207, 255 };
pub const docker_accent: [4]u8 = .{ 103, 181, 224, 255 };
pub const create_accent: [4]u8 = .{ 153, 230, 173, 255 };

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

pub fn outline(batch: *ui.Batcher, rect: ui.Rect, width: f32, color: [4]u8) void {
    if (rect.w <= 0 or rect.h <= 0 or width <= 0) return;
    batch.quad(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = width }, color);
    batch.quad(.{ .x = rect.x, .y = rect.y + rect.h - width, .w = rect.w, .h = width }, color);
    batch.quad(.{ .x = rect.x, .y = rect.y + width, .w = width, .h = rect.h - 2 * width }, color);
    batch.quad(.{ .x = rect.x + rect.w - width, .y = rect.y + width, .w = width, .h = rect.h - 2 * width }, color);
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

/// Quiet empty-state silhouette; the hollow body and dash distinguish it
/// from the filled folders in the tree and the clickable creation controls.
pub fn emptyFolder(batch: *ui.Batcher, center_x: f32, center_y: f32, scale: f32) void {
    const icon = Icon{ .batch = batch, .x = center_x, .y = center_y, .scale = scale };
    icon.rounded(.{ .x = -15, .y = -12, .w = 14, .h = 8 }, toolbar_disabled);
    icon.rounded(.{ .x = -18, .y = -7, .w = 36, .h = 26 }, toolbar_disabled);
    icon.rounded(.{ .x = -13, .y = -10, .w = 10, .h = 6 }, background);
    icon.rounded(.{ .x = -16, .y = -5, .w = 32, .h = 22 }, background);
    icon.rounded(.{ .x = -5, .y = 5, .w = 10, .h = 2 }, muted);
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
    icon.quad(.{ .x = x - 3.5, .y = y - 1, .w = 7, .h = 2 }, color);
    icon.quad(.{ .x = x - 1, .y = y - 3.5, .w = 2, .h = 7 }, color);
}

/// Raised button chrome shared by the SSH/Docker tiles and the compact
/// sidebar toolbar. The bottom shadow and inset highlight make the controls
/// read as clickable surfaces even when nothing is hovered.
pub fn raisedButton(batch: *ui.Batcher, rect: ui.Rect, fill: [4]u8, border_color: [4]u8) void {
    rounded(batch, .{ .x = rect.x, .y = rect.y + 2, .w = rect.w, .h = rect.h }, toolbar_shadow);
    rounded(batch, rect, border_color);
    rounded(batch, .{ .x = rect.x + 1.5, .y = rect.y + 1.5, .w = rect.w - 3, .h = rect.h - 3.5 }, fill);
    batch.quad(.{ .x = rect.x + 5, .y = rect.y + 2.5, .w = rect.w - 10, .h = 1 }, .{ 178, 201, 232, 80 });
}

/// The connection marks are deliberately wider than their visible body so a
/// caller can center an icon-and-label pair as one compact group.
pub fn connectionMarkWidth(scale: f32) f32 {
    return 24 * scale;
}

/// A small terminal is more legible as the SSH mark than a generic glyph.
/// It intentionally has the same footprint as the Docker whale below.
pub fn sshMark(batch: *ui.Batcher, x: f32, y: f32, scale: f32, color: [4]u8) void {
    const icon = Icon{ .batch = batch, .x = x, .y = y, .scale = scale };
    icon.rounded(.{ .x = -10, .y = -7, .w = 20, .h = 14 }, .{ 20, 27, 38, 255 });
    icon.quad(.{ .x = -6.5, .y = -3.5, .w = 4, .h = 1.5 }, color);
    icon.quad(.{ .x = -4, .y = -2, .w = 1.5, .h = 1.5 }, color);
    icon.quad(.{ .x = -6.5, .y = -0.5, .w = 4, .h = 1.5 }, color);
    icon.quad(.{ .x = 0.5, .y = 2, .w = 5, .h = 1.5 }, color);
}

/// A compact, owned rendering of Docker's container-carrying whale: stacked
/// containers, broad body, eye, and tail. Keeping it analytic avoids a logo
/// asset, texture upload, and a separate icon font.
pub fn dockerMark(batch: *ui.Batcher, x: f32, y: f32, scale: f32, color: [4]u8) void {
    const icon = Icon{ .batch = batch, .x = x, .y = y, .scale = scale };
    // Containers, in Docker's recognizable two-over-three stack.
    for (0..2) |i| {
        icon.rounded(.{ .x = -5.5 + @as(f32, @floatFromInt(i)) * 5, .y = -11, .w = 4, .h = 3.25 }, color);
    }
    for (0..3) |i| {
        icon.rounded(.{ .x = -8 + @as(f32, @floatFromInt(i)) * 5, .y = -7, .w = 4, .h = 3.25 }, color);
    }
    // Whale and its forked tail.
    icon.rounded(.{ .x = -10, .y = -2.5, .w = 20, .h = 9.5 }, color);
    icon.rounded(.{ .x = 7, .y = -4, .w = 5, .h = 8 }, color);
    icon.quad(.{ .x = -13, .y = -4.5, .w = 4, .h = 2.25 }, color);
    icon.quad(.{ .x = -15, .y = -6.75, .w = 3, .h = 2.25 }, color);
    icon.quad(.{ .x = -15, .y = -0.25, .w = 3, .h = 2.25 }, color);
    icon.rounded(.{ .x = 8.5, .y = -1.25, .w = 1.75, .h = 1.75 }, background);
}

/// Thick geometric navigation arrows stay clear at sidebar sizes where a
/// text-glyph arrow becomes too slight.
pub fn navArrow(batch: *ui.Batcher, x: f32, y: f32, scale: f32, forward: bool, color: [4]u8) void {
    const icon = Icon{ .batch = batch, .x = x, .y = y, .scale = scale };
    if (forward) {
        icon.rounded(.{ .x = -9, .y = -1.25, .w = 14, .h = 2.5 }, color);
        icon.quad(.{ .x = 3, .y = -6, .w = 2, .h = 2 }, color);
        icon.quad(.{ .x = 5, .y = -4, .w = 2, .h = 2 }, color);
        icon.quad(.{ .x = 7, .y = -2, .w = 2, .h = 4 }, color);
        icon.quad(.{ .x = 5, .y = 2, .w = 2, .h = 2 }, color);
        icon.quad(.{ .x = 3, .y = 4, .w = 2, .h = 2 }, color);
    } else {
        icon.rounded(.{ .x = -5, .y = -1.25, .w = 14, .h = 2.5 }, color);
        icon.quad(.{ .x = -5, .y = -6, .w = 2, .h = 2 }, color);
        icon.quad(.{ .x = -7, .y = -4, .w = 2, .h = 2 }, color);
        icon.quad(.{ .x = -9, .y = -2, .w = 2, .h = 4 }, color);
        icon.quad(.{ .x = -7, .y = 2, .w = 2, .h = 2 }, color);
        icon.quad(.{ .x = -5, .y = 4, .w = 2, .h = 2 }, color);
    }
}

/// File-type marks are compact vector badges rather than a dependency on an
/// icon font or bitmap theme. The familiar silhouettes make a mixed tree
/// scannable while retaining exact edges at any sidebar zoom.
pub fn fileIcon(batch: *ui.Batcher, name: []const u8, origin_x: f32, origin_y: f32, scale: f32) void {
    const ext = std.fs.path.extension(name);
    const icon = Icon{ .batch = batch, .x = origin_x, .y = origin_y, .scale = scale };
    if (std.mem.eql(u8, ext, ".py") or std.mem.eql(u8, ext, ".pyi")) {
        // Interlocking upper/lower forms echo Python's familiar two-part mark.
        icon.rounded(.{ .x = 1, .y = -8, .w = 10, .h = 8 }, .{ 221, 194, 91, 255 });
        icon.rounded(.{ .x = 6, .y = -1, .w = 10, .h = 8 }, .{ 92, 150, 211, 255 });
        icon.rounded(.{ .x = 7, .y = -5.5, .w = 1.5, .h = 1.5 }, background);
        icon.rounded(.{ .x = 8.5, .y = 3.5, .w = 1.5, .h = 1.5 }, background);
    } else if (std.mem.eql(u8, ext, ".zig")) {
        page(batch, origin_x, origin_y, scale, .{ 229, 136, 69, 255 });
        icon.quad(.{ .x = 5, .y = -4.5, .w = 6, .h = 1.75 }, background);
        icon.quad(.{ .x = 3, .y = -1, .w = 6, .h = 1.75 }, background);
        icon.quad(.{ .x = 6, .y = 2.5, .w = 6, .h = 1.75 }, background);
    } else if (std.mem.eql(u8, ext, ".rs")) {
        page(batch, origin_x, origin_y, scale, .{ 211, 145, 89, 255 });
        icon.rounded(.{ .x = 5, .y = -4, .w = 6, .h = 6 }, background);
        icon.rounded(.{ .x = 6.5, .y = -2.5, .w = 3, .h = 3 }, .{ 211, 145, 89, 255 });
    } else if (std.mem.eql(u8, ext, ".md") or std.mem.eql(u8, ext, ".txt")) {
        page(batch, origin_x, origin_y, scale, .{ 112, 172, 191, 255 });
        icon.quad(.{ .x = 5, .y = -4.5, .w = 1.5, .h = 7 }, background);
        icon.quad(.{ .x = 6.5, .y = -4.5, .w = 2, .h = 2 }, background);
        icon.quad(.{ .x = 10, .y = -4.5, .w = 2, .h = 2 }, background);
        icon.quad(.{ .x = 8.5, .y = -2.5, .w = 1.5, .h = 5 }, background);
    } else if (std.mem.eql(u8, ext, ".json") or std.mem.eql(u8, ext, ".toml") or std.mem.eql(u8, ext, ".yaml") or std.mem.eql(u8, ext, ".yml")) {
        page(batch, origin_x, origin_y, scale, .{ 198, 170, 101, 255 });
        // Small brace-pairs distinguish structured data from source code.
        icon.quad(.{ .x = 5, .y = -4.5, .w = 1.5, .h = 3 }, background);
        icon.quad(.{ .x = 6, .y = -4.5, .w = 1.5, .h = 1.5 }, background);
        icon.quad(.{ .x = 6, .y = 1, .w = 1.5, .h = 1.5 }, background);
        icon.quad(.{ .x = 11, .y = -4.5, .w = 1.5, .h = 3 }, background);
        icon.quad(.{ .x = 10, .y = -4.5, .w = 1.5, .h = 1.5 }, background);
        icon.quad(.{ .x = 10, .y = 1, .w = 1.5, .h = 1.5 }, background);
    } else if (std.mem.eql(u8, ext, ".c") or std.mem.eql(u8, ext, ".h") or std.mem.eql(u8, ext, ".cc") or std.mem.eql(u8, ext, ".cpp") or std.mem.eql(u8, ext, ".hpp") or std.mem.eql(u8, ext, ".js") or std.mem.eql(u8, ext, ".ts") or std.mem.eql(u8, ext, ".tsx") or std.mem.eql(u8, ext, ".jsx") or std.mem.eql(u8, ext, ".go")) {
        page(batch, origin_x, origin_y, scale, if (std.mem.eql(u8, ext, ".js") or std.mem.eql(u8, ext, ".ts") or std.mem.eql(u8, ext, ".tsx") or std.mem.eql(u8, ext, ".jsx")) .{ 220, 195, 92, 255 } else .{ 108, 166, 222, 255 });
        // Paired chevrons are the common code-file silhouette.
        icon.quad(.{ .x = 5, .y = -3.5, .w = 1.5, .h = 1.5 }, background);
        icon.quad(.{ .x = 6.5, .y = -2, .w = 1.5, .h = 1.5 }, background);
        icon.quad(.{ .x = 5, .y = -0.5, .w = 1.5, .h = 1.5 }, background);
        icon.quad(.{ .x = 10.5, .y = -3.5, .w = 1.5, .h = 1.5 }, background);
        icon.quad(.{ .x = 9, .y = -2, .w = 1.5, .h = 1.5 }, background);
        icon.quad(.{ .x = 10.5, .y = -0.5, .w = 1.5, .h = 1.5 }, background);
    } else {
        page(batch, origin_x, origin_y, scale, fileColor(name));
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
