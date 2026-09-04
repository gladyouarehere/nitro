//! editor/run — the interactive editable view and latency overlay.
//!
//! Owns the real window loop: SDL platform -> headless harness -> per-frame
//! arena layout -> quad batch -> Vulkan present, plus the honest latency
//! overlay. Motion is presentation-only: critically damped springs animate
//! document scroll and caret geometry here without entering the deterministic
//! editor core.
//!
//! ---------------------------------------------------------------------------
//! Frame loop
//! ---------------------------------------------------------------------------
//! 1. platform.pump: SDL events -> harness input events (text bytes copied
//!    into `text_buf`; insert events borrow slices of it until applied).
//!    Every appended event is pushed to the harness and applied via
//!    harness.run(). Any input event resets the caret blink timer.
//! 2. Stream/staging driver (only with `RunOptions.stream_demo`, the Phase 2
//!    DoD demo): stage an empty replacement at the cursor and reserve the
//!    known full stream size during setup, then per frame push the next chunk
//!    of scripted text and advance the typewriter reveal. Pushing precedes
//!    revealing AND stays strictly ahead of it — `staging.revealedBytes`,
//!    the single source of the rate rule, catching up to the end of the
//!    accumulated text flips the edit to `.staged` and makes further pushes
//!    fail, so the chunk cadence is a floor and a faster reveal pulls chunks
//!    in early.
//!    `stream_elapsed` accumulates the SAME capped
//!    animation delta the springs use, so no extra clock exists. The edit
//!    commits (one undo step, through the command layer, decision #15) only
//!    once the whole text is pushed, fully revealed and every span is at
//!    rest, which is what makes the commit reflow nothing.
//! 3. Cursor-follow scroll: update the discrete logical `scroll_top`, then
//!    retarget the presentation scroll spring in document pixels. Cursor x/y
//!    targets are likewise derived from the complete logical cursor line.
//!    All three springs step exactly once from one capped monotonic delta,
//!    and so does the span animator.
//! 4. Per-frame arena reset (`.retain_capacity`) -> build quads. THIS arena
//!    is the allocator the zero-alloc frame-path contract (batcher docs,
//!    perf rule #2) refers to: every per-frame allocation — UTF-8 decode,
//!    line layout, staged preview text, batch buffers — comes from it, so
//!    steady-state frames are heap-neutral (capacity is retained across
//!    frames; only glyph-cache and GPU-side growth touch the long-lived
//!    allocator). Animated spans live in stack arrays and never allocate.
//! 5. Document text: intersect the animated fractional scroll with the content
//!    viewport, then shape visible lines at document y minus animated scroll.
//!    The line source is the harness display list, except while an edit is
//!    staged, when it is staging's arena-owned byte preview. The preview is
//!    PRESENTATION ONLY: it never enters the harness, editor core, replay
//!    hash, or latency samples — cursor line/col, scroll policy, and every
//!    measurement keep coming from the harness display list. Visible lines
//!    are shaped with `shape.layoutRun` under that line's animated spans, so
//!    an arriving glyph expands from zero width and its neighbours slide
//!    instead of the paragraph reflowing (perf rule #4). A span's scale
//!    doubles as its opacity multiplier: text fades in exactly as fast as it
//!    widens, and revealed-but-uncommitted glyphs draw in `staged_color`.
//!    A content scissor keeps text, caret, and IME geometry below the overlay.
//! 6. Cursor: pixel x target = sum of glyph advances over the codepoints that
//!    START within the first `cursor_col` bytes (a column landing mid-codepoint
//!    counts that codepoint's full advance; bucket-0 atlas lookups are fine
//!    because advances are subpixel-bucket independent). The animated x is
//!    offset by the content left inset only while rendering. The 2px solid
//!    caret remains blink-gated.
//! 7. IME: platform.composition.text is drawn from the same animated caret
//!    point; platform.setCaretArea anchors the candidate window every frame
//!    (window coordinates — scaled from drawable pixels for
//!    HIGH_PIXEL_DENSITY), even when the content scissor clips the caret.
//! 8. Latency overlay (risk #4 honesty): rolling 120-frame ring of full
//!    frame times (p50/p99/max) and an input-process->submit window recorded
//!    ONLY on frames whose pump appended >= 1 event. Its start is taken after
//!    the SDL pump and its endpoint is the successful vkQueueSubmit return.
//!    The photon number is pure vblank estimation — 1/vsync_hz minus the
//!    measured acquire wait, floored at 0 — and is labeled "est".
//! 9. Queue every lazy atlas write discovered while building the frame, then
//!    Renderer.draw (resize -> explicit recreate; device loss -> the renderer
//!    recovers internally, drops the frame, and uploads a full atlas snapshot).
//!
//! Exit: max_frames reached or window closed; RunStats printed to stderr.

const std = @import("std");
const platform_mod = @import("../platform/sdl.zig");
const renderer_mod = @import("../gpu/vulkan.zig");
const batcher_mod = @import("../ui/batcher.zig");
const spring_mod = @import("../ui/root.zig").spring;
const atlas_mod = @import("../text/atlas.zig");
const shape = @import("../text/shape.zig");
const harness_mod = @import("../core/harness.zig");
const anim_mod = @import("../ui/root.zig").anim;
const staging_mod = @import("staging.zig");
const rope_mod = @import("../buffer/rope.zig");

// Version lives in main (the exe root); a file-level import cycle on a
// comptime const is fine in Zig and keeps the version single-sourced.
const version = @import("../main.zig").version;

// ---------------------------------------------------------------------------
// Frozen public contract
// ---------------------------------------------------------------------------

pub const RunOptions = struct {
    /// Self-terminate after N presented frames (CI smoke).
    max_frames: ?u64 = null,
    /// Smoke/demo: inject these characters one per frame through the real
    /// input -> state -> render path (exercises input-process->submit).
    type_demo: ?[]const u8 = null,
    /// Phase 2 DoD demo: stage this text as a streaming AI insert at the
    /// cursor and reveal it with the typewriter + span animation.
    stream_demo: ?[]const u8 = null,
    /// Typewriter reveal rate for `stream_demo`, in codepoints per second.
    stream_chars_per_second: f32 = 60.0,
    /// Bytes handed to `Staging.push` per simulated stream chunk.
    stream_chunk_bytes: usize = 4,
    /// Frames between two simulated stream chunks.
    stream_frames_per_chunk: usize = 2,
    font_path: []const u8 = "/usr/share/fonts/TTF/DejaVuSans.ttf",
    font_px: u32 = 20,
};

pub const RunStats = struct {
    frames: u64,
    frame_p50_ns: u64,
    frame_p99_ns: u64,
    frame_max_ns: u64,
    /// p99 from after the SDL pump on accepted-event frames through the
    /// successful vkQueueSubmit return.
    input_process_to_submit_p99_ns: u64,
    /// Samples currently represented by `input_process_to_submit_p99_ns`.
    input_sample_count: u64,
    /// Display refresh used for the photon estimate.
    vsync_hz: f32,
    /// `--stream` demo outcome: bytes the typewriter actually revealed and
    /// whether the staged edit reached `Staging.commit`. Both stay at
    /// zero/false when no stream demo ran, which is what keeps the stats
    /// line unchanged for every other invocation.
    stream_revealed_bytes: usize = 0,
    stream_committed: bool = false,
};

// ---------------------------------------------------------------------------
// Layout constants
// ---------------------------------------------------------------------------

/// Line height = font_px * 1.4 (rounded); baseline sits font_px * 1.1 from
/// the line top. Correct per-font metrics come with proper line metrics.
pub const line_height_scale: f32 = 1.4;
pub const baseline_scale: f32 = 1.1;

pub const top_pad_px: f32 = 8;
pub const content_left_px: f32 = 8;
pub const overlay_row_count: usize = 3;
pub const cursor_width_px: f32 = 2;
pub const scroll_margin_lines: usize = 3;
pub const blink_period_ms: u64 = 530;
pub const latency_window: usize = 120;
pub const default_refresh_hz: f32 = 60.0;

pub const text_color: [4]u8 = .{ 0xD8, 0xD8, 0xDC, 255 };
pub const cursor_color: [4]u8 = .{ 0xE8, 0xE8, 0xEC, 255 };
pub const ime_color: [4]u8 = .{ 0x8A, 0xD8, 0xB4, 255 };
/// Revealed-but-uncommitted (staged) text: a distinct hue is the only signal
/// that these glyphs are a proposal living in the shadow rope, not document
/// content. It becomes `text_color` the instant the edit commits.
pub const staged_color: [4]u8 = .{ 0x7A, 0xB8, 0xF0, 255 };

