//! Identity shaper + line layout (GOAL.md decision #16): layout operates on
//! glyph runs from day 1; the v1 shaper is 1 codepoint : 1 glyph with
//! kerning off. Retrofitting HarfBuzz/bidi later means swapping this module,
//! not reworking the run-based layout.
//!
//! Layout is *layout-stable under animation* (GOAL.md perf rule #4): the
//! animated quantity is a per-`Span` horizontal `scale` folded into the pen
//! walk, so scaling a span moves every FOLLOWING glyph by exactly the advance
//! width that span gained or lost and moves NO preceding glyph. Vertical
//! placement never scales — `y` is a pure function of the baseline and the
//! glyph's bearing — so a growing or collapsing span can never shift a line
//! up or down, and no re-wrap/reflow is ever needed mid-animation.
//!
//! With Slug-style analytic glyph outlines, pen and draw positions move
//! continuously without discrete subpixel bucket snapping.
//!
//! The static and animated paths are the same code: a run whose spans are all
//! at `scale = 1` (or which has no spans at all) lays out identically to the
//! unanimated run, which is what makes committing a finished animation a
//! no-op on screen instead of a reflow.

const std = @import("std");
const outline = @import("outline.zig");
const testing = std.testing;

/// A contiguous, animated slice of a run, in codepoint-index space over the
/// run passed to `layoutRun`/`runWidth`.
///
/// Invariants the caller MUST uphold: spans are sorted ascending by `first`
/// and are non-overlapping (layout walks them with a single forward cursor
/// and never rescans). A span with `count == 0` is ignored. `first`/`count`
/// past the end of the run are clamped, i.e. the out-of-range tail simply
/// covers nothing. Codepoints covered by no span are laid out with scale 1
/// and alpha 1, which is exactly the static layout.
pub const Span = struct {
    /// First codepoint index covered (inclusive).
    first: usize,
    /// Codepoints covered; `0` means the span is ignored.
    count: usize,
    /// Horizontal scale of advance and bearing, clamped into `[0,1]`.
    scale: f32,
    /// Opacity multiplier, clamped into `[0,1]`.
    alpha: f32 = 1.0,
};

/// One shaped glyph resolved to a draw position.
pub const PlacedGlyph = struct {
    glyph: outline.Glyph,
    x: f32, // top-left draw position (screen y-down)
    y: f32,
    /// Glyph width scale applied when drawing; `1.0` == static layout.
    scale_x: f32 = 1.0,
    /// Opacity multiplier; `1.0` == fully opaque.
    alpha: f32 = 1.0,
};

/// Shared by layout, width measurement and mouse hit testing. A tab owns
/// one byte/caret step and no ink, but advances to the next visual tab stop.
pub fn nextGlyph(font: *outline.Font, cp: u21, column: *usize) !outline.Glyph {
    if (cp != '\t') {
        column.* += 1;
        return font.glyph(cp);
    }
    const width: usize = @max(1, font.tab_columns);
    const cells = width - column.* % width;
    column.* += cells;
    var glyph = try font.glyph(' ');
    glyph.codepoint = '\t';
    glyph.advance *= @floatFromInt(cells);
    glyph.width = 0;
    glyph.height = 0;
    glyph.curve_count = 0;
    return glyph;
}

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

/// Clamps an animated factor into `[0,1]`; non-finite input degrades to 1.0
/// so a NaN leaking out of a spring can never poison a frame's geometry.
fn factor(v: f32) f32 {
    if (!std.math.isFinite(v)) return 1.0;
    return std.math.clamp(v, 0.0, 1.0);
}

/// Forward-only cursor over a sorted, non-overlapping `Span` list.
const SpanCursor = struct {
    spans: []const Span,
    index: usize = 0,

    /// Effective `{ scale, alpha }` for codepoint index `i`. Must be called
    /// with non-decreasing `i`; amortized O(1) per codepoint.
    fn at(self: *SpanCursor, i: usize) struct { scale: f32, alpha: f32 } {
        while (self.index < self.spans.len) {
            const s = self.spans[self.index];
            // Skip ignored spans and spans wholly behind `i`.
            if (s.count == 0 or s.first + s.count <= i) {
                self.index += 1;
                continue;
            }
            if (s.first <= i) return .{ .scale = factor(s.scale), .alpha = factor(s.alpha) };
            break;
        }
        return .{ .scale = 1.0, .alpha = 1.0 };
    }
};

