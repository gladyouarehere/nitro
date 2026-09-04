//! editor/staging — speculative (AI) edits as staged rope branches.
//!
//! A `StagedEdit` is a proposed replacement of the document byte range
//! `[start, end)` by `text`, held entirely outside the document: staging
//! NEVER mutates the buffer except through `EditorState.applyTransaction`
//! (decision #15), so a staged edit costs the document zero generations and
//! zero undo steps until it is committed.
//!
//! Shadow document (decision #5, #17): the preview shown to the user is a
//! staged *branch* — `Rope.snapshot()` of the document (O(1) node retain)
//! with every live edit's REVEALED prefix applied. A branch is not the
//! document, so it is mutated with `Rope.insert/delete` directly; it is
//! explicitly pinned (its base version too) and released when replaced.
//! Anchors are never created on a branch: `snapshot()` copies
//! `next_anchor_id`, so diverged ropes would mint colliding anchor ids.
//!
//! Typewriter reveal: `visible-chars = f(time)`. Time enters only as an
//! explicit `elapsed_seconds`/`chars_per_second` parameter — no wall clock is
//! read here, so the document and its history stay deterministic and
//! replayable. `visible` is monotonically non-decreasing and always lands on
//! a UTF-8 codepoint boundary, so a chunk boundary that splits a codepoint is
//! never shown and never reaches the rope.
//!
//! Frame cost: renderers use `previewBytes()` to compose the revealed prefixes
//! into their frame allocator without touching the cached rope. `shadow()` is
//! reserved for O(1)-snapshot branch mechanics and debugging: when dirty, it
//! path-copies rope nodes through the long-lived staging allocator and is not
//! frame-path safe.
//!
//! Staleness (risk #6): every edit records the `History` generation it was
//! staged against. A commit or byte preview whose base generation no longer
//! matches is refused (`error.StaleEdit`) instead of using offsets against a
//! different document — never assumed valid, always compared.

const std = @import("std");
const rope = @import("../buffer/rope.zig");
const commands = @import("commands.zig");
const state = @import("state.zig");

/// Lifecycle of a staged edit.
///   streaming: text may still grow via `push`; reveal is catching up.
///   staged:    full text pushed and revealed; awaiting commit/reject.
///   committed: applied to the document (terminal; the edit is then dropped).
///   rejected:  discarded without touching the document (terminal).
pub const Phase = enum { streaming, staged, committed, rejected };

/// Handle for a staged edit; unique within one `Staging` for its lifetime.
/// Ids are never reused, so a handle held across a commit/reject resolves to
/// `null` rather than to a different edit.
pub const Id = u32;

/// Live staged-edit capacity. Fixed so the pool itself never allocates and a
/// runaway producer cannot grow it without bound; `stage` reports
/// `error.TooManyEdits` at the ceiling.
pub const max_edits: usize = 8;

/// One speculative replacement of `[start, end)` by `text`.
///
/// `start == end` is a pure insertion. Offsets are byte offsets in the
/// document version identified by `base_generation`. `visible` is the
/// revealed byte prefix of `text`: always on a UTF-8 codepoint boundary,
/// never decreasing, and `<= text.items.len`. `text` is owned by the
/// `Staging` that created the edit.
pub const StagedEdit = struct {
    id: Id,
    start: usize,
    end: usize,
    /// Owned full replacement text; the commit target, not the preview.
    text: std.ArrayList(u8),
    /// Revealed byte prefix of `text` (codepoint-aligned, monotonic).
    visible: usize,
    phase: Phase,
    /// `History.generation()` when the edit was staged (risk #6).
    base_generation: u64,
};

