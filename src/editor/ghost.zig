//! editor/ghost — display-only inline completions guarded by request and
//! document generations.
//!
//! A completion is accumulated in a bounded, setup-reserved buffer. It is
//! never inserted into the rope while pending: `previewBytes` composes an
//! arena-owned presentation document, and `accept` performs the sole mutation
//! through `EditorState.insertText` (one typed transaction/undo step).
//! Request id, history generation, and cursor seam must all still match before
//! a chunk, terminal, preview, or acceptance is honored. Replacement snaps the
//! old proposal away and restarts the critically damped opacity spring at 0.

const std = @import("std");
const rope = @import("../buffer/rope.zig");
const spring_mod = @import("../ui/spring.zig");
const state_mod = @import("state.zig");

pub const max_completion_bytes: usize = 256 * 1024;
pub const fade_frequency_hz: f32 = 7.0;

pub const Phase = enum { idle, waiting, streaming, ready };

pub const Ghost = struct {
    allocator: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    phase: Phase = .idle,
    request_id: i64 = 0,
    base_generation: u64 = 0,
    at: usize = 0,
    next_seq: u32 = 0,
    opacity: spring_mod.Spring = spring_mod.Spring.init(0, .{ .frequency_hz = fade_frequency_hz }),
    stale_drops: u64 = 0,
    request_drops: u64 = 0,
    replacements: u64 = 0,
    cancellations: u64 = 0,

    /// Reserves the entire completion budget before the frame loop. Chunk
    /// ingestion and spring stepping therefore never grow persistent storage.
    pub fn init(allocator: std.mem.Allocator) !Ghost {
        var self: Ghost = .{ .allocator = allocator };
        errdefer self.text.deinit(allocator);
        try self.text.ensureTotalCapacity(allocator, max_completion_bytes);
        return self;
    }

    pub fn deinit(self: *Ghost) void {
        self.text.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn active(self: *const Ghost) bool {
        return self.phase != .idle;
    }

    pub fn visible(self: *const Ghost) bool {
        return self.active() and self.text.items.len != 0;
    }

    pub fn activeRequest(self: *const Ghost) ?i64 {
        return if (self.active()) self.request_id else null;
    }

    /// Starts or replaces a request. Returns the superseded request id so the
    /// caller can send a best-effort sidecar cancel without coupling this
    /// presentation state to IO.
    pub fn begin(self: *Ghost, request_id: i64, generation: u64, at: usize) ?i64 {
        const replaced = self.activeRequest();
        if (replaced != null) self.replacements += 1;
        self.text.clearRetainingCapacity();
        self.phase = .waiting;
        self.request_id = request_id;
        self.base_generation = generation;
        self.at = at;
        self.next_seq = 0;
        self.opacity.snap(0);
        return replaced;
    }

    /// Appends one protocol chunk. Sequence gaps are terminal for the proposal:
    /// accepting a completion with missing bytes is never safe.
    pub fn append(self: *Ghost, request_id: i64, seq: u32, chunk: []const u8, generation: u64, cursor: usize) !bool {
        if (!self.matchesRequest(request_id)) {
            self.request_drops += 1;
            return false;
        }
        if (!self.fresh(generation, cursor)) {
            self.dropStale();
            return false;
        }
        if (seq != self.next_seq) {
            self.request_drops += 1;
            self.clear();
            return false;
        }
        if (!std.unicode.utf8ValidateSlice(chunk)) {
            self.clear();
            return error.InvalidUtf8;
        }
        if (chunk.len > max_completion_bytes - self.text.items.len) {
            self.clear();
            return error.CompletionTooLarge;
        }
        self.text.appendSliceAssumeCapacity(chunk);
        self.next_seq += 1;
        if (self.text.items.len != 0) {
            self.phase = .streaming;
            self.opacity.retarget(1);
        }
        return true;
    }

    pub fn finish(self: *Ghost, request_id: i64, generation: u64, cursor: usize) bool {
        if (!self.matchesRequest(request_id)) {
            self.request_drops += 1;
            return false;
        }
        if (!self.fresh(generation, cursor)) {
            self.dropStale();
            return false;
        }
        if (self.text.items.len == 0) {
            self.clear();
            return true;
        }
        self.phase = .ready;
        return true;
    }

    /// Drops the proposal if either currency it was issued against moved.
    /// Returns the stale request id for a best-effort sidecar cancel.
    pub fn invalidate(self: *Ghost, generation: u64, cursor: usize) ?i64 {
        if (!self.active() or self.fresh(generation, cursor)) return null;
        const id = self.request_id;
        self.dropStale();
        return id;
    }

    /// Explicit dismissal. Returns the request id that should be cancelled.
    pub fn cancel(self: *Ghost) ?i64 {
        const id = self.activeRequest() orelse return null;
        self.cancellations += 1;
        self.clear();
        return id;
    }

    pub fn step(self: *Ghost, dt_seconds: f32) void {
        self.opacity.step(dt_seconds);
    }

    pub fn range(self: *const Ghost) ?rope.Range {
        if (!self.visible()) return null;
        return .{ .start = self.at, .end = self.at + self.text.items.len };
    }

    /// Composes `document[0..at] + ghost + document[at..]` in the caller's
    /// frame arena. The rope and history are untouched.
    pub fn previewBytes(self: *const Ghost, allocator: std.mem.Allocator, editor: *const state_mod.EditorState) ![]u8 {
        if (!self.visible()) return editor.buffer.bytes(allocator);
        if (!self.fresh(editor.history.generation(), editor.cursor)) return error.StaleCompletion;
        const document_len = editor.buffer.length();
        if (self.at > document_len) return error.StaleCompletion;
        var preview = try editor.buffer.bytes(allocator);
        errdefer allocator.free(preview);
        const new_len = std.math.add(usize, document_len, self.text.items.len) catch return error.Overflow;
        preview = try allocator.realloc(preview, new_len);
        std.mem.copyBackwards(
            u8,
            preview[self.at + self.text.items.len ..],
            preview[self.at..document_len],
        );
        @memcpy(preview[self.at .. self.at + self.text.items.len], self.text.items);
        return preview;
    }

    /// Accepts as exactly one ordinary insert transaction. On success the
    /// generation advances once, the cursor lands after all completion bytes,
    /// and the pending proposal disappears.
    pub fn accept(self: *Ghost, editor: *state_mod.EditorState) !bool {
        if (!self.visible()) return false;
        if (!self.fresh(editor.history.generation(), editor.cursor)) {
            self.dropStale();
            return false;
        }
        try editor.insertText(self.text.items);
        self.clear();
        return true;
    }

    fn matchesRequest(self: *const Ghost, request_id: i64) bool {
        return self.active() and self.request_id == request_id;
    }

    fn fresh(self: *const Ghost, generation: u64, cursor: usize) bool {
        return self.base_generation == generation and self.at == cursor;
    }

    fn dropStale(self: *Ghost) void {
        self.stale_drops += 1;
        self.clear();
    }

    fn clear(self: *Ghost) void {
        self.text.clearRetainingCapacity();
        self.phase = .idle;
        self.request_id = 0;
        self.next_seq = 0;
        self.opacity.snap(0);
    }
};

pub const DemoStats = struct {
    preview_lines: usize,
    rope_unchanged_before_accept: bool,
    fade_first: f32,
    fade_last: f32,
    fade_monotonic: bool,
    replaced: bool,
    stale_drops: u64,
    cancellations: u64,
    accepted: bool,
    final_generation: u64,
};

/// Deterministic offline completion lifecycle used by `nitro ghost`: real
/// EditorState transactions and preview composition, fixed 120 Hz spring
/// steps, no sidecar/provider/network.
pub fn runDemo(allocator: std.mem.Allocator) !DemoStats {
    var editor = state_mod.EditorState.init(allocator);
    defer editor.deinit();
    try editor.insertText("fn main() {\n    \n}\n");
    try editor.cursorTo(16);
    var ghost = try Ghost.init(allocator);
    defer ghost.deinit();

    const base_generation = editor.history.generation();
    const base_hash = blk: {
        const bytes = try editor.buffer.bytes(allocator);
        defer allocator.free(bytes);
        break :blk std.hash.Wyhash.hash(0, bytes);
    };
    _ = ghost.begin(1, base_generation, editor.cursor);
    _ = try ghost.append(1, 0, "const x = 1;\n    return x;\n    x += 1;", base_generation, editor.cursor);
    _ = ghost.finish(1, base_generation, editor.cursor);
    const preview = try ghost.previewBytes(allocator, &editor);
    defer allocator.free(preview);
    const preview_lines = std.mem.countScalar(u8, ghost.text.items, '\n') + 1;
    const unchanged_hash = blk: {
        const bytes = try editor.buffer.bytes(allocator);
        defer allocator.free(bytes);
        break :blk std.hash.Wyhash.hash(0, bytes);
    };

    var fade_first: f32 = 0;
    var fade_last: f32 = 0;
    var monotonic = true;
    for (0..120) |frame| {
        ghost.step(1.0 / 120.0);
        if (frame == 0) fade_first = ghost.opacity.value;
        if (ghost.opacity.value < fade_last) monotonic = false;
        fade_last = ghost.opacity.value;
    }

    const replaced = ghost.begin(2, editor.history.generation(), editor.cursor) == 1;
    _ = try ghost.append(2, 0, "old", editor.history.generation(), editor.cursor);
    try editor.insertText("!");
    _ = ghost.invalidate(editor.history.generation(), editor.cursor);

    _ = ghost.begin(3, editor.history.generation(), editor.cursor);
    _ = try ghost.append(3, 0, "cancelled", editor.history.generation(), editor.cursor);
    _ = ghost.finish(3, editor.history.generation(), editor.cursor);
    _ = ghost.cancel();

    _ = ghost.begin(4, editor.history.generation(), editor.cursor);
    _ = try ghost.append(4, 0, "one\ntwo", editor.history.generation(), editor.cursor);
    _ = ghost.finish(4, editor.history.generation(), editor.cursor);
    const accepted = try ghost.accept(&editor);

    return .{
        .preview_lines = preview_lines,
        .rope_unchanged_before_accept = base_generation == 1 and base_hash == unchanged_hash,
        .fade_first = fade_first,
        .fade_last = fade_last,
        .fade_monotonic = monotonic,
        .replaced = replaced,
        .stale_drops = ghost.stale_drops,
        .cancellations = ghost.cancellations,
        .accepted = accepted,
        .final_generation = editor.history.generation(),
    };
}

pub fn formatDemoStats(buf: []u8, stats: DemoStats) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "ghost: lines={d} rope_unchanged={} fade={d:.3}->{d:.3} monotonic={} replaced={} stale_drops={d} cancellations={d} accepted={} generation={d}",
        .{
            stats.preview_lines,
            stats.rope_unchanged_before_accept,
            stats.fade_first,
            stats.fade_last,
            stats.fade_monotonic,
            stats.replaced,
            stats.stale_drops,
            stats.cancellations,
            stats.accepted,
            stats.final_generation,
        },
    ) catch buf[0..0];
}

