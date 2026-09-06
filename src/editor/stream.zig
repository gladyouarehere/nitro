//! editor/stream — the Phase 2 "fluidity" definition-of-done harnesses:
//! scripted streaming insertion-expand and deletion-collapse, driven
//! headlessly through the real stack (`EditorState` + `staging.Staging` +
//! `anim.Animator` + `shape.layoutRun`) and measured instead of eyeballed.
//!
//! Deterministic by construction: time enters exclusively as a fixed f32
//! delta from `Options.dt_seconds` or `CollapseOptions.dt_seconds`. No clock,
//! timer, timestamp, or frame pacer is read anywhere in this file, so equal
//! options produce bit-identical statistics. Presentation state never enters
//! the deterministic core: reveal/collapse and springs stay outside history,
//! while each document mutation is exactly one `Staging.commit` through the
//! command layer (decision #15).
//!
//! What is measured, and why those numbers are the DoD
//! ---------------------------------------------------------------------------
//! Perf rule #4 (no reflow during animation) is three separate claims, so the
//! harness reports three separate numbers, all computed from consecutive
//! frames' geometry:
//!
//! - `max_prefix_pen_step_px` — motion of the text that PRECEDES an animating
//!   span. This is the hard one and it must be exactly `0.0`: an expanding
//!   glyph is only allowed to push what follows it. `runScripted` asserts it.
//! - `vertical_shift_frames` — frames in which a glyph that kept its identity
//!   AND its line changed `y`. Vertical placement is a pure function of the
//!   baseline and `bearing_y` and is never scaled, so this must stay 0; a
//!   revealed newline does add a line to the document, and glyphs that move to
//!   a new line index are content motion, not animation, and are excluded.
//! - `nonmonotonic_frames` + `max_pen_step_px` — the pen sequence of every
//!   line stays non-decreasing (no glyph ever crosses backwards over its
//!   neighbour) and no single frame teleports the pen.
//!
//! Frame-to-frame comparison is keyed by each glyph's *identity* — its byte
//! offset in the staged preview, mapped through the one insertion the frame
//! performed — never by glyph index. A revealed codepoint re-indexes the whole
//! tail of its line, so index-keyed comparison would measure the insertion
//! (a whole advance width) instead of the motion (a spring increment).
//!
//! The continuous quantity is the PEN, `x - bearing_x * scale_x`, never the
//! raw quad origin `x`: `bearing_x` is the integer bitmap-box origin baked per
//! subpixel bucket, so `x` legitimately snaps by up to one texel when the pen
//! fraction crosses a bucket boundary while the ink moves smoothly (risk #3,
//! and see `shape.zig`'s header).
//!
//! Perf rule #2 (no allocation on the frame path) is measured too: every
//! per-frame allocation comes from one `ArenaAllocator` that is reset with
//! `.retain_capacity`, and `arena_growth_frames` counts steady-state frames
//! (after `warmup_frames`) whose capacity had to grow. Zero means steady-state
//! frames are heap-neutral. The frame-to-frame measurement buffers are
//! long-lived and pre-reserved for the same reason.
//!
//! And the commit boundary is the point of the whole exercise: the commit is
//! gated on `animator.atRest()`, so the animator is provably empty when it
//! fires, and the frames measured after it (`post_commit_frames`) fold into
//! `max_pen_step_px` across the boundary — a reflowing commit cannot hide.
//! `final_matches_static` then pins what the frame loop cannot: the committed
//! bytes are exactly `base` with `text` inserted at `at`, and the commit only
//! fired at rest. The commit is therefore a visual no-op — the
//! staged->commit morph endpoint, not a reflow — measured, not assumed.
//!
//! Springs only (perf rule #5): all motion is `anim.Animator`'s critically
//! damped springs. There is no easing curve, duration or keyframe here.
//!
//! Both halves of the layout-stable animation layer are scripted in this one
//! module. The EXPAND half is the streaming insert (`runScripted`): text
//! arrives and every revealed codepoint widens from zero width. The SHRINK
//! half is the deletion collapse (`runCollapse`): a staged pure deletion whose
//! doomed range shrinks to zero width in place while its neighbours slide left
//! by exactly the advance width it gives up, and only then commits.
//!
//! The shrink scenario renders the ORIGINAL document text with a collapsing
//! span over the doomed codepoints — never the deletion preview. `stage(start,
//! end, "")` represents the pending transaction with the range already absent
//! from previews, so the original bytes must remain the render source until
//! exact scale-0 rest. The commit then swaps to the shortened document; what
//! `final_matches_shortened` proves is that this costs not one pixel.

const std = @import("std");
const state = @import("state.zig");
const staging = @import("staging.zig");
const atlas = @import("../text/atlas.zig");
const shape = @import("../text/shape.zig");
const anim = @import("../ui/root.zig").anim;

/// Script for one run. Every field is presentation-side; none of it reaches
/// the document except `base`/`text`/`at`, which describe the edit itself.
pub const Options = struct {
    /// Document the demo starts from (seeded as one plain insert).
    base: []const u8 = "fn main() void {\n    // nitro\n}\n",
    /// Byte offset in `base` where the stream is staged.
    at: usize = 21,
    /// Text the simulated model streams in.
    text: []const u8 = "\n    print(\"hello from a streamed edit\");",
    /// Bytes per simulated SSE chunk.
    chunk_bytes: usize = 4,
    /// Frames between chunks. The feed pulls ahead of this cadence when the
    /// reveal schedule would otherwise drain the stream (see `drive`).
    frames_per_chunk: usize = 2,
    /// Typewriter reveal rate handed to `Staging.reveal`.
    chars_per_second: f32 = 60.0,
    /// Fixed frame delta: deterministic, and the only notion of time here.
    dt_seconds: f32 = 1.0 / 60.0,
    /// Hard stop, so a misconfigured script cannot run forever.
    max_frames: usize = 900,
    /// Pixel height the `Atlas` handed to `runScripted` was built at.
    font_px: u32 = 20,
};

/// Everything one run proves, as numbers.
pub const Stats = struct {
    /// Frames executed (>= 1 unless `max_frames` was 0).
    frames: usize,
    /// Spans opened — one per revealed codepoint.
    spans_opened: usize,
    /// Bytes of `Options.text` the typewriter revealed.
    revealed_bytes: usize,
    /// Whether the staged edit reached `Staging.commit`.
    committed: bool,
    /// Largest single-frame pen motion of any glyph, in pixels.
    max_pen_step_px: f32,
    /// Largest single-frame pen motion of any glyph preceding every live span
    /// on its line. Perf rule #4: exactly `0.0`.
    max_prefix_pen_step_px: f32,
    /// Frames whose per-line pen sequence was not non-decreasing.
    nonmonotonic_frames: usize,
    /// Frames in which an identity-preserved glyph moved vertically.
    vertical_shift_frames: usize,
    /// Whether the run committed with the animator at rest and the committed
    /// document holds exactly `base` with `text` inserted at `at`. The
    /// no-op proof itself is measured, not asserted here: `max_pen_step_px`
    /// spans the commit boundary (see `post_commit_frames`).
    final_matches_static: bool,
    /// Peak live spans in one frame; never exceeds `anim.max_spans`.
    peak_spans: usize,
    /// Peak frame-arena capacity, in bytes.
    peak_frame_arena_bytes: usize,
    /// Steady-state frames (after `warmup_frames`) that grew the arena.
    arena_growth_frames: usize,
};

