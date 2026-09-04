//! ui/anim — presentation-only span animation layer (GOAL decision #10).
//!
//! This module owns the *motion* of text spans, nothing else. It sits between
//! the buffer and the layout/batcher stages: a consumer reports "codepoints
//! [first, first+count) of line L are appearing / disappearing" and reads back
//! a horizontal scale per frame. Layout then shrinks or expands exactly those
//! glyph advances, so neighbours slide instead of the paragraph reflowing
//! (perf rule #4: no reflow during animation, full relayout only on commit).
//!
//! Springs only, never tweens (perf rule #5). Every value is driven by the
//! critically damped solver in `spring.zig`; there are no easing curves, no
//! durations and no keyframes anywhere in this file.
//!
//! Fixed inline storage, so the frame path never allocates (perf rule #2):
//! `Animator` has no allocator field and no allocator parameter, holds at most
//! `max_spans` spans in a flat array, and keeps `begin` infallible by evicting
//! the oldest insert span first. An absent span means static scale 1: safe for
//! an insert, but wrong for an in-flight delete, so callers must ensure delete
//! choreography never exhausts the pool.
//!
//! No wall clock lives here. `step` takes an explicit `dt_seconds` supplied by
//! the render loop; the animation layer never reads a timer itself. That is
//! precisely what keeps the deterministic editor core (`EditorState`, the
//! command history, the replay harness and its hashes) clock-free: animation
//! state is a pure function of the deltas the presentation layer feeds it.
//!
//! Dependency contract: `std` plus `spring.zig`, and nothing else. The layer
//! knows no text, no atlas, no rope, no C library — its geometry is plain
//! codepoint indices, so the same machinery can later drive panels, gutters
//! and any other span-like motion.

const std = @import("std");
const spring = @import("spring.zig");

/// Direction of a span's motion. `insert` spans expand 0 -> 1 as text appears;
/// `delete` spans collapse 1 -> 0 so removed text shrinks in place.
pub const Kind = enum { insert, delete };

/// Handle for a live span. Monotonic and never reused, so a stale handle can
/// never address a different span (risk #6: compare, never assume).
pub const Id = u32;

/// Inline span capacity. At the ceiling, the oldest insert is evicted first;
/// an all-delete pool falls back to its oldest id solely to keep `begin`
/// infallible. Callers must bound simultaneous delete choreography below this.
pub const max_spans: usize = 128;

/// One animated codepoint range. Presentation-only: no buffer state is
/// implied and nothing here participates in undo, replay or hashing.
///
/// `first`/`count` are codepoint indices into the *animated* line text — the
/// text the layout stage is about to shape, not byte offsets and not document
/// offsets. `count == 0` means the span covers nothing and is ignored.
///
/// `scale.value` is the horizontal scale the layout engine applies to the
/// covered glyphs (advance, bearing and sprite width). It is deliberately
/// unclamped in [0,1] terms only by the spring's own no-overshoot property,
/// and doubles as the opacity multiplier at the call site, so a collapsing
/// span fades exactly as fast as it narrows.
pub const Span = struct {
    id: Id,
    kind: Kind,
    line: usize,
    first: usize,
    count: usize,
    scale: spring.Spring,
};