/// Pool of live staged edits plus the cached shadow branch they preview.
///
/// Borrows the `EditorState`; owns every staged text, the cached shadow rope
/// and the base version that shadow was derived from. The document is only
/// ever mutated by `commit`, and only via `EditorState.applyTransaction`.
pub const Staging = struct {
    allocator: std.mem.Allocator,
    /// Borrowed editor; staging never outlives it.
    editor: *state.EditorState,
    /// Live edits in stage order; only `edits[0..count]` is initialized.
    edits: [max_edits]StagedEdit = undefined,
    count: usize = 0,
    next_id: Id = 1,
    /// Cached shadow branch: `base` plus every live edit's revealed prefix.
    /// Null until the first `shadow()` call.
    cached: ?rope.Rope = null,
    /// Pinned document version `cached` was built from (decision #17): the
    /// rebuild reads its length and content, never the live document, so a
    /// rebuild is atomic with respect to concurrent editing.
    base: ?rope.Rope = null,
    /// Document generation observed when `cached` was built; a mismatch means
    /// the document moved and the shadow must be rebuilt.
    cached_generation: u64 = 0,
    /// Set by every operation that changes what the shadow should contain.
    dirty: bool = true,

    pub fn init(allocator: std.mem.Allocator, editor: *state.EditorState) Staging {
        return .{ .allocator = allocator, .editor = editor };
    }

    /// Releases every staged text, the cached shadow branch and its pinned
    /// base version. The document is untouched: pending edits are dropped,
    /// not committed.
    pub fn deinit(self: *Staging) void {
        for (self.edits[0..self.count]) |*edit| edit.text.deinit(self.allocator);
        self.count = 0;
        self.releaseShadow();
        self.* = undefined;
    }

    /// Stages a replacement of `[start, end)` by `text` (copied).
    ///
    /// Errors, checked in this order: `error.OutOfBounds` for `start > end`
    /// or `end` past the document length; `error.NotCodepointBoundary` when
    /// `start` or `end` lands inside a multi-byte codepoint of the document
    /// version the edit is staged against; `error.InvalidUtf8` for invalid
    /// `text`; `error.TooManyEdits` at `max_edits` live edits;
    /// `error.OverlappingEdit` when the range conflicts with a live edit.
    ///
    /// Codepoint boundaries are what make the commit seam valid
    /// (decision #15): because the staged edges are boundaries of the current
    /// document and `text` is valid UTF-8, the seam offsets `commit` plants
    /// (`start` and `start + text.len`) are boundaries in the frames
    /// `undo`/`redo` restore — and `undo`/`redo` only clamp, they never snap.
    /// Rebase preserves boundary-ness inductively: a surviving edit lies
    /// strictly before the committed range (its untouched prefix, edges
    /// unchanged) or strictly after it (shifted by the whole-transaction
    /// delta, and the committed range itself never splits a codepoint because
    /// its edges were boundaries).
    ///
    /// Validating UTF-8 here (and in `push`) is what lets `commit` promise
    /// that the transaction can never fail validation later.
    pub fn stage(self: *Staging, start: usize, end: usize, text: []const u8) !Id {
        if (start > end or end > self.editor.buffer.length()) return error.OutOfBounds;
        if (!try isCodepointBoundary(&self.editor.buffer, self.allocator, start) or
            !try isCodepointBoundary(&self.editor.buffer, self.allocator, end))
        {
            return error.NotCodepointBoundary;
        }
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        if (self.count == max_edits) return error.TooManyEdits;
        for (self.edits[0..self.count]) |other| {
            if (conflicts(start, end, other.start, other.end)) return error.OverlappingEdit;
        }

        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.allocator);
        try buf.appendSlice(self.allocator, text);

        const id = self.next_id;
        self.next_id += 1;
        self.edits[self.count] = .{
            .id = id,
            .start = start,
            .end = end,
            .text = buf,
            .visible = 0,
            .phase = .streaming,
            .base_generation = self.editor.history.generation(),
        };
        self.count += 1;
        self.dirty = true;
        return id;
    }

    /// Ensures `id`'s streamed text can hold at least `byte_capacity` bytes.
    /// Callers with a known stream size reserve during long-lived setup so
    /// `push` cannot grow the buffer on the frame path.
    pub fn reserve(self: *Staging, id: Id, byte_capacity: usize) !void {
        const edit = self.findMut(id) orelse return error.UnknownEdit;
        try edit.text.ensureTotalCapacity(self.allocator, byte_capacity);
    }

    /// Appends streamed bytes to a `.streaming` edit. `error.NotStreaming`
    /// once the reveal has caught up with the whole text (see `reveal`),
    /// `error.UnknownEdit` for a dead id.
    ///
    /// A chunk boundary may split a codepoint, so validation is applied to
    /// the ACCUMULATED text and only rejects bytes that no continuation can
    /// rescue; a trailing partial sequence is kept and completed by a later
    /// chunk. A rejected chunk leaves the accumulated text exactly as it was.
    pub fn push(self: *Staging, id: Id, chunk: []const u8) !void {
        const edit = self.findMut(id) orelse return error.UnknownEdit;
        if (edit.phase != .streaming) return error.NotStreaming;
        const kept = edit.text.items.len;
        try edit.text.appendSlice(self.allocator, chunk);
        if (!utf8Completable(edit.text.items)) {
            edit.text.shrinkRetainingCapacity(kept);
            return error.InvalidUtf8;
        }
        self.dirty = true;
    }

    /// Advances the typewriter reveal of `id` to `revealedBytes(text,
    /// elapsed_seconds, chars_per_second)` and returns the resulting
    /// `visible`. Monotonic: a reveal never un-reveals, so a jittery clock or
    /// an out-of-order call cannot make text disappear. 0 for a dead id.
    ///
    /// Reaching the end of the accumulated text ends the stream: the phase
    /// flips `.streaming` -> `.staged`, after which `push` is rejected. A
    /// producer with more to send must therefore push before the reveal
    /// catches up (the caller owns the reveal rate, so this is its choice).
    pub fn reveal(self: *Staging, id: Id, elapsed_seconds: f32, chars_per_second: f32) usize {
        const edit = self.findMut(id) orelse return 0;
        const want = revealedBytes(edit.text.items, elapsed_seconds, chars_per_second);
        if (want > edit.visible) {
            edit.visible = want;
            self.dirty = true;
        }
        if (edit.phase == .streaming and edit.visible == edit.text.items.len) edit.phase = .staged;
        return edit.visible;
    }

    /// Reveals everything pushed so far at once (a trailing partial codepoint
    /// stays hidden) and returns the resulting `visible`. 0 for a dead id.
    pub fn revealAll(self: *Staging, id: Id) usize {
        const edit = self.findMut(id) orelse return 0;
        const want = codepointPrefix(edit.text.items, std.math.maxInt(usize));
        if (want > edit.visible) {
            edit.visible = want;
            self.dirty = true;
        }
        if (edit.phase == .streaming and edit.visible == edit.text.items.len) edit.phase = .staged;
        return edit.visible;
    }

    /// Borrowed view of one live edit, or null if the id is unknown or the
    /// edit is already committed/rejected. Invalidated by any `stage`,
    /// `commit` or `reject` (the pool is a compacted array).
    pub fn get(self: *const Staging, id: Id) ?*const StagedEdit {
        const index = self.indexOf(id) orelse return null;
        return &self.edits[index];
    }

    /// All live edits, in stage order. Same invalidation rule as `get`.
    pub fn live(self: *const Staging) []const StagedEdit {
        return self.edits[0..self.count];
    }

    /// Whether `id` was staged against a document version that no longer
    /// matches (risk #6). True for an unknown id: a missing edit is never
    /// reported as fresh.
    pub fn isStale(self: *const Staging, id: Id) bool {
        const edit = self.get(id) orelse return true;
        return edit.base_generation != self.editor.history.generation();
    }

    /// The cached shadow branch used by branch mechanics and debugging.
    /// Rebuilt only when an edit changed or the document generation moved;
    /// otherwise it is returned as-is (zero rope work). A dirty rebuild
    /// path-copies nodes through `self.allocator`, so renderers must use
    /// `previewBytes` instead of calling this on the frame path.
    ///
    /// The returned rope is owned by this `Staging` and is invalidated by the
    /// next mutating call.
    pub fn shadow(self: *Staging) !*const rope.Rope {
        if (self.cached == null or self.dirty or self.cached_generation != self.editor.history.generation()) {
            try self.rebuild();
        }
        return &self.cached.?;
    }

    /// Composes the current document and every live edit's revealed prefix
    /// into one contiguous slice owned by `allocator`.
    ///
    /// Edits are applied in ascending document-offset order using fixed stack
    /// storage. This never creates, refreshes, or mutates `base`/`cached`, and
    /// never allocates through `self.allocator`. Every edit must still match
    /// the current document generation; otherwise no preview is produced and
    /// `error.StaleEdit` is returned. Codepoint-boundary enforcement happens
    /// once at `stage` time; this deliberately performs no redundant
    /// boundary scans.
    pub fn previewBytes(self: *const Staging, allocator: std.mem.Allocator) ![]u8 {
        const generation = self.editor.history.generation();
        const document_len = self.editor.buffer.length();
        var order: [max_edits]usize = undefined;

        for (self.edits[0..self.count], 0..) |edit, slot| {
            if (edit.base_generation != generation) return error.StaleEdit;
            if (edit.start > edit.end or edit.end > document_len or edit.visible > edit.text.items.len) {
                return error.OutOfBounds;
            }
            order[slot] = slot;
        }
        if (self.count == 0) return self.editor.buffer.bytes(allocator);

        // Insertion sort by ascending start; at most `max_edits` items.
        var sorted: usize = 1;
        while (sorted < self.count) : (sorted += 1) {
            const slot = order[sorted];
            var j = sorted;
            while (j > 0 and self.edits[order[j - 1]].start > self.edits[slot].start) : (j -= 1) {
                order[j] = order[j - 1];
            }
            order[j] = slot;
        }

        var preview_len = document_len;
        var work_len = document_len;
        var previous_end: usize = 0;
        for (order[0..self.count]) |slot| {
            const edit = &self.edits[slot];
            if (edit.start < previous_end) return error.OverlappingEdit;
            const removed = edit.end - edit.start;
            if (removed > preview_len) return error.OutOfBounds;
            preview_len -= removed;
            if (edit.visible > std.math.maxInt(usize) - preview_len) return error.Overflow;
            preview_len += edit.visible;
            work_len = @max(work_len, preview_len);
            previous_end = edit.end;
        }

        // Keep one caller-owned allocation and apply edits in ascending
        // document order. Each completed edit shifts the untouched tail, so
        // `composed_end + (edit.start - source_end)` maps the next original
        // offset into the current in-place buffer.
        var preview = try self.editor.buffer.bytes(allocator);
        errdefer allocator.free(preview);
        if (work_len > preview.len) preview = try allocator.realloc(preview, work_len);

        var current_len = document_len;
        var source_end: usize = 0;
        var composed_end: usize = 0;
        for (order[0..self.count]) |slot| {
            const edit = &self.edits[slot];
            const gap = edit.start - source_end;
            if (gap > std.math.maxInt(usize) - composed_end) return error.Overflow;
            const actual_start = composed_end + gap;
            if (actual_start > current_len) return error.OutOfBounds;
            const removed = edit.end - edit.start;
            if (removed > current_len - actual_start) return error.OutOfBounds;
            const actual_end = actual_start + removed;
            if (edit.visible > std.math.maxInt(usize) - actual_start) return error.Overflow;
            const destination = actual_start + edit.visible;
            const next_len = current_len - removed + edit.visible;
            const tail_len = current_len - actual_end;
            if (destination > actual_end) {
                std.mem.copyBackwards(
                    u8,
                    preview[destination .. destination + tail_len],
                    preview[actual_end .. actual_end + tail_len],
                );
            } else if (destination < actual_end) {
                std.mem.copyForwards(
                    u8,
                    preview[destination .. destination + tail_len],
                    preview[actual_end .. actual_end + tail_len],
                );
            }
            @memcpy(preview[actual_start..destination], edit.text.items[0..edit.visible]);
            current_len = next_len;
            source_end = edit.end;
            composed_end = destination;
        }
        std.debug.assert(current_len == preview_len);
        if (preview.len != preview_len) preview = try allocator.realloc(preview, preview_len);
        return preview;
    }

    /// Byte range of `id`'s revealed text inside the current shadow: `start`
    /// shifted by the net byte delta of every live edit that starts earlier,
    /// spanning `visible` bytes. Null for an unknown or dead id.
    pub fn shadowRange(self: *const Staging, id: Id) ?rope.Range {
        const edit = self.get(id) orelse return null;
        var shift: isize = 0;
        for (self.edits[0..self.count]) |other| {
            if (other.id == edit.id or other.start >= edit.start) continue;
            shift += @as(isize, @intCast(other.visible)) - @as(isize, @intCast(other.end - other.start));
        }
        const start: usize = @intCast(@as(isize, @intCast(edit.start)) + shift);
        return .{ .start = start, .end = start + edit.visible };
    }

    /// Commits `id`: the staged->commit morph endpoint. Applies the FULL text
    /// (not the revealed prefix) as ONE transaction through
    /// `EditorState.applyTransaction`, so one speculative edit is exactly one
    /// undo step, and moves the cursor past the inserted text.
    ///
    /// `error.StaleEdit` if the document moved since staging (nothing is
    /// mutated), `error.UnknownEdit` for a dead id. A no-op edit (empty range
    /// and empty text) is dropped without touching the history.
    ///
    /// Surviving edits are re-based: one that starts at or after the
    /// committed range shifts by the net byte delta and adopts the new
    /// generation (the shift IS the rebase, so it stays committable); one
    /// that starts before the range keeps its offsets and is likewise
    /// re-based. An edit overlapping the committed range cannot be resolved
    /// and is dropped — unreachable while `stage` rejects conflicts, kept as
    /// defense in depth.
    pub fn commit(self: *Staging, id: Id) !void {
        const index = self.indexOf(id) orelse return error.UnknownEdit;
        const edit = &self.edits[index];
        if (edit.base_generation != self.editor.history.generation()) return error.StaleEdit;

        const start = edit.start;
        const end = edit.end;
        const full = edit.text.items;
        const full_len = full.len;

        var ops: [2]commands.EditOp = undefined;
        var op_count: usize = 0;
        if (end > start) {
            ops[op_count] = .{ .delete = .{ .start = start, .end = end } };
            op_count += 1;
        }
        if (full_len > 0) {
            ops[op_count] = .{ .insert = .{ .at = start, .text = full } };
            op_count += 1;
        }
        if (op_count > 0) {
            // Applied before anything is dropped: a failure leaves the edit
            // live and the pool untouched.
            try self.editor.applyTransaction(
                .{ .ops = ops[0..op_count], .label = "staged" },
                .{ .undo_cursor = start, .redo_cursor = start + full_len },
            );
        }

        edit.phase = .committed;
        self.removeAt(index);
        self.rebase(start, end, full_len);
        self.dirty = true;
        try self.editor.cursorTo(start + full_len);
    }

    /// Discards `id` and releases everything it owns. The document is never
    /// mutated; an unknown id is a no-op.
    pub fn reject(self: *Staging, id: Id) void {
        const index = self.indexOf(id) orelse return;
        self.edits[index].phase = .rejected;
        self.removeAt(index);
        self.dirty = true;
    }

    /// Rebuilds the shadow branch from a fresh pin of the document.
    ///
    /// Edits are applied in DESCENDING `start` order so that every offset is
    /// still valid when its edit runs: rewriting a later range cannot move an
    /// earlier one. Ranges are clamped to the pinned length, so a stale edit
    /// previews harmlessly instead of failing the rebuild.
    fn rebuild(self: *Staging) !void {
        var base = self.editor.buffer.snapshot();
        errdefer base.deinit();
        var branch = base.snapshot();
        errdefer branch.deinit();

        const base_len = base.length();
        var order: [max_edits]usize = undefined;
        for (0..self.count) |slot| order[slot] = slot;
        // Insertion sort by descending `start`; at most `max_edits` items.
        var sorted: usize = 1;
        while (sorted < self.count) : (sorted += 1) {
            const slot = order[sorted];
            var j = sorted;
            while (j > 0 and self.edits[order[j - 1]].start < self.edits[slot].start) : (j -= 1) {
                order[j] = order[j - 1];
            }
            order[j] = slot;
        }

        for (order[0..self.count]) |i| {
            const edit = &self.edits[i];
            const at = @min(edit.start, base_len);
            const to = @min(@max(edit.end, at), base_len);
            if (to > at) try branch.delete(.{ .start = at, .end = to });
            if (edit.visible > 0) try branch.insert(at, edit.text.items[0..edit.visible]);
        }

        self.releaseShadow();
        self.base = base;
        self.cached = branch;
        self.cached_generation = self.editor.history.generation();
        self.dirty = false;
    }

    /// Releases the cached branch and its pinned base version, if any.
    fn releaseShadow(self: *Staging) void {
        if (self.cached) |*cached| cached.deinit();
        self.cached = null;
        if (self.base) |*base| base.deinit();
        self.base = null;
    }

    /// Re-bases the surviving edits after `[start, end)` became `len` bytes.
    fn rebase(self: *Staging, start: usize, end: usize, len: usize) void {
        const delta = @as(isize, @intCast(len)) - @as(isize, @intCast(end - start));
        const generation = self.editor.history.generation();
        var i: usize = 0;
        while (i < self.count) {
            const edit = &self.edits[i];
            if (edit.start >= end) {
                edit.start = @intCast(@as(isize, @intCast(edit.start)) + delta);
                edit.end = @intCast(@as(isize, @intCast(edit.end)) + delta);
            } else if (edit.end > start) {
                // Overlaps the committed range: unresolvable, so drop it
                // rather than preview offsets that mean nothing.
                self.removeAt(i);
                continue;
            }
            edit.base_generation = generation;
            i += 1;
        }
    }

    /// Drops `edits[index]`, freeing its text and compacting the pool so
    /// `live()` keeps stage order. The final removal also releases both rope
    /// snapshots immediately; no obsolete document version remains pinned.
    fn removeAt(self: *Staging, index: usize) void {
        self.edits[index].text.deinit(self.allocator);
        var i = index;
        while (i + 1 < self.count) : (i += 1) self.edits[i] = self.edits[i + 1];
        self.count -= 1;
        if (self.count == 0) self.releaseShadow();
    }

    fn indexOf(self: *const Staging, id: Id) ?usize {
        for (self.edits[0..self.count], 0..) |edit, i| {
            if (edit.id == id) return i;
        }
        return null;
    }

    fn findMut(self: *Staging, id: Id) ?*StagedEdit {
        const index = self.indexOf(id) orelse return null;
        return &self.edits[index];
    }
};