/// Script for one deletion collapse. Presentation-side except `base` and the
/// range, which describe the edit itself.
pub const CollapseOptions = struct {
    base: []const u8 = "const before = 1; const doomed = 2; const after = 3;",
    /// Byte range of `base` that collapses. Must be inside one line.
    start: usize = 18,
    end: usize = 36,
    dt_seconds: f32 = 1.0 / 60.0,
    max_frames: usize = 300,
    font_px: u32 = 20,
};

/// Everything one collapse run proves, as numbers.
pub const CollapseStats = struct {
    frames: usize,
    collapsed_codepoints: usize,
    /// Max |Δpen| of any glyph BEFORE the collapsing range. MUST be 0.
    max_prefix_pen_step_px: f32,
    /// Max |Δpen| of any single frame for the glyphs that slide.
    max_follower_pen_step_px: f32,
    /// Total distance the followers slid over the whole collapse.
    follower_slide_px: f32,
    /// Static advance width of the collapsing range.
    range_advance_px: f32,
    nonmonotonic_frames: usize,
    vertical_shift_frames: usize,
    /// At rest the animated layout equals the static layout of the document
    /// with the range deleted.
    final_matches_shortened: bool,
    committed: bool,
};

/// Left inset of the text column, in pixels. Layout constants are local to
/// this module on purpose: the harness measures the animation, not `run.zig`'s
/// window chrome, and must not depend on it.
const content_left: f32 = 8.0;

/// Frames excluded from the arena-growth measurement. The first frames may
/// legitimately discover the working-set size; only steady state is required
/// to be heap-neutral.
const warmup_frames: usize = 30;

/// Frames run after the commit, so the "commit reflows nothing" claim is
/// measured across the commit boundary instead of assumed.
const post_commit_frames: usize = 4;

/// Frame-arena reserve per document byte. A document byte is at most one
/// codepoint, hence at most one `shape.PlacedGlyph` (~40 B) plus one `u21`
/// (4 B) plus its preview-byte storage; the `ArrayList` growth inside decode,
/// layout, and Rope byte copies can leave additional arena capacity behind.
/// 256 B/byte is several times that worst case, so the arena is sized once
/// here and never grows in the loop.
const arena_bytes_per_doc_byte: usize = 256;

/// Floor for the frame-arena reserve: even an empty script needs room for the
/// batch of small allocations one frame makes.
const arena_reserve_floor: usize = 16 * 1024;

/// One glyph's identity and geometry within one frame.
const Sample = struct {
    /// Byte offset of the glyph's first byte in the text that was laid out:
    /// the glyph's identity across frames (see `compare`).
    offset: usize,
    /// Line index the glyph was laid out on.
    line: usize,
    /// Continuous pen position, `x - bearing_x * scale_x`. Every motion claim
    /// in this file is made about this number and never about `x`.
    pen: f32,
    /// Top-left draw x, exactly as laid out. Snaps by up to one texel when the
    /// pen crosses a subpixel bucket, so it is only ever compared for
    /// bit-identity across a commit, never differenced across frames.
    x: f32,
    /// Top-left draw y, exactly as laid out.
    y: f32,
    /// Horizontal scale the glyph was drawn at; `0.0` means it collapsed away.
    scale_x: f32,
    /// Opacity multiplier the glyph was drawn at.
    alpha: f32,
    /// Whether the glyph precedes every live span on its line.
    prefix: bool,
};

/// Position of a byte offset inside the text being laid out.
const Position = struct { line: usize, codepoint: usize };

/// What one frame moved relative to its predecessor.
const FrameDelta = struct {
    pen_step: f32 = 0.0,
    prefix_pen_step: f32 = 0.0,
    vertical_shift: bool = false,
};

/// Where one frame's `shape.Span` list comes from.
///
/// The streaming scenario reads the live pool: spans are born and retired
/// while the text under them changes, so only the animator knows the truth.
/// The collapse scenario supplies the list itself, because the frame in which
/// a collapse ENDS must still be laid out with the settled span:
/// `anim.Animator.step` retires a span the moment its spring reaches its exact
/// target, so a `.delete` span's final `scale = 0.0` is never readable through
/// `lineSpans` — and simply dropping the span would snap the doomed glyphs
/// back to full width for one frame, which is the exact reflow this harness
/// exists to forbid.
const SpanSource = union(enum) {
    /// The live span pool, queried per line.
    pool: *const anim.Animator,
    /// Fixed spans for exactly one line; every other line is unanimated.
    fixed: struct { line: usize, spans: []const shape.Span },

    /// The spans covering `line_index`, sorted ascending by `first` and
    /// non-overlapping — `shape.Span`'s contract. `scratch` and `out` are the
    /// caller's stack storage, so this never allocates (perf rule #2).
    fn forLine(
        self: SpanSource,
        line_index: usize,
        scratch: *[anim.max_spans]anim.Span,
        out: *[anim.max_spans]shape.Span,
    ) []const shape.Span {
        switch (self) {
            .pool => |animator| {
                const count = animator.lineSpans(line_index, scratch);
                // anim.Span -> shape.Span is re-mapped here and in run.zig on
                // purpose: it is the deliberate layer boundary (anim must not
                // import shape).
                for (scratch[0..count], 0..) |span, i| {
                    // A span's scale is also its opacity: text fades in
                    // exactly as fast as it widens, and out as fast as it
                    // narrows.
                    out[i] = .{
                        .first = span.first,
                        .count = span.count,
                        .scale = span.scale.value,
                        .alpha = span.scale.value,
                    };
                }
                return out[0..count];
            },
            .fixed => |fixed| {
                if (fixed.line != line_index) return out[0..0];
                return fixed.spans;
            },
        }
    }
};

/// Runs the scripted demo against an already-built atlas and returns what it
/// measured. `font` must have been built at `options.font_px`.
///
/// Owns its own `EditorState`: the document is created from `options.base`,
/// streamed into, committed and dropped. Errors propagate — an out-of-range
/// `options.at` is `error.OutOfBounds` from `Staging.stage`, not a clamp.
pub fn runScripted(allocator: std.mem.Allocator, font: *atlas.Atlas, options: Options) !Stats {
    var editor = state.EditorState.init(allocator);
    defer editor.deinit();
    try seed(&editor, options);
    return drive(&editor, font, options);
}

