//! Production streaming AI edit controller.
//!
//! Provider bytes remain outside the document in `staging.Staging`. The
//! controller renders a patience-line/Myers-character composite containing
//! both doomed and arriving characters: delete runs collapse in place and
//! insert runs expand typewriter-style (one spring per revealed codepoint,
//! the Phase 2 pattern). Once terminal input is fully revealed and every
//! spring rests, the controller freezes maximal non-equal Myers groups into
//! deterministic review hunks. Nothing mutates the document until every hunk
//! is accepted or rejected; the exact mixed result then lands as one typed
//! transaction, while an all-rejected/no-op result touches no history.
//!
//! Spring identity: `anim.Animator`'s spans are anonymous, so a re-diffed
//! plan cannot express "this run is the SAME run as last frame, only
//! moved". The controller therefore owns its own keyed span table (same
//! fixed capacity, same critically damped springs, same oldest-insert-first
//! eviction): every desired span carries a stable key — the kind plus the
//! run's absolute byte offset in `original` (deletes) or in the staged text
//! (inserts), both invariant across stable-prefix advancement — and
//! `preview()` reconciles the table against it. Unchanged runs keep their
//! in-flight spring, new runs begin at the kind's origin, disappeared runs
//! drop. The table stays sorted by `(line, first)` and non-overlapping, as
//! `shape.Span`'s contract requires, and `lineSpans()` hands it to the
//! render path in the same shape the Phase 2 animator query does.
//!
//! An insertion starts expanding only when first presented. Settled or
//! evicted inserts draw at full width without a span. Deletes hold scale 0
//! through review until their hunk is resolved or the edit is committed.
//!
//! Document-owned rope anchors in Staging rebase unrelated edits.

const std = @import("std");
const staging = @import("staging.zig");
const diff = @import("diff.zig");
const anim = @import("../ui/root.zig").anim;
const spring_mod = @import("../ui/root.zig").spring;
const rope = @import("../buffer/rope.zig");
const state = @import("state.zig");

pub const max_edit_bytes = 64 * 1024;
pub const max_hunks: usize = 2048;

/// Span spring frequency, matching `anim.Animator`'s default so glyph motion
/// reads identically across the scripted and streaming paths.
const span_frequency_hz: f32 = 22.0;
const Begun = struct { deletes: u64, inserts: u64 };

fn definesFunctionMacro(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const head = std.mem.trimStart(u8, line, " \t");
        if (head.len == 0 or head[0] != '#') continue;
        const directive = std.mem.trimStart(u8, head[1..], " \t");
        const rest = std.mem.cutPrefix(u8, directive, "define") orelse continue;
        if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) continue;
        const definition = std.mem.trimStart(u8, rest, " \t");
        var name_end: usize = 0;
        while (name_end < definition.len and (std.ascii.isAlphanumeric(definition[name_end]) or definition[name_end] == '_')) : (name_end += 1) {}
        if (name_end != 0 and name_end < definition.len and definition[name_end] == '(') return true;
    }
    return false;
}