/// Whether two staged ranges cannot coexist: they intersect, or they share a
/// start offset. Equal starts are a conflict even for empty ranges (pure
/// insertions), because the order in which they would apply is undefined.
fn conflicts(a_start: usize, a_end: usize, b_start: usize, b_end: usize) bool {
    if (a_start == b_start) return true;
    return a_start < b_end and b_start < a_end;
}

/// Whether `offset` is a UTF-8 codepoint boundary of `buffer`. Offsets 0 and
/// `buffer.length()` always are; an interior offset is a boundary unless the
/// byte there is a UTF-8 continuation byte (10xxxxxx).
fn isCodepointBoundary(buffer: *const rope.Rope, allocator: std.mem.Allocator, offset: usize) !bool {
    if (offset == 0 or offset == buffer.length()) return true;
    const window = try buffer.slice(allocator, .{ .start = offset, .end = offset + 1 });
    defer allocator.free(window);
    return (window[0] & 0xC0) != 0x80;
}

/// Typewriter schedule `visible-chars = f(time)`: the byte length of the
/// first `floor(elapsed_seconds * chars_per_second)` codepoints of `text`,
/// clamped to its codepoint count. Allocation-free and pure.
///
/// The result is always a codepoint boundary — a partial trailing sequence
/// stays hidden. Degenerate inputs, in precedence order: a NaN or infinite
/// argument reveals 0 (garbage time shows nothing rather than dumping text);
/// `chars_per_second <= 0` means "no rate limit" and reveals everything; a
/// negative or zero `elapsed_seconds` reveals 0.
pub fn revealedBytes(text: []const u8, elapsed_seconds: f32, chars_per_second: f32) usize {
    if (!std.math.isFinite(elapsed_seconds) or !std.math.isFinite(chars_per_second)) return 0;
    if (chars_per_second <= 0) return codepointPrefix(text, std.math.maxInt(usize));
    if (elapsed_seconds <= 0) return 0;
    const chars = @floor(elapsed_seconds * chars_per_second);
    if (chars <= 0) return 0;
    // A codepoint is at least one byte, so `text.len` codepoints is
    // everything; the compare also keeps the cast below in range.
    if (chars >= @as(f32, @floatFromInt(text.len))) return codepointPrefix(text, std.math.maxInt(usize));
    return codepointPrefix(text, @intFromFloat(chars));
}

