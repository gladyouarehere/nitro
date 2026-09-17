//! text/outline — pre-extracted font outlines & analytic glyphs (Phase 5).
//!
//! Replaces raster atlas baking with direct analytic outline curves for
//! Slug-style GPU analytic evaluation. All glyph outlines and metrics are
//! extracted at `Font.init` time into flat, immutable GPU-uploadable curve
//! buffers; the frame path performs zero allocations and zero runtime rasterization.

const std = @import("std");
const stb = @cImport(@cInclude("stb_truetype.h"));

/// 48-byte GPU curve buffer primitive.
/// Coordinates are in normalized glyph bounding box [0, 1] with y-down.
/// - degree 1 (line): endpoints p0, p1
/// - degree 2 (quadratic bezier): p0, p1 (control), p2 (end)
/// - degree 3 (cubic bezier): p0, p1 (control 1), p2 (control 2), p3 (end)
pub const Curve = extern struct {
    p0: [2]f32,
    p1: [2]f32,
    p2: [2]f32,
    p3: [2]f32,
    degree: u32,
    pad: [3]u32 = .{ 0, 0, 0 },
};

comptime {
    if (@sizeOf(Curve) != 48) {
        @compileError("Curve must be exactly 48 bytes");
    }
}

pub const Glyph = struct {
    codepoint: u21,
    id: u32,
    curve_first: u32,
    curve_count: u32,
    bearing_x: f32, // exact unrounded pixels
    bearing_y: f32, // exact unrounded pixels; draw top-left at (pen_x + bearing_x, baseline_y - bearing_y); screen y-down
    advance: f32, // exact unrounded horizontal advance in pixels
    width: f32, // exact unrounded glyph bounding box width in pixels
    height: f32, // exact unrounded glyph bounding box height in pixels
};

/// Internal unscaled metrics in font design units.
const FontUnitGlyph = struct {
    id: u32,
    curve_first: u32,
    curve_count: u32,
    advance: f32,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
};