test "C missing-code insertion rejects a macro workaround before review" {
    const allocator = std.testing.allocator;
    var editor = state.EditorState.init(allocator);
    defer editor.deinit();
    try editor.insertText("if (read_entire_file(\"hello.c\", &data) < 1) {}\n");
    var pool = staging.Staging.init(allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(allocator, &pool, 0);
    defer controller.deinit();
    try controller.beginInsertion(1, .{ .local = 0, .outer = 0, .file = 0 }, 0, null);
    controller.reject_function_macros = true;
    try std.testing.expect(try controller.append(1, "@local\n\tlong data;\n\t# define read_entire_file(path, out) (*(out) = (read_entire_file)(path))"));
    try std.testing.expectError(error.FunctionMacroInsertion, controller.finish(1));
    try std.testing.expect(!controller.reviewing());
    try std.testing.expect(!definesFunctionMacro("#define LIMIT (42)\nstatic int f(void) { return LIMIT; }"));
}

pub const Preview = struct {
    bytes: []const u8,
    range: rope.Range,
    original_end: usize,
    deleted: []const rope.Range = &.{},
    revision: u64,

    /// End of the last rendered proposal text, before trailing whitespace
    /// and bytes that are visible only for the deletion animation.
    pub fn outputEnd(self: Preview) usize {
        var end = self.range.end;
        var deleted = self.deleted.len;
        while (end > self.range.start) {
            if (deleted != 0 and end == self.deleted[deleted - 1].end) {
                end = self.deleted[deleted - 1].start;
                deleted -= 1;
            } else if (std.ascii.isWhitespace(self.bytes[end - 1])) {
                end -= 1;
            } else break;
        }
        return end;
    }
};

test "proposal end excludes trailing deleted text and blank lines" {
    const before = "before\n";
    const code = "replacement";
    const tail = "\n\nremoved\n after";
    const preview: Preview = .{
        .bytes = before ++ code ++ tail,
        .range = .{ .start = before.len, .end = before.len + code.len + "\n\nremoved".len },
        .original_end = 0,
        .deleted = &.{.{ .start = before.len + code.len + 2, .end = before.len + code.len + "\n\nremoved".len }},
        .revision = 0,
    };
    try std.testing.expectEqual(before.len + code.len, preview.outputEnd());
}

pub const Decision = enum { unresolved, accepted, rejected };

pub const Hunk = struct {
    old_start: usize,
    old_end: usize,
    new_start: usize,
    new_end: usize,
    line: usize = 0,
    composite_start: usize = 0,
    composite_end: usize = 0,
    decision: Decision = .unresolved,
};

pub const Resolution = enum { pending, committed, unchanged, discarded };

/// One animated run in the controller's keyed table.
const RunState = struct {
    /// Kind-namespaced absolute byte offset (see `insertKey`/`deleteKey`):
    /// stable across reveal ticks and stable-prefix advancement.
    key: u64,
    kind: anim.Kind,
    /// Codepoint position of the run's first codepoint inside the preview.
    line: usize,
    first: usize,
    count: usize,
    scale: spring_mod.Spring,
    /// Monotonic birth order; the eviction rule drops the oldest insert.
    born: u64,
};

/// One span the current plan wants animated, in composite order.
const Desired = struct {
    key: u64,
    kind: anim.Kind,
    line: usize,
    first: usize,
    count: usize,
};

const Point = struct { line: usize, column: usize };

fn insertKey(offset: usize) u64 {
    return @as(u64, offset) << 1;
}

fn deleteKey(offset: usize) u64 {
    return (@as(u64, offset) << 1) | 1;
}

fn newSpring(kind: anim.Kind) spring_mod.Spring {
    var scale = spring_mod.Spring.init(
        switch (kind) {
            .insert => 0.0,
            .delete => 1.0,
        },
        .{ .frequency_hz = span_frequency_hz },
    );
    scale.retarget(switch (kind) {
        .insert => 1.0,
        .delete => 0.0,
    });
    return scale;
}

pub const InsertionSites = struct {
    local: usize,
    outer: usize,
    file: usize,
};

pub const CEditFragments = struct { file_scope: []const u8, body: []const u8 };

fn localEditFragments(original_prefix: []const u8, replacement: []const u8) ?CEditFragments {
    if (original_prefix.len == 0) return .{ .file_scope = "", .body = replacement };
    var search_start: usize = 0;
    while (std.mem.indexOfPos(u8, replacement, search_start, original_prefix)) |start| {
        if (start == 0 or replacement[start - 1] == '\n') {
            return .{ .file_scope = replacement[0..start], .body = replacement[start + original_prefix.len ..] };
        }
        search_start = start + 1;
    }
    return null;
}

fn validLocalReplacement(original_prefix: []const u8, replacement: []const u8) bool {
    const fragments = localEditFragments(original_prefix, replacement) orelse return false;
    const brace_indent = @import("brace_indent.zig");
    return brace_indent.isCFileFragment(fragments.file_scope) and brace_indent.isCBlockFragment(fragments.body);
}

test "inline C body edits allow helper definitions and preserve the original block" {
    const prefix = "int main(void) {\n";
    try std.testing.expect(validLocalReplacement(prefix, "#include <stdio.h>\n\n" ++ prefix ++
        "    if (1) { puts(\"}\"); }\n    return 0;"));
    try std.testing.expect(validLocalReplacement(prefix, "static int read_byte(FILE *f) { return fgetc(f); }\n" ++
        prefix ++ "    int byte = read_byte(input);"));
    try std.testing.expect(!validLocalReplacement(prefix, prefix ++
        "    extern int read_hello(void);\n    return read_hello();"));
    try std.testing.expect(!validLocalReplacement(prefix, prefix ++
        "    extern int read_hello(void);\n    return read_hello();\n}\n#include <stdio.h>\nint read_hello(void) {"));
    try std.testing.expect(!validLocalReplacement(prefix, "int rewritten(void) {\n    return 0;"));
    try std.testing.expect(!validLocalReplacement("", "    #include <stdio.h>\n    return 0;"));
}

const Placement = struct {
    sites: [3]rope.Rope.Anchor,
    prefix: [7]u8 = undefined,
    len: usize = 0,
};

const InsertionSource = struct {
    start: rope.Rope.Anchor,
    end: rope.Rope.Anchor,
    bytes: []u8,
};

pub const Controller = struct {
    allocator: std.mem.Allocator,
    pool: *staging.Staging,
    id: ?staging.Id = null,
    request_id: i64 = 0,
    insertion: bool = false,
    reject_function_macros: bool = false,
    /// Bytes before a blank-line body target which must be returned verbatim.
    /// A positive length permits file-scope additions ahead of that prefix.
    local_prefix_len: ?usize = null,
    local_syntax_checked: bool = false,
    placement: ?Placement = null,
    insertion_source: ?InsertionSource = null,
    document_generation: u64 = 0,
    skip_output: bool = false,
    original: []u8 = &.{},
    /// Pre-reserved mixed result; rebuilt only on a keyboard decision, never
    /// by steady frame/render work.
    mixed: std.ArrayList(u8) = .empty,
    /// Final Myers plan copied once when review freezes. Capacity is reserved
    /// during `begin`; steady review previews never diff or allocate here.
    frozen_runs: std.ArrayList(diff.Run) = .empty,
    /// Keyed span table (see module header). Sorted by `(line, first)`.
    tracked: [anim.max_spans]RunState = undefined,
    tracked_len: usize = 0,
    next_born: u64 = 1,
    reveal_credit: f32 = 0,
    chars_per_second: f32,
    previous_visible: usize = 0,
    presented_visible: usize = 0,
    stable_old: usize = 0,
    stable_new: usize = 0,
    dirty: bool = false,
    terminal: bool = false,
    review_ready: bool = false,
    in_review: bool = false,
    hunks: [max_hunks]Hunk = undefined,
    hunk_len: usize = 0,
    selected_hunk: usize = 0,
    committed: bool = false,
    stale_drops: u64 = 0,
    revisions: u64 = 0,
    preview_revision: u64 = 0,
    typewriter_runs: u64 = 0,
    delete_runs: u64 = 0,
    insert_runs: u64 = 0,
    morphs: u64 = 0,
    hunk_total: u64 = 0,
    hunk_accepted: u64 = 0,
    hunk_rejected: u64 = 0,
    diff_computations: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, pool: *staging.Staging, chars_per_second: f32) Controller {
        return .{ .allocator = allocator, .pool = pool, .chars_per_second = chars_per_second };
    }

    pub fn deinit(self: *Controller) void {
        self.cancel();
        if (self.original.len > 0) self.allocator.free(self.original);
        self.mixed.deinit(self.allocator);
        self.frozen_runs.deinit(self.allocator);
        self.* = undefined;
    }

    /// Begins one whole-range edit. This is request/input-path setup, not a
    /// steady frame: original bytes and the target capacity are reserved once.
    pub fn begin(self: *Controller, request_id: i64, start: usize, end: usize) !void {
        self.cancel();
        if (self.original.len > 0) self.allocator.free(self.original);
        self.original = try self.pool.editor.buffer.slice(self.allocator, .{ .start = start, .end = end });
        errdefer {
            self.allocator.free(self.original);
            self.original = &.{};
        }
        const id = try self.pool.stage(start, end, "");
        errdefer self.pool.reject(id);
        try self.pool.reserve(id, max_edit_bytes);
        try self.mixed.ensureTotalCapacity(self.allocator, self.original.len + max_edit_bytes);
        try self.frozen_runs.ensureTotalCapacity(self.allocator, diff.max_runs);
        self.insertion = false;
        self.reject_function_macros = false;
        self.local_prefix_len = null;
        self.resetRequest(id, request_id);
    }

    pub fn beginInsertion(self: *Controller, request_id: i64, sites: InsertionSites, fallback: usize, source: ?rope.Range) !void {
        try self.begin(request_id, fallback, fallback);
        errdefer self.cancel();
        const buffer = &self.pool.editor.buffer;
        var anchors: [3]rope.Rope.Anchor = undefined;
        var count: usize = 0;
        while (count < anchors.len) : (count += 1) {
            anchors[count] = buffer.createAnchor(([_]usize{ sites.local, sites.outer, sites.file })[count], .left) catch |err| {
                for (anchors[0..count]) |anchor| buffer.destroyAnchor(anchor);
                return err;
            };
        }
        self.insertion = true;
        self.placement = .{ .sites = anchors };
        if (source) |range| {
            const bytes = try buffer.slice(self.allocator, range);
            errdefer self.allocator.free(bytes);
            const start = try buffer.createAnchor(range.start, .left);
            errdefer buffer.destroyAnchor(start);
            const end = try buffer.createAnchor(range.end, .right);
            self.insertion_source = .{ .start = start, .end = end, .bytes = bytes };
        }
    }

    pub fn restart(self: *Controller, request_id: i64) !void {
        const id = self.id orelse return error.NoActiveEdit;
        if (!self.refreshDocument()) return error.StaleEdit;
        try self.pool.restart(id);
        self.releasePlacement();
        self.resetRequest(id, request_id);
    }

    fn resetRequest(self: *Controller, id: staging.Id, request_id: i64) void {
        self.mixed.clearRetainingCapacity();
        self.frozen_runs.clearRetainingCapacity();
        self.id = id;
        self.request_id = request_id;
        self.document_generation = self.pool.editor.history.generation();
        self.skip_output = false;
        self.local_syntax_checked = false;
        self.tracked_len = 0;
        self.reveal_credit = 0;
        self.previous_visible = 0;
        self.presented_visible = 0;
        self.stable_old = 0;
        self.stable_new = 0;
        self.dirty = true;
        self.terminal = false;
        self.review_ready = false;
        self.in_review = false;
        self.hunk_len = 0;
        self.selected_hunk = 0;
        self.committed = false;
        self.hunk_total = 0;
        self.hunk_accepted = 0;
        self.hunk_rejected = 0;
        self.diff_computations = 0;
    }

    pub fn active(self: *const Controller) bool {
        return self.id != null;
    }

    /// Rebase source coordinates and span positions after ordinary typing.
    /// Length alone cannot distinguish an unrelated edit from a replacement
    /// of the same size, so validate the source bytes before accepting either.
    pub fn refreshDocument(self: *Controller) bool {
        const id = self.id orelse return false;
        const generation = self.pool.editor.history.generation();
        if (self.document_generation == generation) return self.pool.get(id) != null;
        if (self.pool.isStale(id)) return false;
        const target = self.pool.get(id).?;
        const buffer = &self.pool.editor.buffer;
        if (!buffer.matchesAt(target.start, self.original)) return false;
        if (self.insertion and target.start != 0 and !buffer.matchesAt(target.start - 1, "\n")) return false;
        if (self.insertion_source) |source| {
            const start = buffer.anchorOffset(source.start);
            const end = buffer.anchorOffset(source.end);
            if (end -| start != source.bytes.len or !buffer.matchesAt(start, source.bytes)) return false;
        }
        self.document_generation = generation;
        self.dirty = true;
        return true;
    }

    fn releasePlacement(self: *Controller) void {
        if (self.placement) |placement| {
            for (placement.sites) |anchor| self.pool.editor.buffer.destroyAnchor(anchor);
            self.placement = null;
        }
    }

    fn releaseInsertionSource(self: *Controller) void {
        if (self.insertion_source) |source| {
            self.pool.editor.buffer.destroyAnchor(source.start);
            self.pool.editor.buffer.destroyAnchor(source.end);
            self.allocator.free(source.bytes);
            self.insertion_source = null;
        }
    }

    pub fn reviewing(self: *const Controller) bool {
        return self.in_review;
    }

    pub fn hunkCount(self: *const Controller) usize {
        return self.hunk_len;
    }
    pub fn acceptedCount(self: *const Controller) usize {
        return @intCast(self.hunk_accepted);
    }

    pub fn rejectedCount(self: *const Controller) usize {
        return @intCast(self.hunk_rejected);
    }

    pub fn hunkAt(self: *const Controller, index: usize) ?Hunk {
        if (index >= self.hunk_len) return null;
        return self.hunks[index];
    }

    /// Decision owning `offset` in the current review composite, or null for
    /// unchanged/equal bytes. Hunk ranges are sorted, so lookup is logarithmic
    /// on the glyph path.
    pub fn decisionAt(self: *const Controller, offset: usize) ?Decision {
        if (!self.in_review) return null;
        var lo: usize = 0;
        var hi = self.hunk_len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const hunk = self.hunks[mid];
            if (offset < hunk.composite_start) {
                hi = mid;
            } else if (offset >= hunk.composite_end) {
                lo = mid + 1;
            } else {
                return hunk.decision;
            }
        }
        return null;
    }

    /// Appends a sidecar delta. Split UTF-8 sequences remain hidden until a
    /// later chunk completes them. Capacity exhaustion degrades by cancelling
    /// this proposal; it never allocates on the frame path.
    pub fn append(self: *Controller, request_id: i64, chunk: []const u8) !bool {
        if (self.id == null or request_id != self.request_id or self.terminal) {
            self.stale_drops += 1;
            return false;
        }
        const id = self.id.?;
        var at: usize = 0;
        while (self.placement != null and at < chunk.len) {
            const placement = &self.placement.?;
            placement.prefix[placement.len] = chunk[at];
            placement.len += 1;
            at += 1;
            const prefix = placement.prefix[0..placement.len];
            const headers = [_][]const u8{ "@local\n", "@outer\n", "@file\n", "@none\n" };
            var could_match = false;
            for (headers, 0..) |header, index| {
                if (!std.mem.startsWith(u8, header, prefix)) continue;
                could_match = true;
                if (header.len != prefix.len) break;
                const sites = placement.sites;
                if (index == 3) {
                    self.skip_output = true;
                } else {
                    const target = self.pool.editor.buffer.anchorOffset(sites[index]);
                    if (target != 0 and !self.pool.editor.buffer.matchesAt(target - 1, "\n")) return error.StaleEdit;
                    try self.pool.relocateInsertion(id, target);
                }
                self.releasePlacement();
                break;
            }
            if (!could_match) {
                try self.pushText(id, prefix);
                self.releasePlacement();
            }
        }
        if (!self.skip_output) try self.pushText(id, chunk[at..]);
        return true;
    }

    fn pushText(self: *Controller, id: staging.Id, text: []const u8) !void {
        if (text.len == 0) return;
        if (text.len > max_edit_bytes - self.pool.get(id).?.text.items.len) return error.StreamCapacityExceeded;
        try self.pool.push(id, text);
    }

    /// Applies a cumulative adversarial snapshot. Used by providers which can
    /// revise their active tail and by deterministic replay. Anchored prefix
    /// bytes are enforced by Staging and cannot be retyped.
    pub fn revise(self: *Controller, request_id: i64, snapshot: []const u8) !staging.Staging.Revision {
        if (self.id == null or request_id != self.request_id or self.terminal) {
            self.stale_drops += 1;
            return error.StaleEdit;
        }
        if (snapshot.len > max_edit_bytes) return error.StreamCapacityExceeded;
        const revision = try self.pool.revise(self.id.?, snapshot);
        self.reveal_credit = 0;
        self.previous_visible = self.pool.get(self.id.?).?.visible;
        self.presented_visible = @min(self.presented_visible, self.previous_visible);
        var kept: usize = 0;
        for (self.tracked[0..self.tracked_len]) |span| {
            if (span.kind == .insert and span.key >= insertKey(revision.old_changed.start)) continue;
            self.tracked[kept] = span;
            kept += 1;
        }
        self.tracked_len = kept;
        self.dirty = true;
        self.revisions += 1;
        return revision;
    }

    pub fn finish(self: *Controller, request_id: i64) !bool {
        if (self.id == null or request_id != self.request_id) {
            self.stale_drops += 1;
            return false;
        }
        const id = self.id.?;
        if (self.placement) |*placement| {
            const prefix = placement.prefix[0..placement.len];
            if (std.mem.eql(u8, prefix, "@none")) self.skip_output = true else try self.pushText(id, prefix);
            self.releasePlacement();
        }
        const text = self.pool.get(id).?.text.items;
        if (self.local_prefix_len) |len| {
            if (!validLocalReplacement(self.original[0..len], text)) return error.EditLeavesBlock;
        }
        if (self.reject_function_macros and definesFunctionMacro(text)) return error.FunctionMacroInsertion;
        if (self.insertion and text.len != 0) {
            if (!std.mem.endsWith(u8, text, "\n")) try self.pushText(id, "\n\n") else if (!std.mem.endsWith(u8, text, "\n\n")) try self.pushText(id, "\n");
        }
        try self.pool.finish(id);
        self.terminal = true;
        return true;
    }

    pub fn cancel(self: *Controller) void {
        self.releasePlacement();
        self.releaseInsertionSource();
        if (self.id) |id| self.pool.reject(id);
        self.id = null;
        self.tracked_len = 0;
        self.terminal = false;
        self.review_ready = false;
        self.in_review = false;
        self.hunk_len = 0;
        self.dirty = false;
        self.mixed.clearRetainingCapacity();
        self.frozen_runs.clearRetainingCapacity();
    }

    /// True iff no span is in motion. At-rest spans may still sit in the
    /// table at scale 1 (inserts) or scale 0 (deletes); they render exactly
    /// like static text and leave only when the plan drops their bytes.
    pub fn settled(self: *const Controller) bool {
        for (self.tracked[0..self.tracked_len]) |*t| {
            if (!t.scale.atRest()) return false;
        }
        return true;
    }

    pub fn hasPreview(self: *const Controller) bool {
        return self.previous_visible != 0 or self.terminal;
    }

    pub fn pendingCEditCheck(self: *const Controller) ?CEditFragments {
        const len = self.local_prefix_len orelse return null;
        if (!self.terminal or self.local_syntax_checked) return null;
        const id = self.id orelse return null;
        return localEditFragments(self.original[0..len], self.pool.get(id).?.text.items);
    }

    fn reveal(self: *Controller, id: staging.Id, dt_seconds: f32) usize {
        const edit = self.pool.get(id).?;
        if (self.local_prefix_len) |len| {
            if (len != 0 and edit.visible == 0) {
                // Wait for the echoed fixed bytes, then reveal them in one
                // step so the untouched source never animates as a deletion.
                const fragments = localEditFragments(self.original[0..len], edit.text.items) orelse return 0;
                const body = edit.text.items.len - fragments.body.len;
                const count = std.unicode.utf8CountCodepoints(edit.text.items[0..body]) catch return 0;
                _ = self.pool.revealMore(id, count);
            }
        }
        if (self.chars_per_second <= 0) return self.pool.revealAll(id);
        const remaining = edit.text.items[edit.visible..];
        if (staging.revealedBytes(remaining, 1, 1) == 0) {
            self.reveal_credit = 0;
            return edit.visible;
        }
        self.reveal_credit += dt_seconds * self.chars_per_second;
        const count: usize = @intFromFloat(@min(@floor(self.reveal_credit), max_edit_bytes));
        self.reveal_credit -= @floatFromInt(count);
        return self.pool.revealMore(id, count);
    }

    /// Advances reveal and springs. Reaching the terminal/rest condition only
    /// arms review freezing; it never commits. `preview` owns the arena-backed
    /// final Myers plan and freezes its bounded hunk metadata on the next
    /// rendered frame.
    pub fn step(self: *Controller, dt_seconds: f32) !void {
        const id = self.id orelse return;
        if (!self.refreshDocument()) {
            self.stale_drops += 1;
            self.cancel();
            return;
        }
        if (!self.in_review) {
            const visible = self.reveal(id, dt_seconds);
            if (visible != self.previous_visible) {
                self.previous_visible = visible;
                self.dirty = true;
            }
            for (self.tracked[0..self.tracked_len]) |*t| t.scale.step(dt_seconds);
            const staged_edit = self.pool.get(id) orelse return;
            if (self.terminal and (self.local_prefix_len == null or self.local_syntax_checked) and !self.dirty and
                staged_edit.visible == staged_edit.text.items.len and self.settled())
            {
                self.review_ready = true;
            }
        }
    }

    pub fn navigate(self: *Controller, delta: isize) void {
        if (!self.in_review or self.hunk_len == 0 or delta == 0) return;
        const len: isize = @intCast(self.hunk_len);
        const current: isize = @intCast(self.selected_hunk);
        self.selected_hunk = @intCast(@mod(current + delta, len));
    }

    pub fn decideSelected(self: *Controller, decision: Decision) !Resolution {
        if (decision == .unresolved or !self.in_review or self.hunk_len == 0) {
            return error.NotReviewing;
        }
        const id = self.id orelse return error.NotReviewing;
        if (!self.refreshDocument()) {
            self.stale_drops += 1;
            self.cancel();
            return .discarded;
        }

        const prior = self.hunks[self.selected_hunk].decision;
        if (prior == .accepted) self.hunk_accepted -= 1;
        if (prior == .rejected) self.hunk_rejected -= 1;
        self.hunks[self.selected_hunk].decision = decision;
        if (decision == .accepted) self.hunk_accepted += 1;
        if (decision == .rejected) self.hunk_rejected += 1;
        self.dirty = true;

        if (self.hunk_accepted + self.hunk_rejected == self.hunk_len) {
            return self.finalizeReview(id);
        }
        var offset: usize = 1;
        while (offset < self.hunk_len) : (offset += 1) {
            const index = (self.selected_hunk + offset) % self.hunk_len;
            if (self.hunks[index].decision == .unresolved) {
                self.selected_hunk = index;
                break;
            }
        }
        return .pending;
    }

    pub fn acceptRemaining(self: *Controller) !Resolution {
        const id = self.id orelse return error.NotReviewing;
        if (!self.in_review) return error.NotReviewing;
        if (!self.refreshDocument()) {
            self.stale_drops += 1;
            self.cancel();
            return .discarded;
        }
        for (self.hunks[0..self.hunk_len]) |*hunk| {
            if (hunk.decision == .unresolved) hunk.decision = .accepted;
        }
        self.hunk_accepted = self.hunk_len - self.hunk_rejected;
        return self.finalizeReview(id);
    }

    /// Live spans of exactly `line`, ascending by `first`, mapped into the
    /// shared `anim.Span` shape. Borrowed until the next mutating call.
    pub fn lineSpans(self: *const Controller, line: usize, out: []anim.Span) usize {
        var written: usize = 0;
        for (self.tracked[0..self.tracked_len]) |t| {
            if (t.line < line) continue;
            if (t.line > line) break;
            if (written == out.len) break;
            out[written] = .{
                .id = @truncate(t.born),
                .kind = t.kind,
                .line = t.line,
                .first = t.first,
                .count = t.count,
                .scale = t.scale,
            };
            written += 1;
        }
        return written;
    }

    /// Builds the streaming or post-stream review composite in the caller's
    /// frame arena. Unresolved hunks retain their delete/insert diff spans;
    /// accepted hunks contribute proposed bytes and rejected hunks contribute
    /// original bytes independently.
    pub fn preview(self: *Controller, arena: std.mem.Allocator) !Preview {
        const id = self.id orelse return error.NoActiveEdit;
        if (!self.refreshDocument()) return error.StaleEdit;
        const staged_edit = self.pool.get(id).?;
        const visible_target = staged_edit.text.items[0..staged_edit.visible];
        const start = staged_edit.start;
        const end = staged_edit.end;

        if (self.dirty) self.preview_revision +%= 1;
        if (self.dirty and self.settled() and !self.in_review) {
            try self.advanceStablePrefix(arena, visible_target);
        }
        var transient_plan: diff.Plan = undefined;
        var owns_plan = false;
        defer if (owns_plan) transient_plan.deinit();
        var runs: []const diff.Run = self.frozen_runs.items;
        if (!self.in_review) {
            transient_plan = try diff.myersChars(
                arena,
                self.original[self.stable_old..],
                visible_target[self.stable_new..],
            );
            owns_plan = true;
            self.diff_computations += 1;
            runs = transient_plan.runs;
        }

        const document = try self.pool.editor.buffer.bytes(arena);
        if (self.review_ready and !self.in_review) {
            try self.freezeReview(runs);
            runs = self.frozen_runs.items;
            if (self.hunk_len == 0) {
                self.cancel();
                return .{ .bytes = document, .range = .{ .start = start, .end = end }, .original_end = end, .revision = self.preview_revision };
            }
        }

        var deleted: std.ArrayList(rope.Range) = .empty;
        var desired: std.ArrayList(Desired) = .empty;
        defer desired.deinit(arena);
        var animate_from = self.presented_visible;
        if (self.dirty) {
            for (self.tracked[0..self.tracked_len]) |span| {
                if (span.kind == .insert and !span.scale.atRest()) animate_from = @min(animate_from, @as(usize, @intCast(span.key >> 1)));
            }
        }
        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(arena, document.len + self.original.len + visible_target.len + 1);
        try out.appendSlice(arena, document[0..start]);

        var point = Point{ .line = 0, .column = 0 };
        advancePoint(&point, document[0..start]);
        try out.appendSlice(arena, visible_target[0..self.stable_new]);
        advancePoint(&point, visible_target[0..self.stable_new]);

        var delete_count: u64 = 0;
        var insert_count: u64 = 0;
        var run_index: usize = 0;
        var hunk_index: usize = 0;
        while (run_index < runs.len) {
            const run = runs[run_index];
            if (run.kind == .equal) {
                const bytes = visible_target[self.stable_new + run.new_start .. self.stable_new + run.new_end];
                try out.appendSlice(arena, bytes);
                advancePoint(&point, bytes);
                run_index += 1;
                continue;
            }

            if (self.in_review) {
                const hunk = &self.hunks[hunk_index];
                hunk.line = point.line;
                hunk.composite_start = out.items.len;
                switch (hunk.decision) {
                    .accepted => {
                        const bytes = visible_target[hunk.new_start..hunk.new_end];
                        try out.appendSlice(arena, bytes);
                        advancePoint(&point, bytes);
                    },
                    .rejected => {
                        const bytes = self.original[hunk.old_start..hunk.old_end];
                        try out.appendSlice(arena, bytes);
                        advancePoint(&point, bytes);
                    },
                    .unresolved => {
                        while (run_index < runs.len and runs[run_index].kind != .equal) : (run_index += 1) {
                            const changed = runs[run_index];
                            switch (changed.kind) {
                                .delete => {
                                    const bytes = self.original[self.stable_old + changed.old_start .. self.stable_old + changed.old_end];
                                    if (self.dirty) {
                                        try collectDelete(
                                            arena,
                                            &desired,
                                            self.stable_old + changed.old_start,
                                            point,
                                            bytes,
                                        );
                                    }
                                    try deleted.append(arena, .{ .start = out.items.len, .end = out.items.len + bytes.len });
                                    try out.appendSlice(arena, bytes);
                                    advancePoint(&point, bytes);
                                },
                                .insert => {
                                    const bytes = visible_target[self.stable_new + changed.new_start .. self.stable_new + changed.new_end];
                                    if (self.dirty) {
                                        try collectInsert(
                                            arena,
                                            &desired,
                                            self.stable_new + changed.new_start,
                                            animate_from,
                                            point,
                                            bytes,
                                        );
                                    }
                                    try out.appendSlice(arena, bytes);
                                    advancePoint(&point, bytes);
                                },
                                .equal => unreachable,
                            }
                        }
                        hunk.composite_end = out.items.len;
                        hunk_index += 1;
                        continue;
                    },
                }
                while (run_index < runs.len and runs[run_index].kind != .equal) : (run_index += 1) {}
                hunk.composite_end = out.items.len;
                hunk_index += 1;
                continue;
            }

            switch (run.kind) {
                .delete => {
                    const bytes = self.original[self.stable_old + run.old_start .. self.stable_old + run.old_end];
                    if (self.dirty) {
                        try collectDelete(arena, &desired, self.stable_old + run.old_start, point, bytes);
                    }
                    try deleted.append(arena, .{ .start = out.items.len, .end = out.items.len + bytes.len });
                    try out.appendSlice(arena, bytes);
                    advancePoint(&point, bytes);
                    delete_count += 1;
                },
                .insert => {
                    const bytes = visible_target[self.stable_new + run.new_start .. self.stable_new + run.new_end];
                    if (self.dirty) {
                        try collectInsert(arena, &desired, self.stable_new + run.new_start, animate_from, point, bytes);
                    }
                    try out.appendSlice(arena, bytes);
                    advancePoint(&point, bytes);
                    insert_count += 1;
                },
                .equal => unreachable,
            }
            run_index += 1;
        }
        // A line insertion has its own row throughout the reveal, even
        // while the provider's final newline is still waiting to be shown.
        if (self.insertion and end < document.len and out.items.len > start and out.items[out.items.len - 1] != '\n') {
            try out.append(arena, '\n');
        }
        const replacement_end = out.items.len;
        try out.appendSlice(arena, document[end..]);

        if (self.dirty) {
            const begun = self.reconcile(desired.items);
            self.presented_visible = visible_target.len;
            if (!self.in_review) {
                self.delete_runs += begun.deletes;
                self.insert_runs += begun.inserts;
                self.typewriter_runs += begun.inserts;
                self.morphs += @min(delete_count, insert_count);
            }
            self.dirty = false;
        }
        return .{
            .bytes = out.items,
            .range = .{ .start = start, .end = replacement_end },
            .original_end = end,
            .deleted = deleted.items,
            .revision = self.preview_revision,
        };
    }

    fn freezeReview(self: *Controller, runs: []const diff.Run) !void {
        // `begin` reserved `diff.max_runs` slots and `myersChars`'s own
        // guard bounds every plan below that, so this cannot fire today —
        // but a ReleaseFast build strips asserts, so the impossible plan
        // must still fail cleanly instead of corrupting `frozen_runs`.
        if (runs.len > self.frozen_runs.capacity) return error.TooManyRuns;
        self.frozen_runs.clearRetainingCapacity();
        self.frozen_runs.appendSliceAssumeCapacity(runs);
        self.hunk_len = 0;
        var open = false;
        for (self.frozen_runs.items) |run| {
            if (run.kind == .equal) {
                open = false;
                continue;
            }
            if (!open) {
                if (self.hunk_len == max_hunks) return error.TooManyHunks;
                self.hunks[self.hunk_len] = .{
                    .old_start = self.stable_old + run.old_start,
                    .old_end = self.stable_old + run.old_end,
                    .new_start = self.stable_new + run.new_start,
                    .new_end = self.stable_new + run.new_end,
                };
                self.hunk_len += 1;
                open = true;
            } else {
                const hunk = &self.hunks[self.hunk_len - 1];
                hunk.old_end = self.stable_old + run.old_end;
                hunk.new_end = self.stable_new + run.new_end;
            }
        }
        self.hunk_total = self.hunk_len;
        self.selected_hunk = 0;
        self.review_ready = false;
        self.in_review = self.hunk_len > 0;
        // The exact same final plan was already reconciled and settled before
        // `review_ready` could arm. Freezing metadata creates no new spans.
        self.dirty = false;
    }

    fn assembleProposal(self: *Controller, text: []const u8) void {
        self.mixed.clearRetainingCapacity();
        var old_at: usize = 0;
        for (self.hunks[0..self.hunk_len]) |hunk| {
            self.mixed.appendSlice(self.allocator, self.original[old_at..hunk.old_start]) catch unreachable;
            switch (hunk.decision) {
                .accepted, .unresolved => self.mixed.appendSlice(
                    self.allocator,
                    text[hunk.new_start..hunk.new_end],
                ) catch unreachable,
                .rejected => self.mixed.appendSlice(
                    self.allocator,
                    self.original[hunk.old_start..hunk.old_end],
                ) catch unreachable,
            }
            old_at = hunk.old_end;
        }
        self.mixed.appendSlice(self.allocator, self.original[old_at..]) catch unreachable;
    }

    /// The proposal as currently reviewed, including the original bytes for
    /// rejected hunks. It remains staged while a refinement is in flight.
    pub fn refinement(self: *Controller) !struct { start: usize, end: usize, text: []const u8 } {
        const id = self.id orelse return error.NotReviewing;
        if (!self.in_review or !self.refreshDocument()) return error.NotReviewing;
        const target = self.pool.get(id).?;
        self.assembleProposal(target.text.items);
        return .{ .start = target.start, .end = target.end, .text = self.mixed.items };
    }

    fn finalizeReview(self: *Controller, id: staging.Id) !Resolution {
        const target = self.pool.get(id) orelse return error.UnknownEdit;
        self.assembleProposal(target.text.items);

        if (self.local_prefix_len) |len| {
            if (!validLocalReplacement(self.original[0..len], self.mixed.items)) {
                self.cancel();
                return .discarded;
            }
        }
        const changed = !std.mem.eql(u8, self.mixed.items, self.original);
        if (changed) {
            try self.pool.commitReplacement(id, self.mixed.items);
            self.committed = true;
        } else {
            self.pool.reject(id);
        }
        self.releaseInsertionSource();
        self.id = null;
        self.tracked_len = 0;
        self.terminal = false;
        self.review_ready = false;
        self.in_review = false;
        self.dirty = false;
        return if (changed) .committed else .unchanged;
    }

    /// Rebuilds the keyed table from this frame's desired spans. Matched keys
    /// keep their spring and adopt the new geometry; unseen keys begin at the
    /// kind's origin; vanished keys drop. Returns how many new spans of each
    /// kind were begun.
    fn reconcile(self: *Controller, desired: []const Desired) Begun {
        var begun: Begun = .{ .deletes = 0, .inserts = 0 };
        var next: [anim.max_spans]RunState = undefined;
        var n: usize = 0;
        for (desired) |d| {
            var match: ?RunState = null;
            for (self.tracked[0..self.tracked_len]) |t| {
                if (t.key == d.key) {
                    match = t;
                    break;
                }
            }
            if (match) |m| {
                if (d.kind == .insert and m.scale.atRest()) continue;
                if (n == anim.max_spans) {
                    // A matched insert that no longer fits is dropped (static
                    // scale 1 renders identically); a matched delete evicts
                    // the oldest insert to keep its collapse alive.
                    if (m.kind == .insert) continue;
                    if (!evictOldest(&next, n, true)) continue;
                    n -= 1;
                }
                next[n] = m;
                next[n].line = d.line;
                next[n].first = d.first;
                next[n].count = d.count;
                n += 1;
                continue;
            }
            if (d.kind == .insert and d.key < insertKey(self.presented_visible)) continue;
            if (n == anim.max_spans) {
                // Pool exhaustion degrades exactly like `anim.Animator`: the
                // oldest insert is evicted first (static scale 1 is safe for
                // an insert); the displaced slot is reused by the new span.
                // An all-delete pool skips new inserts entirely rather than
                // disturb a collapsing delete (its zero-width frame must
                // survive until the plan drops it).
                if (d.kind == .insert and evictOldest(&next, n, true)) {
                    n -= 1;
                } else if (evictOldest(&next, n, false)) {
                    n -= 1;
                } else continue;
            }
            next[n] = .{
                .key = d.key,
                .kind = d.kind,
                .line = d.line,
                .first = d.first,
                .count = d.count,
                .scale = newSpring(d.kind),
                .born = self.next_born,
            };
            self.next_born += 1;
            n += 1;
            switch (d.kind) {
                .delete => begun.deletes += 1,
                .insert => begun.inserts += 1,
            }
        }
        @memcpy(self.tracked[0..n], next[0..n]);
        self.tracked_len = n;
        return begun;
    }

    fn advanceStablePrefix(self: *Controller, arena: std.mem.Allocator, target: []const u8) !void {
        const id = self.id.?;
        const anchors = try diff.patienceAnchors(arena, self.original[self.stable_old..], target[self.stable_new..]);
        defer arena.free(anchors);
        var old_line: usize = 0;
        var new_line: usize = 0;
        for (anchors) |anchor| {
            if (anchor.old_line != old_line or anchor.new_line != new_line) break;
            const old_start = self.stable_old + anchor.old_byte;
            const new_start = self.stable_new + anchor.new_byte;
            const old_end = lineEnd(self.original, old_start) orelse break;
            const new_end = lineEnd(target, new_start) orelse break;
            if (!std.mem.eql(u8, self.original[old_start..old_end], target[new_start..new_end])) break;
            self.stable_old = old_end;
            self.stable_new = new_end;
            old_line += 1;
            new_line += 1;
        }
        if (self.stable_new > self.pool.get(id).?.stable_prefix) {
            try self.pool.anchor(id, self.stable_new);
        }
    }
};