/// Byte length of the first `max_codepoints` codepoints of `text`, stopping
/// at the first byte that is not a complete valid codepoint.
fn codepointPrefix(text: []const u8, max_codepoints: usize) usize {
    var i: usize = 0;
    var seen: usize = 0;
    while (seen < max_codepoints and i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
        if (i + len > text.len) break;
        if (!std.unicode.utf8ValidateSlice(text[i..][0..len])) break;
        i += len;
        seen += 1;
    }
    return i;
}

/// Whether `text` is valid UTF-8 up to an optional trailing partial sequence
/// that some continuation bytes could still complete. This is the streaming
/// acceptance test: it tolerates a chunk boundary inside a codepoint but
/// still rejects bytes that can never become valid.
fn utf8Completable(text: []const u8) bool {
    const complete = codepointPrefix(text, std.math.maxInt(usize));
    if (complete == text.len) return true;
    return utf8PartialCompletable(text[complete..]);
}

/// Whether `partial` is a strict prefix of some valid UTF-8 codepoint.
fn utf8PartialCompletable(partial: []const u8) bool {
    const lead = partial[0];
    const len = std.unicode.utf8ByteSequenceLength(lead) catch return false;
    if (partial.len >= len) return false; // complete or over-long run: not a prefix
    // Leads no continuation can rescue: C0/C1 are overlong, F5..F7 encode
    // past U+10FFFF (F8.. already failed the length lookup).
    if (lead == 0xC0 or lead == 0xC1 or lead >= 0xF5) return false;
    if (partial.len == 1) return true;
    const first = partial[1];
    const first_ok = switch (lead) {
        0xE0 => first >= 0xA0 and first <= 0xBF, // else overlong
        0xED => first >= 0x80 and first <= 0x9F, // else surrogate half
        0xF0 => first >= 0x90 and first <= 0xBF, // else overlong
        0xF4 => first >= 0x80 and first <= 0x8F, // else past U+10FFFF
        else => first >= 0x80 and first <= 0xBF,
    };
    if (!first_ok) return false;
    if (partial.len == 2) return true;
    return partial[2] >= 0x80 and partial[2] <= 0xBF;
}

