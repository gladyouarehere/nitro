//! editor/state — view model over the rope + command history (codepoint-
//! aligned cursor).
//!
//! `EditorState` pairs a `Rope` buffer with the `History` command layer
//! (GOAL.md decision #15): every mutation is expressed as a single-op
//! `Transaction` and flows through `History.apply/undo/redo` — this file
//! never calls `Rope.insert/delete` directly. The cursor is a byte offset
//! that is ALWAYS on a UTF-8 codepoint boundary: movement steps by
//! codepoints (found by scanning while `(byte & 0xC0) == 0x80`), so the
//! buffer content stays valid UTF-8 after any event sequence.
//!
//! Self-reference note: `History` stores a pointer to `buffer`, but
//! `EditorState` is returned by value from `init` and Zig copies struct
//! values. Every history entry point therefore re-establishes the binding
//! via `rebind`, so an `EditorState` stays correct wherever it lives.

const std = @import("std");
const rope = @import("../buffer/rope.zig");
const commands = @import("commands.zig");

/// View model: rope content + undo history + codepoint-aligned byte cursor.
pub const EditorState = struct {
    /// Cursor seam for one history-stack entry: the offsets where undo/redo
    /// land the cursor in the frame each transition creates. `undo_cursor`
    /// MUST be a codepoint boundary in the frame `undo` restores and
    /// `redo_cursor` a boundary in the frame `redo` restores, so the
    /// cursor-on-boundary invariant survives every transition.
    pub const Seam = struct { undo_cursor: usize, redo_cursor: usize };
    undo_seams: std.ArrayList(Seam) = .empty,
    redo_seams: std.ArrayList(Seam) = .empty,

    allocator: std.mem.Allocator,
    /// Owned buffer; all mutations flow through `history` (decision #15).
    buffer: rope.Rope,
    /// Command history bound to `&buffer` (re-established by `rebind`).
    history: commands.History,
    /// Byte offset, 0 <= cursor <= buffer.length() after mutations, and
    /// ALWAYS on a UTF-8 codepoint boundary: movement and the undo/redo
    /// seam rule (below) all land on boundaries; mutating ops only clamp
    /// it back into range as defense in depth.
    cursor: usize = 0,
    /// Selection anchor: the span between this and the cursor is selected,
    /// null means nothing is. Any mutation clears it — a visual selection
    /// does not survive the edit it describes, and a stale byte offset into
    /// text that has since changed is worse than no selection at all. That
    /// rule is what lets this be a plain offset instead of a rope anchor.
    selection_anchor: ?usize = null,

    pub fn init(allocator: std.mem.Allocator) EditorState {
        var self: EditorState = .{
            .allocator = allocator,
            .buffer = rope.Rope.init(allocator),
            .history = undefined,
        };
        self.history = commands.History.init(allocator, &self.buffer);
        return self;
    }

    pub fn deinit(self: *EditorState) void {
        self.history.deinit();
        self.buffer.deinit();
        self.undo_seams.deinit(self.allocator);
        self.redo_seams.deinit(self.allocator);
    }

    /// Re-points the history at the current struct address (see file docs).
    fn rebind(self: *EditorState) void {
        self.history.buffer = &self.buffer;
    }

    /// Clamps the cursor into the valid byte range and returns it.
    fn clampedCursor(self: *EditorState) usize {
        self.cursor = @min(self.cursor, self.buffer.length());
        return self.cursor;
    }

    /// Applies `tx` atomically through the command layer (decision #15) with
    /// an explicit cursor seam. Reserving the seam slot first keeps the seam
    /// stacks exactly parallel to the history stacks even when `apply` fails
    /// (it mutates nothing then). Does NOT move the cursor — callers do.
    /// `seam.undo_cursor` MUST be a codepoint boundary in the frame `undo`
    /// restores and `seam.redo_cursor` a boundary in the frame `redo`
    /// restores.
    /// Byte range covered by the selection, normalized, or null when there
    /// is none (or when it is empty).
    pub fn selectionRange(self: *const EditorState) ?Range {
        const anchor = self.selection_anchor orelse return null;
        const length = self.buffer.length();
        const a = @min(anchor, length);
        const b = @min(self.cursor, length);
        if (a == b) return null;
        return .{ .start = @min(a, b), .end = @max(a, b) };
    }

    pub const Range = struct { start: usize, end: usize };

    pub fn setSelectionAnchor(self: *EditorState, offset: usize) void {
        self.selection_anchor = @min(offset, self.buffer.length());
    }

    pub fn clearSelection(self: *EditorState) void {
        self.selection_anchor = null;
    }

    pub fn applyTransaction(self: *EditorState, tx: commands.Transaction, seam: Seam) !void {
        self.rebind();
        // See `selection_anchor`: the selection dies with the text it spanned.
        self.selection_anchor = null;
        try self.undo_seams.ensureUnusedCapacity(self.allocator, 1);
        try self.history.apply(tx);
        self.undo_seams.appendAssumeCapacity(seam);
        self.redo_seams.clearRetainingCapacity();
    }

    /// Installs a per-op mutation observer on the command layer (see
    /// `commands.MutationObserver`). Used by the syntax layer to track buffer
    /// edits for incremental parsing; runs on the caller's thread.
    pub fn setMutationObserver(self: *EditorState, observer: commands.MutationObserver) void {
        self.rebind();
        self.history.observer = observer;
    }

    /// Applies a single-op transaction with the seam derived from the
    /// FORWARD op:
    ///   insert -> undo_cursor = at (the restored frame's insertion
    ///             point, a boundary), redo_cursor = at + text.len;
    ///   delete -> undo_cursor = del.end (end of the restored text, a
    ///             boundary once the text is back), redo_cursor =
    ///             del.start (the deletion point, a boundary).
    /// All four offsets are codepoint boundaries in the frame where the
    /// cursor is set, preserving the valid-UTF-8 invariant.
    fn applySingle(self: *EditorState, op: commands.EditOp) !void {
        const seam: Seam = switch (op) {
            .insert => |ins| .{ .undo_cursor = ins.at, .redo_cursor = ins.at + ins.text.len },
            .delete => |del| .{ .undo_cursor = del.end, .redo_cursor = del.start },
        };
        try self.applyTransaction(.{ .ops = &.{op} }, seam);
    }

    /// Inserts `text` at the cursor; cursor advances past it. An empty text
    /// is a no-op that does not bump the generation.
    pub fn insertText(self: *EditorState, text: []const u8) !void {
        self.rebind();
        if (text.len == 0) return;
        const at = self.clampedCursor();
        try self.applySingle(.{ .insert = .{ .at = at, .text = text } });
        self.cursor = at + text.len;
    }

    /// Deletes the one UTF-8 codepoint before the cursor. A no-op at offset
    /// 0 (no apply, no generation bump). The cursor is always on a
    /// codepoint boundary, so this never splits a codepoint; the boundary
    /// scan back to the preceding lead byte is kept as defense in depth.
    pub fn backspace(self: *EditorState) !void {
        self.rebind();
        const cur = self.clampedCursor();
        if (cur == 0) return;
        // Scan back over continuation bytes (10xxxxxx) to the lead byte; a
        // valid UTF-8 codepoint has at most 3 continuation bytes, so 4
        // bytes of lookahead always contain the whole codepoint.
        const window_start = if (cur >= 4) cur - 4 else 0;
        const window = try self.buffer.slice(self.allocator, .{ .start = window_start, .end = cur });
        defer self.allocator.free(window);
        var local = window.len - 1;
        while (local > 0 and (window[local] & 0xC0) == 0x80) local -= 1;
        const start = window_start + local;
        try self.applySingle(.{ .delete = .{ .start = start, .end = cur } });
        self.cursor = start;
    }

    /// Deletes the one UTF-8 codepoint after the cursor. A no-op at the end
    /// of the buffer (no apply, no generation bump); cursor unchanged. The
    /// boundary scan forward past the codepoint's continuation bytes is
    /// kept as defense in depth.
    pub fn deleteForward(self: *EditorState) !void {
        self.rebind();
        const cur = self.clampedCursor();
        const len = self.buffer.length();
        if (cur == len) return;
        const window_end = @min(len, cur + 4);
        const window = try self.buffer.slice(self.allocator, .{ .start = cur, .end = window_end });
        defer self.allocator.free(window);
        var end_local: usize = 1;
        while (end_local < window.len and (window[end_local] & 0xC0) == 0x80) end_local += 1;
        const end = cur + end_local;
        try self.applySingle(.{ .delete = .{ .start = cur, .end = end } });
    }

    /// Inserts a newline at the cursor.
    pub fn newline(self: *EditorState) !void {
        try self.insertText("\n");
    }

    /// Moves the cursor by `delta` codepoints (the sign gives the
    /// direction), clamped to [0, buffer.length()]. Each step scans while
    /// `(byte & 0xC0) == 0x80` to land on the next codepoint boundary, so
    /// the cursor is always left on a boundary and the buffer content
    /// stays valid UTF-8 after any event sequence.
    pub fn moveCursor(self: *EditorState, delta: isize) !void {
        const len = self.buffer.length();
        var cur = self.cursor;
        var steps: usize = @abs(delta);
        while (steps > 0) : (steps -= 1) {
            if (delta > 0) {
                if (cur >= len) break;
                const window = try self.buffer.slice(self.allocator, .{ .start = cur, .end = @min(len, cur + 4) });
                defer self.allocator.free(window);
                // `cur` is a boundary: skip the lead byte plus its
                // continuation bytes to reach the next boundary.
                var next: usize = 1;
                while (next < window.len and (window[next] & 0xC0) == 0x80) next += 1;
                cur += next;
            } else {
                if (cur == 0) break;
                const window_start = if (cur >= 4) cur - 4 else 0;
                const window = try self.buffer.slice(self.allocator, .{ .start = window_start, .end = cur });
                defer self.allocator.free(window);
                // Scan back over continuation bytes to the lead byte.
                var local = window.len - 1;
                while (local > 0 and (window[local] & 0xC0) == 0x80) local -= 1;
                cur = window_start + local;
            }
        }
        self.cursor = cur;
    }

    /// Window size for the line scans below. Scanning in windows keeps
    /// vertical movement O(line length) instead of O(file): an arrow key in a
    /// 50 MB file must not slice the whole rope.
    const line_scan_window: usize = 4096;

    /// Offset of the start of the line containing `offset`.
    fn lineStartBefore(self: *EditorState, offset: usize) !usize {
        var end = @min(offset, self.buffer.length());
        while (end > 0) {
            const start = if (end >= line_scan_window) end - line_scan_window else 0;
            const chunk = try self.buffer.slice(self.allocator, .{ .start = start, .end = end });
            defer self.allocator.free(chunk);
            if (std.mem.lastIndexOfScalar(u8, chunk, '\n')) |nl| return start + nl + 1;
            end = start;
        }
        return 0;
    }

    /// Offset of the newline ending the line containing `offset` (or the
    /// buffer length for the last line).
    fn lineEndAfter(self: *EditorState, offset: usize) !usize {
        const len = self.buffer.length();
        var start = @min(offset, len);
        while (start < len) {
            const end = @min(len, start + line_scan_window);
            const chunk = try self.buffer.slice(self.allocator, .{ .start = start, .end = end });
            defer self.allocator.free(chunk);
            if (std.mem.indexOfScalar(u8, chunk, '\n')) |nl| return start + nl;
            start = end;
        }
        return len;
    }

    /// Moves the cursor `delta` lines, keeping the byte column and clamping
    /// to the end of a shorter target line. The column is taken from the
    /// cursor's CURRENT position each time rather than remembered across
    /// presses, so walking down past a short line and back up does not
    /// restore the original column (a goal column belongs to the view, and
    /// arrives with the multi-cursor work).
    pub fn moveCursorLine(self: *EditorState, delta: isize) !void {
        if (delta == 0) return;
        const len = self.buffer.length();
        const cur = @min(self.cursor, len);
        var start = try self.lineStartBefore(cur);
        const column = cur - start;
        var steps: usize = @abs(delta);
        while (steps > 0) : (steps -= 1) {
            if (delta < 0) {
                if (start == 0) break;
                start = try self.lineStartBefore(start - 1);
            } else {
                const end = try self.lineEndAfter(start);
                if (end >= len) break;
                start = end + 1;
            }
        }
        const line_end = try self.lineEndAfter(start);
        try self.cursorTo(@min(start + column, line_end));
    }

    /// Moves the cursor to `offset`, clamped to the buffer length. If the
    /// clamped offset lands mid-codepoint, it snaps FORWARD to the next
    /// codepoint boundary, so `cursorTo` can never place the cursor
    /// mid-codepoint (the buffer content stays valid UTF-8).
    pub fn cursorTo(self: *EditorState, offset: usize) !void {
        self.cursor = @min(offset, self.buffer.length());
        const len = self.buffer.length();
        if (self.cursor == len) return;
        const window = try self.buffer.slice(self.allocator, .{ .start = self.cursor, .end = @min(len, self.cursor + 4) });
        defer self.allocator.free(window);
        if ((window[0] & 0xC0) == 0x80) {
            // Mid-codepoint: skip the partial byte plus this codepoint's
            // remaining continuation bytes to reach the next boundary.
            var next: usize = 1;
            while (next < window.len and (window[next] & 0xC0) == 0x80) next += 1;
            self.cursor += next;
        }
    }

    /// Undoes one transaction. On success the cursor lands on the
    /// transaction's seam `undo_cursor`: for an insert{at,text} that is
    /// `at` (the restored frame's insertion point); for a
    /// delete{start,end} it is `del.end` (end of the restored text). Both
    /// are codepoint boundaries in the restored frame, then clamped to the
    /// buffer length as defense in depth. Returns false if there is
    /// nothing to undo.
    pub fn undo(self: *EditorState) !bool {
        self.rebind();
        try self.redo_seams.ensureUnusedCapacity(self.allocator, 1);
        const undone = try self.history.undo();
        if (undone) {
            const seam = self.undo_seams.pop().?;
            self.redo_seams.appendAssumeCapacity(seam);
            self.cursor = @min(seam.undo_cursor, self.buffer.length());
        }
        return undone;
    }

    /// Re-applies the most recently undone transaction. On success the
    /// cursor lands on the transaction's seam `redo_cursor`: for an
    /// insert{at,text} it is `at + text.len` (after the re-inserted
    /// text); for a delete{start,end} it is `del.start` (the deletion
    /// point). Both are codepoint boundaries in the re-applied frame,
    /// then clamped to the buffer length as defense in depth. Returns
    /// false if there is nothing to redo.
    pub fn redo(self: *EditorState) !bool {
        self.rebind();
        try self.undo_seams.ensureUnusedCapacity(self.allocator, 1);
        const redone = try self.history.redo();
        if (redone) {
            const seam = self.redo_seams.pop().?;
            self.undo_seams.appendAssumeCapacity(seam);
            self.cursor = @min(seam.redo_cursor, self.buffer.length());
        }
        return redone;
    }
};