pub const font_read_limit: std.Io.Limit = .limited(64 * 1024 * 1024);
/// After a frame's events are applied, recycle text_buf: keep capacity under
/// this threshold (zero-alloc steady state), free it beyond (a paste-heavy
/// session must not pin megabytes forever).
pub const text_recycle_bytes: usize = 64 * 1024;

pub fn lineHeight(font_px: u32) f32 {
    return @round(@as(f32, @floatFromInt(font_px)) * line_height_scale);
}

pub fn baselineOffset(font_px: u32) f32 {
    return @round(@as(f32, @floatFromInt(font_px)) * baseline_scale);
}

/// Convert a glyph sprite's atlas-texel bounds to normalized sampler
/// coordinates using the atlas's stable, precomputed reciprocal extent.
fn normalizedSpriteUv(
    sprite: atlas_mod.Sprite,
    u_scale: f32,
    v_scale: f32,
) batcher_mod.UvRect {
    return .{
        .u0 = @as(f32, @floatFromInt(sprite.x)) * u_scale,
        .v0 = @as(f32, @floatFromInt(sprite.y)) * v_scale,
        .u1 = @as(f32, @floatFromInt(@as(u32, sprite.x) + @as(u32, sprite.w))) * u_scale,
        .v1 = @as(f32, @floatFromInt(@as(u32, sprite.y) + @as(u32, sprite.h))) * v_scale,
    };
}

/// Content starts below the overlay strip (3 lines) plus one pad gap.
pub fn contentTopPx(font_px: u32) f32 {
    return 2 * top_pad_px + @as(f32, @floatFromInt(overlay_row_count)) * lineHeight(font_px);
}

/// Drawable height available below the static overlay.
pub fn contentHeightPx(viewport_h: u32, font_px: u32) f32 {
    return @max(0.0, @as(f32, @floatFromInt(viewport_h)) - contentTopPx(font_px));
}

/// Whole logical rows that fit in the content viewport. The logical
/// cursor-follow policy always retains capacity for at least one row.
pub fn linesOnScreen(viewport_h: u32, font_px: u32) usize {
    const lh = lineHeight(font_px);
    if (lh <= 0) return 1;
    const n: usize = @intFromFloat(@floor(contentHeightPx(viewport_h, font_px) / lh));
    return @max(1, n);
}

pub const LineRange = struct { first: usize, count: usize };

/// Document lines whose half-open vertical extents intersect the content
/// viewport at an animated, potentially fractional scroll position.
pub fn visibleLineRange(
    scroll_y_px: f32,
    line_count: usize,
    content_h_px: f32,
    line_h_px: f32,
) LineRange {
    if (line_count == 0 or
        !std.math.isFinite(scroll_y_px) or
        !std.math.isFinite(content_h_px) or
        !std.math.isFinite(line_h_px) or
        content_h_px <= 0 or
        line_h_px <= 0)
    {
        return .{ .first = 0, .count = 0 };
    }

    const visible_start = @max(0.0, scroll_y_px);
    const visible_end = scroll_y_px + content_h_px;
    const document_end = @as(f32, @floatFromInt(line_count)) * line_h_px;
    if (visible_end <= 0) return .{ .first = 0, .count = 0 };
    if (visible_start >= document_end) {
        return .{ .first = line_count, .count = 0 };
    }

    const first: usize = @intFromFloat(@floor(visible_start / line_h_px));
    const end: usize = @min(
        line_count,
        @as(usize, @intFromFloat(@ceil(@min(visible_end, document_end) / line_h_px))),
    );
    return .{ .first = first, .count = end - first };
}

/// Screen top y of a document line under animated scroll.
pub fn lineTopY(line_index: usize, scroll_y_px: f32, font_px: u32) f32 {
    return contentTopPx(font_px) +
        @as(f32, @floatFromInt(line_index)) * lineHeight(font_px) -
        scroll_y_px;
}

/// Elapsed animation time from monotonic timestamps, saturated so stalls do
/// not accumulate catch-up motion. Reversed or repeated timestamps do not
/// advance presentation state.
pub fn animationDeltaSeconds(previous_ns: u64, current_ns: u64) f32 {
    if (current_ns <= previous_ns) return 0;
    const elapsed: f32 = @as(f32, @floatFromInt(current_ns - previous_ns)) /
        @as(f32, @floatFromInt(std.time.ns_per_s));
    return @min(elapsed, spring_mod.Spring.max_dt_seconds);
}

/// Cursor-follow policy for the discrete target row: if `cursor_line` is
/// outside [scroll_top, scroll_top + lines_on_screen), move the target so it
/// sits `margin` lines from the crossed edge; always clamp it to
/// [0, max(0, line_count - lines_on_screen)].
pub fn clampScroll(
    scroll_top: usize,
    cursor_line: usize,
    lines_on_screen: usize,
    line_count: usize,
    margin: usize,
) usize {
    if (lines_on_screen == 0 or line_count == 0) return 0;
    const max_scroll = line_count - @min(line_count, lines_on_screen);
    const cur = @min(cursor_line, line_count - 1);
    const m = @min(margin, lines_on_screen);
    var s = scroll_top;
    if (cur < s) {
        s = cur -| m;
    } else if (cur > s + lines_on_screen - 1) {
        // cur >= s + lines_on_screen here, so the target is >= margin + 1.
        s = cur + 1 + m - lines_on_screen;
    }
    return @min(s, max_scroll);
}

// ---------------------------------------------------------------------------
// Cursor geometry
// ---------------------------------------------------------------------------

/// One codepoint's byte length and advance, in document order.
pub const ByteAdvance = struct { bytes: usize, advance: f32 };

/// Pixel x of a byte column: sum the advances of the codepoints that START
/// within the first `col_bytes` bytes. A column landing mid-codepoint counts
/// the full advance of the codepoint containing it (v1 caret granularity).
pub fn cursorPixelX(segments: []const ByteAdvance, col_bytes: usize) f32 {
    var x: f32 = 0;
    var consumed: usize = 0;
    for (segments) |seg| {
        if (consumed >= col_bytes) break;
        x += seg.advance;
        consumed += seg.bytes;
    }
    return x;
}

pub const CaretPoint = struct { x: f32, y: f32 };

/// Transform animated document-space cursor coordinates into screen space.
pub fn renderedCaret(
    cursor_x_px: f32,
    cursor_y_px: f32,
    scroll_y_px: f32,
    font_px: u32,
) CaretPoint {
    return .{
        .x = content_left_px + cursor_x_px,
        .y = contentTopPx(font_px) + cursor_y_px - scroll_y_px,
    };
}

/// Caret blink phase: visible for the first half of each 2*period cycle.
pub fn blinkVisible(elapsed_ms: u64) bool {
    return (elapsed_ms / blink_period_ms) % 2 == 0;
}

// ---------------------------------------------------------------------------
// Animated text presentation (pure parts)
// ---------------------------------------------------------------------------

/// A document split into lines: `lines[i]` starts at `starts[i]` bytes. Two
/// parallel slices, because the render loop wants the line texts in exactly
/// the shape the harness display list already has (`[]const []const u8`) and
/// only the staged-window mapping needs the offsets.
pub const Document = struct {
    lines: []const []const u8,
    starts: []const usize,
};

/// Split `bytes` on '\n' exactly the way the harness builds its display list:
/// newline count + 1 lines, so a trailing newline yields a final empty line.
/// The line slices alias `bytes`; `allocator` only holds the two spines.
pub fn splitDocument(allocator: std.mem.Allocator, bytes: []const u8) !Document {
    const count = std.mem.countScalar(u8, bytes, '\n') + 1;
    const lines = try allocator.alloc([]const u8, count);
    const starts = try allocator.alloc(usize, count);
    var offset: usize = 0;
    var i: usize = 0;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| : (i += 1) {
        lines[i] = line;
        starts[i] = offset;
        offset += line.len + 1; // the consumed '\n'
    }
    std.debug.assert(i == count);
    return .{ .lines = lines, .starts = starts };
}

/// A line index and a codepoint column within that line.
pub const DocPoint = struct { line: usize, col: usize };

/// Line index and codepoint column of byte `offset` in `text`. Used to seed
/// the span walk from the shadow document itself, so an arriving glyph's
/// codepoint index is derived from the bytes that will be shaped rather than
/// assumed. Offsets past the end clamp to the end.
pub fn docPointAt(text: []const u8, offset: usize) DocPoint {
    var point: DocPoint = .{ .line = 0, .col = 0 };
    for (text[0..@min(offset, text.len)]) |b| {
        if (b == '\n') {
            point.line += 1;
            point.col = 0;
        } else if ((b & 0xC0) != 0x80) {
            // Continuation bytes belong to the codepoint already counted.
            point.col += 1;
        }
    }
    return point;
}