// ---

const testing = std.testing;

fn expectRope(r: *const rope.Rope, expected: []const u8) !void {
    const bytes = try r.bytes(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(expected, bytes);
}

fn expectShadow(st: *Staging, expected: []const u8) !void {
    try expectRope(try st.shadow(), expected);
}

fn expectPreviewMatchesShadow(st: *Staging) !void {
    const preview = try st.previewBytes(testing.allocator);
    defer testing.allocator.free(preview);
    const shadow_bytes = try (try st.shadow()).bytes(testing.allocator);
    defer testing.allocator.free(shadow_bytes);
    try testing.expectEqualStrings(shadow_bytes, preview);
}

test "preview bytes match shadow across disjoint reveal states and use the caller allocator" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("abcdefghij");

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    // Deliberately stage out of document order: preview sorts fixed indices,
    // while the externally visible pool remains in stage order.
    const late_delete = try st.stage(7, 9, "");
    const early_insert = try st.stage(1, 1, "XY");
    const middle_replace = try st.stage(3, 5, "123");

    try expectPreviewMatchesShadow(&st);
    _ = st.reveal(early_insert, 1.0, 1.0);
    _ = st.reveal(middle_replace, 2.0, 1.0);
    try expectPreviewMatchesShadow(&st);
    _ = st.revealAll(early_insert);
    _ = st.revealAll(middle_replace);
    _ = st.revealAll(late_delete);
    try expectPreviewMatchesShadow(&st);

    var storage: [512]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const preview = try st.previewBytes(fixed.allocator());
    defer fixed.allocator().free(preview);
    try testing.expectEqualStrings("aXYbc123fgj", preview);
    const preview_address = @intFromPtr(preview.ptr);
    const storage_address = @intFromPtr(&storage);
    try testing.expect(preview_address >= storage_address);
    try testing.expect(preview_address + preview.len <= storage_address + storage.len);

    st.reject(early_insert);
    st.reject(middle_replace);
    st.reject(late_delete);
    const plain = try st.previewBytes(testing.allocator);
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("abcdefghij", plain);
}

