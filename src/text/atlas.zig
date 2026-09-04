//! Glyph atlas: single-channel (R8) coverage, shelf-packed, baked on demand
//! with vendored stb_truetype (see vendor/VENDOR.md; implementation compiled
//! in stb_impl.c — this file cImports the header WITHOUT the implementation
//! define).
//!
//! Glyph cache is keyed by (codepoint, subpixel bucket) from day 1
//! (GOAL.md risk #3): sprites are baked at 4 subpixel offsets per pixel so
//! glyph motion lands on crisp atlas samples instead of blurring.

const std = @import("std");
const stb = @cImport(@cInclude("stb_truetype.h"));

pub const Sprite = struct { x: u16, y: u16, w: u16, h: u16 };

pub const Glyph = struct {
    codepoint: u21,
    sprite: Sprite,
    bearing_x: f32,
    bearing_y: f32, // pixels; draw top-left at (pen_x + bearing_x, baseline_y - bearing_y); screen y-down
    advance: f32, // horizontal advance in pixels
};

/// Atlas starts at this size and grows in height steps of `grow_step` up to
/// `max_height` (error.OutOfSpace beyond).
const initial_width: u32 = 1024;
const initial_height: u32 = 256;
const grow_step: u32 = 256;
const max_height: u32 = 2048;
/// 1px empty border around every sprite; keeps linear sampling from bleeding
/// neighbours into glyph edges and the disjointness invariant trivially local.
const pad: u32 = 1;

const CacheKey = struct { codepoint: u21, bucket: u2 };