/// A codepoint range within one shaped line.
pub const CpRange = struct { first: usize, count: usize };

/// Codepoint indices of `line` (whose first byte sits at document offset
/// `line_start`) that fall inside the document byte window `window`. The
/// window is contiguous, so the result is the contiguous run of codepoints
/// the staged colour applies to; an untouched line yields `count == 0`.
pub fn stagedCodepointRange(line: []const u8, line_start: usize, window: rope_mod.Range) CpRange {
    var first: usize = 0;
    var count: usize = 0;
    var index: usize = 0;
    for (line, 0..) |b, i| {
        if ((b & 0xC0) == 0x80) continue; // mid-codepoint
        const at = line_start + i;
        if (at >= window.start and at < window.end) {
            if (count == 0) first = index;
            count += 1;
        }
        index += 1;
    }
    return .{ .first = first, .count = count };
}

/// `base` with its alpha multiplied by an animated span opacity. A span's
/// scale IS its opacity multiplier (see ui/anim), so a glyph fades in exactly
/// as fast as it widens. Non-finite input degrades to fully opaque rather
/// than poisoning the frame.
pub fn scaledColor(base: [4]u8, alpha: f32) [4]u8 {
    const a = if (std.math.isFinite(alpha)) std.math.clamp(alpha, 0.0, 1.0) else 1.0;
    const scaled = @round(@as(f32, @floatFromInt(base[3])) * a);
    return .{
        base[0],
        base[1],
        base[2],
        @intFromFloat(std.math.clamp(scaled, 0.0, 255.0)),
    };
}

/// Minimum animated sprite width worth a quad, in pixels.
pub const min_glyph_px: f32 = 0.25;

/// Whether an animated glyph is worth vertices: a sub-quarter-pixel or
/// fully transparent quad costs bandwidth and shows nothing.
pub fn glyphVisible(scale_x: f32, sprite_w: u16, alpha: f32) bool {
    if (!std.math.isFinite(scale_x) or !std.math.isFinite(alpha)) return false;
    if (alpha <= 1.0 / 255.0) return false;
    return @as(f32, @floatFromInt(sprite_w)) * scale_x >= min_glyph_px;
}

// ---------------------------------------------------------------------------
// Latency measurement (pure parts)
// ---------------------------------------------------------------------------

/// Rolling ring of the last `latency_window` samples.
pub const LatencyRing = struct {
    buf: [latency_window]u64 = @splat(0),
    len: usize = 0,
    head: usize = 0, // next write slot

    pub fn record(self: *LatencyRing, ns: u64) void {
        self.buf[self.head] = ns;
        self.head = (self.head + 1) % latency_window;
        if (self.len < latency_window) self.len += 1;
    }

    pub fn empty(self: *const LatencyRing) bool {
        return self.len == 0;
    }

    /// Copies the samples oldest-to-newest into `out`; returns how many.
    pub fn copy(self: *const LatencyRing, out: []u64) usize {
        const n = @min(self.len, out.len);
        const start = if (self.len < latency_window) 0 else self.head;
        for (0..n) |i| out[i] = self.buf[(start + i) % latency_window];
        return n;
    }
};

pub const Percentiles = struct { p50_ns: u64, p99_ns: u64, max_ns: u64 };

/// Nearest-rank percentile over ascending-sorted samples (ceil(p*n/100)).
pub fn nearestRank(sorted: []const u64, percent: u32) u64 {
    if (sorted.len == 0) return 0;
    const rank = (percent * sorted.len + 99) / 100;
    return sorted[@min(rank, sorted.len) - 1];
}

/// p50/p99/max over the ring's window. `scratch` must be at least
/// `latency_window` long and is used as sort workspace (content destroyed).
pub fn ringPercentiles(ring: *const LatencyRing, scratch: *[latency_window]u64) Percentiles {
    const n = ring.copy(scratch);
    if (n == 0) return .{ .p50_ns = 0, .p99_ns = 0, .max_ns = 0 };
    const sorted = scratch[0..n];
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
    return .{
        .p50_ns = nearestRank(sorted, 50),
        .p99_ns = nearestRank(sorted, 99),
        .max_ns = sorted[n - 1],
    };
}

/// input-process->submit windowing: a frame measures one window when its SDL
/// pump appended one or more accepted editor events. The start is taken after
/// the pump and the endpoint is the successful vkQueueSubmit return.
pub const InputProcessSubmitMeter = struct {
    pending_start_ns: ?u64 = null,

    pub fn onInputProcessed(self: *InputProcessSubmitMeter, events_appended: usize, now_ns: u64) void {
        if (events_appended > 0) self.pending_start_ns = now_ns;
    }

    /// Returns the window for this successful submit, or null when the frame
    /// consumed no input.
    pub fn onSubmit(self: *InputProcessSubmitMeter, submit_end_ns: u64) ?u64 {
        const start = self.pending_start_ns orelse return null;
        self.pending_start_ns = null;
        return submit_end_ns -| start;
    }

    /// A failed frame must not attach its input start to a later submit.
    pub fn onDrop(self: *InputProcessSubmitMeter) void {
        self.pending_start_ns = null;
    }
};

// ---------------------------------------------------------------------------
// Overlay text formatting
// ---------------------------------------------------------------------------

pub fn nsToMs(ns: u64) f32 {
    return @as(f32, @floatFromInt(ns)) / 1_000_000.0;
}

pub fn formatTitleLine(buf: []u8, ver: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "nitro {s}", .{ver}) catch buf[0..0];
}

pub fn formatFrameLine(buf: []u8, p50_ns: u64, p99_ns: u64, max_ns: u64) []const u8 {
    return std.fmt.bufPrint(buf, "frame p50 {d:.2}ms p99 {d:.2}ms max {d:.2}ms", .{
        nsToMs(p50_ns), nsToMs(p99_ns), nsToMs(max_ns),
    }) catch buf[0..0];
}

pub fn formatInputLine(buf: []u8, p99_ns: u64, sample_count: u64, photon_ms: f32, hz: f32) []const u8 {
    if (sample_count == 0) {
        return std.fmt.bufPrint(buf, "input-process->submit p99 n/a (n=0) | photon ~{d:.2}ms (est @ {d:.0}Hz)", .{
            photon_ms, hz,
        }) catch buf[0..0];
    }
    return std.fmt.bufPrint(buf, "input-process->submit p99 {d:.2}ms (measured, n={d}) | photon ~{d:.2}ms (est @ {d:.0}Hz)", .{
        nsToMs(p99_ns), sample_count, photon_ms, hz,
    }) catch buf[0..0];
}

pub fn formatRunStatsLine(buf: []u8, stats: RunStats) []const u8 {
    const head = if (stats.input_sample_count == 0) std.fmt.bufPrint(
        buf,
        "nitro: frames={d} frame p50={d:.2}ms p99={d:.2}ms max={d:.2}ms input-process->submit p99=n/a input_samples=0 vsync={d:.0}Hz",
        .{
            stats.frames,
            nsToMs(stats.frame_p50_ns),
            nsToMs(stats.frame_p99_ns),
            nsToMs(stats.frame_max_ns),
            stats.vsync_hz,
        },
    ) catch return buf[0..0] else std.fmt.bufPrint(
        buf,
        "nitro: frames={d} frame p50={d:.2}ms p99={d:.2}ms max={d:.2}ms input-process->submit p99={d:.2}ms input_samples={d} vsync={d:.0}Hz",
        .{
            stats.frames,
            nsToMs(stats.frame_p50_ns),
            nsToMs(stats.frame_p99_ns),
            nsToMs(stats.frame_max_ns),
            nsToMs(stats.input_process_to_submit_p99_ns),
            stats.input_sample_count,
            stats.vsync_hz,
        },
    ) catch return buf[0..0];

    // The stream segment appears only for a `--stream` run, so every other
    // invocation's line is byte-identical to what it was before staging
    // existed. A truncated tail keeps the head rather than losing the line.
    if (stats.stream_revealed_bytes == 0 and !stats.stream_committed) return head;
    const tail = std.fmt.bufPrint(buf[head.len..], " stream_revealed={d}B stream_committed={}", .{
        stats.stream_revealed_bytes,
        stats.stream_committed,
    }) catch return head;
    return buf[0 .. head.len + tail.len];
}