/// Evicts the oldest-born span from `next[0..len]`, inserts only when
/// `inserts_only`. Returns false when nothing qualified.
fn evictOldest(next: []RunState, len: usize, inserts_only: bool) bool {
    std.debug.assert(len > 0);
    var victim: usize = 0;
    var found = false;
    for (next[0..len], 0..) |t, i| {
        if (inserts_only and t.kind != .insert) continue;
        if (!found or t.born < next[victim].born) {
            victim = i;
            found = true;
        }
    }
    if (!found) return false;
    var cursor = victim;
    while (cursor + 1 < len) : (cursor += 1) next[cursor] = next[cursor + 1];
    return true;
}

/// Advances a composite-walk position over `bytes`: newlines reset the column,
/// every other codepoint advances it.
fn advancePoint(point: *Point, bytes: []const u8) void {
    var i: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        if (bytes[i] == '\n') {
            point.line += 1;
            point.column = 0;
        } else point.column += 1;
        i += len;
    }
}

/// Desired spans for one delete run. A run may span lines, but a span is
/// per-line, so the doomed bytes are segmented at newlines (the newline
/// codepoint itself is unspanned — it has no width). Each segment keys on its
/// own absolute offset in `original`, so segmentation changes only re-begin
/// the segments that actually changed.
fn collectDelete(
    arena: std.mem.Allocator,
    desired: *std.ArrayList(Desired),
    base_old_offset: usize,
    start: Point,
    bytes: []const u8,
) !void {
    var line = start.line;
    var col = start.column;
    var seg_line = start.line;
    var seg_col = start.column;
    var seg_byte: usize = 0;
    var seg_cp: usize = 0;
    var i: usize = 0;
    var cp: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        if (bytes[i] == '\n') {
            if (cp > seg_cp) {
                try desired.append(arena, .{
                    .key = deleteKey(base_old_offset + seg_byte),
                    .kind = .delete,
                    .line = seg_line,
                    .first = seg_col,
                    .count = cp - seg_cp,
                });
            }
            line += 1;
            col = 0;
            seg_line = line;
            seg_col = col;
            seg_byte = i + 1;
            seg_cp = cp + 1;
        } else {
            col += 1;
        }
        cp += 1;
        i += len;
    }
    if (cp > seg_cp) {
        try desired.append(arena, .{
            .key = deleteKey(base_old_offset + seg_byte),
            .kind = .delete,
            .line = seg_line,
            .first = seg_col,
            .count = cp - seg_cp,
        });
    }
}
/// Desired spans for one insert run: one expanding span per codepoint, the
/// typewriter pattern. Keys are the codepoint's absolute byte offset in the
/// staged text, stable as the reveal advances.
fn collectInsert(
    arena: std.mem.Allocator,
    desired: *std.ArrayList(Desired),
    base_new_offset: usize,
    animate_from: usize,
    start: Point,
    bytes: []const u8,
) !void {
    var i = @min(bytes.len, animate_from -| base_new_offset);
    var point = start;
    advancePoint(&point, bytes[0..i]);
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        if (bytes[i] == '\n') {
            point.line += 1;
            point.column = 0;
        } else {
            try desired.append(arena, .{
                .key = insertKey(base_new_offset + i),
                .kind = .insert,
                .line = point.line,
                .first = point.column,
                .count = 1,
            });
            point.column += 1;
        }
        i += len;
    }
}