/// Fixed-capacity pool of animated spans, ordered by `(line, first)`
/// ascending so a per-line query is already in layout order.
///
/// Invariants:
/// - every stored span is in motion; an at-rest span is retired, therefore
///   `atRest()` is exactly "no stored spans";
/// - `spans[0..len]` is sorted by `(line, first)`;
/// - ids are strictly increasing in creation order and never reused.
pub const Animator = struct {
    /// Inline storage; only `spans[0..len]` is initialized.
    spans: [max_spans]Span = undefined,
    len: usize = 0,
    /// Spring frequency handed to every span created by `begin`.
    frequency_hz: f32,
    /// Next id to mint; monotonic across retirement and `clear`.
    next_id: Id,

    /// Tuning for the springs this animator creates. The default is snappier
    /// than the spring module's own default: glyph-level motion must read as
    /// instant, not as a slide.
    pub const Options = struct { frequency_hz: f32 = 22.0 };

    /// Create an empty animator. Asserts (via `spring.Spring.init` on first
    /// `begin`) that the frequency is usable.
    pub fn init(options: Options) Animator {
        return .{ .frequency_hz = options.frequency_hz, .next_id = 1 };
    }

    /// Start animating `count` codepoints at `first` on `line` and return the
    /// span's id.
    ///
    /// The spring starts at the kind's origin and is retargeted to its
    /// destination: `insert` 0 -> 1, `delete` 1 -> 0. A `count == 0` span
    /// covers nothing, so it is born at rest and is never stored — the id is
    /// still minted and returned so callers need no special case.
    ///
    /// Cannot fail and cannot allocate. A full pool evicts its oldest insert
    /// span preferentially; without a span, inserted text simply becomes
    /// static at scale 1. If every span is a delete, the oldest id is evicted
    /// as an infallible last resort — callers must prevent that case because
    /// an absent delete also renders at static scale 1.
    pub fn begin(self: *Animator, kind: Kind, line: usize, first: usize, count: usize) Id {
        const id = self.next_id;
        self.next_id += 1;
        if (count == 0) return id;

        if (self.len == max_spans) self.retireOldest();

        const origin: f32 = switch (kind) {
            .insert => 0.0,
            .delete => 1.0,
        };
        var scale = spring.Spring.init(origin, .{ .frequency_hz = self.frequency_hz });
        scale.retarget(1.0 - origin);

        self.insertSorted(.{
            .id = id,
            .kind = kind,
            .line = line,
            .first = first,
            .count = count,
            .scale = scale,
        });
        return id;
    }

    /// Advance every span by `dt_seconds`, then retire the ones that reached
    /// rest. The caller has already capped the delta against a stall;
    /// `spring.Spring.step` additionally clamps to `max_dt_seconds` and
    /// ignores non-finite or non-positive deltas, so a bad delta is inert
    /// rather than explosive. Because the spring canonicalizes to its exact
    /// target when it settles, a retired span always ended precisely at 1.0
    /// or 0.0. Survivors keep their relative order.
    pub fn step(self: *Animator, dt_seconds: f32) void {
        var index: usize = 0;
        var kept: usize = 0;
        while (index < self.len) : (index += 1) {
            self.spans[index].scale.step(dt_seconds);
            if (self.spans[index].scale.atRest()) continue;
            if (kept != index) self.spans[kept] = self.spans[index];
            kept += 1;
        }
        self.len = kept;
    }

    /// Live spans in `(line, first)` order. Valid until the next mutating
    /// call; borrow it for the duration of one frame, never across frames.
    pub fn active(self: *const Animator) []const Span {
        return self.spans[0..self.len];
    }

    /// Copy the live spans of exactly `line` into `out` in ascending `first`
    /// order and return how many were written — at most `out.len`, so a short
    /// buffer truncates instead of overflowing. Allocation-free.
    pub fn lineSpans(self: *const Animator, line: usize, out: []Span) usize {
        var written: usize = 0;
        for (self.spans[0..self.len]) |span| {
            if (span.line < line) continue;
            if (span.line > line) break;
            if (written == out.len) break;
            out[written] = span;
            written += 1;
        }
        return written;
    }

    /// True iff nothing is animating. Equivalent to `active().len == 0`: the
    /// pool only ever holds spans still in motion.
    pub fn atRest(self: *const Animator) bool {
        return self.len == 0;
    }

    /// Drop every span without finishing it. Ids stay monotonic, so handles
    /// minted before the clear can never alias a later span.
    pub fn clear(self: *Animator) void {
        self.len = 0;
    }

    /// Insert into `spans[0..len]` keeping `(line, first)` ascending; equal
    /// keys stay in creation order. Assumes there is room.
    fn insertSorted(self: *Animator, span: Span) void {
        std.debug.assert(self.len < max_spans);
        var index: usize = 0;
        while (index < self.len and !lessThan(span, self.spans[index])) : (index += 1) {}
        var back = self.len;
        while (back > index) : (back -= 1) self.spans[back] = self.spans[back - 1];
        self.spans[index] = span;
        self.len += 1;
    }

    /// Drop the oldest insert span. If every live span is a delete, drop the
    /// oldest id as the infallible fallback documented by `begin`.
    fn retireOldest(self: *Animator) void {
        std.debug.assert(self.len > 0);
        var oldest: usize = 0;
        var oldest_insert: ?usize = null;
        for (self.spans[0..self.len], 0..) |span, index| {
            if (span.id < self.spans[oldest].id) oldest = index;
            if (span.kind != .insert) continue;
            if (oldest_insert == null or span.id < self.spans[oldest_insert.?].id) {
                oldest_insert = index;
            }
        }
        self.removeAt(oldest_insert orelse oldest);
    }

    /// Remove one span, preserving the order of the rest.
    fn removeAt(self: *Animator, index: usize) void {
        std.debug.assert(index < self.len);
        var cursor = index;
        while (cursor + 1 < self.len) : (cursor += 1) self.spans[cursor] = self.spans[cursor + 1];
        self.len -= 1;
    }
};