pub const Atlas = struct {
    allocator: std.mem.Allocator,
    /// Borrowed; must outlive the Atlas (stbtt keeps no copy).
    font_bytes: []const u8,
    info: stb.stbtt_fontinfo,
    scale: f32,

    /// One contiguous buffer, row-major R8, rows top-to-bottom,
    /// row stride == width. Grown by realloc (contents preserved, new tail
    /// zeroed).
    pix: []u8,
    atlas_w: u32,
    atlas_h: u32,
    shelf_x: u32 = 0,
    shelf_y: u32 = 0,
    shelf_h: u32 = 0,
    cache: std.AutoHashMap(CacheKey, Glyph),

    /// font_bytes must outlive the Atlas (stbtt keeps no copy).
    pub fn init(allocator: std.mem.Allocator, font_bytes: []const u8, pixel_height: u32) !Atlas {
        if (pixel_height == 0) return error.InvalidFont;
        if (stb.stbtt_GetFontOffsetForIndex(font_bytes.ptr, 0) < 0) return error.InvalidFont;
        var info: stb.stbtt_fontinfo = undefined;
        if (stb.stbtt_InitFont(&info, font_bytes.ptr, 0) == 0) return error.InvalidFont;

        const pix = try allocator.alloc(u8, initial_width * initial_height);
        errdefer allocator.free(pix);
        @memset(pix, 0);

        return .{
            .allocator = allocator,
            .font_bytes = font_bytes,
            .info = info,
            .scale = stb.stbtt_ScaleForPixelHeight(&info, @floatFromInt(pixel_height)),
            .pix = pix,
            .atlas_w = initial_width,
            .atlas_h = initial_height,
            .cache = std.AutoHashMap(CacheKey, Glyph).init(allocator),
        };
    }

    pub fn deinit(self: *Atlas) void {
        self.allocator.free(self.pix);
        self.cache.deinit();
        self.* = undefined;
    }

    /// Bake on demand. subpixel_x is quantized into 4 buckets per pixel
    /// (risk #3 glyph-cache key: codepoint + size + subpixel-bucket).
    pub fn glyph(self: *Atlas, codepoint: u21, subpixel_x: f32) !Glyph {
        const bucket = bucketFor(subpixel_x);
        const key: CacheKey = .{ .codepoint = codepoint, .bucket = bucket };
        if (self.cache.get(key)) |hit| return hit;
        const baked = try self.bake(codepoint, bucketOffset(bucket));
        try self.cache.put(key, baked);
        return baked;
    }

    /// Single-channel R8 coverage, row-major, rows top-to-bottom.
    pub fn pixels(self: *const Atlas) []const u8 {
        return self.pix;
    }

    pub fn width(self: *const Atlas) u32 {
        return self.atlas_w;
    }

    pub fn height(self: *const Atlas) u32 {
        return self.atlas_h;
    }

    /// Quantize frac(subpixel_x) into the 4 buckets {0, .25, .5, .75}.
    pub fn bucketFor(subpixel_x: f32) u2 {
        if (!std.math.isFinite(subpixel_x)) return 0;
        const frac = @mod(subpixel_x, 1.0); // non-negative even for negative input
        const idx: u32 = @intFromFloat(@floor(frac * 4.0));
        return @intCast(@min(idx, 3));
    }

    pub fn bucketOffset(bucket: u2) f32 {
        return @as(f32, @floatFromInt(bucket)) * 0.25;
    }

    fn bake(self: *Atlas, codepoint: u21, shift_x: f32) !Glyph {
        var x0: c_int = undefined;
        var y0: c_int = undefined;
        var x1: c_int = undefined;
        var y1: c_int = undefined;
        stb.stbtt_GetCodepointBitmapBoxSubpixel(
            &self.info,
            @intCast(codepoint),
            self.scale,
            self.scale,
            shift_x,
            0,
            &x0,
            &y0,
            &x1,
            &y1,
        );
        const w: u32 = @intCast(x1 - x0);
        const h: u32 = @intCast(y1 - y0);
        const sprite = try self.allocate(w, h);
        if (w > 0 and h > 0) {
            stb.stbtt_MakeCodepointBitmapSubpixel(
                &self.info,
                self.pix[@as(usize, sprite.y) * self.atlas_w + sprite.x ..].ptr,
                @intCast(w),
                @intCast(h),
                @intCast(self.atlas_w),
                self.scale,
                self.scale,
                shift_x,
                0,
                @intCast(codepoint),
            );
        }
        var advance: c_int = undefined;
        var lsb: c_int = undefined;
        stb.stbtt_GetCodepointHMetrics(&self.info, @intCast(codepoint), &advance, &lsb);
        return .{
            .codepoint = codepoint,
            .sprite = sprite,
            // Screen y-down: box.y0 is negative above the baseline, so
            // bearing_y = -y0 places the top edge above the baseline.
            .bearing_x = @floatFromInt(x0),
            .bearing_y = @floatFromInt(-y0),
            .advance = @as(f32, @floatFromInt(advance)) * self.scale,
        };
    }

    /// Shelf packer: rects are laid left-to-right in shelves; a rect that
    /// does not fit the current shelf row opens a new shelf below. Every
    /// rect occupies (w + pad, h + pad) so sprites never touch.
    fn allocate(self: *Atlas, w: u32, h: u32) !Sprite {
        if (w == 0 or h == 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 }; // blank glyph (e.g. space)
        if (w + pad > self.atlas_w) return error.OutOfSpace; // wider than any shelf row
        if (self.shelf_x + w + pad > self.atlas_w) {
            self.shelf_x = 0;
            self.shelf_y += self.shelf_h; // next shelf starts below the finished one
            self.shelf_h = 0;
        }
        if (self.shelf_y + h + pad > self.atlas_h) try self.grow(h);
        const sprite: Sprite = .{
            .x = @intCast(self.shelf_x),
            .y = @intCast(self.shelf_y),
            .w = @intCast(w),
            .h = @intCast(h),
        };
        self.shelf_x += w + pad;
        self.shelf_h = @max(self.shelf_h, h + pad);
        return sprite;
    }

    fn grow(self: *Atlas, needed_h: u32) !void {
        var new_h = self.atlas_h;
        while (self.shelf_y + needed_h + pad > new_h) {
            new_h += grow_step;
            if (new_h > max_height) return error.OutOfSpace;
        }
        const old = self.pix;
        self.pix = try self.allocator.realloc(old, self.atlas_w * new_h);
        @memset(self.pix[old.len..], 0);
        self.atlas_h = new_h;
    }
};

test "bucketFor quantizes frac into 4 buckets" {
    try std.testing.expectEqual(@as(u2, 0), Atlas.bucketFor(0.0));
    try std.testing.expectEqual(@as(u2, 3), Atlas.bucketFor(-0.1)); // @mod(-0.1, 1) = 0.9
    try std.testing.expectEqual(@as(u2, 1), Atlas.bucketFor(0.25));
    try std.testing.expectEqual(@as(u2, 1), Atlas.bucketFor(0.26));
    try std.testing.expectEqual(@as(u2, 2), Atlas.bucketFor(0.5));
    try std.testing.expectEqual(@as(u2, 3), Atlas.bucketFor(0.75));
    try std.testing.expectEqual(@as(u2, 3), Atlas.bucketFor(0.999999));
    try std.testing.expectEqual(@as(u2, 0), Atlas.bucketFor(3.0)); // frac = 0
    try std.testing.expectEqual(@as(u2, 0), Atlas.bucketFor(std.math.nan(f32)));
    try std.testing.expectEqual(@as(f32, 0.5), Atlas.bucketOffset(2));
}