pub const Font = struct {
    /// Display columns per literal tab; language settings may override this.
    tab_columns: u8 = 4,
    allocator: std.mem.Allocator,
    info: stb.stbtt_fontinfo,
    scale: f32,
    num_glyphs: u32,

    /// Flat GPU-uploadable buffer of pre-extracted curves for all glyphs.
    curves: []const Curve,
    curve_base: u32 = 0,

    /// Indexed directly by glyph index (0 .. num_glyphs - 1).
    glyph_units: []const FontUnitGlyph,

    /// font_bytes must outlive Font (stbtt keeps no copy).
    pub fn init(allocator: std.mem.Allocator, font_bytes: []const u8, pixel_height: u32) !Font {
        if (pixel_height == 0) return error.InvalidFont;
        if (stb.stbtt_GetFontOffsetForIndex(font_bytes.ptr, 0) < 0) return error.InvalidFont;
        var info: stb.stbtt_fontinfo = undefined;
        if (stb.stbtt_InitFont(&info, font_bytes.ptr, 0) == 0) return error.InvalidFont;

        const num_glyphs: u32 = if (info.numGlyphs > 0) @intCast(info.numGlyphs) else 0;
        if (num_glyphs == 0) return error.InvalidFont;

        const scale = stb.stbtt_ScaleForMappingEmToPixels(&info, @floatFromInt(pixel_height));

        var curves_list = std.ArrayList(Curve).empty;
        errdefer curves_list.deinit(allocator);

        const glyph_units = try allocator.alloc(FontUnitGlyph, num_glyphs);
        errdefer allocator.free(glyph_units);

        // Pre-extract ALL glyph outlines and metrics (including glyph 0: .notdef).
        var g: u32 = 0;
        while (g < num_glyphs) : (g += 1) {
            var adv: c_int = 0;
            var lsb: c_int = 0;
            stb.stbtt_GetGlyphHMetrics(&info, @intCast(g), &adv, &lsb);

            var bx0: c_int = 0;
            var by0: c_int = 0;
            var bx1: c_int = 0;
            var by1: c_int = 0;
            _ = stb.stbtt_GetGlyphBox(&info, @intCast(g), &bx0, &by0, &bx1, &by1);

            const fx0: f32 = @floatFromInt(bx0);
            const fy0: f32 = @floatFromInt(by0);
            const fx1: f32 = @floatFromInt(bx1);
            const fy1: f32 = @floatFromInt(by1);

            const bw = fx1 - fx0;
            const bh = fy1 - fy0;

            const curve_first: u32 = @intCast(curves_list.items.len);

            var stb_verts: [*c]stb.stbtt_vertex = null;
            const num_verts = stb.stbtt_GetGlyphShape(&info, @intCast(g), &stb_verts);
            defer if (num_verts > 0 and stb_verts != null) stb.stbtt_FreeShape(&info, stb_verts);

            // If stbtt_GetGlyphShape fails to allocate memory (returns 0 with null pointer)
            // for a glyph that is not empty, report OutOfMemory rather than silently discarding.
            if (num_verts == 0 and stb_verts == null and stb.stbtt_IsGlyphEmpty(&info, @intCast(g)) == 0) {
                return error.OutOfMemory;
            }

            if (num_verts > 0 and stb_verts != null and bw > 0.001 and bh > 0.001) {
                var cur_x: f32 = 0;
                var cur_y: f32 = 0;

                const inv_w = 1.0 / bw;
                const inv_h = 1.0 / bh;

                var v_idx: usize = 0;
                while (v_idx < @as(usize, @intCast(num_verts))) : (v_idx += 1) {
                    const v = stb_verts[v_idx];
                    const vx: f32 = @floatFromInt(v.x);
                    const vy: f32 = @floatFromInt(v.y);

                    switch (v.type) {
                        stb.STBTT_vmove => {
                            cur_x = vx;
                            cur_y = vy;
                        },
                        stb.STBTT_vline => {
                            // Map unscaled (vx, vy) with y-up to normalized bbox [0, 1] with y-down.
                            // x_norm = (x - x0) / bw
                            // y_norm = (y1 - y) / bh
                            const p0: [2]f32 = .{ (cur_x - fx0) * inv_w, (fy1 - cur_y) * inv_h };
                            const p1: [2]f32 = .{ (vx - fx0) * inv_w, (fy1 - vy) * inv_h };
                            try curves_list.append(allocator, .{
                                .p0 = p0,
                                .p1 = p1,
                                .p2 = .{ 0, 0 },
                                .p3 = .{ 0, 0 },
                                .degree = 1,
                            });
                            cur_x = vx;
                            cur_y = vy;
                        },
                        stb.STBTT_vcurve => {
                            const cx: f32 = @floatFromInt(v.cx);
                            const cy: f32 = @floatFromInt(v.cy);
                            const p0: [2]f32 = .{ (cur_x - fx0) * inv_w, (fy1 - cur_y) * inv_h };
                            const p1: [2]f32 = .{ (cx - fx0) * inv_w, (fy1 - cy) * inv_h };
                            const p2: [2]f32 = .{ (vx - fx0) * inv_w, (fy1 - vy) * inv_h };
                            try curves_list.append(allocator, .{
                                .p0 = p0,
                                .p1 = p1,
                                .p2 = p2,
                                .p3 = .{ 0, 0 },
                                .degree = 2,
                            });
                            cur_x = vx;
                            cur_y = vy;
                        },
                        stb.STBTT_vcubic => {
                            const cx: f32 = @floatFromInt(v.cx);
                            const cy: f32 = @floatFromInt(v.cy);
                            const cx1: f32 = @floatFromInt(v.cx1);
                            const cy1: f32 = @floatFromInt(v.cy1);
                            const p0: [2]f32 = .{ (cur_x - fx0) * inv_w, (fy1 - cur_y) * inv_h };
                            const p1: [2]f32 = .{ (cx - fx0) * inv_w, (fy1 - cy) * inv_h };
                            const p2: [2]f32 = .{ (cx1 - fx0) * inv_w, (fy1 - cy1) * inv_h };
                            const p3: [2]f32 = .{ (vx - fx0) * inv_w, (fy1 - vy) * inv_h };
                            try curves_list.append(allocator, .{
                                .p0 = p0,
                                .p1 = p1,
                                .p2 = p2,
                                .p3 = p3,
                                .degree = 3,
                            });
                            cur_x = vx;
                            cur_y = vy;
                        },
                        else => {},
                    }
                }
            }

            const curve_count: u32 = @intCast(curves_list.items.len - curve_first);
            glyph_units[g] = .{
                .id = g,
                .curve_first = curve_first,
                .curve_count = curve_count,
                .advance = @floatFromInt(adv),
                .x0 = fx0,
                .y0 = fy0,
                .x1 = fx1,
                .y1 = fy1,
            };
        }

        return .{
            .allocator = allocator,
            .info = info,
            .scale = scale,
            .num_glyphs = num_glyphs,
            .curves = try curves_list.toOwnedSlice(allocator),
            .glyph_units = glyph_units,
        };
    }

    /// Precomputed synthetic oblique outlines, sharing no mutable arrays.
    /// Shear is baked once; frame glyph lookup uses ordinary analytic jobs.
    pub fn italicVariant(self: *const Font, allocator: std.mem.Allocator) !Font {
        var variant = self.*;
        variant.allocator = allocator;
        const curves = try allocator.dupe(Curve, self.curves);
        errdefer allocator.free(curves);
        const units = try allocator.dupe(FontUnitGlyph, self.glyph_units);
        variant.curves = curves;
        variant.glyph_units = units;
        variant.curve_base = @intCast(self.curves.len);
        for (units) |*unit| {
            const width = unit.x1 - unit.x0;
            const extra = (unit.y1 - unit.y0) * 0.2;
            if (width <= 0) continue;
            const ratio = extra / width;
            for (curves[unit.curve_first..][0..unit.curve_count]) |*curve| {
                inline for (.{ "p0", "p1", "p2", "p3" }) |field| {
                    var point = &@field(curve, field);
                    point[0] = (point[0] + ratio * (1 - point[1])) / (1 + ratio);
                }
            }
            unit.x1 += extra;
        }
        return variant;
    }

    pub fn deinit(self: *Font) void {
        self.allocator.free(self.curves);
        self.allocator.free(self.glyph_units);
        self.* = undefined;
    }

    /// Recalculates scale only. Zero allocations, safe on frame path / zoom.
    ///
    /// `pixel_height` is the EM size, which is what every editor's "font
    /// size" means. stb's `ScaleForPixelHeight` maps ascent−descent instead:
    /// asking it for 20 renders JetBrains Mono at em 15.2px and DejaVu Sans
    /// at 17.2px — a quarter smaller than the number says, with proportionally
    /// thinner stems spread across more partially covered pixels. That was
    /// most of "the text looks blurry"; the renderer was faithfully drawing
    /// text nobody asked for the size of.
    pub fn setPixelHeight(self: *Font, pixel_height: f32) void {
        if (!std.math.isFinite(pixel_height) or pixel_height <= 0.0) return;
        self.scale = stb.stbtt_ScaleForMappingEmToPixels(&self.info, pixel_height);
    }

    /// Resolves codepoint to an exact scaled Glyph without floor/ceil rounding. Zero allocations.
    pub fn glyph(self: *const Font, codepoint: u21) !Glyph {
        const glyph_index_raw = stb.stbtt_FindGlyphIndex(&self.info, @intCast(codepoint));
        const glyph_index: u32 = if (glyph_index_raw >= 0 and @as(u32, @intCast(glyph_index_raw)) < self.num_glyphs)
            @intCast(glyph_index_raw)
        else
            0;

        const u = self.glyph_units[glyph_index];
        const bw = @max(0.0, u.x1 - u.x0);
        const bh = @max(0.0, u.y1 - u.y0);

        return .{
            .codepoint = codepoint,
            .id = glyph_index,
            .curve_first = self.curve_base + u.curve_first,
            .curve_count = u.curve_count,
            .bearing_x = u.x0 * self.scale,
            .bearing_y = u.y1 * self.scale,
            .advance = u.advance * self.scale,
            .width = bw * self.scale,
            .height = bh * self.scale,
        };
    }
};