/// Loads a font and bakes its atlas at `font_px`, warm for printable ASCII.
/// The duplicated font-load half of `runWithFont`/`runCollapseWithFont`.
///
/// Returns the font bytes together with the atlas because the atlas only
/// borrows them (`atlas.Atlas.font_bytes`): the caller must keep the bytes
/// alive for exactly as long as the atlas, freeing them after `deinit`.
fn loadAtlas(
    allocator: std.mem.Allocator,
    io: std.Io,
    font_path: []const u8,
    font_px: u32,
) !struct { bytes: []u8, atlas: atlas.Atlas } {
    const font_bytes = std.Io.Dir.cwd().readFileAlloc(
        io,
        font_path,
        allocator,
        std.Io.Limit.limited(64 * 1024 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.FontNotFound,
        else => return err,
    };
    errdefer allocator.free(font_bytes);

    var font = try atlas.Atlas.init(allocator, font_bytes, font_px);
    errdefer font.deinit();
    try font.warmPrintableAscii();
    return .{ .bytes = font_bytes, .atlas = font };
}

/// Loads a font, builds the atlas at `options.font_px` and runs the demo.
/// The CLI entry point; `error.FontNotFound` for a missing font file.
pub fn runWithFont(
    allocator: std.mem.Allocator,
    io: std.Io,
    font_path: []const u8,
    options: Options,
) !Stats {
    var loaded = try loadAtlas(allocator, io, font_path, options.font_px);
    defer allocator.free(loaded.bytes);
    defer loaded.atlas.deinit();
    return runScripted(allocator, &loaded.atlas, options);
}

/// One-line summary of a run, for stderr. Truncates to an empty slice rather
/// than failing (same contract as `run.zig`'s formatters); fits in 256 bytes.
pub fn formatStatsLine(buf: []u8, stats: Stats) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "stream: frames={d} revealed={d}B spans={d} peak_spans={d} committed={} " ++
            "pen_step_max={d:.4}px prefix_step_max={d:.4}px nonmonotonic={d} vshift={d} " ++
            "static_match={} arena_peak={d}B arena_growth={d}",
        .{
            stats.frames,
            stats.revealed_bytes,
            stats.spans_opened,
            stats.peak_spans,
            stats.committed,
            stats.max_pen_step_px,
            stats.max_prefix_pen_step_px,
            stats.nonmonotonic_frames,
            stats.vertical_shift_frames,
            stats.final_matches_static,
            stats.peak_frame_arena_bytes,
            stats.arena_growth_frames,
        },
    ) catch buf[0..0];
}

/// Runs the scripted deletion collapse against an already-built atlas and
/// returns what it measured. `font` must have been built at
/// `options.font_px`.
///
/// Owns its own `EditorState`: the document is created from `options.base`,
/// collapsed, committed and dropped. Bad bounds propagate `error.OutOfBounds`
/// from staging; a range crossing a newline is `error.MultilineCollapse`.
pub fn runCollapse(
    allocator: std.mem.Allocator,
    font: *atlas.Atlas,
    options: CollapseOptions,
) !CollapseStats {
    var editor = state.EditorState.init(allocator);
    defer editor.deinit();
    // Seeded exactly like the streaming scenario — one plain insert — so a
    // non-empty collapse commit is the second and only other history entry.
    try seed(&editor, .{ .base = options.base, .at = options.start });
    return driveCollapse(&editor, font, options);
}

/// Loads a font, builds the atlas at `options.font_px` and runs the collapse.
/// The CLI entry point; `error.FontNotFound` for a missing font file.
pub fn runCollapseWithFont(
    allocator: std.mem.Allocator,
    io: std.Io,
    font_path: []const u8,
    options: CollapseOptions,
) !CollapseStats {
    var loaded = try loadAtlas(allocator, io, font_path, options.font_px);
    defer allocator.free(loaded.bytes);
    defer loaded.atlas.deinit();
    return runCollapse(allocator, &loaded.atlas, options);
}

/// One-line summary of a collapse run, for stderr. Truncates to an empty
/// slice rather than failing (same contract as `formatStatsLine`); fits in
/// 256 bytes.
pub fn formatCollapseStatsLine(buf: []u8, stats: CollapseStats) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "collapse: frames={d} collapsed={d}cp prefix_step_max={d:.4}px " ++
            "follower_step_max={d:.4}px slide={d:.4}px range_advance={d:.4}px " ++
            "nonmonotonic={d} vshift={d} shortened_match={} committed={}",
        .{
            stats.frames,
            stats.collapsed_codepoints,
            stats.max_prefix_pen_step_px,
            stats.max_follower_pen_step_px,
            stats.follower_slide_px,
            stats.range_advance_px,
            stats.nonmonotonic_frames,
            stats.vertical_shift_frames,
            stats.final_matches_shortened,
            stats.committed,
        },
    ) catch buf[0..0];
}

/// Seeds `editor` with `options.base` and parks the cursor at `options.at`:
/// the state the demo starts from. One plain insert, so the stream's commit is
/// the second and only other history entry.
fn seed(editor: *state.EditorState, options: Options) !void {
    try editor.insertText(options.base);
    try editor.cursorTo(@min(options.at, editor.buffer.length()));
}