/// Lays a run out with per-span horizontal scaling.
///
/// For codepoint index `i` with effective scale `s`, the glyph is placed at
/// `x = pen + bearing_x * s`, `y = baseline_y - bearing_y` and the pen
/// advances by `advance * s`. `y` is never scaled: preceding glyphs keep
/// bit-identical `x`, following glyphs move by exactly the advance width the
/// span gained or lost, and nothing moves vertically.
pub fn layoutRun(
    allocator: std.mem.Allocator,
    font: *outline.Font,
    codepoints: []const u21,
    spans: []const Span,
    pen_x: f32,
    baseline_y: f32,
) ![]PlacedGlyph {
    var out: std.ArrayList(PlacedGlyph) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacityPrecise(allocator, codepoints.len);

    var cursor: SpanCursor = .{ .spans = spans };
    var pen = pen_x;
    var column: usize = 0;
    for (codepoints, 0..) |cp, i| {
        const f = cursor.at(i);
        const g = try nextGlyph(font, cp, &column);
        out.appendAssumeCapacity(.{
            .glyph = g,
            .x = pen + g.bearing_x * f.scale,
            .y = baseline_y - g.bearing_y,
            .scale_x = f.scale,
            .alpha = f.alpha,
        });
        pen += g.advance * f.scale;
    }
    return out.toOwnedSlice(allocator);
}

/// Total advance width of a run under `spans`: the sum of `advance * scale`.
/// Allocation-free, so it is safe on the frame path (GOAL.md perf rule #2).
pub fn runWidth(font: *outline.Font, codepoints: []const u21, spans: []const Span) !f32 {
    var cursor: SpanCursor = .{ .spans = spans };
    var total: f32 = 0.0;
    var column: usize = 0;
    for (codepoints, 0..) |cp, i| {
        const f = cursor.at(i);
        const g = try nextGlyph(font, cp, &column);
        total += g.advance * f.scale;
    }
    return total;
}

/// Lays one line out (caller split lines; no '\n' handling inside).
/// Glyphs are placed at (pen_x + bearing_x, baseline_y - bearing_y).
///
/// This is exactly `layoutRun` with an empty span list — the static path and
/// the animated path are structurally the same code, which is the guarantee
/// that committing a finished animation reflows nothing.
pub fn layoutLine(
    allocator: std.mem.Allocator,
    font: *outline.Font,
    codepoints: []const u21,
    pen_x: f32,
    baseline_y: f32,
) ![]PlacedGlyph {
    return layoutRun(allocator, font, codepoints, &.{}, pen_x, baseline_y);
}

// --- tests -----------------------------------------------------------------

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

test "literal tabs have no ink and layout agrees with caret widths at every tab size" {
    const bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(bytes);
    var font = try outline.Font.init(testing.allocator, bytes, 24);
    defer font.deinit();
    const cps = try decode(testing.allocator, "\t\tx\ty");
    defer testing.allocator.free(cps);
    for ([_]u8{ 2, 4, 8 }) |width| {
        font.tab_columns = width;
        const placed = try layoutLine(testing.allocator, &font, cps, 12, 50);
        defer testing.allocator.free(placed);
        for (cps, 0..) |cp, i| {
            const expected = 12 + try runWidth(&font, cps[0..i], &.{});
            try testing.expectApproxEqAbs(expected, placed[i].x - placed[i].glyph.bearing_x, 0.001);
            if (cp == '\t') try testing.expectEqual(@as(u32, 0), placed[i].glyph.curve_count);
        }
    }
}

/// Machine-specific fixture: skips when DejaVuSans is absent.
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

    var font = try outline.Font.init(testing.allocator, font_bytes, 32);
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

test "layoutRun with no spans equals layoutLine exactly" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try outline.Font.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "abcdef");
    defer testing.allocator.free(cps);

    const line = try layoutLine(testing.allocator, &font, cps, 7.25, 64.0);
    defer testing.allocator.free(line);
    const run = try layoutRun(testing.allocator, &font, cps, &.{}, 7.25, 64.0);
    defer testing.allocator.free(run);

    try testing.expectEqual(line.len, run.len);
    for (line, 0..) |lp, i| {
        const rp = run[i];
        try testing.expectEqual(lp.glyph.codepoint, rp.glyph.codepoint);
        try testing.expectEqual(lp.x, rp.x);
        try testing.expectEqual(lp.y, rp.y);
        try testing.expectEqual(lp.scale_x, rp.scale_x);
        try testing.expectEqual(lp.alpha, rp.alpha);
    }
}

test "spans at scale 1 lay out identically to no spans" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try outline.Font.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "identity");
    defer testing.allocator.free(cps);

    const unscaled = try layoutLine(testing.allocator, &font, cps, 0.0, 50.0);
    defer testing.allocator.free(unscaled);

    const spans = [_]Span{
        .{ .first = 1, .count = 2, .scale = 1.0 },
        .{ .first = 4, .count = 3, .scale = 1.0 },
    };
    const scaled = try layoutRun(testing.allocator, &font, cps, &spans, 0.0, 50.0);
    defer testing.allocator.free(scaled);

    for (unscaled, 0..) |u, i| {
        try testing.expectEqual(u.x, scaled[i].x);
        try testing.expectEqual(u.y, scaled[i].y);
    }
}

