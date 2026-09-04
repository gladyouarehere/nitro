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

/// Fixed backing extent. Keeping this stable makes `pixels()` safe to borrow
/// for deferred GPU uploads for the lifetime of the atlas.
const atlas_width: u32 = 1024;
const atlas_height: u32 = 2048;
/// 1px empty border around every sprite; keeps linear sampling from bleeding
/// neighbours into glyph edges and the disjointness invariant trivially local.
const pad: u32 = 1;

const CacheKey = struct { codepoint: u21, bucket: u2 };
/// Bounding rectangle of atlas pixels written since the last clear.
pub const DirtyRect = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
};

pub const Atlas = struct {
    allocator: std.mem.Allocator,
    /// Borrowed; must outlive the Atlas (stbtt keeps no copy).
    font_bytes: []const u8,
    info: stb.stbtt_fontinfo,
    scale: f32,

    /// One fixed-size contiguous buffer, row-major R8, rows top-to-bottom,
    /// row stride == atlas_width.
    pix: []u8,
    dirty: ?DirtyRect = null,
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

        const pix = try allocator.alloc(u8, atlas_width * atlas_height);
        errdefer allocator.free(pix);
        @memset(pix, 0);

        return .{
            .allocator = allocator,
            .font_bytes = font_bytes,
            .info = info,
            .scale = stb.stbtt_ScaleForPixelHeight(&info, @floatFromInt(pixel_height)),
            .pix = pix,
            .dirty = null,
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
    /// Bake printable ASCII in every subpixel bucket before the initial
    /// full-atlas upload.
    pub fn warmPrintableAscii(self: *Atlas) !void {
        const bucket_offsets = [_]f32{ 0.0, 0.25, 0.5, 0.75 };
        for (0x20..0x7f) |codepoint| {
            for (bucket_offsets) |offset| {
                _ = try self.glyph(@intCast(codepoint), offset);
            }
        }
    }

    /// Single-channel R8 coverage, row-major, rows top-to-bottom.
    pub fn pixels(self: *const Atlas) []const u8 {
        return self.pix;
    }

    pub fn width(_: *const Atlas) u32 {
        return atlas_width;
    }

    pub fn height(_: *const Atlas) u32 {
        return atlas_height;
    }

    /// Returns the union of nonblank sprites baked since `clearDirty`.
    pub fn dirtyRect(self: *const Atlas) ?DirtyRect {
        return self.dirty;
    }

    pub fn clearDirty(self: *Atlas) void {
        self.dirty = null;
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
                self.pix[@as(usize, sprite.y) * atlas_width + sprite.x ..].ptr,
                @intCast(w),
                @intCast(h),
                @intCast(atlas_width),
                self.scale,
                self.scale,
                shift_x,
                0,
                @intCast(codepoint),
            );
            self.markDirty(sprite);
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
        if (w > atlas_width - pad) return error.OutOfSpace; // wider than any shelf row
        if (self.shelf_x + w + pad > atlas_width) {
            self.shelf_x = 0;
            self.shelf_y += self.shelf_h; // next shelf starts below the finished one
            self.shelf_h = 0;
        }
        if (h > atlas_height - pad or self.shelf_y > atlas_height - pad - h) {
            return error.OutOfSpace;
        }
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

    fn markDirty(self: *Atlas, sprite: Sprite) void {
        const next: DirtyRect = .{
            .x = sprite.x,
            .y = sprite.y,
            .width = sprite.w,
            .height = sprite.h,
        };
        if (self.dirty) |current| {
            const x = @min(current.x, next.x);
            const y = @min(current.y, next.y);
            self.dirty = .{
                .x = x,
                .y = y,
                .width = @max(current.x + current.width, next.x + next.width) - x,
                .height = @max(current.y + current.height, next.y + next.height) - y,
            };
        } else {
            self.dirty = next;
        }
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
    try std.testing.expectEqual(@as(?DirtyRect, null), atlas.dirtyRect());

    const g = try atlas.glyph('A', 0.0);
    try std.testing.expect(g.advance > 0);
    try std.testing.expect(g.sprite.w > 0);
    try std.testing.expect(g.sprite.h > 0);
    // sprite inside atlas bounds and not empty of coverage
    try std.testing.expect(@as(u32, g.sprite.x) + g.sprite.w <= atlas.width());
    try std.testing.expect(@as(u32, g.sprite.y) + g.sprite.h <= atlas.height());
    try std.testing.expectEqual(DirtyRect{
        .x = g.sprite.x,
        .y = g.sprite.y,
        .width = g.sprite.w,
        .height = g.sprite.h,
    }, atlas.dirtyRect().?);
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

test "cache hits and blank glyphs leave a cleared atlas clean" {
    const font = try loadTestFont(std.testing.allocator);
    defer std.testing.allocator.free(font);

    var atlas = try Atlas.init(std.testing.allocator, font, 32);
    defer atlas.deinit();

    const baked = try atlas.glyph('B', 0.0);
    try std.testing.expect(atlas.dirtyRect() != null);
    atlas.clearDirty();

    const cached = try atlas.glyph('B', 0.0);
    try std.testing.expect(std.meta.eql(baked, cached));
    try std.testing.expectEqual(@as(?DirtyRect, null), atlas.dirtyRect());

    const blank = try atlas.glyph(' ', 0.0);
    try std.testing.expectEqual(@as(u16, 0), blank.sprite.w);
    try std.testing.expectEqual(@as(u16, 0), blank.sprite.h);
    try std.testing.expectEqual(@as(?DirtyRect, null), atlas.dirtyRect());
}

test "printable ASCII warmup caches every bucket and leaves Unicode lazy" {
    const font = try loadTestFont(std.testing.allocator);
    defer std.testing.allocator.free(font);

    var atlas = try Atlas.init(std.testing.allocator, font, 32);
    defer atlas.deinit();

    try atlas.warmPrintableAscii();
    try std.testing.expectEqual(@as(usize, 95 * 4), atlas.cache.count());
    atlas.clearDirty();

    const bucket_offsets = [_]f32{ 0.0, 0.25, 0.5, 0.75 };
    for (0x20..0x7f) |codepoint| {
        for (bucket_offsets) |offset| {
            const cached = try atlas.glyph(@intCast(codepoint), offset);
            try std.testing.expectEqual(@as(u21, @intCast(codepoint)), cached.codepoint);
            try std.testing.expectEqual(@as(?DirtyRect, null), atlas.dirtyRect());
        }
    }

    const unicode = try atlas.glyph(0x03a9, 0.0);
    try std.testing.expect(unicode.sprite.w > 0);
    try std.testing.expect(unicode.sprite.h > 0);
    try std.testing.expect(atlas.dirtyRect() != null);
}

test "subpixel buckets produce distinct sprites for a curved glyph" {
    const font = try loadTestFont(std.testing.allocator);
    defer std.testing.allocator.free(font);

    var atlas = try Atlas.init(std.testing.allocator, font, 32);
    defer atlas.deinit();

    const left = try atlas.glyph('O', 0.0);
    const left_dirty = atlas.dirtyRect().?;
    try std.testing.expectEqual(DirtyRect{
        .x = left.sprite.x,
        .y = left.sprite.y,
        .width = left.sprite.w,
        .height = left.sprite.h,
    }, left_dirty);
    const mid = try atlas.glyph('O', 0.5);
    try std.testing.expect(!std.meta.eql(left.sprite, mid.sprite));
    const x = @min(@as(u32, left.sprite.x), @as(u32, mid.sprite.x));
    const y = @min(@as(u32, left.sprite.y), @as(u32, mid.sprite.y));
    try std.testing.expectEqual(DirtyRect{
        .x = x,
        .y = y,
        .width = @max(
            @as(u32, left.sprite.x) + left.sprite.w,
            @as(u32, mid.sprite.x) + mid.sprite.w,
        ) - x,
        .height = @max(
            @as(u32, left.sprite.y) + left.sprite.h,
            @as(u32, mid.sprite.y) + mid.sprite.h,
        ) - y,
    }, atlas.dirtyRect().?);
}

test "fixed atlas packs beyond the former initial height without moving pixels" {
    const font = try loadTestFont(std.testing.allocator);
    defer std.testing.allocator.free(font);

    var atlas = try Atlas.init(std.testing.allocator, font, 64);
    defer atlas.deinit();

    try std.testing.expectEqual(@as(u32, 1024), atlas.width());
    try std.testing.expectEqual(@as(u32, 2048), atlas.height());
    try std.testing.expectEqual(
        @as(usize, atlas.width()) * @as(usize, atlas.height()),
        atlas.pixels().len,
    );
    const pixels_ptr = atlas.pixels().ptr;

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

    try std.testing.expect(pixels_ptr == atlas.pixels().ptr);
    try std.testing.expectEqual(
        @as(usize, atlas.width()) * @as(usize, atlas.height()),
        atlas.pixels().len,
    );

    var beyond_former_height = false;
    var expected_dirty: ?DirtyRect = null;
    for (glyphs.items, 0..) |a, i| {
        if (a.sprite.w == 0 or a.sprite.h == 0) continue;
        const sprite_rect: DirtyRect = .{
            .x = a.sprite.x,
            .y = a.sprite.y,
            .width = a.sprite.w,
            .height = a.sprite.h,
        };
        if (expected_dirty) |current| {
            const x = @min(current.x, sprite_rect.x);
            const y = @min(current.y, sprite_rect.y);
            expected_dirty = .{
                .x = x,
                .y = y,
                .width = @max(
                    current.x + current.width,
                    sprite_rect.x + sprite_rect.width,
                ) - x,
                .height = @max(
                    current.y + current.height,
                    sprite_rect.y + sprite_rect.height,
                ) - y,
            };
        } else {
            expected_dirty = sprite_rect;
        }
        beyond_former_height = beyond_former_height or
            @as(u32, a.sprite.y) + a.sprite.h > 256;

        // Pairwise disjoint (all-or-nothing is cheap enough at this scale).
        for (glyphs.items[i + 1 ..]) |b| {
            if (b.sprite.w == 0 or b.sprite.h == 0) continue;
            const x_overlap = @as(u32, a.sprite.x) < @as(u32, b.sprite.x) + b.sprite.w and
                @as(u32, b.sprite.x) < @as(u32, a.sprite.x) + a.sprite.w;
            const y_overlap = @as(u32, a.sprite.y) < @as(u32, b.sprite.y) + b.sprite.h and
                @as(u32, b.sprite.y) < @as(u32, a.sprite.y) + a.sprite.h;
            try std.testing.expect(!(x_overlap and y_overlap));
        }
    }

    try std.testing.expect(beyond_former_height);
    try std.testing.expectEqual(expected_dirty.?, atlas.dirtyRect().?);
    const dirty = atlas.dirtyRect().?;
    try std.testing.expect(dirty.x + dirty.width <= atlas.width());
    try std.testing.expect(dirty.y + dirty.height <= atlas.height());
}

test "fixed atlas reports OutOfSpace instead of growing" {
    const font = try loadTestFont(std.testing.allocator);
    defer std.testing.allocator.free(font);

    var atlas = try Atlas.init(std.testing.allocator, font, 32);
    defer atlas.deinit();

    _ = try atlas.allocate(atlas_width - pad, atlas_height - pad);
    try std.testing.expectError(error.OutOfSpace, atlas.allocate(1, 1));
    try std.testing.expectEqual(@as(u32, 1024), atlas.width());
    try std.testing.expectEqual(@as(u32, 2048), atlas.height());
}