/// Estimated input->photon latency (risk #4 honesty): pure vblank math —
/// 1/vsync_hz minus this frame's measured acquire wait, floored at 0. The
/// real value is not observable from the CPU; the overlay labels it "est".
pub fn photonEstimateMs(vsync_hz: f32, acquire_wait_ns: u64) f32 {
    if (!std.math.isFinite(vsync_hz) or vsync_hz <= 0) return 0;
    return @max(0.0, 1000.0 / vsync_hz - nsToMs(acquire_wait_ns));
}

// ---------------------------------------------------------------------------
// The run loop
// ---------------------------------------------------------------------------

/// Monotonic nanoseconds via the process Io (CLOCK_MONOTONIC equivalent).
fn nowNs(io: std.Io) u64 {
    const t = std.Io.Timestamp.now(io, .awake);
    return @intCast(t.nanoseconds);
}

fn sdlWindow(p: *const platform_mod.Platform) *platform_mod.c.SDL_Window {
    return @ptrCast(@alignCast(p.window()));
}

/// Display refresh for the photon estimate; falls back to 60 Hz when the
/// display mode is unavailable or reports 0.
fn displayRefreshHz(p: *const platform_mod.Platform) f32 {
    const win = sdlWindow(p);
    const display_id = platform_mod.c.SDL_GetDisplayForWindow(win);
    const mode = platform_mod.c.SDL_GetCurrentDisplayMode(display_id) orelse
        return default_refresh_hz;
    if (mode.*.refresh_rate > 0) return mode.*.refresh_rate;
    return default_refresh_hz;
}

/// Window coordinates per drawable pixel: SDL_SetTextInputArea takes window
/// coordinates while our layout is in drawable pixels (HIGH_PIXEL_DENSITY).
fn windowScale(p: *const platform_mod.Platform) f32 {
    const px = p.pixelSize();
    if (px[0] == 0) return 1;
    const win = sdlWindow(p);
    var w: c_int = 0;
    var h: c_int = 0;
    _ = platform_mod.c.SDL_GetWindowSize(win, &w, &h);
    return @as(f32, @floatFromInt(@max(w, 0))) / @as(f32, @floatFromInt(px[0]));
}