test "glyphs before a scaled span never move" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try outline.Font.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "abcdef");
    defer testing.allocator.free(cps);

    const base = try layoutLine(testing.allocator, &font, cps, 0.0, 0.0);
    defer testing.allocator.free(base);

    for ([_]f32{ 0.0, 0.25, 0.5, 0.75 }) |s| {
        const spans = [_]Span{.{ .first = 3, .count = 2, .scale = s }};
        const animated = try layoutRun(testing.allocator, &font, cps, &spans, 0.0, 0.0);
        defer testing.allocator.free(animated);

        for (0..3) |k| {
            try testing.expectEqual(base[k].x, animated[k].x);
            try testing.expectEqual(base[k].y, animated[k].y);
        }
    }
}

test "a collapsed span pulls following glyphs left by exactly its advance width" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try outline.Font.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const full = try decode(testing.allocator, "abcdefgh");
    defer testing.allocator.free(full);
    const short = try decode(testing.allocator, "abfgh");
    defer testing.allocator.free(short);

    const spans = [_]Span{.{ .first = 2, .count = 3, .scale = 0.0 }};
    const collapsed = try layoutRun(testing.allocator, &font, full, &spans, 0.0, 0.0);
    defer testing.allocator.free(collapsed);
    const shortened = try layoutLine(testing.allocator, &font, short, 0.0, 0.0);
    defer testing.allocator.free(shortened);

    for (0..2) |k| {
        try testing.expectEqual(shortened[k].x, collapsed[k].x);
        try testing.expectEqual(shortened[k].y, collapsed[k].y);
    }
    for (0..3) |k| {
        try testing.expectApproxEqAbs(shortened[2 + k].x, collapsed[5 + k].x, 0.01);
        try testing.expectApproxEqAbs(shortened[2 + k].y, collapsed[5 + k].y, 0.01);
    }
    try testing.expectApproxEqAbs(
        try runWidth(&font, short, &.{}),
        try runWidth(&font, full, &spans),
        0.01,
    );
}

test "scale sweep moves the following pen continuously" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try outline.Font.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "abcdefgh");
    defer testing.allocator.free(cps);

    const span_full_advance = try runWidth(&font, cps[2..5], &.{});
    const max_delta = span_full_advance * 0.05 + 0.01;

    var prev_pen: [3]f32 = undefined;
    var have_prev = false;
    for (0..21) |k| {
        const scale = @as(f32, @floatFromInt(k)) * 0.05;
        const spans = [_]Span{.{ .first = 2, .count = 3, .scale = scale }};
        const placed = try layoutRun(testing.allocator, &font, cps, &spans, 0.0, 30.0);
        defer testing.allocator.free(placed);

        for (placed[5..8], 0..) |p, i| {
            const pen = p.x - p.glyph.bearing_x * p.scale_x;
            if (have_prev) {
                try testing.expect(pen >= prev_pen[i]); // monotonic
                try testing.expect(pen - prev_pen[i] <= max_delta); // no jumps
            }
            prev_pen[i] = pen;
        }
        have_prev = true;
    }
}

test "runWidth is the sum of scaled advances and matches the laid-out pen" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try outline.Font.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "width check");
    defer testing.allocator.free(cps);

    const spans = [_]Span{
        .{ .first = 1, .count = 2, .scale = 0.5 },
        .{ .first = 6, .count = 3, .scale = 0.25 },
    };
    const w = try runWidth(&font, cps, &spans);
    const placed = try layoutRun(testing.allocator, &font, cps, &spans, 15.0, 0.0);
    defer testing.allocator.free(placed);

    const last = placed[placed.len - 1];
    const pen_end = last.x - last.glyph.bearing_x * last.scale_x + last.glyph.advance * last.scale_x;
    try testing.expectApproxEqAbs(15.0 + w, pen_end, 0.001);
}

test "layoutRun clamps out-of-range spans and ignores empty ones" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try outline.Font.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "abc");
    defer testing.allocator.free(cps);

    const spans = [_]Span{
        .{ .first = 1, .count = 0, .scale = 0.0 }, // empty: ignored
        .{ .first = 2, .count = 100, .scale = 0.5 }, // clamps to [2,3)
        .{ .first = 99, .count = 5, .scale = 0.0 }, // wholly out of range: ignored
    };
    const placed = try layoutRun(testing.allocator, &font, cps, &spans, 0.0, 0.0);
    defer testing.allocator.free(placed);

    try testing.expectEqual(@as(f32, 1.0), placed[0].scale_x);
    try testing.expectEqual(@as(f32, 1.0), placed[1].scale_x);
    try testing.expectEqual(@as(f32, 0.5), placed[2].scale_x);
}