/// The frame loop. `editor` must already hold `options.base` (see `seed`);
/// exposed to the tests in this file so they can inspect the document, the
/// history generation and undo after the commit.
fn drive(editor: *state.EditorState, font: *atlas.Atlas, options: Options) !Stats {
    const allocator = editor.allocator;

    var pool = staging.Staging.init(allocator, editor);
    defer pool.deinit();
    var animator = anim.Animator.init(.{});

    // The frame path's only allocator. Reserved once up front, then reset with
    // `.retain_capacity` every frame, so steady-state frames are heap-neutral
    // (perf rule #2) and `arena_growth_frames` can prove it.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const doc_bytes = options.base.len + options.text.len;
    const reserve = doc_bytes * arena_bytes_per_doc_byte + arena_reserve_floor;
    _ = try arena.allocator().alloc(u8, reserve);
    _ = arena.reset(.retain_capacity);

    // Previous/current frame geometry. Long-lived and pre-reserved: the
    // measurement must not itself allocate on the frame path, and the previous
    // frame's pens must outlive the arena reset that starts the next frame.
    var front: std.ArrayList(Sample) = .empty;
    defer front.deinit(allocator);
    var back: std.ArrayList(Sample) = .empty;
    defer back.deinit(allocator);
    try front.ensureTotalCapacity(allocator, doc_bytes + 1);
    try back.ensureTotalCapacity(allocator, doc_bytes + 1);
    var prev = &front;
    var now = &back;
    var have_prev = false;

    const id = try pool.stage(options.at, options.at, "");
    try pool.reserve(id, options.text.len);
    const cadence = @max(options.frames_per_chunk, 1);
    const chunk = @max(options.chunk_bytes, 1);

    var stats: Stats = .{
        .frames = 0,
        .spans_opened = 0,
        .revealed_bytes = 0,
        .committed = false,
        .max_pen_step_px = 0.0,
        .max_prefix_pen_step_px = 0.0,
        .nonmonotonic_frames = 0,
        .vertical_shift_frames = 0,
        .peak_spans = 0,
        .final_matches_static = false,
        .peak_frame_arena_bytes = 0,
        .arena_growth_frames = 0,
    };

    var elapsed: f32 = 0.0;
    var pushed: usize = 0;
    var committed = false;
    var post_commit: usize = 0;
    var arena_peak = arena.queryCapacity();

    var frame: usize = 0;
    while (frame < options.max_frames) : (frame += 1) {
        _ = arena.reset(.retain_capacity);
        const frame_arena = arena.allocator();
        elapsed += options.dt_seconds;

        var revealed_before: usize = 0;
        var revealed_now: usize = 0;
        var preview_start = options.at;

        if (!committed) {
            // 1. Feed. The scripted cadence first, then as many extra chunks
            // as the reveal schedule demands: a stream that runs dry ENDS
            // (`Staging` flips `.streaming` -> `.staged`) and cannot resume,
            // so the producer must always stay strictly ahead of the reveal.
            if (frame % cadence == 0) pushed = try feed(&pool, id, options.text, pushed, chunk);
            const want = staging.revealedBytes(options.text, elapsed, options.chars_per_second);
            while (pushed < options.text.len and pushed <= want) {
                pushed = try feed(&pool, id, options.text, pushed, chunk);
            }
            if (pushed == options.text.len and !pool.get(id).?.terminal_received) try pool.finish(id);

            // 2. Reveal, then open one span per newly revealed codepoint so
            // each arriving character expands from zero width.
            const edit = pool.get(id).?;
            revealed_before = edit.visible;
            revealed_now = pool.reveal(id, elapsed, options.chars_per_second);
            if (pool.shadowRange(id)) |range| preview_start = range.start;
            stats.revealed_bytes = revealed_now;
        }

        const preview_bytes = try pool.previewBytes(frame_arena);

        if (revealed_now > revealed_before) {
            const text = pool.get(id).?.text.items;
            var byte = revealed_before;
            while (byte < revealed_now) {
                // Read the span's line/codepoint index from the preview about
                // to be shaped, never guess it from the document offset.
                // Reveals append at the frontier, so existing spans never
                // need re-indexing; a revealed newline covers no glyph.
                const position = textPosition(preview_bytes, preview_start + byte);
                _ = animator.begin(.insert, position.line, position.codepoint, 1);
                stats.spans_opened += 1;
                byte += std.unicode.utf8ByteSequenceLength(text[byte]) catch 1;
            }
        }

        // 3. Animate. One step per frame, from the frame's own fixed delta.
        animator.step(options.dt_seconds);
        stats.peak_spans = @max(stats.peak_spans, animator.active().len);

        // 4./5. Lay the staged preview out and compare consecutive frames.
        const monotone = try layoutFrame(
            frame_arena,
            allocator,
            font,
            preview_bytes,
            .{ .pool = &animator },
            options.font_px,
            now,
        );
        if (!monotone) stats.nonmonotonic_frames += 1;
        if (have_prev) {
            const delta = compare(
                prev.items,
                now.items,
                preview_start + revealed_before,
                revealed_now - revealed_before,
            );
            stats.max_pen_step_px = @max(stats.max_pen_step_px, delta.pen_step);
            stats.max_prefix_pen_step_px = @max(stats.max_prefix_pen_step_px, delta.prefix_pen_step);
            if (delta.vertical_shift) stats.vertical_shift_frames += 1;
        }
        std.mem.swap(*std.ArrayList(Sample), &prev, &now);
        have_prev = true;

        const capacity = arena.queryCapacity();
        stats.peak_frame_arena_bytes = @max(stats.peak_frame_arena_bytes, capacity);
        // "Grew" means "exceeded every earlier frame", so a capacity that
        // merely oscillates around a retained size is not miscounted.
        if (frame >= warmup_frames and capacity > arena_peak) stats.arena_growth_frames += 1;
        arena_peak = @max(arena_peak, capacity);
        stats.frames = frame + 1;

        // 6. Commit, once the whole text is pushed, fully revealed and every
        // span has settled. That ordering is what makes the commit a no-op on
        // screen; committing mid-animation would relayout under the user.
        if (!committed) {
            if (pool.get(id)) |edit| {
                if (pushed == options.text.len and
                    edit.visible == edit.text.items.len and
                    animator.atRest())
                {
                    try pool.commit(id);
                    committed = true;
                    stats.committed = true;
                }
            }
        } else {
            post_commit += 1;
            if (post_commit >= post_commit_frames) break;
        }
    }

    // 7. Pin what the frame loop cannot assert directly: the committed bytes
    // and the at-rest commit gate. The no-op proof itself is already
    // measured — the post-commit frames fold into `max_pen_step_px` across
    // the commit boundary. Off the frame path, so the arena may grow here
    // without polluting the perf measurement.
    _ = arena.reset(.retain_capacity);
    stats.final_matches_static = try matchesStatic(
        arena.allocator(),
        editor,
        &animator,
        options,
        committed,
    );

    // Perf rule #4's hard half: text preceding an animating span never moves.
    std.debug.assert(stats.max_prefix_pen_step_px == 0.0);
    return stats;
}