/// After device loss the renderer rebuilt the device and discarded its
/// texture list and queued updates. Upload the complete current CPU atlas and
/// adopt the fresh texture id.
fn recoverAtlas(
    renderer: *renderer_mod.Renderer,
    texture: *renderer_mod.Texture,
    font: *const atlas_mod.Atlas,
) !void {
    texture.* = try renderer.uploadTexture(font.pixels(), font.width(), font.height());
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: RunOptions) !RunStats {
    // -- long-lived setup --------------------------------------------------
    var platform = try platform_mod.Platform.init(allocator);
    defer platform.deinit();

    // Renderer init failure (headless/no display) surfaces as-is: this
    // binary IS the interactive product; CI exercises the headless replay.
    var renderer = try renderer_mod.Renderer.init(allocator, platform.window());
    defer renderer.deinit();

    const font_bytes = std.Io.Dir.cwd().readFileAlloc(
        io,
        options.font_path,
        allocator,
        font_read_limit,
    ) catch |err| switch (err) {
        error.FileNotFound => return error.FontNotFound,
        else => return err,
    };
    defer allocator.free(font_bytes);

    var font = try atlas_mod.Atlas.init(allocator, font_bytes, options.font_px);
    defer font.deinit();
    try font.warmPrintableAscii();
    const atlas_u_scale = 1.0 / @as(f32, @floatFromInt(font.width()));
    const atlas_v_scale = 1.0 / @as(f32, @floatFromInt(font.height()));

    var atlas_texture = try renderer.uploadTexture(font.pixels(), font.width(), font.height());
    font.clearDirty();

    var h = harness_mod.Harness.init(allocator);
    defer h.deinit();

    var events: std.ArrayList(harness_mod.InputEvent) = .empty;
    defer events.deinit(allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(allocator);

    // The per-frame arena: reset with .retain_capacity every frame. This is
    // the arena the zero-alloc frame-path contract refers to — all decode,
    // layout and batch allocations come from it, so steady-state frames are
    // heap-neutral; only glyph-cache/GPU growth touches `allocator`.
    var frame_arena = std.heap.ArenaAllocator.init(allocator);
    defer frame_arena.deinit();
    var batcher = batcher_mod.Batcher.init(frame_arena.allocator());
    defer batcher.deinit();

    // -- per-session state -------------------------------------------------
    const vsync_hz = displayRefreshHz(&platform);
    var scroll_top: usize = 0;
    var scroll_spring = spring_mod.Spring.init(0, .{});
    var cursor_x_spring = spring_mod.Spring.init(0, .{});
    var cursor_y_spring = spring_mod.Spring.init(0, .{});
    // Staging borrows `h`'s editor (a stable pointer into the Harness local),
    // so it must be declared AFTER `h`: reverse-order defers then run
    // `staging.deinit()` before `h.deinit()`, never the other way round.
    var staging = staging_mod.Staging.init(allocator, h.editor());
    defer staging.deinit();
    var animator = anim_mod.Animator.init(.{});
    // Live `stream_demo` edit, pre-staged at the user's current cursor so all
    // staging-buffer growth happens before the frame loop.
    var staged_edit: ?staging_mod.Id = null;
    if (options.stream_demo) |stream_text| {
        const at = h.editor().cursor;
        const id = try staging.stage(at, at, "");
        try staging.reserve(id, stream_text.len);
        staged_edit = id;
    }
    // Reveal clock for the staged edit: the sum of the same capped animation
    // deltas the springs consume. Never a wall clock.
    var stream_elapsed: f32 = 0;
    // Bytes of `stream_demo` already handed to `Staging.push`.
    var stream_pushed: usize = 0;
    // Bytes already revealed, i.e. already given an animated span.
    var stream_revealed: usize = 0;
    // Shadow-document line the next revealed codepoint lands on, and its
    // codepoint column there. Seeded from the shadow, advanced per reveal.
    var stream_line: usize = 0;
    var stream_col: usize = 0;
    // Frames since the stream started, for the chunk cadence.
    var stream_frames: usize = 0;
    // The demo has committed (or been dropped); never stage a second time.
    var stream_done = false;
    // Set only by a real `Staging.commit`, never by the stale-drop path, so
    // the smoke line distinguishes "landed" from "abandoned".
    var stream_committed = false;
    var demo_frames: usize = 0;
    var frames: u64 = 0;
    var blink_reset_ns: u64 = nowNs(io);
    var previous_animation_ns = blink_reset_ns;
    var frame_ring: LatencyRing = .{};
    var input_ring: LatencyRing = .{};
    var meter: InputProcessSubmitMeter = .{};
    var scratch: [latency_window]u64 = undefined;

    while (true) {
        if (options.max_frames) |cap| {
            if (frames >= cap) break;
        }
        const frame_start = nowNs(io);
        const animation_dt = animationDeltaSeconds(previous_animation_ns, frame_start);
        previous_animation_ns = frame_start;

        // -- 1. input ------------------------------------------------------
        const pre = events.items.len;
        if (options.type_demo) |demo| {
            if (demo_frames < demo.len) {
                // Advance one UTF-8 codepoint per frame (byte-slicing would
                // split multi-byte characters and trip the UTF-8 guard).
                var len: usize = 1;
                while (demo_frames + len < demo.len and (demo[demo_frames + len] & 0xC0) == 0x80) len += 1;
                const ev = try platform_mod.insertTextEvent(allocator, &text_buf, demo[demo_frames .. demo_frames + len]);
                try events.append(allocator, ev);
                demo_frames += len;
            }
        }
        const pumped = platform.pump(&events, &text_buf);
        if (pumped.quit) break;
        const appended = events.items.len - pre;
        if (appended > 0) {
            // Start the latency window immediately after the completed SDL
            // pump, before applying any accepted editor event.
            const input_process_start_ns = renderer_mod.monotonicNowNs();
            // Any input resets the blink phase: the caret stays visible
            // for one full on-half after typing.
            blink_reset_ns = nowNs(io);
            meter.onInputProcessed(appended, input_process_start_ns);
        }
        for (events.items[pre..]) |event| try h.push(event);
        _ = try h.run();
        // Insert events borrow text_buf bytes only until applied; the queue
        // is drained now, so the buffer can be recycled.
        events.clearRetainingCapacity();
        if (text_buf.items.len > text_recycle_bytes) {
            text_buf.clearAndFree(allocator);
        } else {
            text_buf.clearRetainingCapacity();
        }

        if (pumped.resized) {
            renderer.recreate() catch |err| switch (err) {
                error.DeviceLost => try recoverAtlas(&renderer, &atlas_texture, &font),
                else => return err,
            };
        }

        // -- 2. stream/staging driver ---------------------------------------
        // The scripted AI insert lives outside the document until it commits
        // through the command layer (decision #15). Reveal work touches
        // neither harness/history nor a clock: it uses the same capped
        // `animation_dt` the springs consume.
        if (options.stream_demo) |stream_text| stream: {
            if (stream_done) break :stream;
            const id = staged_edit orelse break :stream;
            // A document edit under the staged range moves the offsets the
            // edit was built against. Compare, never assume (risk #6): drop
            // the demo instead of committing a stale transaction.
            if (staging.isStale(id)) {
                staging.reject(id);
                animator.clear();
                staged_edit = null;
                stream_done = true;
                break :stream;
            }
            const edit = staging.get(id).?;
            if (stream_pushed == stream_text.len and
                edit.visible == edit.text.items.len and
                animator.atRest())
            {
                // Fully streamed, fully revealed, every span settled: the
                // commit is a relayout of text that is already at scale 1,
                // so it moves nothing on screen (perf rule #4).
                try staging.commit(id);
                try h.refreshDisplay();
                staged_edit = null;
                stream_done = true;
                stream_committed = true;
                break :stream;
            }
            // Push before revealing, and keep the feed strictly ahead of the
            // reveal: when `staging.revealedBytes` — the single source of the
            // rate rule — would catch up to the end of the ACCUMULATED text,
            // it flips the edit to `.staged`, after which `push` returns
            // error.NotStreaming. The cadence below is therefore a floor —
            // one chunk every `stream_frames_per_chunk` frames — and a reveal
            // faster than that cadence pulls the next chunks in early.
            const chunk_frames = @max(1, options.stream_frames_per_chunk);
            const chunk_bytes = @max(1, options.stream_chunk_bytes);
            const next_elapsed = stream_elapsed + animation_dt;
            var due = stream_frames % chunk_frames == 0;
            while (stream_pushed < stream_text.len and
                (due or staging_mod.revealedBytes(
                    edit.text.items,
                    next_elapsed,
                    options.stream_chars_per_second,
                ) >= edit.text.items.len))
            {
                const end = @min(stream_text.len, stream_pushed + chunk_bytes);
                try staging.push(id, stream_text[stream_pushed..end]);
                stream_pushed = end;
                due = false;
            }
            stream_frames += 1;
            stream_elapsed = next_elapsed;
            _ = staging.reveal(id, stream_elapsed, options.stream_chars_per_second);
        }

        // -- 3. cursor-follow targets ---------------------------------------
        const display = h.display();
        const px_size = platform.pixelSize();
        const content_h_px = contentHeightPx(px_size[1], options.font_px);
        const line_h_px = lineHeight(options.font_px);
        const visible_rows = linesOnScreen(px_size[1], options.font_px);
        scroll_top = clampScroll(
            scroll_top,
            display.cursor_line,
            visible_rows,
            display.lines.len,
            scroll_margin_lines,
        );

        // -- 4. arena reset -> build the frame ------------------------------
        _ = frame_arena.reset(.retain_capacity);
        const arena = frame_arena.allocator();
        batcher.reset();

        // Cursor targets are computed from the complete logical cursor line
        // before visible-line culling. X excludes the static content inset;
        // y and scroll remain in document pixel coordinates.
        const cursor_line_text = display.lines[display.cursor_line];
        const prefix = cursor_line_text[0..@min(display.cursor_col, cursor_line_text.len)];
        var cursor_x_target: f32 = 0;
        const prefix_cps = try shape.decode(arena, prefix);
        for (prefix_cps) |cp| cursor_x_target += (try font.glyph(cp, 0.0)).advance;
        const cursor_y_target =
            @as(f32, @floatFromInt(display.cursor_line)) * line_h_px;
        const scroll_y_target = @as(f32, @floatFromInt(scroll_top)) * line_h_px;

        // Document source: while an edit is staged the frame renders its
        // arena-owned preview instead of the harness display list. The
        // preview is PRESENTATION ONLY — the cursor targets above, the scroll
        // policy and every latency sample keep coming from `display`, so
        // nothing here can reach editor history or replay hashes.
        var doc_lines: []const []const u8 = display.lines;
        var doc_starts: []const usize = &.{};
        var staged_window: ?rope_mod.Range = null;
        if (staging.live().len > 0) {
            const preview_bytes = try staging.previewBytes(arena);
            const doc = try splitDocument(arena, preview_bytes);
            doc_lines = doc.lines;
            doc_starts = doc.starts;
            if (staged_edit) |id| {
                if (staging.shadowRange(id)) |range| {
                    staged_window = range;
                    // Nothing revealed yet: (re)seed the span walk from the
                    // shadow itself, so an arriving glyph's codepoint index is
                    // derived from the bytes about to be shaped, never guessed.
                    if (stream_revealed == 0) {
                        const seed = docPointAt(preview_bytes, range.start);
                        stream_line = seed.line;
                        stream_col = seed.col;
                    }
                    // One insert span per codepoint the reveal just exposed:
                    // every arriving character expands from zero width while
                    // its neighbours slide by exactly that advance.
                    var at = @min(range.start + stream_revealed, range.end);
                    while (at < range.end) : (at += 1) {
                        const b = preview_bytes[at];
                        if ((b & 0xC0) == 0x80) continue; // mid-codepoint
                        if (b == '\n') {
                            stream_line += 1;
                            stream_col = 0;
                        } else {
                            _ = animator.begin(.insert, stream_line, stream_col, 1);
                            stream_col += 1;
                        }
                    }
                    stream_revealed = range.end - range.start;
                }
            }
        }

        scroll_spring.retarget(scroll_y_target);
        cursor_x_spring.retarget(cursor_x_target);
        cursor_y_spring.retarget(cursor_y_target);
        scroll_spring.step(animation_dt);
        cursor_x_spring.step(animation_dt);
        cursor_y_spring.step(animation_dt);
        animator.step(animation_dt);

        const visible = visibleLineRange(
            scroll_spring.value,
            doc_lines.len,
            content_h_px,
            line_h_px,
        );
        batcher.pushScissor(.{
            .x = 0,
            .y = contentTopPx(options.font_px),
            .w = @floatFromInt(px_size[0]),
            .h = content_h_px,
        });

        // Animated spans are read into stack arrays, so animation adds no
        // allocation at all to the frame path (perf rule #2). With no live
        // span every line passes an empty slice, which `layoutRun` shapes
        // exactly like the static `layoutLine` path.
        var line_spans: [anim_mod.max_spans]anim_mod.Span = undefined;
        var shaped_spans: [anim_mod.max_spans]shape.Span = undefined;
        for (doc_lines[visible.first..][0..visible.count], visible.first..) |line, line_index| {
            const baseline = lineTopY(
                line_index,
                scroll_spring.value,
                options.font_px,
            ) + baselineOffset(options.font_px);
            const cps = try shape.decode(arena, line);
            const span_count = animator.lineSpans(line_index, &line_spans);
            for (line_spans[0..span_count], 0..) |s, i| {
                // A span's scale doubles as its opacity multiplier, so a
                // glyph fades in exactly as fast as it widens.
                shaped_spans[i] = .{
                    .first = s.first,
                    .count = s.count,
                    .scale = s.scale.value,
                    .alpha = s.scale.value,
                };
            }
            const placed = try shape.layoutRun(
                arena,
                &font,
                cps,
                shaped_spans[0..span_count],
                content_left_px,
                baseline,
            );
            // Revealed-but-uncommitted glyphs are the staged window of this
            // line, mapped from shadow bytes to codepoint indices.
            const staged_cps: CpRange = if (staged_window) |window|
                stagedCodepointRange(line, doc_starts[line_index], window)
            else
                .{ .first = 0, .count = 0 };
            for (placed, 0..) |p, i| {
                if (p.glyph.sprite.w == 0 or p.glyph.sprite.h == 0) continue;
                if (!glyphVisible(p.scale_x, p.glyph.sprite.w, p.alpha)) continue;
                const is_staged = i >= staged_cps.first and
                    i - staged_cps.first < staged_cps.count;
                batcher.glyph(
                    .{
                        .x = p.x,
                        .y = p.y,
                        .w = @as(f32, @floatFromInt(p.glyph.sprite.w)) * p.scale_x,
                        .h = @floatFromInt(p.glyph.sprite.h),
                    },
                    normalizedSpriteUv(
                        p.glyph.sprite,
                        atlas_u_scale,
                        atlas_v_scale,
                    ),
                    scaledColor(if (is_staged) staged_color else text_color, p.alpha),
                );
            }
        }

        // -- 5. caret --------------------------------------------------------
        const caret = renderedCaret(
            cursor_x_spring.value,
            cursor_y_spring.value,
            scroll_spring.value,
            options.font_px,
        );
        const elapsed_ms = (nowNs(io) -| blink_reset_ns) / std.time.ns_per_ms;
        if (blinkVisible(elapsed_ms)) {
            batcher.quad(
                .{ .x = caret.x, .y = caret.y, .w = cursor_width_px, .h = line_h_px },
                cursor_color,
            );
        }

        // -- 6. IME composition --------------------------------------------
        if (platform.composition.text.len > 0) {
            const comp_cps = try shape.decode(arena, platform.composition.text);
            const comp_placed = try shape.layoutLine(
                arena,
                &font,
                comp_cps,
                caret.x,
                caret.y + baselineOffset(options.font_px),
            );
            for (comp_placed) |p| {
                if (p.glyph.sprite.w == 0 or p.glyph.sprite.h == 0) continue;
                batcher.glyph(
                    .{
                        .x = p.x,
                        .y = p.y,
                        .w = @floatFromInt(p.glyph.sprite.w),
                        .h = @floatFromInt(p.glyph.sprite.h),
                    },
                    normalizedSpriteUv(
                        p.glyph.sprite,
                        atlas_u_scale,
                        atlas_v_scale,
                    ),
                    ime_color,
                );
            }
        }
        const scale = windowScale(&platform);
        platform.setCaretArea(
            @intFromFloat(caret.x * scale),
            @intFromFloat(caret.y * scale),
            @intFromFloat(line_h_px * scale),
        );
        batcher.popScissor();

        // -- 7. latency overlay ---------------------------------------------
        const last_stats = renderer.stats();
        const frame_p = ringPercentiles(&frame_ring, &scratch);
        const input_p = ringPercentiles(&input_ring, &scratch);
        var title_buf: [64]u8 = undefined;
        var frame_buf: [96]u8 = undefined;
        var input_buf: [128]u8 = undefined;
        const overlay_lines = [3][]const u8{
            try arena.dupe(u8, formatTitleLine(&title_buf, version)),
            try arena.dupe(u8, formatFrameLine(&frame_buf, frame_p.p50_ns, frame_p.p99_ns, frame_p.max_ns)),
            try arena.dupe(u8, formatInputLine(
                &input_buf,
                input_p.p99_ns,
                @intCast(input_ring.len),
                photonEstimateMs(vsync_hz, last_stats.acquire_wait_ns),
                vsync_hz,
            )),
        };
        for (overlay_lines, 0..) |line, i| {
            const cps = try shape.decode(arena, line);
            const placed = try shape.layoutLine(
                arena,
                &font,
                cps,
                content_left_px,
                top_pad_px + @as(f32, @floatFromInt(i)) * lineHeight(options.font_px) +
                    baselineOffset(options.font_px),
            );
            for (placed) |p| {
                if (p.glyph.sprite.w == 0 or p.glyph.sprite.h == 0) continue;
                batcher.glyph(
                    .{
                        .x = p.x,
                        .y = p.y,
                        .w = @floatFromInt(p.glyph.sprite.w),
                        .h = @floatFromInt(p.glyph.sprite.h),
                    },
                    normalizedSpriteUv(
                        p.glyph.sprite,
                        atlas_u_scale,
                        atlas_v_scale,
                    ),
                    text_color,
                );
            }
        }

        // -- 8. atlas sync + submit -----------------------------------------

        // Every lookup above has now contributed its lazy cache miss. Queue
        // their union before this frame can sample the atlas; keep CPU dirty
        // state intact if queueing fails.
        if (font.dirtyRect()) |dirty| {
            const region: renderer_mod.TextureRegion = .{
                .x = dirty.x,
                .y = dirty.y,
                .width = dirty.width,
                .height = dirty.height,
            };
            try renderer.queueTextureUpdate(
                atlas_texture,
                font.pixels(),
                font.width(),
                font.height(),
                region,
            );
            font.clearDirty();
        }

        const batch = try batcher.finish();
        const clear_color = [4]f32{ 0.07, 0.07, 0.09, 1.0 };
        if (renderer.draw(batch, atlas_texture, clear_color)) |_| {} else |err| {
            meter.onDrop();
            switch (err) {
                // Device loss was recovered internally; texture ids and
                // queued updates died with the old device. Drop this frame and
                // upload the complete current CPU atlas before continuing.
                error.DeviceLost => {
                    try recoverAtlas(&renderer, &atlas_texture, &font);
                    continue;
                },
                else => return err,
            }
        }

        // -- 9. measure ------------------------------------------------------
        const submit_end_ns = renderer.stats().submit_end_ns;
        const frame_end = nowNs(io);
        frames += 1;
        frame_ring.record(frame_end - frame_start);
        if (meter.onSubmit(submit_end_ns)) |delta| input_ring.record(delta);
    }

    const frame_p = ringPercentiles(&frame_ring, &scratch);
    const input_p = ringPercentiles(&input_ring, &scratch);
    const stats: RunStats = .{
        .frames = frames,
        .frame_p50_ns = frame_p.p50_ns,
        .frame_p99_ns = frame_p.p99_ns,
        .frame_max_ns = frame_p.max_ns,
        .input_process_to_submit_p99_ns = input_p.p99_ns,
        .input_sample_count = @intCast(input_ring.len),
        .vsync_hz = vsync_hz,
        .stream_revealed_bytes = stream_revealed,
        .stream_committed = stream_committed,
    };
    var stats_buf: [256]u8 = undefined;
    std.debug.print("{s}\n", .{formatRunStatsLine(&stats_buf, stats)});
    return stats;
}

// ---------------------------------------------------------------------------
// Tests (no window / no GPU — everything below is pure)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "sprite UVs are exact normalized atlas fractions, not raw texels" {
    const sprite: atlas_mod.Sprite = .{ .x = 256, .y = 512, .w = 128, .h = 256 };
    const uv = normalizedSpriteUv(sprite, 1.0 / 1024.0, 1.0 / 2048.0);

    try testing.expectEqual(
        batcher_mod.UvRect{ .u0 = 0.25, .v0 = 0.25, .u1 = 0.375, .v1 = 0.375 },
        uv,
    );
    try testing.expect(uv.u0 != @as(f32, @floatFromInt(sprite.x)));
    try testing.expect(uv.v0 != @as(f32, @floatFromInt(sprite.y)));
}

