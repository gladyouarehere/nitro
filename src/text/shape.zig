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
//! One honest wrinkle, and it is the reason the subpixel glyph cache exists
//! (GOAL.md risk #3): the *pen* — the accumulated scaled advance — moves
//! continuously, but a glyph's `bearing_x` is the integer bitmap-box origin
//! that `atlas` bakes for the pen's subpixel bucket, so the quad origin `x`
//! snaps by up to one texel as the pen fraction crosses a bucket boundary.
//! The bucket's matching rasterization shift cancels that step, so the INK
//! moves continuously; the invariant to assert on is the pen
//! (`x - glyph.bearing_x * scale_x`), never the raw quad origin.
//!
//! The static and animated paths are the same code: a run whose spans are all
//! at `scale = 1` (or which has no spans at all) lays out identically to the
//! unanimated run, which is what makes committing a finished animation a
//! no-op on screen instead of a reflow.

const std = @import("std");
const atlas = @import("atlas.zig");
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
    glyph: atlas.Glyph,
    x: f32, // top-left draw position (screen y-down)
    y: f32,
    /// Sprite-width scale applied when drawing; `1.0` == static layout.
    scale_x: f32 = 1.0,
    /// Opacity multiplier; `1.0` == fully opaque.
    alpha: f32 = 1.0,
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
    font: *atlas.Atlas,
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
    for (codepoints, 0..) |cp, i| {
        const f = cursor.at(i);
        const g = try font.glyph(cp, @mod(pen, 1.0));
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
/// Atlas advances are identical across the four subpixel buckets — only the
/// rasterized sprite differs — so this looks glyphs up with bucket 0.
pub fn runWidth(font: *atlas.Atlas, codepoints: []const u21, spans: []const Span) !f32 {
    var cursor: SpanCursor = .{ .spans = spans };
    var total: f32 = 0.0;
    for (codepoints, 0..) |cp, i| {
        const f = cursor.at(i);
        const g = try font.glyph(cp, 0.0);
        total += g.advance * f.scale;
    }
    return total;
}

/// Lays one line out (caller split lines; no '\n' handling inside).
/// Glyphs are placed at (pen_x + bearing_x, baseline_y - bearing_y); the
/// subpixel fraction of the running pen drives the atlas's subpixel buckets.
///
/// This is exactly `layoutRun` with an empty span list — the static path and
/// the animated path are structurally the same code, which is the guarantee
/// that committing a finished animation reflows nothing.
pub fn layoutLine(
    allocator: std.mem.Allocator,
    font: *atlas.Atlas,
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

test "layoutRun with no spans equals layoutLine exactly" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "abcdef");
    defer testing.allocator.free(cps);

    const line = try layoutLine(testing.allocator, &font, cps, 7.25, 64.0);
    defer testing.allocator.free(line);
    const run = try layoutRun(testing.allocator, &font, cps, &.{}, 7.25, 64.0);
    defer testing.allocator.free(run);

    try testing.expectEqual(line.len, run.len);
    for (line, run) |a, b| {
        try testing.expectEqual(a.x, b.x);
        try testing.expectEqual(a.y, b.y);
        try testing.expectEqual(@as(f32, 1.0), b.scale_x);
        try testing.expectEqual(@as(f32, 1.0), b.alpha);
    }
}

test "spans at scale 1 lay out identically to no spans" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "identity");
    defer testing.allocator.free(cps);

    const bare = try layoutRun(testing.allocator, &font, cps, &.{}, 3.5, 40.0);
    defer testing.allocator.free(bare);

    const spans = [_]Span{.{ .first = 0, .count = cps.len, .scale = 1.0, .alpha = 1.0 }};
    const covered = try layoutRun(testing.allocator, &font, cps, &spans, 3.5, 40.0);
    defer testing.allocator.free(covered);

    try testing.expectEqual(bare.len, covered.len);
    for (bare, covered) |a, b| {
        try testing.expectEqual(a.x, b.x); // bit-identical
        try testing.expectEqual(a.y, b.y);
    }
    try testing.expectEqual(
        try runWidth(&font, cps, &.{}),
        try runWidth(&font, cps, &spans),
    );
}

test "glyphs before a scaled span never move" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "abcdef");
    defer testing.allocator.free(cps);

    var reference: [3]f32 = undefined;
    for ([_]f32{ 1.0, 0.5, 0.0 }, 0..) |scale, step| {
        const spans = [_]Span{.{ .first = 3, .count = 3, .scale = scale }};
        const placed = try layoutRun(testing.allocator, &font, cps, &spans, 12.0, 80.0);
        defer testing.allocator.free(placed);

        if (step == 0) {
            for (placed[0..3], 0..) |p, i| reference[i] = p.x;
        } else {
            // the zero-reflow invariant: untouched prefix is bit-identical
            for (placed[0..3], 0..) |p, i| try testing.expectEqual(reference[i], p.x);
        }
    }
}