fn lineEnd(text: []const u8, start: usize) ?usize {
    const newline = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse return null;
    return newline + 1;
}

pub const DemoStats = struct {
    anchored_bytes: usize,
    rediff_start: usize,
    typewriter_runs: u64,
    delete_runs: u64,
    insert_runs: u64,
    morphs: u64,
    prefix_wiggle_bytes: usize,
    final_match: bool,
    committed: bool,
    arena_growth: usize,
};

pub fn runAdversarial(allocator: std.mem.Allocator) !DemoStats {
    var editor = state.EditorState.init(allocator);
    defer editor.deinit();
    const original = "header\nreturn left + right;\nfooter\n";
    const first = "header\nreturn left + value;\nfooter\n";
    const revised = "header\nreturn left - value;\nfooter\n";
    try editor.insertText(original);
    const generation = editor.history.generation();
    var pool = staging.Staging.init(allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(allocator, &pool, 0);
    defer controller.deinit();
    try controller.begin(7, 0, editor.buffer.length());

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    _ = try arena.allocator().alloc(u8, 4 * 1024 * 1024);
    _ = arena.reset(.retain_capacity);
    const capacity = arena.queryCapacity();

    _ = try controller.revise(7, first);
    _ = controller.pool.revealAll(controller.id.?);
    _ = try controller.preview(arena.allocator());
    while (!controller.settled()) _ = try controller.step(1.0 / 60.0);
    _ = arena.reset(.retain_capacity);
    _ = try controller.preview(arena.allocator());
    const anchored_bytes = controller.stable_new;
    const stable_copy = try allocator.dupe(u8, first[0..anchored_bytes]);
    defer allocator.free(stable_copy);

    _ = try controller.revise(7, revised);
    _ = controller.pool.revealAll(controller.id.?);
    _ = arena.reset(.retain_capacity);
    const preview = try controller.preview(arena.allocator());
    _ = preview;
    const rediff_start = controller.stable_new;
    const prefix_wiggle = if (std.mem.eql(u8, stable_copy, revised[0..anchored_bytes])) 0 else anchored_bytes;
    _ = try controller.finish(7);
    try settleIntoReview(&controller, &arena);
    if (try acceptAllReview(&controller) != .committed) return error.ReviewDidNotCommit;
    const final = try editor.buffer.bytes(allocator);
    defer allocator.free(final);
    const final_match = std.mem.eql(u8, final, revised);
    if (editor.history.generation() != generation + 1) return error.NotOneTransaction;
    if (!try editor.undo()) return error.NotUndoable;
    const undone = try editor.buffer.bytes(allocator);
    defer allocator.free(undone);
    if (!std.mem.eql(u8, undone, original)) return error.BadUndo;
    return .{
        .anchored_bytes = anchored_bytes,
        .rediff_start = rediff_start,
        .typewriter_runs = controller.typewriter_runs,
        .delete_runs = controller.delete_runs,
        .insert_runs = controller.insert_runs,
        .morphs = controller.morphs,
        .prefix_wiggle_bytes = prefix_wiggle,
        .final_match = final_match,
        .committed = controller.committed,
        .arena_growth = @intFromBool(arena.queryCapacity() > capacity),
    };
}

pub fn formatDemoStats(buf: []u8, stats: DemoStats) []const u8 {
    return std.fmt.bufPrint(buf, "morph: anchored={d}B rediff_start={d} typewriter_runs={d} delete_runs={d} insert_runs={d} morphs={d} prefix_wiggle={d}B final_match={} committed={} arena_growth={d}", .{ stats.anchored_bytes, stats.rediff_start, stats.typewriter_runs, stats.delete_runs, stats.insert_runs, stats.morphs, stats.prefix_wiggle_bytes, stats.final_match, stats.committed, stats.arena_growth }) catch buf[0..0];
}

// ---

const testing = std.testing;

/// Asserts the table invariants the render path relies on: sorted by
/// `(line, first)` and non-overlapping, as `shape.Span` requires.
fn expectTableOrdered(controller: *const Controller) !void {
    var previous: ?RunState = null;
    for (controller.tracked[0..controller.tracked_len]) |t| {
        if (previous) |p| {
            try testing.expect(t.line > p.line or (t.line == p.line and t.first > p.first));
            try testing.expect(t.line > p.line or p.first + p.count <= t.first);
        }
        previous = t;
    }
}

fn settleIntoReview(controller: *Controller, arena: *std.heap.ArenaAllocator) !void {
    var guard: usize = 0;
    while (controller.active() and !controller.reviewing() and guard < 10000) : (guard += 1) {
        try controller.step(1.0 / 60.0);
        _ = arena.reset(.retain_capacity);
        _ = try controller.preview(arena.allocator());
    }
    if (!controller.reviewing()) return error.ReviewDidNotStart;
}

fn acceptAllReview(controller: *Controller) !Resolution {
    var result: Resolution = .pending;
    while (controller.reviewing()) result = try controller.decideSelected(.accepted);
    return result;
}

test "delete collapse keeps spring identity then waits for explicit hunk acceptance" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("aa XX bb");
    const generation = editor.history.generation();

    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try controller.begin(1, 0, editor.buffer.length());
    _ = try controller.revise(1, "aa YY bb");

    // First dirty frame after the reveal caught up: the doomed "XX" run and
    // the arriving "YY" codepoints get their spans.
    _ = try controller.step(1.0 / 60.0); // cps = 0: reveals everything
    _ = try controller.preview(arena.allocator());
    try expectTableOrdered(&controller);
    try testing.expect(!controller.settled());

    var delete_scale: ?f32 = null;
    for (controller.tracked[0..controller.tracked_len]) |t| {
        if (t.kind == .delete) delete_scale = t.scale.value;
    }
    try testing.expect(delete_scale != null);
    try testing.expect(delete_scale.? > 0.0);

    // Each adversarial echo re-diffs the same snapshot. The delete span must
    // keep its spring (strictly collapsing, never restarted at 1.0) while the
    // plan is rebuilt — the regression the per-frame clear+begin used to hit.
    var previous = delete_scale.?;
    for (0..4) |_| {
        _ = try controller.step(1.0 / 60.0);
        _ = try controller.revise(1, "aa YY bb");
        _ = try controller.preview(arena.allocator());
        try expectTableOrdered(&controller);
        for (controller.tracked[0..controller.tracked_len]) |t| {
            if (t.kind != .delete) continue;
            try testing.expect(t.scale.value < previous);
            previous = t.scale.value;
        }
    }

    // Terminal done + fully revealed + every spring at rest freezes a hunk
    // review. The document remains unchanged until an explicit decision.
    _ = try controller.finish(1);
    try settleIntoReview(&controller, &arena);
    try testing.expect(controller.reviewing());
    try testing.expectEqual(@as(usize, 1), controller.hunkCount());
    const before_decision = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(before_decision);
    try testing.expectEqualStrings("aa XX bb", before_decision);
    try testing.expectEqual(generation, editor.history.generation());
    try testing.expectEqual(Resolution.committed, try controller.decideSelected(.accepted));
    try testing.expect(!controller.active());
    const final = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(final);
    try testing.expectEqualStrings("aa YY bb", final);
    try testing.expectEqual(generation + 1, editor.history.generation());
    try testing.expect(try editor.undo());
}