const testing = std.testing;

fn expectState(s: *EditorState, content: []const u8, cursor: usize) !void {
    try testing.expectEqual(cursor, s.cursor);
    const bytes = try s.buffer.bytes(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(content, bytes);
}

test "insertText types at the cursor, advances it, bumps generation" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("héllo"); // é is 2 bytes
    try expectState(&s, "héllo", 6);
    try testing.expectEqual(@as(u64, 1), s.history.generation());
    try s.cursorTo(1);
    try s.insertText("X");
    try expectState(&s, "hXéllo", 2);
    try testing.expectEqual(@as(u64, 2), s.history.generation());
    // Empty insert is a successful no-op: no apply, no generation bump.
    try s.insertText("");
    try expectState(&s, "hXéllo", 2);
    try testing.expectEqual(@as(u64, 2), s.history.generation());
}

test "backspace deletes one codepoint and no-ops at offset 0" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    // "aé🚀z" = 1 + 2 + 4 + 1 = 8 bytes.
    try s.insertText("aé🚀z");
    try expectState(&s, "aé🚀z", 8);
    try s.backspace(); // removes 'z'
    try expectState(&s, "aé🚀", 7);
    try testing.expectEqual(@as(u64, 2), s.history.generation());
    try s.backspace(); // removes 🚀
    try expectState(&s, "aé", 3);
    try s.backspace(); // removes é
    try expectState(&s, "a", 1);
    try s.backspace(); // removes a
    try expectState(&s, "", 0);
    try testing.expectEqual(@as(u64, 5), s.history.generation());
    try s.backspace(); // no-op: no apply, no generation bump
    try expectState(&s, "", 0);
    try testing.expectEqual(@as(u64, 5), s.history.generation());
}