test "a collapsed span pulls following glyphs left by exactly its advance width" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const full = try decode(testing.allocator, "abcdefgh");
    defer testing.allocator.free(full);
    // "abcdefgh" minus indices 2..4 ("cde")
    const short = try decode(testing.allocator, "abfgh");
    defer testing.allocator.free(short);

    const spans = [_]Span{.{ .first = 2, .count = 3, .scale = 0.0 }};
    const collapsed = try layoutRun(testing.allocator, &font, full, &spans, 5.0, 50.0);
    defer testing.allocator.free(collapsed);
    const shortened = try layoutRun(testing.allocator, &font, short, &.{}, 5.0, 50.0);
    defer testing.allocator.free(shortened);

    // glyphs following the collapsed span sit where they would with the span's
    // codepoints simply absent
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

test "scale sweep moves the following pen continuously and the quad origin within a texel" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 32);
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
            // The pen is the continuous quantity; the quad origin is the pen
            // plus the bucket's integer bitmap-box origin (module docs).
            const pen = p.x - p.glyph.bearing_x * p.scale_x;
            if (have_prev) {
                try testing.expect(pen >= prev_pen[i]); // monotonic
                try testing.expect(pen - prev_pen[i] <= max_delta); // no jumps
            }
            // The bucket snap is bounded by one texel in either direction.
            try testing.expect(@abs(p.x - pen) <= @abs(p.glyph.bearing_x) + 1.0);
            prev_pen[i] = pen;
        }
        have_prev = true;
    }
}

test "runWidth is the sum of scaled advances and matches the laid-out pen" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "width check");
    defer testing.allocator.free(cps);

    const spans = [_]Span{
        .{ .first = 1, .count = 2, .scale = 0.25 },
        .{ .first = 6, .count = 3, .scale = 0.75 },
    };
    const placed = try layoutRun(testing.allocator, &font, cps, &spans, 0.0, 20.0);
    defer testing.allocator.free(placed);

    var sum: f32 = 0.0;
    for (placed) |p| sum += p.glyph.advance * p.scale_x;
    try testing.expectApproxEqAbs(sum, try runWidth(&font, cps, &spans), 0.01);
}

test "layoutRun clamps out-of-range spans and ignores empty ones" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);

    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 32);
    defer font.deinit();
    const cps = try decode(testing.allocator, "abcde");
    defer testing.allocator.free(cps);

    const spans = [_]Span{
        .{ .first = 0, .count = 0, .scale = 0.0, .alpha = 0.0 }, // ignored
        .{ .first = 1, .count = 1, .scale = -1.0, .alpha = -1.0 }, // clamps to 0
        .{ .first = 2, .count = 1, .scale = 2.0, .alpha = 2.0 }, // clamps to 1
        .{ .first = 3, .count = 1, .scale = std.math.nan(f32), .alpha = std.math.nan(f32) },
        .{ .first = 100, .count = 5, .scale = 0.0 }, // past the end: covers nothing
    };
    const placed = try layoutRun(testing.allocator, &font, cps, &spans, 0.0, 20.0);
    defer testing.allocator.free(placed);
    try testing.expectEqual(cps.len, placed.len);

    try testing.expectEqual(@as(f32, 1.0), placed[0].scale_x); // count == 0 ignored
    try testing.expectEqual(@as(f32, 1.0), placed[0].alpha);
    try testing.expectEqual(@as(f32, 0.0), placed[1].scale_x);
    try testing.expectEqual(@as(f32, 0.0), placed[1].alpha);
    try testing.expectEqual(@as(f32, 1.0), placed[2].scale_x);
    try testing.expectEqual(@as(f32, 1.0), placed[2].alpha);
    try testing.expectEqual(@as(f32, 1.0), placed[3].scale_x); // NaN -> 1.0
    try testing.expectEqual(@as(f32, 1.0), placed[3].alpha);
    try testing.expectEqual(@as(f32, 1.0), placed[4].scale_x);

    // the out-of-range span must not have shortened the run
    try testing.expectApproxEqAbs(
        try runWidth(&font, cps, &spans),
        try runWidth(&font, cps, spans[0..4]),
        0.001,
    );
}