const testing = std.testing;

fn seededEditor() !state_mod.EditorState {
    var editor = state_mod.EditorState.init(testing.allocator);
    errdefer editor.deinit();
    try editor.insertText("fn main() {\n    \n}\n");
    try editor.cursorTo(16);
    return editor;
}

test "multiline preview is display-only and acceptance is one transaction" {
    var editor = try seededEditor();
    defer editor.deinit();
    const generation = editor.history.generation();
    const cursor = editor.cursor;

    var ghost = try Ghost.init(testing.allocator);
    defer ghost.deinit();
    _ = ghost.begin(41, generation, cursor);
    try testing.expect(try ghost.append(41, 0, "const x = 1;\n    return x;", generation, cursor));
    try testing.expect(ghost.finish(41, generation, cursor));

    const before = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(before);
    try testing.expectEqualStrings("fn main() {\n    \n}\n", before);
    try testing.expectEqual(generation, editor.history.generation());

    const preview = try ghost.previewBytes(testing.allocator, &editor);
    defer testing.allocator.free(preview);
    try testing.expectEqualStrings("fn main() {\n    const x = 1;\n    return x;\n}\n", preview);
    try testing.expectEqual(@as(usize, 4), std.mem.countScalar(u8, preview, '\n'));

    try testing.expect(try ghost.accept(&editor));
    try testing.expectEqual(generation + 1, editor.history.generation());
    const accepted = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(accepted);
    try testing.expectEqualStrings(preview, accepted);
    try testing.expect(try editor.undo());
    const undone = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(undone);
    try testing.expectEqualStrings(before, undone);
}