test "deleteForward removes the codepoint after the cursor and no-ops at end" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("aé🚀");
    try s.cursorTo(1); // boundary between 'a' and é
    try s.deleteForward(); // removes é, cursor stays
    try expectState(&s, "a🚀", 1);
    try testing.expectEqual(@as(u64, 2), s.history.generation());
    try s.deleteForward(); // removes 🚀
    try expectState(&s, "a", 1);
    try s.deleteForward(); // no-op at end (cursor at length)
    try testing.expectEqual(@as(u64, 3), s.history.generation());
    try s.backspace(); // removes a
    try expectState(&s, "", 0);
    try s.backspace(); // no-op at offset 0
    try testing.expectEqual(@as(u64, 4), s.history.generation());
}

test "newline inserts a line break" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("ab");
    try s.newline();
    try expectState(&s, "ab\n", 3);
    try testing.expectEqual(@as(u64, 2), s.history.generation());
    try testing.expectEqual(@as(usize, 2), s.buffer.lineCount());
}

test "moveCursor steps codepoints with clamping; cursorTo clamps and snaps" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("héllo"); // bytes: h C3 A9 l l o -> length 6
    try testing.expectEqual(@as(usize, 6), s.cursor);
    try s.moveCursor(-1); // one codepoint back: boundary before 'o'
    try testing.expectEqual(@as(usize, 5), s.cursor);
    try s.moveCursor(-1); // boundary before the second 'l'
    try testing.expectEqual(@as(usize, 4), s.cursor);
    try s.moveCursor(1); // one codepoint forward again
    try testing.expectEqual(@as(usize, 5), s.cursor);
    try s.moveCursor(-10); // clamps at 0
    try expectState(&s, "héllo", 0);
    try s.moveCursor(100); // clamps at length
    try expectState(&s, "héllo", 6);
    try s.cursorTo(2); // mid-é (second byte): snaps forward to offset 3
    try expectState(&s, "héllo", 3);
    try s.cursorTo(100); // clamps at length
    try expectState(&s, "héllo", 6);
    try s.cursorTo(3); // already a boundary: stays
    try expectState(&s, "héllo", 3);
    // Cursor moves never touch the history.
    try testing.expectEqual(@as(u64, 1), s.history.generation());
}