/// Helper to convert a synthetic array of stbtt_vertex into normalized Curves for unit testing.
pub fn convertVerticesToCurves(
    allocator: std.mem.Allocator,
    stb_verts: []const stb.stbtt_vertex,
    bx0: f32,
    by0: f32,
    bx1: f32,
    by1: f32,
) ![]Curve {
    var curves = std.ArrayList(Curve).empty;
    errdefer curves.deinit(allocator);

    const bw = bx1 - bx0;
    const bh = by1 - by0;
    if (bw <= 0.001 or bh <= 0.001) return curves.toOwnedSlice(allocator);

    const inv_w = 1.0 / bw;
    const inv_h = 1.0 / bh;

    var cur_x: f32 = 0;
    var cur_y: f32 = 0;

    for (stb_verts) |v| {
        const vx: f32 = @floatFromInt(v.x);
        const vy: f32 = @floatFromInt(v.y);
        switch (v.type) {
            stb.STBTT_vmove => {
                cur_x = vx;
                cur_y = vy;
            },
            stb.STBTT_vline => {
                try curves.append(allocator, .{
                    .p0 = .{ (cur_x - bx0) * inv_w, (by1 - cur_y) * inv_h },
                    .p1 = .{ (vx - bx0) * inv_w, (by1 - vy) * inv_h },
                    .p2 = .{ 0, 0 },
                    .p3 = .{ 0, 0 },
                    .degree = 1,
                });
                cur_x = vx;
                cur_y = vy;
            },
            stb.STBTT_vcurve => {
                const cx: f32 = @floatFromInt(v.cx);
                const cy: f32 = @floatFromInt(v.cy);
                try curves.append(allocator, .{
                    .p0 = .{ (cur_x - bx0) * inv_w, (by1 - cur_y) * inv_h },
                    .p1 = .{ (cx - bx0) * inv_w, (by1 - cy) * inv_h },
                    .p2 = .{ (vx - bx0) * inv_w, (by1 - vy) * inv_h },
                    .p3 = .{ 0, 0 },
                    .degree = 2,
                });
                cur_x = vx;
                cur_y = vy;
            },
            stb.STBTT_vcubic => {
                const cx: f32 = @floatFromInt(v.cx);
                const cy: f32 = @floatFromInt(v.cy);
                const cx1: f32 = @floatFromInt(v.cx1);
                const cy1: f32 = @floatFromInt(v.cy1);
                try curves.append(allocator, .{
                    .p0 = .{ (cur_x - bx0) * inv_w, (by1 - cur_y) * inv_h },
                    .p1 = .{ (cx - bx0) * inv_w, (by1 - cy) * inv_h },
                    .p2 = .{ (cx1 - bx0) * inv_w, (by1 - cy1) * inv_h },
                    .p3 = .{ (vx - bx0) * inv_w, (by1 - vy) * inv_h },
                    .degree = 3,
                });
                cur_x = vx;
                cur_y = vy;
            },
            else => {},
        }
    }
    return curves.toOwnedSlice(allocator);
}