test "terminal stream never commits before a rendered review and decision" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("before");
    const generation = editor.history.generation();

    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try controller.begin(3, 0, editor.buffer.length());
    _ = try controller.revise(3, "after");
    _ = try controller.finish(3);

    for (0..100) |_| try controller.step(1.0 / 60.0);
    try testing.expect(!controller.reviewing());
    try testing.expectEqual(generation, editor.history.generation());
    try settleIntoReview(&controller, &arena);
    try testing.expectEqual(generation, editor.history.generation());
    try testing.expectEqual(Resolution.committed, try acceptAllReview(&controller));
    const final = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(final);
    try testing.expectEqualStrings("after", final);
}

test "live edit reveals UTF-8 incrementally across provider pauses and done" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 64);
    defer controller.deinit();
    try controller.begin(1, 0, 0);

    for (0..100) |_| try controller.step(1.0 / 64.0);
    try testing.expect(!controller.hasPreview());

    try testing.expect(try controller.append(1, "ab\xc3"));
    try controller.step(1.0 / 64.0);
    try testing.expectEqual(@as(usize, 1), controller.previous_visible);
    try controller.step(1.0 / 64.0);
    for (0..100) |_| try controller.step(1.0 / 64.0);
    try testing.expectEqual(@as(usize, 2), controller.previous_visible);

    try testing.expect(try controller.append(1, "\xa9cd"));
    try testing.expect(try controller.finish(1));
    try controller.step(1.0 / 64.0);
    try testing.expectEqual(@as(usize, 4), controller.previous_visible);
    try testing.expect(!controller.reviewing());
    try controller.step(1.0 / 64.0);
    try testing.expectEqual(@as(usize, 5), controller.previous_visible);
    try controller.step(1.0 / 64.0);
    try testing.expectEqual(@as(usize, 6), controller.previous_visible);
    try testing.expectEqual(@as(usize, 0), editor.buffer.length());
}