test "preview bytes never create or refresh cached rope state" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("abc");

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    const id = try st.stage(3, 3, "XY");
    _ = st.reveal(id, 1.0, 1.0);

    for (0..2) |_| {
        const preview = try st.previewBytes(testing.allocator);
        defer testing.allocator.free(preview);
        try testing.expectEqualStrings("abcX", preview);
    }
    try testing.expect(st.cached == null);
    try testing.expect(st.base == null);
    try testing.expect(st.dirty);

    const cached = try st.shadow();
    const cached_nodes = cached.nodeCount();
    const cached_length = cached.length();
    const cached_generation = st.cached_generation;
    _ = st.revealAll(id);
    try testing.expect(st.dirty);

    for (0..2) |_| {
        const preview = try st.previewBytes(testing.allocator);
        defer testing.allocator.free(preview);
        try testing.expectEqualStrings("abcXY", preview);
    }
    try testing.expect(st.cached != null);
    try testing.expect(st.base != null);
    try testing.expectEqual(cached_nodes, st.cached.?.nodeCount());
    try testing.expectEqual(cached_length, st.cached.?.length());
    try testing.expectEqual(cached_generation, st.cached_generation);
    try testing.expect(st.dirty);
}

test "revealedBytes is codepoint-aligned and monotonic in time" {
    // "é日本🚀" = 2 + 3 + 3 + 4 = 12 bytes; the only legal answers are the
    // codepoint boundaries.
    const mixed = "é日本🚀";
    const boundaries = [_]usize{ 0, 2, 5, 8, 12 };

    var previous: usize = 0;
    var elapsed: f32 = 0;
    while (elapsed <= 2.0) : (elapsed += 0.05) {
        const n = revealedBytes(mixed, elapsed, 4.0);
        try testing.expect(n >= previous); // never un-reveals
        try testing.expect(std.mem.indexOfScalar(usize, &boundaries, n) != null);
        previous = n;
    }
    try testing.expectEqual(@as(usize, mixed.len), previous); // saturates

    // Exact schedule at one codepoint per second.
    try testing.expectEqual(@as(usize, 0), revealedBytes(mixed, 0.0, 1.0));
    try testing.expectEqual(@as(usize, 2), revealedBytes(mixed, 1.0, 1.0));
    try testing.expectEqual(@as(usize, 5), revealedBytes(mixed, 2.5, 1.0));
    try testing.expectEqual(@as(usize, 8), revealedBytes(mixed, 3.0, 1.0));
    try testing.expectEqual(@as(usize, 12), revealedBytes(mixed, 99.0, 1.0));

    // ASCII: one byte per codepoint, saturating at the length.
    try testing.expectEqual(@as(usize, 3), revealedBytes("hello", 1.0, 3.0));
    try testing.expectEqual(@as(usize, 5), revealedBytes("hello", 100.0, 3.0));

    // Degenerate inputs.
    try testing.expectEqual(@as(usize, 0), revealedBytes(mixed, -1.0, 10.0));
    try testing.expectEqual(@as(usize, 0), revealedBytes(mixed, std.math.nan(f32), 10.0));
    try testing.expectEqual(@as(usize, 0), revealedBytes(mixed, std.math.inf(f32), 10.0));
    try testing.expectEqual(@as(usize, 0), revealedBytes(mixed, -std.math.inf(f32), 10.0));
    try testing.expectEqual(@as(usize, 0), revealedBytes(mixed, 1.0, std.math.nan(f32)));
    try testing.expectEqual(@as(usize, 12), revealedBytes(mixed, 0.0, 0.0));
    try testing.expectEqual(@as(usize, 12), revealedBytes(mixed, 1.0, -3.0));

    // A trailing partial codepoint is never exposed, however much time passes.
    try testing.expectEqual(@as(usize, 0), revealedBytes("\xe6", 10.0, 10.0));
    try testing.expectEqual(@as(usize, 0), revealedBytes("\xe6\x97", 10.0, 10.0));
    try testing.expectEqual(@as(usize, 1), revealedBytes("a\xe6\x97", 10.0, 10.0));
}

test "a staged insert leaves the document untouched until commit" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("hello world");
    const generation = editor.history.generation();

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    const id = try st.stage(5, 5, ", brave");
    try testing.expectEqual(@as(usize, 3), st.reveal(id, 1.0, 3.0));

    // The document sees nothing: no bytes, no generation, no undo step
    // beyond the one the typed text created, and no cursor move.
    try expectRope(&editor.buffer, "hello world");
    try testing.expectEqual(generation, editor.history.generation());
    try testing.expectEqual(@as(usize, 1), editor.undo_seams.items.len);
    try testing.expectEqual(@as(usize, 11), editor.cursor);
    // The preview shows exactly the revealed prefix.
    try expectShadow(&st, "hello, b world");
    try testing.expectEqual(Phase.streaming, st.get(id).?.phase);
    try testing.expectEqual(@as(usize, 1), st.live().len);
}

test "the shadow document is the base plus the revealed prefix" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("abcdef");

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    const id = try st.stage(3, 3, "123");

    try expectShadow(&st, "abcdef"); // nothing revealed yet
    try testing.expectEqual(@as(usize, 1), st.reveal(id, 1.0, 1.0));
    try expectShadow(&st, "abc1def");
    try testing.expectEqual(@as(usize, 2), st.reveal(id, 2.0, 1.0));
    try expectShadow(&st, "abc12def");
    try testing.expectEqual(@as(usize, 3), st.revealAll(id));
    try expectShadow(&st, "abc123def");
    try testing.expectEqual(Phase.staged, st.get(id).?.phase);
}