const testing = std.testing;

const test_font_path = "/usr/share/fonts/TTF/DejaVuSans.ttf";

fn loadTestFont(allocator: std.mem.Allocator) ![]u8 {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    return std.Io.Dir.cwd().readFileAlloc(
        threaded.io(),
        test_font_path,
        allocator,
        std.Io.Limit.limited(64 * 1024 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
}

test "Font setPixelHeight scales bbox, bearings and advance strictly linearly without rounding" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try Font.init(testing.allocator, font_bytes, 16);
    defer font.deinit();

    const g16 = try font.glyph('A');

    // Test a non-integer fractional zoom scale (e.g. 2.75x)
    const zoom_factor: f32 = 2.75;
    font.setPixelHeight(16.0 * zoom_factor);
    const g_zoomed = try font.glyph('A');

    try testing.expectApproxEqRel(g16.advance * zoom_factor, g_zoomed.advance, 1e-5);
    try testing.expectApproxEqRel(g16.bearing_x * zoom_factor, g_zoomed.bearing_x, 1e-5);
    try testing.expectApproxEqRel(g16.bearing_y * zoom_factor, g_zoomed.bearing_y, 1e-5);
    try testing.expectApproxEqRel(g16.width * zoom_factor, g_zoomed.width, 1e-5);
    try testing.expectApproxEqRel(g16.height * zoom_factor, g_zoomed.height, 1e-5);
}

test "Font exposes immutable in-range outline slices and allocation-free zoom" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try Font.init(testing.allocator, font_bytes, 20);
    defer font.deinit();
    const curves_ptr = font.curves.ptr;
    const curves_len = font.curves.len;

    const visible = try font.glyph('A');
    try testing.expect(visible.curve_count > 0);
    try testing.expect(@as(usize, visible.curve_first) + visible.curve_count <= font.curves.len);
    try testing.expect(visible.width > 0 and visible.height > 0 and visible.advance > 0);

    const blank = try font.glyph(' ');
    try testing.expectEqual(@as(u32, 0), blank.curve_count);
    try testing.expectEqual(@as(f32, 0), blank.width);
    try testing.expectEqual(@as(f32, 0), blank.height);
    try testing.expect(blank.advance > 0);

    font.setPixelHeight(73.125);
    try testing.expect(font.curves.ptr == curves_ptr);
    try testing.expectEqual(curves_len, font.curves.len);
    // Invalid dynamic scale requests are inert, not a way to poison layout.
    const scaled = try font.glyph('A');
    font.setPixelHeight(std.math.nan(f32));
    try testing.expectEqual(scaled.advance, (try font.glyph('A')).advance);
}