test "sprite UVs stay within the normalized range at atlas edges" {
    const uv = normalizedSpriteUv(
        .{ .x = 1000, .y = 2000, .w = 24, .h = 48 },
        1.0 / 1024.0,
        1.0 / 2048.0,
    );

    try testing.expectEqual(@as(f32, 0.9765625), uv.u0);
    try testing.expectEqual(@as(f32, 0.9765625), uv.v0);
    try testing.expectEqual(@as(f32, 1.0), uv.u1);
    try testing.expectEqual(@as(f32, 1.0), uv.v1);
    inline for (.{ uv.u0, uv.v0, uv.u1, uv.v1 }) |coordinate| {
        try testing.expect(coordinate >= 0.0);
        try testing.expect(coordinate <= 1.0);
    }
}

test "content geometry reserves the overlay and floors row capacity" {
    try testing.expectEqual(@as(f32, 28.0), lineHeight(20));
    try testing.expectEqual(@as(f32, 22.0), baselineOffset(20));
    try testing.expectEqual(@as(f32, 100.0), contentTopPx(20));
    try testing.expectEqual(@as(f32, 700.0), contentHeightPx(800, 20));
    try testing.expectEqual(@as(f32, 0.0), contentHeightPx(99, 20));
    try testing.expectEqual(@as(usize, 25), linesOnScreen(800, 20));
    try testing.expectEqual(@as(usize, 1), linesOnScreen(127, 20));
    try testing.expectEqual(@as(usize, 1), linesOnScreen(0, 20));
}