test "undo/redo cursor follows the seam rule" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("hi"); // gen 1, cursor 2; seam {undo 0, redo 2}
    try s.insertText(" wörld"); // insert{2, 7 bytes}; gen 2, cursor 9; seam {undo 2, redo 9}
    try expectState(&s, "hi wörld", 9);
    // Undo of insert{2," wörld"}: seam undo_cursor = at = 2.
    try testing.expect(try s.undo());
    try expectState(&s, "hi", 2);
    try testing.expectEqual(@as(u64, 3), s.history.generation());
    // Undo of insert{0,"hi"}: seam undo_cursor = at = 0.
    try testing.expect(try s.undo());
    try expectState(&s, "", 0);
    // Undo stack empty: no-op, generation unchanged.
    try testing.expect(!try s.undo());
    try testing.expectEqual(@as(u64, 4), s.history.generation());
    // Redo of insert{0,"hi"}: seam redo_cursor = at + len = 2.
    try testing.expect(try s.redo());
    try expectState(&s, "hi", 2);
    // Redo of insert{2," wörld"}: seam redo_cursor = 2 + 7 = 9 == length.
    try testing.expect(try s.redo());
    try expectState(&s, "hi wörld", 9);
    try testing.expect(!try s.redo());
}

test "undo of a multi-byte delete restores bytes and cursor" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("a€"); // 1 + 3 = 4 bytes, cursor 4
    try s.cursorTo(1);
    try s.deleteForward(); // delete{1,4} of "€"; gen 2, cursor stays 1; seam {undo 4, redo 1}
    try expectState(&s, "a", 1);
    // Undo: inverse insert{1,"€"}; seam undo_cursor = at = 4 == length.
    try testing.expect(try s.undo());
    try expectState(&s, "a€", 4);
    try testing.expectEqual(@as(u64, 3), s.history.generation());
    // Redo: forward delete{1,4}; seam redo_cursor = del.start = 1.
    try testing.expect(try s.redo());
    try expectState(&s, "a", 1);
    try testing.expectEqual(@as(u64, 4), s.history.generation());
}