/// The collapse frame loop. `editor` must already hold `options.base` (see
/// `seed`); exposed to the tests in this file so they can inspect the
/// document, the history generation and undo after the commit.
fn driveCollapse(
    editor: *state.EditorState,
    font: *atlas.Atlas,
    options: CollapseOptions,
) !CollapseStats {
    const allocator = editor.allocator;

    var pool = staging.Staging.init(allocator, editor);
    defer pool.deinit();
    // A pure deletion: an empty replacement of a range. `stage` validates
    // ordering and bounds; revealing the empty replacement marks the proposal
    // complete without touching the document.
    const id = try pool.stage(options.start, options.end, "");
    _ = pool.revealAll(id);
    try pool.finish(id);

    // Collapse lays out the ORIGINAL text. A deletion preview has already
    // removed its range, so rendering that preview could not animate the
    // doomed glyphs from scale 1 to scale 0.
    const document = try editor.buffer.bytes(allocator);
    defer allocator.free(document);
    const doomed_text = document[options.start..options.end];
    if (std.mem.indexOfScalar(u8, doomed_text, '\n') != null) {
        return error.MultilineCollapse;
    }
    const doomed = try shape.decode(allocator, doomed_text);
    defer allocator.free(doomed);

    // Positions and identities come from the exact original bytes laid out.
    const position = textPosition(document, options.start);
    const follower_index = glyphIndexOf(document, options.end);

    var animator = anim.Animator.init(.{});
    // Exactly one delete span covers the full codepoint range. For an empty
    // range `begin` mints an id but stores no inert span.
    _ = animator.begin(.delete, position.line, position.codepoint, doomed.len);

    // The frame path's only allocator. Reserved once up front, then reset with
    // `.retain_capacity` every frame, so steady-state frames are heap-neutral
    // (perf rule #2).
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const reserve = document.len * arena_bytes_per_doc_byte + arena_reserve_floor;
    _ = try arena.allocator().alloc(u8, reserve);
    _ = arena.reset(.retain_capacity);

    // Previous/current frame geometry. Long-lived and pre-reserved: the
    // measurement must not itself allocate on the frame path, and the previous
    // frame's pens must outlive the arena reset that starts the next frame.
    var front: std.ArrayList(Sample) = .empty;
    defer front.deinit(allocator);
    var back: std.ArrayList(Sample) = .empty;
    defer back.deinit(allocator);
    try front.ensureTotalCapacity(allocator, document.len + 1);
    try back.ensureTotalCapacity(allocator, document.len + 1);
    var prev = &front;
    var now = &back;
    var have_prev = false;

    var stats: CollapseStats = .{
        .frames = 0,
        .collapsed_codepoints = doomed.len,
        .max_prefix_pen_step_px = 0.0,
        .max_follower_pen_step_px = 0.0,
        .follower_slide_px = 0.0,
        .range_advance_px = try shape.runWidth(font, doomed, &.{}),
        .nonmonotonic_frames = 0,
        .vertical_shift_frames = 0,
        .final_matches_shortened = false,
        .committed = false,
    };

    // The committed, shortened document: null until the collapse commits, and
    // the render source from that frame on.
    var shortened: ?[]u8 = null;
    defer if (shortened) |bytes| allocator.free(bytes);

    // Pen of the first sliding glyph, fully open and fully collapsed.
    var slide_open: f32 = 0.0;
    var slide_closed: f32 = 0.0;
    var have_slide = false;
    var post_commit: usize = 0;

    var frame: usize = 0;
    while (frame < options.max_frames) : (frame += 1) {
        _ = arena.reset(.retain_capacity);
        const frame_arena = arena.allocator();

        // Frame 0 is the collapse's OPENING state and is laid out before the
        // first spring step: the span still stands at scale 1.0, so frame 0 is
        // bit-identical to the untouched static document and is the reference
        // the total slide is measured against. Stepping first would bury the
        // first (and largest) spring increment inside the reference frame and
        // under-report both `follower_slide_px` and the per-frame bound.
        if (frame > 0) animator.step(options.dt_seconds);

        var line_spans: [anim.max_spans]anim.Span = undefined;
        const live = animator.lineSpans(position.line, &line_spans);
        // Retirement occurs on the step that canonicalizes the spring to its
        // exact target. Keep rendering that terminal scale-0 span for this
        // frame even though it is no longer present in the live pool.
        const scale: f32 = if (live > 0) line_spans[0].scale.value else 0.0;
        const collapse_spans = [_]shape.Span{.{
            .first = position.codepoint,
            .count = doomed.len,
            .scale = scale,
            // Scale doubles as opacity: the range fades exactly as fast as it
            // narrows.
            .alpha = scale,
        }};
        // After the commit the shortened document IS the render source and
        // there is nothing left to animate.
        const active_spans: []const shape.Span =
            if (shortened == null) &collapse_spans else &.{};

        const monotone = try layoutFrame(
            frame_arena,
            allocator,
            font,
            shortened orelse document,
            .{ .fixed = .{ .line = position.line, .spans = active_spans } },
            options.font_px,
            now,
        );
        if (!monotone) stats.nonmonotonic_frames += 1;

        if (have_prev) {
            // Identity mapping (frontier 0, shift 0): this scenario neither
            // reveals nor removes a codepoint mid-animation, so glyph i of one
            // frame IS glyph i of the next and offsets are stable. Index
            // keying is exact here and only here — the streaming scenario must
            // key by byte offset because a revealed codepoint re-indexes the
            // whole tail of its line.
            const delta = compare(prev.items, now.items, 0, 0);
            stats.max_prefix_pen_step_px = @max(stats.max_prefix_pen_step_px, delta.prefix_pen_step);
            if (delta.vertical_shift) stats.vertical_shift_frames += 1;
            stats.max_follower_pen_step_px = @max(
                stats.max_follower_pen_step_px,
                followerStep(prev.items, now.items, follower_index),
            );
        }

        if (follower_index < now.items.len) {
            const pen = now.items[follower_index].pen;
            if (!have_slide) {
                slide_open = pen;
                have_slide = true;
            }
            if (shortened == null) slide_closed = pen;
        }

        var boundary = false;
        if (shortened == null) {
            if (animator.atRest() and scale == 0.0) {
                // Commit only once the collapse has settled at exactly zero
                // width; committing mid-animation would relayout under the
                // user.
                try pool.commit(id);
                stats.committed = true;
                const bytes = try editor.buffer.bytes(allocator);
                shortened = bytes;

                // Its own scratch: this runs once, at the boundary, and must
                // not disturb the frame arena it is measured beside.
                var scratch = std.heap.ArenaAllocator.init(allocator);
                defer scratch.deinit();
                stats.final_matches_shortened = try matchesShortened(
                    scratch.allocator(),
                    font,
                    bytes,
                    now.items,
                    options.font_px,
                );
                // Glyph identity changes here — the doomed glyphs cease to
                // exist — so the boundary itself is not measured by a pen
                // step. It is measured by `final_matches_shortened`, which is
                // the strictly stronger claim: not "it barely moved" but "it
                // is the same pixels".
                boundary = true;
            }
        } else {
            post_commit += 1;
        }

        std.mem.swap(*std.ArrayList(Sample), &prev, &now);
        have_prev = !boundary;
        stats.frames = frame + 1;
        if (post_commit >= post_commit_frames) break;
    }

    stats.follower_slide_px = slide_open - slide_closed;

    // Perf rule #4's hard half: text preceding a collapsing span never moves.
    std.debug.assert(stats.max_prefix_pen_step_px == 0.0);
    return stats;
}

/// Pushes the next chunk of `text` and returns the new pushed-byte count.
/// A drained script is a no-op, never an `error.NotStreaming`.
fn feed(
    pool: *staging.Staging,
    id: staging.Id,
    text: []const u8,
    pushed: usize,
    chunk: usize,
) !usize {
    if (pushed >= text.len) return pushed;
    const count = @min(chunk, text.len - pushed);
    const end = pushed + count;
    try pool.push(id, text[pushed..end]);
    return end;
}

