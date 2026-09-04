//! Identity shaper + line layout (GOAL.md decision #16): layout operates on
//! glyph runs from day 1; the v1 shaper is 1 codepoint : 1 glyph with
//! kerning off. Retrofitting HarfBuzz/bidi later means swapping this module,
//! not reworking the run-based layout.

const std = @import("std");
const atlas = @import("atlas.zig");
const testing = std.testing;

pub const PlacedGlyph = struct {
    glyph: atlas.Glyph,
    x: f32, // top-left draw position (screen y-down)
    y: f32,
};

/// UTF-8 -> codepoints (std.unicode; error on invalid — callers validate).
pub fn decode(allocator: std.mem.Allocator, text: []const u8) ![]u21 {
    const view = try std.unicode.Utf8View.init(text);
    var it = view.iterator();
    var out: std.ArrayList(u21) = .empty;
    errdefer out.deinit(allocator);
    while (it.nextCodepoint()) |cp| {
        try out.append(allocator, cp);
    }
    return out.toOwnedSlice(allocator);
}

/// Lays one line out (caller split lines; no '\n' handling inside).
/// Glyphs are placed at (pen_x + bearing_x, baseline_y - bearing_y); the
/// subpixel fraction of the running pen drives the atlas's subpixel buckets.
pub fn layoutLine(
    allocator: std.mem.Allocator,
    font: *atlas.Atlas,
    codepoints: []const u21,
    pen_x: f32,
    baseline_y: f32,
) ![]PlacedGlyph {
    var out: std.ArrayList(PlacedGlyph) = .empty;
    errdefer out.deinit(allocator);
    var pen = pen_x;
    for (codepoints) |cp| {
        const g = try font.glyph(cp, @mod(pen, 1.0));
        try out.append(allocator, .{
            .glyph = g,
            .x = pen + g.bearing_x,
            .y = baseline_y - g.bearing_y,
        });
        pen += g.advance;
    }
    return out.toOwnedSlice(allocator);
}

test "decode ascii, multi-byte and 4-byte UTF-8" {
    const cps = try decode(testing.allocator, "aé🚀");
    defer testing.allocator.free(cps);
    try testing.expectEqualSlices(u21, &.{ 'a', 0xE9, 0x1F680 }, cps);
}

test "decode empty and invalid UTF-8" {
    const empty = try decode(testing.allocator, "");
    defer testing.allocator.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);

    try testing.expectError(error.InvalidUtf8, decode(testing.allocator, "a\xffb"));
    // overlong encoding of 'a'
    try testing.expectError(error.InvalidUtf8, decode(testing.allocator, "\xC0\x81"));
}

/// Machine-specific fixture (see atlas.zig): skips when DejaVuSans is absent.
fn loadTestFont(allocator: std.mem.Allocator) ![]u8 {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    return std.Io.Dir.cwd().readFileAlloc(
        threaded.io(),
        "/usr/share/fonts/TTF/DejaVuSans.ttf",
        allocator,
        std.Io.Limit.limited(64 * 1024 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => error.SkipZigTest,
        else => err,
    };
}

test "layoutLine advances pen and pins y to baseline minus bearing" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "hello");
    defer testing.allocator.free(cps);

    const placed = try layoutLine(testing.allocator, &font, cps, 10.0, 100.0);
    defer testing.allocator.free(placed);
    try testing.expectEqual(cps.len, placed.len);

    var prev_right = placed[0].x;
    for (placed) |p| {
        try testing.expect(p.x >= prev_right); // monotonically increasing
        prev_right = p.x;
        try testing.expectApproxEqAbs(100.0 - p.glyph.bearing_y, p.y, 0.001);
    }
    // the pen actually consumed advance
    const last = placed[placed.len - 1];
    try testing.expect(last.x + last.glyph.advance > 10.0);
}