test "visibleLineRange intersects animated scroll with the content viewport" {
    const lh: f32 = 28;
    // Integral alignment includes exactly the two intersecting rows.
    try testing.expectEqual(
        LineRange{ .first = 10, .count = 2 },
        visibleLineRange(280, 100, 56, lh),
    );
    // Fractional scroll exposes a partial row at both edges.
    try testing.expectEqual(
        LineRange{ .first = 10, .count = 3 },
        visibleLineRange(280.5, 100, 56, lh),
    );
    // Negative spring positions are clipped against document y=0.
    try testing.expectEqual(
        LineRange{ .first = 0, .count = 2 },
        visibleLineRange(-14, 100, 56, lh),
    );
    // A line beginning exactly at the viewport end does not intersect it.
    try testing.expectEqual(
        LineRange{ .first = 0, .count = 2 },
        visibleLineRange(14, 100, 42, lh),
    );
    // At and beyond the document end, there is no visible document slice.
    try testing.expectEqual(
        LineRange{ .first = 100, .count = 0 },
        visibleLineRange(2800, 100, 56, lh),
    );
    try testing.expectEqual(
        LineRange{ .first = 100, .count = 0 },
        visibleLineRange(3000, 100, 56, lh),
    );
}

test "lineTopY transforms document lines through fractional scroll" {
    try testing.expectEqual(@as(f32, 100), lineTopY(0, 0, 20));
    try testing.expectEqual(@as(f32, 142), lineTopY(2, 14, 20));
}

test "animationDeltaSeconds rejects reversed time and caps stalls" {
    try testing.expectEqual(@as(f32, 0), animationDeltaSeconds(200, 100));
    try testing.expectEqual(@as(f32, 0), animationDeltaSeconds(200, 200));
    try testing.expectApproxEqAbs(
        @as(f32, 0.01),
        animationDeltaSeconds(1_000_000_000, 1_010_000_000),
        0.000001,
    );
    try testing.expectEqual(
        spring_mod.Spring.max_dt_seconds,
        animationDeltaSeconds(1_000_000_000, 10_000_000_000),
    );
}

test "renderedCaret adds content origin and subtracts animated scroll" {
    try testing.expectEqual(
        CaretPoint{ .x = 20.5, .y = 169.5 },
        renderedCaret(12.5, 84, 14.5, 20),
    );
}

test "clampScroll chooses a bounded target row with margin" {
    const los: usize = 28;
    // Cursor above the view: choose a target with the requested top margin.
    try testing.expectEqual(@as(usize, 0), clampScroll(10, 2, los, 100, scroll_margin_lines));
    // Cursor below the view (line 40, view ends at 10+28-1=37): choose the
    // target with the cursor margin lines above the bottom edge.
    try testing.expectEqual(@as(usize, 40 + 1 + scroll_margin_lines - los), clampScroll(10, 40, los, 100, scroll_margin_lines));
    // Cursor comfortably inside: scroll unchanged.
    try testing.expectEqual(@as(usize, 10), clampScroll(10, 20, los, 100, scroll_margin_lines));
    // Scroll clamped to the bottom of the document.
    try testing.expectEqual(@as(usize, 100 - los), clampScroll(10, 99, los, 100, scroll_margin_lines));
    // Degenerate viewport.
    try testing.expectEqual(@as(usize, 0), clampScroll(10, 40, 0, 100, scroll_margin_lines));
    // One-line viewport: margin collapses to 1 row, so the cursor ends up at
    // the first row of the target view.
    try testing.expectEqual(@as(usize, 8), clampScroll(0, 7, 1, 100, scroll_margin_lines));
}

test "cursorPixelX sums advances of codepoints starting within the column" {
    const segments = [_]ByteAdvance{
        .{ .bytes = 2, .advance = 8 }, // é
        .{ .bytes = 4, .advance = 12 }, // 🚀
        .{ .bytes = 1, .advance = 6 }, // a
    };
    try testing.expectEqual(@as(f32, 0), cursorPixelX(&segments, 0));
    try testing.expectEqual(@as(f32, 8), cursorPixelX(&segments, 1)); // mid-codepoint: full advance
    try testing.expectEqual(@as(f32, 8), cursorPixelX(&segments, 2));
    try testing.expectEqual(@as(f32, 20), cursorPixelX(&segments, 3));
    try testing.expectEqual(@as(f32, 26), cursorPixelX(&segments, 7)); // end of line
    try testing.expectEqual(@as(f32, 26), cursorPixelX(&segments, 99)); // clamped
}

test "blinkVisible toggles at the 530ms period boundary" {
    try testing.expect(blinkVisible(0));
    try testing.expect(blinkVisible(529));
    try testing.expect(!blinkVisible(530));
    try testing.expect(!blinkVisible(1059));
    try testing.expect(blinkVisible(1060));
    // Reset semantics: elapsed 0 right after input is always visible.
    try testing.expect(blinkVisible(0));
}

test "LatencyRing keeps the last window in oldest-first order" {
    var ring: LatencyRing = .{};
    for (0..latency_window + 30) |i| ring.record(i);
    try testing.expectEqual(@as(usize, latency_window), ring.len);
    var out: [latency_window]u64 = undefined;
    const n = ring.copy(&out);
    try testing.expectEqual(latency_window, n);
    try testing.expectEqual(@as(u64, 30), out[0]); // oldest survivor
    try testing.expectEqual(@as(u64, 30 + latency_window - 1), out[latency_window - 1]);
}

test "ring percentiles match a naive sort of the same window" {
    var ring: LatencyRing = .{};
    var naive: [250]u64 = undefined;
    var lcg: u32 = 0x1234abcd;
    for (0..250) |i| {
        lcg = lcg *% 1664525 +% 1013904223;
        const ns: u64 = @as(u64, lcg % 5_000_000) + 100_000;
        ring.record(ns);
        naive[i] = ns;
    }
    var naive_sorted: [latency_window]u64 = undefined;
    @memcpy(naive_sorted[0..], naive[250 - latency_window ..][0..latency_window]);
    std.mem.sort(u64, &naive_sorted, {}, std.sort.asc(u64));

    var scratch: [latency_window]u64 = undefined;
    const got = ringPercentiles(&ring, &scratch);
    try testing.expectEqual(nearestRank(&naive_sorted, 50), got.p50_ns);
    try testing.expectEqual(nearestRank(&naive_sorted, 99), got.p99_ns);
    try testing.expectEqual(naive_sorted[latency_window - 1], got.max_ns);
}

test "nearestRank is the ceil(p*n/100)-th smallest sample" {
    const samples = [_]u64{ 10, 20, 30, 40, 50, 60, 70, 80, 90, 100 };
    try testing.expectEqual(@as(u64, 50), nearestRank(&samples, 50));
    try testing.expectEqual(@as(u64, 100), nearestRank(&samples, 99));
    try testing.expectEqual(@as(u64, 100), nearestRank(&samples, 100));
    try testing.expectEqual(@as(u64, 10), nearestRank(&samples, 1));
    try testing.expectEqual(@as(u64, 0), nearestRank(&[_]u64{}, 50));
}

test "InputProcessSubmitMeter records one sample per successful input frame and drops failures" {
    var meter: InputProcessSubmitMeter = .{};
    // No accepted input means no measurement.
    try testing.expectEqual(@as(?u64, null), meter.onSubmit(1_000));
    // Multiple accepted events in one frame still produce one sample.
    meter.onInputProcessed(2, 500);
    try testing.expectEqual(@as(?u64, 700), meter.onSubmit(1_200));
    try testing.expectEqual(@as(?u64, null), meter.onSubmit(2_000));
    // A dropped frame cannot leak its start into a later successful submit.
    meter.onInputProcessed(1, 3_000);
    meter.onDrop();
    try testing.expectEqual(@as(?u64, null), meter.onSubmit(4_000));
    // The meter remains usable after a drop.
    meter.onInputProcessed(1, 4_500);
    try testing.expectEqual(@as(?u64, 500), meter.onSubmit(5_000));
    // Zero appended events do not arm the meter.
    meter.onInputProcessed(0, 6_000);
    try testing.expectEqual(@as(?u64, null), meter.onSubmit(7_000));
}

test "overlay lines render exact expected substrings" {
    var title_buf: [64]u8 = undefined;
    const title = formatTitleLine(&title_buf, version);
    try testing.expect(std.mem.startsWith(u8, title, "nitro "));
    try testing.expect(std.mem.endsWith(u8, title, version));

    var frame_buf: [96]u8 = undefined;
    const frame_line = formatFrameLine(&frame_buf, 1_500_000, 9_990_000, 20_000_000);
    try testing.expectEqualStrings("frame p50 1.50ms p99 9.99ms max 20.00ms", frame_line);

    var input_buf: [128]u8 = undefined;
    const input_line = formatInputLine(&input_buf, 1_000_000, 7, photonEstimateMs(200.0, 0), 200.0);
    try testing.expectEqualStrings(
        "input-process->submit p99 1.00ms (measured, n=7) | photon ~5.00ms (est @ 200Hz)",
        input_line,
    );
    const empty_input_line = formatInputLine(&input_buf, 99_000_000, 0, photonEstimateMs(200.0, 0), 200.0);
    try testing.expectEqualStrings(
        "input-process->submit p99 n/a (n=0) | photon ~5.00ms (est @ 200Hz)",
        empty_input_line,
    );
}