test "commit is one undoable transaction that lands the full text" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("hello world");
    const generation = editor.history.generation();

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    const id = try st.stage(5, 5, ", brave");
    _ = st.reveal(id, 1.0, 2.0); // only partly revealed: commit lands it all
    _ = try st.shadow();
    try testing.expect(st.cached != null);
    try testing.expect(st.base != null);

    try st.commit(id);
    try testing.expectEqual(generation + 1, editor.history.generation());
    try expectRope(&editor.buffer, "hello, brave world");
    try testing.expectEqual(@as(usize, 12), editor.cursor);
    try testing.expect(st.get(id) == null);
    try testing.expectEqual(@as(usize, 0), st.live().len);
    try testing.expect(st.cached == null);
    try testing.expect(st.base == null);

    // One undo step for the whole AI edit, byte exact, cursor on the seam.
    try testing.expect(try editor.undo());
    try expectRope(&editor.buffer, "hello world");
    try testing.expectEqual(@as(usize, 5), editor.cursor);
    try testing.expect(try editor.redo());
    try expectRope(&editor.buffer, "hello, brave world");
    try testing.expectEqual(@as(usize, 12), editor.cursor);
}

test "a staged replace deletes and inserts atomically" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("hello world");
    const generation = editor.history.generation();

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    const id = try st.stage(0, 5, "goodbye");
    _ = st.revealAll(id);
    try expectShadow(&st, "goodbye world");

    try st.commit(id);
    try testing.expectEqual(generation + 1, editor.history.generation());
    try expectRope(&editor.buffer, "goodbye world");
    try testing.expectEqual(@as(usize, 7), editor.cursor);

    // Delete + insert collapse into a single undo step.
    try testing.expect(try editor.undo());
    try expectRope(&editor.buffer, "hello world");
    try testing.expectEqual(@as(usize, 0), editor.cursor);
    try testing.expect(try editor.redo());
    try expectRope(&editor.buffer, "goodbye world");
}

test "external document change stales every edit before commit can rebase" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("hello");

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    const id = try st.stage(5, 5, " world");
    const other = try st.stage(0, 1, "H");
    _ = st.revealAll(id);
    _ = st.revealAll(other);
    const base_generation = st.get(id).?.base_generation;
    try testing.expect(!st.isStale(id));
    try testing.expect(!st.isStale(other));

    // The user types: neither staged offset set may be adopted into the new
    // generation merely because one edit attempted to commit.
    try editor.insertText("!");
    const generation = editor.history.generation();
    try testing.expect(st.isStale(id));
    try testing.expect(st.isStale(other));

    try testing.expectError(error.StaleEdit, st.previewBytes(testing.allocator));
    try testing.expectError(error.StaleEdit, st.commit(id));
    try expectRope(&editor.buffer, "hello!");
    try testing.expectEqual(generation, editor.history.generation());
    try testing.expectEqual(@as(usize, 5), st.get(id).?.start);
    try testing.expectEqual(@as(usize, 5), st.get(id).?.end);
    try testing.expectEqual(@as(usize, 0), st.get(other).?.start);
    try testing.expectEqual(@as(usize, 1), st.get(other).?.end);
    try testing.expectEqual(base_generation, st.get(id).?.base_generation);
    try testing.expectEqual(base_generation, st.get(other).?.base_generation);
}

test "reject drops the edit and cached pins without touching document state" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("abc");
    const generation = editor.history.generation();

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    const id = try st.stage(1, 2, "XXXX");
    _ = st.revealAll(id);
    try expectShadow(&st, "aXXXXc");
    try testing.expect(st.cached != null);
    try testing.expect(st.base != null);

    st.reject(id);
    try testing.expect(st.get(id) == null);
    try testing.expect(st.shadowRange(id) == null);
    try testing.expectEqual(@as(usize, 0), st.live().len);
    try testing.expect(st.cached == null);
    try testing.expect(st.base == null);
    try expectRope(&editor.buffer, "abc");
    try testing.expectEqual(generation, editor.history.generation());
}

test "reserve preallocates streaming text and rejects unknown ids" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    const id = try st.stage(0, 0, "");
    try st.reserve(id, 64);
    const capacity = st.get(id).?.text.capacity;
    try testing.expect(capacity >= 64);
    try st.push(id, "known full stream");
    try testing.expectEqual(capacity, st.get(id).?.text.capacity);
    try testing.expectError(error.UnknownEdit, st.reserve(id + 100, 1));
}

test "two disjoint staged edits compose in the shadow and shift on commit" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("one two three");

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    const first = try st.stage(0, 3, "ONE!"); // net +1 byte
    const second = try st.stage(8, 13, "3"); // net -4 bytes
    _ = st.revealAll(first);
    _ = st.revealAll(second);

    try expectShadow(&st, "ONE! two 3");
    try testing.expectEqual(rope.Range{ .start = 0, .end = 4 }, st.shadowRange(first).?);
    // Shifted by the earlier edit's net delta.
    try testing.expectEqual(rope.Range{ .start = 9, .end = 10 }, st.shadowRange(second).?);

    try st.commit(first);
    // A sibling still needs the branch cache; only the final removal drops
    // the pins. The dirty cache is rebuilt on the next explicit shadow call.
    try testing.expect(st.cached != null);
    try testing.expect(st.base != null);
    try testing.expect(st.dirty);
    try expectRope(&editor.buffer, "ONE! two three");
    // The later edit's base range followed the net delta and stays committable.
    try testing.expectEqual(@as(usize, 9), st.get(second).?.start);
    try testing.expectEqual(@as(usize, 14), st.get(second).?.end);
    try testing.expect(!st.isStale(second));
    try testing.expectEqual(rope.Range{ .start = 9, .end = 10 }, st.shadowRange(second).?);
    try expectShadow(&st, "ONE! two 3");

    try st.commit(second);
    try expectRope(&editor.buffer, "ONE! two 3");
    try testing.expectEqual(@as(usize, 0), st.live().len);
}