/// Lays every line of `text` out under `spans`, recording one `Sample` per
/// glyph into `out`, and returns whether every line's pen sequence was
/// non-decreasing. Both scenarios share this single layout path.
///
/// `frame_arena` holds the per-frame layout; `gpa` only ever backs `out`'s
/// pre-reserved capacity, so the frame path stays allocation-free.
fn layoutFrame(
    frame_arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    font: *atlas.Atlas,
    text: []const u8,
    spans: SpanSource,
    font_px: u32,
    out: *std.ArrayList(Sample),
) !bool {
    // Stack storage: spans never allocate (perf rule #2).
    var line_spans: [anim.max_spans]anim.Span = undefined;
    var run_spans: [anim.max_spans]shape.Span = undefined;

    out.clearRetainingCapacity();
    var monotone = true;
    var line_index: usize = 0;
    var line_start: usize = 0;
    var rest = text;
    while (true) {
        const newline = std.mem.indexOfScalar(u8, rest, '\n');
        const line = if (newline) |i| rest[0..i] else rest;

        const codepoints = try shape.decode(frame_arena, line);
        const run = spans.forLine(line_index, &line_spans, &run_spans);
        var first_animated: usize = std.math.maxInt(usize);
        for (run) |span| {
            if (span.count > 0) first_animated = @min(first_animated, span.first);
        }

        const placed = try shape.layoutRun(
            frame_arena,
            font,
            codepoints,
            run,
            content_left,
            baselineFor(line_index, font_px),
        );

        var byte: usize = 0;
        var previous_pen = -std.math.inf(f32);
        for (placed, 0..) |glyph, i| {
            const pen = glyph.x - glyph.glyph.bearing_x * glyph.scale_x;
            if (pen < previous_pen) monotone = false;
            previous_pen = pen;
            try out.append(gpa, .{
                .offset = line_start + byte,
                .line = line_index,
                .pen = pen,
                .x = glyph.x,
                .y = glyph.y,
                .scale_x = glyph.scale_x,
                .alpha = glyph.alpha,
                .prefix = i < first_animated,
            });
            byte += std.unicode.utf8CodepointSequenceLength(glyph.glyph.codepoint) catch 1;
        }

        const break_at = newline orelse break;
        line_start += break_at + 1;
        rest = rest[break_at + 1 ..];
        line_index += 1;
    }
    return monotone;
}

/// Compares two frames' geometry glyph identity by glyph identity.
///
/// `frontier` is the end of the previous frame's revealed region in preview
/// bytes, and `shift` is the byte count revealed by the current frame. Every
/// prior glyph at or after the frontier moved right by `shift`; glyphs before
/// it did not, so mapping previous offsets through that change recovers each
/// identity. Glyphs whose line index changed are skipped — a revealed newline
/// is document content, not animation.
fn compare(prev: []const Sample, now: []const Sample, frontier: usize, shift: usize) FrameDelta {
    var delta: FrameDelta = .{};
    var i: usize = 0;
    var j: usize = 0;
    while (i < prev.len and j < now.len) {
        const mapped = if (prev[i].offset < frontier) prev[i].offset else prev[i].offset + shift;
        if (mapped < now[j].offset) {
            i += 1;
            continue;
        }
        if (mapped > now[j].offset) {
            j += 1;
            continue;
        }
        const before = prev[i];
        const after = now[j];
        i += 1;
        j += 1;
        if (before.line != after.line) continue;

        const step = @abs(after.pen - before.pen);
        delta.pen_step = @max(delta.pen_step, step);
        if (before.prefix and after.prefix) {
            delta.prefix_pen_step = @max(delta.prefix_pen_step, step);
        }
        if (after.y != before.y) delta.vertical_shift = true;
    }
    return delta;
}

/// Whether the run committed with the animator at rest, and the committed
/// document holds exactly `base` with `text` inserted at `at`.
///
/// This deliberately does not also compare an animated layout against a
/// static one: the commit is gated on `animator.atRest()` (and
/// `Animator.step` retires spans at rest), so the animator is provably empty
/// by the time this runs and that comparison would be trivially true. The
/// measured no-op proof lives in `drive`: the `post_commit_frames` frames
/// laid out from the committed document are folded into `max_pen_step_px`
/// across the commit boundary, which a reflowing commit could not hide.
fn matchesStatic(
    scratch: std.mem.Allocator,
    editor: *const state.EditorState,
    animator: *const anim.Animator,
    options: Options,
    committed: bool,
) !bool {
    if (!committed or !animator.atRest()) return false;

    const document = try editor.buffer.bytes(scratch);
    const at = @min(options.at, options.base.len);
    var expected: std.ArrayList(u8) = .empty;
    try expected.ensureTotalCapacityPrecise(scratch, options.base.len + options.text.len);
    expected.appendSliceAssumeCapacity(options.base[0..at]);
    expected.appendSliceAssumeCapacity(options.text);
    expected.appendSliceAssumeCapacity(options.base[at..]);
    return std.mem.eql(u8, document, expected.items);
}

/// Whether laying the shortened (post-commit) document out statically
/// reproduces the collapse's final frame exactly, glyph for glyph, once the
/// glyphs that collapsed to zero width are skipped.
///
/// This is the shrink half of `matchesStatic`: the commit swaps the render
/// source from "the document plus a settled zero-scale span" to "the shortened
/// document", and that swap must not move a single pixel. A collapsed glyph is
/// recognized by `scale_x == 0.0` — the spring's canonical endpoint — which is
/// exactly the set of glyphs the deletion removed.
fn matchesShortened(
    scratch: std.mem.Allocator,
    font: *atlas.Atlas,
    shortened: []const u8,
    final_frame: []const Sample,
    font_px: u32,
) !bool {
    var index: usize = 0;
    var line_index: usize = 0;
    var rest: []const u8 = shortened;
    while (true) {
        const newline = std.mem.indexOfScalar(u8, rest, '\n');
        const line = if (newline) |i| rest[0..i] else rest;

        const codepoints = try shape.decode(scratch, line);
        const placed = try shape.layoutRun(
            scratch,
            font,
            codepoints,
            &.{},
            content_left,
            baselineFor(line_index, font_px),
        );

        for (placed) |glyph| {
            while (index < final_frame.len and final_frame[index].scale_x == 0.0) index += 1;
            if (index == final_frame.len) return false;
            const sample = final_frame[index];
            index += 1;
            if (sample.line != line_index) return false;
            const pen = glyph.x - glyph.glyph.bearing_x * glyph.scale_x;
            if (sample.pen != pen or sample.x != glyph.x or sample.y != glyph.y) return false;
            if (sample.scale_x != glyph.scale_x or sample.alpha != glyph.alpha) return false;
        }

        const break_at = newline orelse break;
        rest = rest[break_at + 1 ..];
        line_index += 1;
    }
    // Every surviving glyph of the final frame was accounted for: the static
    // layout is neither short nor long.
    while (index < final_frame.len and final_frame[index].scale_x == 0.0) index += 1;
    return index == final_frame.len;
}