test "stderr stats expose the input ring sample count and render empty as n/a" {
    var stats: RunStats = .{
        .frames = 360,
        .frame_p50_ns = 500_000,
        .frame_p99_ns = 1_190_000,
        .frame_max_ns = 2_000_000,
        .input_process_to_submit_p99_ns = 650_000,
        .input_sample_count = 120,
        .vsync_hz = 200,
    };
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "nitro: frames=360 frame p50=0.50ms p99=1.19ms max=2.00ms input-process->submit p99=0.65ms input_samples=120 vsync=200Hz",
        formatRunStatsLine(&buf, stats),
    );

    stats.input_process_to_submit_p99_ns = 99_000_000;
    stats.input_sample_count = 0;
    try testing.expectEqualStrings(
        "nitro: frames=360 frame p50=0.50ms p99=1.19ms max=2.00ms input-process->submit p99=n/a input_samples=0 vsync=200Hz",
        formatRunStatsLine(&buf, stats),
    );
}

test "the stats line grows a stream segment only for a stream run" {
    var stats: RunStats = .{
        .frames = 360,
        .frame_p50_ns = 500_000,
        .frame_p99_ns = 1_190_000,
        .frame_max_ns = 2_000_000,
        .input_process_to_submit_p99_ns = 650_000,
        .input_sample_count = 120,
        .vsync_hz = 200,
    };
    var buf: [256]u8 = undefined;
    const without = formatRunStatsLine(&buf, stats);
    try testing.expect(std.mem.indexOf(u8, without, "stream_") == null);

    stats.stream_revealed_bytes = 41;
    stats.stream_committed = true;
    try testing.expectEqualStrings(
        "nitro: frames=360 frame p50=0.50ms p99=1.19ms max=2.00ms input-process->submit p99=0.65ms input_samples=120 vsync=200Hz stream_revealed=41B stream_committed=true",
        formatRunStatsLine(&buf, stats),
    );

    // An abandoned stream is reported as revealed-but-uncommitted, never as
    // absent: a stale drop must not look like a run that never streamed.
    stats.stream_committed = false;
    try testing.expect(std.mem.endsWith(
        u8,
        formatRunStatsLine(&buf, stats),
        "stream_revealed=41B stream_committed=false",
    ));

    // No room for the tail: the head survives instead of the line vanishing.
    var tight: [130]u8 = undefined;
    stats.stream_committed = true;
    const clipped = formatRunStatsLine(&tight, stats);
    try testing.expect(std.mem.startsWith(u8, clipped, "nitro: frames=360"));
    try testing.expect(std.mem.indexOf(u8, clipped, "stream_") == null);
}

test "photonEstimateMs is vblank math floored at zero" {
    try testing.expectApproxEqAbs(@as(f32, 5.0), photonEstimateMs(200.0, 0), 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 3.0), photonEstimateMs(200.0, 2_000_000), 0.0001);
    try testing.expectEqual(@as(f32, 0), photonEstimateMs(200.0, 10_000_000)); // floor
    try testing.expectEqual(@as(f32, 0), photonEstimateMs(0, 0));
    try testing.expectEqual(@as(f32, 0), photonEstimateMs(std.math.nan(f32), 0));
}

test "splitDocument matches the harness display split and records byte offsets" {
    const doc = try splitDocument(testing.allocator, "fn main() {\n    x\n}\n");
    defer testing.allocator.free(doc.lines);
    defer testing.allocator.free(doc.starts);

    // A trailing newline yields a final empty line, exactly like the harness.
    try testing.expectEqual(@as(usize, 4), doc.lines.len);
    try testing.expectEqualStrings("fn main() {", doc.lines[0]);
    try testing.expectEqualStrings("    x", doc.lines[1]);
    try testing.expectEqualStrings("}", doc.lines[2]);
    try testing.expectEqualStrings("", doc.lines[3]);
    try testing.expectEqualSlices(usize, &.{ 0, 12, 18, 20 }, doc.starts);

    const empty = try splitDocument(testing.allocator, "");
    defer testing.allocator.free(empty.lines);
    defer testing.allocator.free(empty.starts);
    try testing.expectEqual(@as(usize, 1), empty.lines.len);
    try testing.expectEqual(@as(usize, 0), empty.starts[0]);
}

test "docPointAt counts lines and codepoint columns, not bytes" {
    const text = "aé🚀\nxy";
    try testing.expectEqual(DocPoint{ .line = 0, .col = 0 }, docPointAt(text, 0));
    try testing.expectEqual(DocPoint{ .line = 0, .col = 1 }, docPointAt(text, 1));
    // Inside the 2-byte 'é': its continuation byte adds no column.
    try testing.expectEqual(DocPoint{ .line = 0, .col = 2 }, docPointAt(text, 2));
    try testing.expectEqual(DocPoint{ .line = 0, .col = 2 }, docPointAt(text, 3));
    // End of line 0: 3 codepoints.
    try testing.expectEqual(DocPoint{ .line = 0, .col = 3 }, docPointAt(text, 7));
    // Past the newline the column restarts.
    try testing.expectEqual(DocPoint{ .line = 1, .col = 0 }, docPointAt(text, 8));
    try testing.expectEqual(DocPoint{ .line = 1, .col = 2 }, docPointAt(text, 10));
    // Offsets past the end clamp instead of reading out of bounds.
    try testing.expectEqual(DocPoint{ .line = 1, .col = 2 }, docPointAt(text, 999));
}

test "stagedCodepointRange maps a document byte window to line codepoints" {
    // Document: "ab\ncdéf\n" — line 1 starts at byte 3 and holds 4 codepoints.
    const line = "cdéf";
    // Window covering "dé" (bytes 4..7).
    try testing.expectEqual(
        CpRange{ .first = 1, .count = 2 },
        stagedCodepointRange(line, 3, .{ .start = 4, .end = 7 }),
    );
    // A window ending mid-codepoint still stages the codepoint it starts in.
    try testing.expectEqual(
        CpRange{ .first = 2, .count = 1 },
        stagedCodepointRange(line, 3, .{ .start = 5, .end = 6 }),
    );
    // Whole line.
    try testing.expectEqual(
        CpRange{ .first = 0, .count = 4 },
        stagedCodepointRange(line, 3, .{ .start = 0, .end = 99 }),
    );
    // Untouched line: no staged run at all.
    try testing.expectEqual(
        CpRange{ .first = 0, .count = 0 },
        stagedCodepointRange(line, 3, .{ .start = 0, .end = 3 }),
    );
    // Empty window.
    try testing.expectEqual(
        CpRange{ .first = 0, .count = 0 },
        stagedCodepointRange(line, 3, .{ .start = 5, .end = 5 }),
    );
}

test "scaledColor multiplies alpha only and is identity at full opacity" {
    try testing.expectEqual(text_color, scaledColor(text_color, 1.0));
    try testing.expectEqual(
        [4]u8{ 0xD8, 0xD8, 0xDC, 128 },
        scaledColor(text_color, 0.5),
    );
    try testing.expectEqual(
        [4]u8{ 0x7A, 0xB8, 0xF0, 0 },
        scaledColor(staged_color, 0.0),
    );
    // Out-of-range and non-finite factors clamp instead of wrapping.
    try testing.expectEqual(text_color, scaledColor(text_color, 4.0));
    try testing.expectEqual(
        [4]u8{ 0xD8, 0xD8, 0xDC, 0 },
        scaledColor(text_color, -1.0),
    );
    try testing.expectEqual(text_color, scaledColor(text_color, std.math.nan(f32)));
}

test "glyphVisible drops sub-quarter-pixel and fully transparent quads" {
    try testing.expect(glyphVisible(1.0, 12, 1.0));
    // A span at 3% of a 12px sprite is still a quarter pixel wide.
    try testing.expect(glyphVisible(0.03, 12, 1.0));
    try testing.expect(!glyphVisible(0.01, 12, 1.0));
    try testing.expect(!glyphVisible(0.0, 12, 1.0));
    try testing.expect(!glyphVisible(1.0, 12, 0.0));
    try testing.expect(!glyphVisible(std.math.nan(f32), 12, 1.0));
    try testing.expect(!glyphVisible(1.0, 12, std.math.nan(f32)));
}