test "a split placement directive adds code without replacing the statement" {
    const source = "header\nfunction {\n    int item = numbers.pop();\n}\n";
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText(source);
    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const call_line = std.mem.find(u8, source, "    int item").?;
    const outer = "header\n".len;
    try controller.beginInsertion(9, .{ .local = call_line, .outer = outer, .file = 0 }, call_line, null);
    try testing.expect(try controller.append(9, "@ou"));
    try testing.expect(try controller.append(9, "ter\nNumbers numbers{42};"));
    try testing.expect(try controller.finish(9));
    try settleIntoReview(&controller, &arena);
    try testing.expectEqual(Resolution.committed, try controller.acceptRemaining());
    const result = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("header\nNumbers numbers{42};\n\nfunction {\n    int item = numbers.pop();\n}\n", result);
}

test "reconcile drops disappeared runs and re-anchors only the active tail" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("keep\nold tail");

    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try controller.begin(5, 0, editor.buffer.length());
    _ = try controller.revise(5, "keep\nnew tail");
    _ = try controller.step(1.0 / 60.0); // cps = 0: reveals everything
    _ = try controller.preview(arena.allocator());

    // The whole line "keep\n" anchored immediately: only the tail is diffed,
    // so the delete run keys at its absolute offset in `original`.
    try testing.expectEqual("keep\n".len, controller.stable_old);
    try testing.expectEqual("keep\n".len, controller.stable_new);
    var delete_key: ?u64 = null;
    for (controller.tracked[0..controller.tracked_len]) |t| {
        if (t.kind == .delete) delete_key = t.key;
    }
    try testing.expectEqual(deleteKey("keep\n".len), delete_key.?);

    // The model revises its tail: the reveal catches up to the new snapshot,
    // the old delete run disappears, the new one begins fresh, and the
    // anchored prefix is untouched.
    _ = try controller.revise(5, "keep\nother tail");
    _ = try controller.step(1.0 / 60.0);
    _ = try controller.preview(arena.allocator());
    try expectTableOrdered(&controller);
    try testing.expectEqual("keep\n".len, controller.stable_old);
    var new_delete_key: ?u64 = null;
    var delete_count: usize = 0;
    for (controller.tracked[0..controller.tracked_len]) |t| {
        if (t.kind != .delete) continue;
        delete_count += 1;
        new_delete_key = t.key;
    }
    try testing.expectEqual(@as(usize, 1), delete_count);
    try testing.expect(new_delete_key.? != delete_key.?);
}