/// Line/codepoint position of a byte offset in the exact text being shaped.
/// Deriving this from the bytes avoids guessing from document edit offsets.
fn textPosition(bytes: []const u8, offset: usize) Position {
    const end = @min(offset, bytes.len);
    var line: usize = 0;
    var line_start: usize = 0;
    for (bytes[0..end], 0..) |byte, i| {
        if (byte != '\n') continue;
        line += 1;
        line_start = i + 1;
    }
    var codepoint: usize = 0;
    var cursor = line_start;
    while (cursor < end) : (codepoint += 1) {
        cursor += std.unicode.utf8ByteSequenceLength(bytes[cursor]) catch 1;
    }
    return .{ .line = line, .codepoint = codepoint };
}

/// Number of glyph slots before `offset`: codepoints, minus line breaks, which
/// place no glyph. `layoutFrame` appends exactly one `Sample` per glyph in
/// document order, so this converts a byte offset into a `Sample` index.
fn glyphIndexOf(bytes: []const u8, offset: usize) usize {
    const end = @min(offset, bytes.len);
    var index: usize = 0;
    var cursor: usize = 0;
    while (cursor < end) {
        if (bytes[cursor] != '\n') index += 1;
        cursor += std.unicode.utf8ByteSequenceLength(bytes[cursor]) catch 1;
    }
    return index;
}

/// Largest single-frame pen motion at or after glyph index `from` — the
/// glyphs a collapse pushes. Keyed by index, which is exact in the collapse
/// scenario (the same codepoints are laid out every frame) and would be wrong
/// in the streaming one (see `compare`).
fn followerStep(prev: []const Sample, now: []const Sample, from: usize) f32 {
    var step: f32 = 0.0;
    var i = from;
    while (i < prev.len and i < now.len) : (i += 1) {
        step = @max(step, @abs(now[i].pen - prev[i].pen));
    }
    return step;
}

/// Baseline of a line index. Fixed leading; never animated, so a growing span
/// cannot move a line vertically.
fn baselineFor(line_index: usize, font_px: u32) f32 {
    const px = @as(f32, @floatFromInt(font_px));
    return @as(f32, @floatFromInt(line_index)) * @round(px * 1.4) + @round(px * 1.1);
}

// ---

const testing = std.testing;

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

test "scripted stream reveals every byte and commits exactly one undo step" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    const options: Options = .{};
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, options.font_px);
    defer font.deinit();

    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try seed(&editor, options);
    const generation_before = editor.history.generation();

    const stats = try drive(&editor, &font, options);
    try testing.expect(stats.committed);
    try testing.expectEqual(options.text.len, stats.revealed_bytes);
    try testing.expectEqual(generation_before + 1, editor.history.generation());

    const document = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(document);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(testing.allocator);
    try expected.appendSlice(testing.allocator, options.base[0..options.at]);
    try expected.appendSlice(testing.allocator, options.text);
    try expected.appendSlice(testing.allocator, options.base[options.at..]);
    try testing.expectEqualStrings(expected.items, document);

    try testing.expect(try editor.undo());
    const undone = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(undone);
    try testing.expectEqualStrings(options.base, undone);
}

test "text before the staged region never moves" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 20);
    defer font.deinit();

    const stats = try runScripted(testing.allocator, &font, .{});
    try testing.expectEqual(@as(f32, 0.0), stats.max_prefix_pen_step_px);
}

test "the animated run never reflows" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 20);
    defer font.deinit();

    const stats = try runScripted(testing.allocator, &font, .{});
    try testing.expectEqual(@as(usize, 0), stats.nonmonotonic_frames);
    try testing.expectEqual(@as(usize, 0), stats.vertical_shift_frames);
}

test "the commit fires at rest with exactly the expected bytes" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 20);
    defer font.deinit();

    const stats = try runScripted(testing.allocator, &font, .{});
    try testing.expect(stats.final_matches_static);
}

test "pen motion stays bounded per frame" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    const options: Options = .{};
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, options.font_px);
    defer font.deinit();

    const stats = try runScripted(testing.allocator, &font, options);
    try testing.expect(std.math.isFinite(stats.max_pen_step_px));
    // The demo really animated: something moved.
    try testing.expect(stats.max_pen_step_px > 0.0);

    // Bound: one frame moves a glyph by the sum over the live spans before it
    // of `advance * delta-scale`. A spring is critically damped and never
    // overshoots, so every delta-scale is within [0,1], and every span covers
    // a distinct codepoint of the streamed text — so the per-frame pen step
    // can never exceed the streamed text's total unscaled advance width.
    const codepoints = try shape.decode(testing.allocator, options.text);
    defer testing.allocator.free(codepoints);
    const bound = try shape.runWidth(&font, codepoints, &.{});
    try testing.expect(stats.max_pen_step_px <= bound);
}

test "the span pool never overflows a long stream" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 20);
    defer font.deinit();

    const stats = try runScripted(testing.allocator, &font, .{
        .text = "streamed tokens arriving one after another; " ** 8,
        .chars_per_second = 900.0,
    });
    try testing.expect(stats.committed);
    try testing.expect(stats.peak_spans <= anim.max_spans);
    // Spans really retired instead of piling up.
    try testing.expect(stats.spans_opened > stats.peak_spans);
}

test "steady-state frames do not grow the frame arena" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 20);
    defer font.deinit();

    const stats = try runScripted(testing.allocator, &font, .{});
    try testing.expect(stats.frames > warmup_frames);
    try testing.expectEqual(@as(usize, 0), stats.arena_growth_frames);
    try testing.expect(stats.peak_frame_arena_bytes > 0);
}

test "the scripted demo is deterministic" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 20);
    defer font.deinit();

    const first = try runScripted(testing.allocator, &font, .{});
    const second = try runScripted(testing.allocator, &font, .{});
    try testing.expectEqual(first, second);
}

test "a zero-length stream commits nothing and stays at rest" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    const options: Options = .{ .text = "" };
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, options.font_px);
    defer font.deinit();

    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try seed(&editor, options);
    const generation_before = editor.history.generation();

    const stats = try drive(&editor, &font, options);
    try testing.expectEqual(@as(usize, 0), stats.revealed_bytes);
    try testing.expectEqual(@as(usize, 0), stats.spans_opened);
    try testing.expectEqual(@as(usize, 0), stats.peak_spans);
    try testing.expectEqual(@as(f32, 0.0), stats.max_pen_step_px);
    try testing.expect(stats.final_matches_static);
    // An empty replacement of an empty range costs the document nothing.
    try testing.expectEqual(generation_before, editor.history.generation());
    const document = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(document);
    try testing.expectEqualStrings(options.base, document);
}