test "undo and redo on empty stacks are no-ops" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try testing.expect(!try s.undo());
    try testing.expect(!try s.redo());
    try testing.expectEqual(@as(u64, 0), s.history.generation());
    try s.insertText("x");
    try testing.expect(!try s.redo()); // fresh apply cleared the redo branch
    try testing.expectEqual(@as(u64, 1), s.history.generation());
}

test "cursorTo snaps forward from mid-codepoint; backspace keeps UTF-8 valid" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("a€"); // bytes: 61 E2 82 AC
    try s.cursorTo(2); // mid-€ (byte 82): snaps forward to boundary 4
    try testing.expectEqual(@as(usize, 4), s.cursor);
    try s.backspace(); // deletes the whole € codepoint
    try expectState(&s, "a", 1);
    try testing.expectEqual(@as(u64, 2), s.history.generation());
}

test "undo/redo of an insert next to a multi-byte codepoint stays on a boundary" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("a€b"); // bytes: 61 E2 82 AC 62, cursor 3
    try s.cursorTo(1); // boundary between 'a' and €
    try s.insertText("x"); // insert{1,"x"} -> "ax€b"; seam {undo 1, redo 2}
    try expectState(&s, "ax€b", 2);
    // Undo of insert{1,"x"}: seam undo_cursor = at = 1 — a boundary in the
    // restored "a€b" frame (the old end-offset rule landed on byte 82,
    // a continuation byte).
    try testing.expect(try s.undo());
    try expectState(&s, "a€b", 1);
    // Redo: seam redo_cursor = at + len = 2 — the E2 lead byte of € in
    // "ax€b", a boundary again.
    try testing.expect(try s.redo());
    try expectState(&s, "ax€b", 2);
}