/// Strict `(line, first)` ordering used to keep the pool sorted.
fn lessThan(a: Span, b: Span) bool {
    if (a.line != b.line) return a.line < b.line;
    return a.first < b.first;
}

// ---

const testing = std.testing;

test "insert spans expand from zero and delete spans collapse from one" {
    var animator = Animator.init(.{});

    _ = animator.begin(.insert, 0, 0, 3);
    _ = animator.begin(.delete, 1, 0, 3);
    try testing.expectEqual(@as(usize, 2), animator.active().len);

    const inserted = animator.active()[0];
    try testing.expectEqual(Kind.insert, inserted.kind);
    try testing.expectEqual(@as(f32, 0.0), inserted.scale.value);
    try testing.expectEqual(@as(f32, 1.0), inserted.scale.target);
    try testing.expect(!inserted.scale.atRest());

    const deleted = animator.active()[1];
    try testing.expectEqual(Kind.delete, deleted.kind);
    try testing.expectEqual(@as(f32, 1.0), deleted.scale.value);
    try testing.expectEqual(@as(f32, 0.0), deleted.scale.target);
    try testing.expect(!deleted.scale.atRest());
}

test "stepping to rest retires spans and restores atRest" {
    var animator = Animator.init(.{});
    _ = animator.begin(.insert, 4, 2, 5);
    try testing.expect(!animator.atRest());

    var last = animator.active()[0];
    var previous = last.scale.value;
    var iterations: usize = 0;
    while (iterations < 600 and !animator.atRest()) : (iterations += 1) {
        animator.step(1.0 / 120.0);
        if (animator.active().len == 0) break;
        last = animator.active()[0];
        try testing.expect(last.scale.value >= previous);
        try testing.expect(last.scale.value < 1.0);
        previous = last.scale.value;
    }

    try testing.expect(animator.atRest());
    try testing.expectEqual(@as(usize, 0), animator.active().len);

    // Retirement happens on the step that canonicalizes the spring, so the
    // span's final observed value is exactly the target.
    last.scale.step(1.0 / 120.0);
    try testing.expect(last.scale.atRest());
    try testing.expectEqual(@as(f32, 1.0), last.scale.value);
}

test "spans stay sorted by line then first" {
    var animator = Animator.init(.{});
    _ = animator.begin(.insert, 7, 3, 1);
    _ = animator.begin(.delete, 2, 9, 1);
    _ = animator.begin(.insert, 7, 0, 1);
    _ = animator.begin(.delete, 2, 1, 1);
    _ = animator.begin(.insert, 5, 4, 1);

    const expected = [_][2]usize{
        .{ 2, 1 }, .{ 2, 9 }, .{ 5, 4 }, .{ 7, 0 }, .{ 7, 3 },
    };
    const live = animator.active();
    try testing.expectEqual(expected.len, live.len);
    for (expected, live) |want, span| {
        try testing.expectEqual(want[0], span.line);
        try testing.expectEqual(want[1], span.first);
    }
}