test "adversarial stream preserves stable prefix and commits one undoable morph" {
    const stats = try runAdversarial(testing.allocator);
    try testing.expect(stats.anchored_bytes > 0);
    try testing.expect(stats.rediff_start >= stats.anchored_bytes);
    try testing.expectEqual(@as(usize, 0), stats.prefix_wiggle_bytes);
    try testing.expect(stats.delete_runs > 0 and stats.insert_runs > 0 and stats.morphs > 0);
    try testing.expect(stats.final_match and stats.committed);
    try testing.expectEqual(@as(usize, 0), stats.arena_growth);
}

test "table capacity evicts oldest inserts and stays bounded over a >128-span stream" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("x");

    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try controller.begin(1, 0, editor.buffer.length());

    // A pure insertion of 300 codepoints: far more per-codepoint insert spans
    // than the fixed table can hold, so reconcile must evict (oldest insert
    // first) while keeping every render invariant.
    const long = &@as([300]u8, @splat('y'));
    _ = try controller.revise(1, long);
    _ = try controller.step(1.0 / 60.0); // cps = 0: reveals everything
    _ = try controller.preview(arena.allocator());
    try testing.expectEqual(anim.max_spans, controller.tracked_len);
    try expectTableOrdered(&controller);

    // Reconciliation over more dirty frames stays bounded and ordered.
    for (0..3) |_| {
        _ = try controller.step(1.0 / 60.0);
        _ = try controller.revise(1, long);
        _ = try controller.preview(arena.allocator());
        try testing.expect(controller.tracked_len <= anim.max_spans);
        try expectTableOrdered(&controller);
    }

    const begun = controller.typewriter_runs;
    try testing.expect(try controller.append(1, "z"));
    try controller.step(1.0 / 60.0);
    _ = try controller.preview(arena.allocator());
    try testing.expectEqual(begun + 1, controller.typewriter_runs);

    // The bounded span pool does not prevent the final hunk review.
    _ = try controller.finish(1);
    try settleIntoReview(&controller, &arena);
    try testing.expectEqual(Resolution.committed, try controller.decideSelected(.accepted));
    const final = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(final);
    try testing.expectEqualStrings(long ++ "z", final);
}

test "a revision to the empty string retreats the preview to a pure deletion" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("doomed");

    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try controller.begin(2, 0, editor.buffer.length());
    _ = try controller.revise(2, "");
    _ = try controller.step(1.0 / 60.0);
    const preview = try controller.preview(arena.allocator());
    // The composite still carries the doomed bytes under collapse spans, and
    // the replacement range covers exactly those six doomed codepoints:
    // commit lands a pure deletion of the staged range.
    try testing.expectEqualStrings("doomed", preview.bytes);
    try testing.expectEqual(@as(usize, 6), preview.range.end - preview.range.start);
    _ = try controller.finish(2);
    try settleIntoReview(&controller, &arena);
    try testing.expectEqual(Resolution.committed, try controller.decideSelected(.accepted));
    const final = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(final);
    try testing.expectEqualStrings("", final);
}

test "two separated hunks produce an exact mixed result in one undo step" {
    const original = "alpha old\nkeep\nomega old\n";
    const proposed = "alpha new\nkeep\nomega new\n";
    const mixed = "alpha new\nkeep\nomega old\n";
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText(original);
    const generation = editor.history.generation();
    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try controller.begin(10, 0, editor.buffer.length());
    _ = try controller.revise(10, proposed);
    _ = try controller.finish(10);
    try settleIntoReview(&controller, &arena);
    try testing.expectEqual(@as(usize, 2), controller.hunkCount());
    controller.navigate(-1);
    try testing.expectEqual(@as(usize, 1), controller.selected_hunk);
    controller.navigate(1);
    try testing.expectEqual(@as(usize, 0), controller.selected_hunk);
    try testing.expectEqual(Resolution.pending, try controller.decideSelected(.accepted));
    try testing.expectEqual(@as(usize, 1), controller.selected_hunk);
    _ = arena.reset(.retain_capacity);
    const partial = try controller.preview(arena.allocator());
    try testing.expect(std.mem.indexOf(u8, partial.bytes, "alpha new") != null);
    const accepted = controller.hunkAt(0).?;
    try testing.expectEqual(Decision.accepted, controller.decisionAt(accepted.composite_start).?);
    try testing.expectEqual(Resolution.committed, try controller.decideSelected(.rejected));
    const final = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(final);
    try testing.expectEqualStrings(mixed, final);
    try testing.expectEqual(generation + 1, editor.history.generation());
    try testing.expect(try editor.undo());
    const undone = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(undone);
    try testing.expectEqualStrings(original, undone);
}

test "rejecting every hunk leaves bytes and history generation unchanged" {
    const original = "one old\nsame\nthree old\n";
    const proposed = "one new\nsame\nthree new\n";
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText(original);
    const generation = editor.history.generation();
    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try controller.begin(11, 0, editor.buffer.length());
    _ = try controller.revise(11, proposed);
    _ = try controller.finish(11);
    try settleIntoReview(&controller, &arena);
    try testing.expectEqual(@as(usize, 2), controller.hunkCount());
    try testing.expectEqual(Resolution.pending, try controller.decideSelected(.rejected));
    try testing.expectEqual(Resolution.unchanged, try controller.decideSelected(.rejected));
    const final = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(final);
    try testing.expectEqualStrings(original, final);
    try testing.expectEqual(generation, editor.history.generation());
}