test "stage rejects overlapping ranges, bad bounds, invalid UTF-8 and pool overflow" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("0123456789abcdefghij"); // 20 bytes

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    _ = try st.stage(2, 5, "x");

    try testing.expectError(error.OverlappingEdit, st.stage(4, 6, "y")); // intersects
    try testing.expectError(error.OverlappingEdit, st.stage(2, 2, "y")); // same start
    try testing.expectError(error.OverlappingEdit, st.stage(3, 3, "y")); // insert inside
    try testing.expectError(error.OutOfBounds, st.stage(6, 5, "y")); // start > end
    try testing.expectError(error.OutOfBounds, st.stage(0, 21, "y")); // past the end
    try testing.expectError(error.InvalidUtf8, st.stage(7, 7, "\xff"));

    // Fill the pool: one live edit plus seven insertion points.
    for (10..17) |at| _ = try st.stage(at, at, "z");
    try testing.expectEqual(max_edits, st.live().len);
    try testing.expectError(error.TooManyEdits, st.stage(19, 19, "z"));
}

test "push accumulates a stream whose chunks split a multi-byte codepoint" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("ab");

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    const id = try st.stage(1, 1, "");

    // "日" = E6 97 A5, delivered one byte at a time.
    try st.push(id, "\xe6");
    try testing.expectEqual(@as(usize, 0), st.reveal(id, 10.0, 100.0));
    try st.push(id, "\x97");
    try testing.expectEqual(@as(usize, 0), st.reveal(id, 10.0, 100.0));
    try expectShadow(&st, "ab"); // a partial codepoint never reaches the rope
    try st.push(id, "\xa5");
    try testing.expectEqual(@as(usize, 3), st.reveal(id, 10.0, 100.0));

    try testing.expectEqualStrings("日", st.get(id).?.text.items);
    try expectShadow(&st, "a日b");
    // The reveal caught up with the stream, so the edit is closed.
    try testing.expectEqual(Phase.staged, st.get(id).?.phase);
    try testing.expectError(error.NotStreaming, st.push(id, "x"));

    // Bytes no continuation can rescue are rejected, leaving the text intact.
    const other = try st.stage(2, 2, "");
    try testing.expectError(error.InvalidUtf8, st.push(other, "\xe6\x97\x20"));
    try testing.expectEqual(@as(usize, 0), st.get(other).?.text.items.len);
}

test "shadow is cached until something dirties it" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("abc");

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();
    const id = try st.stage(3, 3, "XY");
    _ = st.reveal(id, 1.0, 1.0);

    const first = try st.shadow();
    const nodes = first.nodeCount();
    const length = first.length();
    try testing.expect(!st.dirty);
    // No intervening change: the cached branch is handed back untouched.
    const second = try st.shadow();
    try testing.expectEqual(nodes, second.nodeCount());
    try testing.expectEqual(length, second.length());
    try expectRope(second, "abcX");

    // A reveal advance dirties the cache.
    _ = st.revealAll(id);
    try testing.expect(st.dirty);
    try expectShadow(&st, "abcXY");

    // So does a document edit, even though no staged edit changed.
    try editor.cursorTo(3);
    try editor.insertText("d");
    try testing.expect(!st.dirty); // only the generation moved
    try expectShadow(&st, "abcXYd");
}

test "stage rejects offsets that split a multi-byte codepoint and mutates nothing" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("a日b"); // 1 + 3 + 1 = 5 bytes; 日 = E6 97 A5
    const generation = editor.history.generation();

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();

    try testing.expectError(error.NotCodepointBoundary, st.stage(2, 3, "X")); // both edges inside 日
    try testing.expectError(error.NotCodepointBoundary, st.stage(3, 3, "X")); // mid-codepoint insertion
    try testing.expectError(error.NotCodepointBoundary, st.stage(1, 3, "X")); // end is 日's last byte
    // A rejected stage mutates nothing: content, generation, pool.
    try expectRope(&editor.buffer, "a日b");
    try testing.expectEqual(generation, editor.history.generation());
    try testing.expectEqual(@as(usize, 0), st.live().len);
}

test "stage accepts boundaries at 0, at length and around a full codepoint" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("a日b"); // 5 bytes

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();

    // Both edges of a whole multi-byte codepoint are boundaries.
    const id = try st.stage(1, 4, "日日");
    try st.commit(id);
    try expectRope(&editor.buffer, "a日日b");
    try testing.expectEqual(@as(usize, 7), editor.cursor); // 1 + 6 bytes: a boundary
    try testing.expect(try editor.undo());
    try expectRope(&editor.buffer, "a日b");
    try testing.expectEqual(@as(usize, 1), editor.cursor); // seam start: a boundary
    try testing.expect(try editor.redo());
    try expectRope(&editor.buffer, "a日日b");

    // Offset 0 is a boundary.
    const head = try st.stage(0, 1, "A");
    try st.commit(head);
    try expectRope(&editor.buffer, "A日日b");
    try testing.expectEqual(@as(usize, 1), editor.cursor); // byte 1 is 日's lead byte
    try testing.expect(try editor.undo());
    try expectRope(&editor.buffer, "a日日b");
    try testing.expectEqual(@as(usize, 0), editor.cursor);
    try testing.expect(try editor.redo());

    // The length is a boundary.
    const len = editor.buffer.length(); // 8
    const tail = try st.stage(len, len, "Z");
    try st.commit(tail);
    try expectRope(&editor.buffer, "A日日bZ");
    try testing.expectEqual(len + 1, editor.cursor);
    try testing.expect(try editor.undo());
    try expectRope(&editor.buffer, "A日日b");
    try testing.expectEqual(len, editor.cursor); // buffer end: a boundary
}

test "boundary check sits between bounds and UTF-8 checks in precedence" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("a日b");

    var st = Staging.init(testing.allocator, &editor);
    defer st.deinit();

    // start > end still reports OutOfBounds even though both edges are
    // mid-codepoint; so does an end past the document.
    try testing.expectError(error.OutOfBounds, st.stage(4, 2, "X"));
    try testing.expectError(error.OutOfBounds, st.stage(0, 6, "X"));
    // A boundary-respecting range with invalid text still reports InvalidUtf8.
    try testing.expectError(error.InvalidUtf8, st.stage(0, 0, "\xff"));
}