test "lineSpans returns only the requested line in ascending order" {
    var animator = Animator.init(.{});
    _ = animator.begin(.insert, 3, 8, 2);
    _ = animator.begin(.insert, 3, 1, 2);
    _ = animator.begin(.insert, 3, 4, 2);
    _ = animator.begin(.delete, 4, 0, 2);

    var out: [8]Span = undefined;
    try testing.expectEqual(@as(usize, 3), animator.lineSpans(3, &out));
    try testing.expectEqual(@as(usize, 1), out[0].first);
    try testing.expectEqual(@as(usize, 4), out[1].first);
    try testing.expectEqual(@as(usize, 8), out[2].first);

    // A short destination truncates rather than overflowing.
    try testing.expectEqual(@as(usize, 2), animator.lineSpans(3, out[0..2]));
    try testing.expectEqual(@as(usize, 1), out[0].first);
    try testing.expectEqual(@as(usize, 4), out[1].first);

    try testing.expectEqual(@as(usize, 1), animator.lineSpans(4, &out));
    try testing.expectEqual(@as(usize, 0), animator.lineSpans(9, &out));
    try testing.expectEqual(@as(usize, 0), animator.lineSpans(3, out[0..0]));
}

test "a full pool evicts the oldest insert before any delete" {
    var animator = Animator.init(.{});
    const protected_delete = animator.begin(.delete, max_spans + 1, 0, 1);
    var previous = protected_delete;
    var oldest_insert: Id = undefined;
    for (0..(max_spans - 1)) |index| {
        const id = animator.begin(.insert, index, 0, 1);
        if (index == 0) oldest_insert = id;
        try testing.expect(id > previous);
        previous = id;
    }

    const newest = animator.begin(.delete, max_spans + 2, 0, 1);
    try testing.expect(newest > previous);
    try testing.expectEqual(max_spans, animator.active().len);
    var saw_protected = false;
    var saw_evicted = false;
    var saw_newest = false;
    for (animator.active()) |span| {
        saw_protected = saw_protected or span.id == protected_delete;
        saw_evicted = saw_evicted or span.id == oldest_insert;
        saw_newest = saw_newest or span.id == newest;
    }
    try testing.expect(saw_protected);
    try testing.expect(!saw_evicted);
    try testing.expect(saw_newest);
}

test "an all-delete full pool evicts its oldest id and keeps ids monotonic" {
    var animator = Animator.init(.{});
    var first: Id = undefined;
    var previous: Id = 0;
    for (0..max_spans) |index| {
        const id = animator.begin(.delete, index, 0, 1);
        if (index == 0) first = id;
        try testing.expect(id > previous);
        previous = id;
    }

    const newest = animator.begin(.insert, max_spans, 0, 1);
    try testing.expect(newest > previous);
    try testing.expectEqual(max_spans, animator.active().len);
    var saw_first = false;
    var saw_newest = false;
    for (animator.active()) |span| {
        saw_first = saw_first or span.id == first;
        saw_newest = saw_newest or span.id == newest;
    }
    try testing.expect(!saw_first);
    try testing.expect(saw_newest);
}

test "zero-count spans are inert" {
    var animator = Animator.init(.{});
    const insert_id = animator.begin(.insert, 2, 5, 0);
    const delete_id = animator.begin(.delete, 2, 5, 0);

    try testing.expect(animator.atRest());
    try testing.expectEqual(@as(usize, 0), animator.active().len);
    try testing.expect(delete_id > insert_id);

    var out: [4]Span = undefined;
    try testing.expectEqual(@as(usize, 0), animator.lineSpans(2, &out));
}

test "ids are never reused across retirement and clear" {
    var animator = Animator.init(.{});
    const first = animator.begin(.insert, 0, 0, 1);

    var iterations: usize = 0;
    while (iterations < 600 and !animator.atRest()) : (iterations += 1) animator.step(1.0 / 120.0);
    try testing.expect(animator.atRest());

    const after_retire = animator.begin(.delete, 0, 0, 1);
    try testing.expect(after_retire > first);

    animator.clear();
    try testing.expect(animator.atRest());

    const after_clear = animator.begin(.insert, 0, 0, 1);
    try testing.expect(after_clear > after_retire);
}