/// Machine-specific test fixture: the system DejaVuSans.ttf. Tests skip
/// (error.SkipZigTest) on machines that do not ship it.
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
        error.FileNotFound => error.SkipZigTest,
        else => err,
    };
}

test "glyph bakes with positive advance and real coverage" {
    const font = try loadTestFont(std.testing.allocator);
    defer std.testing.allocator.free(font);

    var atlas = try Atlas.init(std.testing.allocator, font, 32);
    defer atlas.deinit();

    const g = try atlas.glyph('A', 0.0);
    try std.testing.expect(g.advance > 0);
    try std.testing.expect(g.sprite.w > 0);
    try std.testing.expect(g.sprite.h > 0);
    // sprite inside atlas bounds and not empty of coverage
    try std.testing.expect(@as(u32, g.sprite.x) + g.sprite.w <= atlas.width());
    try std.testing.expect(@as(u32, g.sprite.y) + g.sprite.h <= atlas.height());
    var any = false;
    var y: u32 = g.sprite.y;
    while (y < g.sprite.y + g.sprite.h) : (y += 1) {
        var x: u32 = g.sprite.x;
        while (x < g.sprite.x + g.sprite.w) : (x += 1) {
            if (atlas.pixels()[y * atlas.width() + x] > 0) {
                any = true;
            }
        }
    }
    try std.testing.expect(any);
}

test "cache hit returns identical glyph" {
    const font = try loadTestFont(std.testing.allocator);
    defer std.testing.allocator.free(font);

    var atlas = try Atlas.init(std.testing.allocator, font, 32);
    defer atlas.deinit();

    const a = try atlas.glyph('B', 0.0);
    const b = try atlas.glyph('B', 0.0);
    try std.testing.expect(std.meta.eql(a, b));
}

test "subpixel buckets produce distinct sprites for a curved glyph" {
    const font = try loadTestFont(std.testing.allocator);
    defer std.testing.allocator.free(font);

    var atlas = try Atlas.init(std.testing.allocator, font, 32);
    defer atlas.deinit();

    const left = try atlas.glyph('O', 0.0);
    const mid = try atlas.glyph('O', 0.5);
    try std.testing.expect(!std.meta.eql(left.sprite, mid.sprite));
}

test "atlas grows and every baked sprite is disjoint" {
    const font = try loadTestFont(std.testing.allocator);
    defer std.testing.allocator.free(font);

    var atlas = try Atlas.init(std.testing.allocator, font, 64);
    defer atlas.deinit();

    var glyphs = std.ArrayList(Glyph).empty;
    defer glyphs.deinit(std.testing.allocator);

    // >= 200 distinct codepoints across latin/greek/cyrillic plus a few CJK
    // (CJK falls back to .notdef in DejaVu — still bakes a distinct slot).
    var cp: u21 = 0x20;
    const last: u21 = 0x100 + 220;
    while (cp < last) : (cp += 1) {
        const g = try atlas.glyph(cp, 0.0);
        try glyphs.append(std.testing.allocator, g);
    }
    try glyphs.append(std.testing.allocator, try atlas.glyph(0x4E00, 0.0));
    try glyphs.append(std.testing.allocator, try atlas.glyph(0x4E2D, 0.0));

    try std.testing.expect(atlas.height() > initial_height);

    // pairwise disjoint (all-or-nothing is cheap enough at this scale)
    for (glyphs.items, 0..) |a, i| {
        for (glyphs.items[i + 1 ..]) |b| {
            if (a.sprite.w == 0 or b.sprite.w == 0) continue;
            const x_overlap = @as(u32, a.sprite.x) < @as(u32, b.sprite.x) + b.sprite.w and
                @as(u32, b.sprite.x) < @as(u32, a.sprite.x) + a.sprite.w;
            const y_overlap = @as(u32, a.sprite.y) < @as(u32, b.sprite.y) + b.sprite.h and
                @as(u32, b.sprite.y) < @as(u32, a.sprite.y) + a.sprite.h;
            try std.testing.expect(!(x_overlap and y_overlap));
        }
    }
}