test "UTF-8 hunk boundaries and pure insertion deletion remain byte safe" {
    {
        var editor = state.EditorState.init(testing.allocator);
        defer editor.deinit();
        try editor.insertText("λ\n");
        var pool = staging.Staging.init(testing.allocator, &editor);
        defer pool.deinit();
        var controller = Controller.init(testing.allocator, &pool, 0);
        defer controller.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try controller.begin(12, editor.buffer.length(), editor.buffer.length());
        _ = try controller.revise(12, "🚀");
        _ = try controller.finish(12);
        try settleIntoReview(&controller, &arena);
        const insertion = controller.hunkAt(0).?;
        try testing.expectEqual(insertion.old_start, insertion.old_end);
        try testing.expect((insertion.new_start == 0 or ("🚀"[insertion.new_start] & 0xC0) != 0x80));
        try testing.expectEqual(Resolution.committed, try controller.decideSelected(.accepted));
        const final = try editor.buffer.bytes(testing.allocator);
        defer testing.allocator.free(final);
        try testing.expectEqualStrings("λ\n🚀", final);
    }
    {
        var editor = state.EditorState.init(testing.allocator);
        defer editor.deinit();
        try editor.insertText("é日");
        var pool = staging.Staging.init(testing.allocator, &editor);
        defer pool.deinit();
        var controller = Controller.init(testing.allocator, &pool, 0);
        defer controller.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try controller.begin(13, 0, editor.buffer.length());
        _ = try controller.revise(13, "");
        _ = try controller.finish(13);
        try settleIntoReview(&controller, &arena);
        const deletion = controller.hunkAt(0).?;
        try testing.expectEqual(deletion.new_start, deletion.new_end);
        try testing.expect((deletion.old_start == 0 or ("é日"[deletion.old_start] & 0xC0) != 0x80));
        try testing.expectEqual(Resolution.committed, try controller.decideSelected(.accepted));
        const final = try editor.buffer.bytes(testing.allocator);
        defer testing.allocator.free(final);
        try testing.expectEqualStrings("", final);
    }
}

test "range-invalidated review is discarded without applying staged bytes" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("abcdef");
    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try controller.begin(14, 1, 5);
    _ = try controller.revise(14, "WXYZ");
    _ = try controller.finish(14);
    try settleIntoReview(&controller, &arena);
    try editor.cursorTo(3);
    try editor.insertText("!");
    const generation = editor.history.generation();
    try controller.step(1.0 / 60.0);
    try testing.expect(!controller.active());
    try testing.expectEqual(@as(u64, 1), controller.stale_drops);
    try testing.expectEqual(generation, editor.history.generation());
    const final = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(final);
    try testing.expectEqualStrings("abc!def", final);
}

test "typing above a streamed insertion rebases placement, glyph spans and review" {
    const t = std.testing;
    const source = "// header\n\nint main(void) {\n\treturn calculate();\n}\n";
    const outer = std.mem.find(u8, source, "int main").?;
    const call = std.mem.find(u8, source, "\treturn").?;
    const call_end = std.mem.findScalarPos(u8, source, call, '\n').?;
    var editor = state.EditorState.init(t.allocator);
    defer editor.deinit();
    try editor.insertText(source);
    var pool = staging.Staging.init(t.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(t.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();

    try controller.beginInsertion(9, .{ .local = call, .outer = outer, .file = 0 }, call, .{ .start = call, .end = call_end });
    try editor.cursorTo(0);
    try editor.insertText("// before response\n");
    try t.expect(try controller.append(9, "@outer\nstatic int calculate(void) {\n\treturn 4"));
    try controller.step(1.0 / 60.0);
    const before = try controller.preview(arena.allocator());
    try t.expectEqual(outer + "// before response\n".len, before.range.start);
    try t.expect(std.mem.find(u8, before.bytes, "return 4\nint main") != null);
    const span = controller.tracked[0];

    try editor.cursorTo(0);
    try editor.insertText("// during response\n");
    const after = try controller.preview(arena.allocator());
    try t.expect(after.revision > before.revision);
    try t.expectEqual(before.range.start + "// during response\n".len, after.range.start);
    try t.expectEqual(span.key, controller.tracked[0].key);
    try t.expectEqual(span.line + 1, controller.tracked[0].line);
    try t.expectEqual(span.scale.value, controller.tracked[0].scale.value);

    try t.expect(try controller.append(9, "2;\n}\n\n"));
    try t.expect(try controller.finish(9));
    try settleIntoReview(&controller, &arena);
    try t.expectEqual(Resolution.committed, try controller.acceptRemaining());
    const actual = try editor.buffer.bytes(t.allocator);
    defer t.allocator.free(actual);
    try t.expectEqualStrings("// during response\n// before response\n// header\n\nstatic int calculate(void) {\n\treturn 42;\n}\n\nint main(void) {\n\treturn calculate();\n}\n", actual);
}

test "same-length edits inside a proposal target invalidate review" {
    const t = std.testing;
    var editor = state.EditorState.init(t.allocator);
    defer editor.deinit();
    try editor.insertText("abcdef");
    var pool = staging.Staging.init(t.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(t.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try controller.begin(1, 1, 5);
    try t.expect(try controller.append(1, "WXYZ"));
    try t.expect(try controller.finish(1));
    try settleIntoReview(&controller, &arena);
    const ops = [_]@import("commands.zig").EditOp{
        .{ .delete = .{ .start = 2, .end = 3 } },
        .{ .insert = .{ .at = 2, .text = "!" } },
    };
    try editor.applyTransaction(.{ .ops = &ops }, .{ .undo_cursor = 2, .redo_cursor = 3 });
    try t.expectEqual(Resolution.discarded, try controller.acceptRemaining());
    try t.expect(editor.buffer.matchesAt(0, "ab!def"));
}

test "steady review never re-diffs and keeps hunk ranges stable" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("alpha old\nkeep\nomega old\n");
    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try controller.begin(20, 0, editor.buffer.length());
    _ = try controller.revise(20, "alpha new\nkeep\nomega new\n");
    _ = try controller.finish(20);
    try settleIntoReview(&controller, &arena);
    try testing.expectEqual(@as(usize, 2), controller.hunkCount());
    try testing.expect(controller.diff_computations > 0); // streaming did diff

    // The frozen state steady review frames must hold exactly.
    const computations = controller.diff_computations;
    const hunks_before = try testing.allocator.dupe(Hunk, controller.hunks[0..controller.hunk_len]);
    defer testing.allocator.free(hunks_before);
    const steady_bytes = try testing.allocator.dupe(u8, (try controller.preview(arena.allocator())).bytes);
    defer testing.allocator.free(steady_bytes);

    // Repeated steady review frames: no decision, no document change. Every
    // preview must reuse the frozen plan — no re-diff, no allocation-driven
    // drift, identical composite bytes and hunk metadata.
    for (0..8) |_| {
        _ = try controller.step(1.0 / 60.0);
        _ = arena.reset(.retain_capacity);
        const preview = try controller.preview(arena.allocator());
        try testing.expectEqualStrings(steady_bytes, preview.bytes);
    }
    try testing.expectEqual(computations, controller.diff_computations);
    try testing.expectEqual(@as(usize, 2), controller.hunkCount());
    try testing.expectEqualSlices(Hunk, hunks_before, controller.hunks[0..controller.hunk_len]);
}

test "review never arms before a preview reconciles the final plan" {
    var editor = state.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText("alpha old\nkeep\nomega old\n");
    var pool = staging.Staging.init(testing.allocator, &editor);
    defer pool.deinit();
    var controller = Controller.init(testing.allocator, &pool, 0);
    defer controller.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try controller.begin(21, 0, editor.buffer.length());
    _ = try controller.revise(21, "alpha new\nkeep\nomega new\n");
    _ = try controller.finish(21);

    // Terminal and fully revealed, but NO preview ever reconciled the final
    // plan: review must not arm and nothing may touch the document.
    for (0..1000) |_| try controller.step(1.0 / 60.0);
    try testing.expect(!controller.review_ready);
    try testing.expect(!controller.reviewing());
    const bytes = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("alpha old\nkeep\nomega old\n", bytes);

    // Once previews run, review starts with every tracked span at rest —
    // freezing consumes the already-reconciled plan and must not birth a
    // span frozen at its origin.
    try settleIntoReview(&controller, &arena);
    try testing.expect(controller.reviewing());
    try testing.expect(controller.settled());
    try testing.expectEqual(@as(usize, 2), controller.hunkCount());
}