test "formatStatsLine renders every field and truncates safely" {
    const stats: Stats = .{
        .frames = 123,
        .spans_opened = 41,
        .revealed_bytes = 40,
        .committed = true,
        .max_pen_step_px = 3.25,
        .max_prefix_pen_step_px = 0.0,
        .nonmonotonic_frames = 0,
        .vertical_shift_frames = 0,
        .peak_spans = 17,
        .final_matches_static = true,
        .peak_frame_arena_bytes = 32768,
        .arena_growth_frames = 0,
    };

    var buf: [256]u8 = undefined;
    const line = formatStatsLine(&buf, stats);
    try testing.expect(line.len > 0);
    try testing.expect(std.mem.indexOf(u8, line, "frames=123") != null);
    try testing.expect(std.mem.indexOf(u8, line, "revealed=40B") != null);
    try testing.expect(std.mem.indexOf(u8, line, "spans=41") != null);
    try testing.expect(std.mem.indexOf(u8, line, "peak_spans=17") != null);
    try testing.expect(std.mem.indexOf(u8, line, "committed=true") != null);
    try testing.expect(std.mem.indexOf(u8, line, "pen_step_max=3.2500px") != null);
    try testing.expect(std.mem.indexOf(u8, line, "prefix_step_max=0.0000px") != null);
    try testing.expect(std.mem.indexOf(u8, line, "nonmonotonic=0") != null);
    try testing.expect(std.mem.indexOf(u8, line, "vshift=0") != null);
    try testing.expect(std.mem.indexOf(u8, line, "static_match=true") != null);
    try testing.expect(std.mem.indexOf(u8, line, "arena_peak=32768B") != null);
    try testing.expect(std.mem.indexOf(u8, line, "arena_growth=0") != null);

    var tiny: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), formatStatsLine(&tiny, stats).len);
}

test "a collapsing range gives its exact advance width to its neighbours" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    const options: CollapseOptions = .{};
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, options.font_px);
    defer font.deinit();

    const stats = try runCollapse(testing.allocator, &font, options);
    try testing.expect(stats.collapsed_codepoints > 0);
    try testing.expect(stats.range_advance_px > 0.0);
    // The followers gave up exactly the range's advance width, no more and no
    // less: the collapse is a pure hand-off, not a reflow.
    try testing.expectApproxEqAbs(stats.range_advance_px, stats.follower_slide_px, 0.01);
}

test "text before a collapsing range never moves" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 20);
    defer font.deinit();

    const stats = try runCollapse(testing.allocator, &font, .{});
    try testing.expectEqual(@as(f32, 0.0), stats.max_prefix_pen_step_px);
}

test "a collapse never reflows" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 20);
    defer font.deinit();

    const stats = try runCollapse(testing.allocator, &font, .{});
    try testing.expectEqual(@as(usize, 0), stats.nonmonotonic_frames);
    try testing.expectEqual(@as(usize, 0), stats.vertical_shift_frames);
}

test "the committed deletion relayout is bit-identical to the animated rest state" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 20);
    defer font.deinit();

    const stats = try runCollapse(testing.allocator, &font, .{});
    try testing.expect(stats.committed);
    try testing.expect(stats.final_matches_shortened);
}

test "a collapse commits one undoable step" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    const options: CollapseOptions = .{};
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, options.font_px);
    defer font.deinit();

    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try seed(&editor, .{ .base = options.base, .at = options.start });
    const generation_before = editor.history.generation();

    const stats = try driveCollapse(&editor, &font, options);
    try testing.expect(stats.committed);
    try testing.expectEqual(generation_before + 1, editor.history.generation());

    const document = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(document);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(testing.allocator);
    try expected.appendSlice(testing.allocator, options.base[0..options.start]);
    try expected.appendSlice(testing.allocator, options.base[options.end..]);
    try testing.expectEqualStrings(expected.items, document);

    try testing.expect(try editor.undo());
    const undone = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(undone);
    try testing.expectEqualStrings(options.base, undone);
}

test "follower motion is bounded per frame" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 20);
    defer font.deinit();

    const stats = try runCollapse(testing.allocator, &font, .{});
    try testing.expect(std.math.isFinite(stats.max_follower_pen_step_px));
    // The collapse really animated: the neighbours moved.
    try testing.expect(stats.max_follower_pen_step_px > 0.0);
    // And no frame moved them further than the whole collapse: a critically
    // damped spring never overshoots, so every per-frame delta-scale is within
    // [0,1] of the range's total advance width.
    try testing.expect(stats.max_follower_pen_step_px <= stats.range_advance_px);
}

test "an empty collapse range is inert" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    const options: CollapseOptions = .{ .start = 18, .end = 18 };
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, options.font_px);
    defer font.deinit();

    const stats = try runCollapse(testing.allocator, &font, options);
    try testing.expectEqual(@as(usize, 0), stats.collapsed_codepoints);
    try testing.expectEqual(@as(f32, 0.0), stats.range_advance_px);
    try testing.expectEqual(@as(f32, 0.0), stats.follower_slide_px);
    try testing.expectEqual(@as(f32, 0.0), stats.max_follower_pen_step_px);
    try testing.expectEqual(@as(f32, 0.0), stats.max_prefix_pen_step_px);
    // An empty replacement of an empty range still reaches the commit; it just
    // costs the document nothing.
    try testing.expect(stats.committed);
    try testing.expect(stats.final_matches_shortened);
}

test "the collapse scenario is deterministic" {
    const font_bytes = try loadTestFont(testing.allocator);
    defer testing.allocator.free(font_bytes);
    var font = try atlas.Atlas.init(testing.allocator, font_bytes, 20);
    defer font.deinit();

    const first = try runCollapse(testing.allocator, &font, .{});
    const second = try runCollapse(testing.allocator, &font, .{});
    try testing.expectEqual(first, second);
}

test "formatCollapseStatsLine renders every field and truncates safely" {
    const stats: CollapseStats = .{
        .frames = 12,
        .collapsed_codepoints = 18,
        .max_prefix_pen_step_px = 0.0,
        .max_follower_pen_step_px = 61.25,
        .follower_slide_px = 98.5,
        .range_advance_px = 98.5,
        .nonmonotonic_frames = 0,
        .vertical_shift_frames = 0,
        .final_matches_shortened = true,
        .committed = true,
    };

    var buf: [256]u8 = undefined;
    const line = formatCollapseStatsLine(&buf, stats);
    try testing.expect(line.len > 0);
    try testing.expect(std.mem.startsWith(u8, line, "collapse: "));
    try testing.expect(std.mem.indexOf(u8, line, "frames=12") != null);
    try testing.expect(std.mem.indexOf(u8, line, "collapsed=18cp") != null);
    try testing.expect(std.mem.indexOf(u8, line, "prefix_step_max=0.0000px") != null);
    try testing.expect(std.mem.indexOf(u8, line, "follower_step_max=61.2500px") != null);
    try testing.expect(std.mem.indexOf(u8, line, "slide=98.5000px") != null);
    try testing.expect(std.mem.indexOf(u8, line, "range_advance=98.5000px") != null);
    try testing.expect(std.mem.indexOf(u8, line, "nonmonotonic=0") != null);
    try testing.expect(std.mem.indexOf(u8, line, "vshift=0") != null);
    try testing.expect(std.mem.indexOf(u8, line, "shortened_match=true") != null);
    try testing.expect(std.mem.indexOf(u8, line, "committed=true") != null);

    var tiny: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), formatCollapseStatsLine(&tiny, stats).len);
}