test "Font glyph extraction preserves closed contours and winding endpoints on glyphs with holes" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try Font.init(testing.allocator, font_bytes, 32);
    defer font.deinit();

    // 'O' in DejaVuSans has 2 distinct closed contours (outer outline + inner hole).
    const g_o = try font.glyph('O');
    try testing.expect(g_o.curve_count >= 8);

    const curves = font.curves[g_o.curve_first .. g_o.curve_first + g_o.curve_count];

    // Count closed loops: in a set of closed contours, each segment's end point
    // connects to the next segment's start point, and the last segment in a loop
    // connects back to the first segment's start point.
    var loops_found: usize = 0;
    var loop_start: [2]f32 = curves[0].p0;
    var i: usize = 0;
    while (i < curves.len) : (i += 1) {
        const c = curves[i];
        const end_pt = if (c.degree == 1) c.p1 else if (c.degree == 2) c.p2 else c.p3;

        // Check if this segment closes back to the loop start
        if (@abs(end_pt[0] - loop_start[0]) < 1e-4 and @abs(end_pt[1] - loop_start[1]) < 1e-4) {
            loops_found += 1;
            if (i + 1 < curves.len) {
                loop_start = curves[i + 1].p0;
            }
        } else if (i + 1 < curves.len) {
            // Contiguity invariant: next segment starts at current segment's end
            const next_c = curves[i + 1];
            try testing.expectApproxEqAbs(end_pt[0], next_c.p0[0], 1e-4);
            try testing.expectApproxEqAbs(end_pt[1], next_c.p0[1], 1e-4);
        }
    }

    // Both outer and inner hole contours must be completely closed.
    try testing.expectEqual(@as(usize, 2), loops_found);
}

test "synthetic stbtt_vertex conversion extracts degree 3 cubic bezier curves accurately" {
    // Construct a synthetic cubic curve: move(0, 0) -> cubic(cx=10, cy=20, cx1=30, cy1=40, x=50, y=50)
    const verts = [_]stb.stbtt_vertex{
        .{ .type = stb.STBTT_vmove, .x = 0, .y = 0, .cx = 0, .cy = 0, .cx1 = 0, .cy1 = 0, .padding = 0 },
        .{ .type = stb.STBTT_vcubic, .x = 50, .y = 50, .cx = 10, .cy = 20, .cx1 = 30, .cy1 = 40, .padding = 0 },
    };

    const curves = try convertVerticesToCurves(testing.allocator, &verts, 0, 0, 50, 50);
    defer testing.allocator.free(curves);

    try testing.expectEqual(@as(usize, 1), curves.len);
    const c = curves[0];
    try testing.expectEqual(@as(u32, 3), c.degree);

    // Bbox: [0, 50] x [0, 50]. y-down flip: y_norm = (50 - y) / 50.
    // Start (0, 0) -> (0.0, 1.0)
    try testing.expectApproxEqAbs(@as(f32, 0.0), c.p0[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1.0), c.p0[1], 1e-4);
    // Control 1 (10, 20) -> (0.2, 0.6)
    try testing.expectApproxEqAbs(@as(f32, 0.2), c.p1[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.6), c.p1[1], 1e-4);
    // Control 2 (30, 40) -> (0.6, 0.2)
    try testing.expectApproxEqAbs(@as(f32, 0.6), c.p2[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.2), c.p2[1], 1e-4);
    // End (50, 50) -> (1.0, 0.0)
    try testing.expectApproxEqAbs(@as(f32, 1.0), c.p3[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.0), c.p3[1], 1e-4);
}