test "fade is a monotonic critically damped spring and replacement restarts it" {
    var editor = try seededEditor();
    defer editor.deinit();
    var ghost = try Ghost.init(testing.allocator);
    defer ghost.deinit();
    _ = ghost.begin(1, editor.history.generation(), editor.cursor);
    _ = try ghost.append(1, 0, "abc", editor.history.generation(), editor.cursor);
    var previous: f32 = 0;
    for (0..30) |_| {
        ghost.step(1.0 / 120.0);
        try testing.expect(ghost.opacity.value >= previous);
        try testing.expect(ghost.opacity.value <= 1);
        previous = ghost.opacity.value;
    }
    try testing.expect(previous > 0 and previous < 1);
    try testing.expectEqual(@as(?i64, 1), ghost.begin(2, editor.history.generation(), editor.cursor));
    try testing.expectEqual(@as(f32, 0), ghost.opacity.value);
    try testing.expectEqual(@as(u64, 1), ghost.replacements);
}

test "request sequence generation and cursor guards drop stale results" {
    var editor = try seededEditor();
    defer editor.deinit();
    var ghost = try Ghost.init(testing.allocator);
    defer ghost.deinit();

    _ = ghost.begin(7, editor.history.generation(), editor.cursor);
    try testing.expect(!(try ghost.append(6, 0, "old", editor.history.generation(), editor.cursor)));
    try testing.expect(ghost.active());
    try testing.expect(!(try ghost.append(7, 2, "gap", editor.history.generation(), editor.cursor)));
    try testing.expect(!ghost.active());

    _ = ghost.begin(8, editor.history.generation(), editor.cursor);
    try editor.insertText("x");
    try testing.expectEqual(@as(?i64, 8), ghost.invalidate(editor.history.generation(), editor.cursor));
    try testing.expect(!ghost.active());
    try testing.expectEqual(@as(u64, 1), ghost.stale_drops);

    _ = ghost.begin(9, editor.history.generation(), editor.cursor);
    try editor.moveCursor(-1);
    try testing.expectEqual(@as(?i64, 9), ghost.invalidate(editor.history.generation(), editor.cursor));
    try testing.expectEqual(@as(u64, 2), ghost.stale_drops);
}

test "explicit cancel preserves rope and history" {
    var editor = try seededEditor();
    defer editor.deinit();
    const generation = editor.history.generation();
    var ghost = try Ghost.init(testing.allocator);
    defer ghost.deinit();
    _ = ghost.begin(10, generation, editor.cursor);
    _ = try ghost.append(10, 0, "discard me", generation, editor.cursor);
    try testing.expectEqual(@as(?i64, 10), ghost.cancel());
    try testing.expectEqual(generation, editor.history.generation());
    try testing.expect(!ghost.visible());
}
