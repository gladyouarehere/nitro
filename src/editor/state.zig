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

/// View model: rope content + undo history + codepoint-aligned cursor set.
pub const EditorState = struct {
    /// Cursor seam for one history-stack entry. Kept for compatibility with
    /// callers that inspect the single-cursor seam; cursor anchors are the
    /// authoritative state across multi-op undo/redo.
    const SelectionSeam = struct { anchor: usize, cursor: usize };
    pub const Seam = struct {
        undo_cursor: usize,
        redo_cursor: usize,
        /// The selection that was active before this transaction. A normal
        /// edit dismisses its selection, but undo restores this snapshot.
        undo_selection: ?SelectionSeam = null,
        /// Reserved for a future transaction that intentionally leaves a
        /// selection active. Current edits always leave this null, matching
        /// the usual editor behavior on redo.
        redo_selection: ?SelectionSeam = null,
    };
    /// Presentation belongs to the buffer and survives tab/workspace switches.
    markdown_preview: bool = false,
    notebook_markdown_edit: ?usize = null,
    notebook_lens_cell: ?usize = null,
    notebook_lens_object: usize = 0,
    document_scroll: f32 = 0,
    document_scroll_x: f32 = 0,
    pdf_page: u32 = 1,
    pdf_pages: u32 = 1,
    pdf_zoom: f32 = 1,
    tabs_for_indent: bool = false,
    undo_seams: std.ArrayList(Seam) = .empty,
    redo_seams: std.ArrayList(Seam) = .empty,

    allocator: std.mem.Allocator,
    /// Owned buffer; all mutations flow through `history` (decision #15).
    buffer: rope.Rope,
    /// Command history bound to `&buffer` (re-established by `rebind`).
    history: commands.History,
    /// Active primary cursor cache retained for existing callers.
    cursor: usize = 0,
    /// Rope-owned cursor handles. Index 0 is always the primary cursor.
    cursors: std.ArrayList(rope.Rope.Anchor) = .empty,
    /// Selection anchor offset cache: the span between this and the primary
    /// cursor. The rope-owned handle below is authoritative while a
    /// selection is active; this cache preserves the existing public field
    /// used by the modal runner without putting a persistent byte offset in
    /// the rope mutation path.
    selection_anchor: ?usize = null,
    /// Persistent rope handle for the selection origin. It survives the
    /// path-copying edits used by history, so undo can restore a selection
    /// even when bytes before it moved. It remains allocated for the life of
    /// the editor state; clearing a selection only toggles the cache above.
    selection_anchor_handle: rope.Rope.Anchor,
    /// Global goal column (byte offset from line start) remembered across
    /// vertical movement; null when the next vertical motion re-derives it
    /// from the primary cursor. Cleared on every successful transaction
    /// and every non-vertical cursor motion.
    goal_column: ?usize = null,

    pub fn init(allocator: std.mem.Allocator) EditorState {
        var self: EditorState = .{
            .allocator = allocator,
            .buffer = rope.Rope.init(allocator),
            .history = undefined,
            .selection_anchor_handle = undefined,
        };
        self.history = commands.History.init(allocator, &self.buffer);
        self.cursors.append(allocator, self.buffer.createAnchor(0, .right) catch @panic("out of memory creating primary cursor")) catch @panic("out of memory storing primary cursor");
        self.selection_anchor_handle = self.buffer.createAnchor(0, .left) catch @panic("out of memory creating selection anchor");
        return self;
    }

    pub fn deinit(self: *EditorState) void {
        for (self.cursors.items) |anchor| self.buffer.destroyAnchor(anchor);
        self.buffer.destroyAnchor(self.selection_anchor_handle);
        self.cursors.deinit(self.allocator);
        self.history.deinit();
        self.buffer.deinit();
        self.undo_seams.deinit(self.allocator);
        self.redo_seams.deinit(self.allocator);
    }

    /// Re-points the history at the current struct address (see file docs).
    fn rebind(self: *EditorState) void {
        self.history.buffer = &self.buffer;
    }

    fn syncCursorCache(self: *EditorState) void {
        std.debug.assert(self.cursors.items.len != 0);
        self.cursor = @min(self.buffer.anchorOffset(self.cursors.items[0]), self.buffer.length());
    }

    pub fn cursorCount(self: *const EditorState) usize {
        return self.cursors.items.len;
    }

    pub fn cursorOffset(self: *const EditorState, index: usize) usize {
        std.debug.assert(index < self.cursors.items.len);
        return @min(self.buffer.anchorOffset(self.cursors.items[index]), self.buffer.length());
    }

    /// Returns a copy of all cursor offsets in primary-first order.
    pub fn cursorOffsets(self: *const EditorState, allocator: std.mem.Allocator) ![]usize {
        const result = try allocator.alloc(usize, self.cursors.items.len);
        for (self.cursors.items, 0..) |anchor, i| result[i] = self.buffer.anchorOffset(anchor);
        return result;
    }

    fn clampedCursor(self: *EditorState) usize {
        self.syncCursorCache();
        return self.cursor;
    }

    fn dedupeCursors(self: *EditorState) void {
        var i: usize = 1;
        while (i < self.cursors.items.len) : (i += 1) {
            var j: usize = 0;
            const off = self.cursorOffset(i);
            var duplicate = false;
            while (j < i) : (j += 1) {
                if (self.cursorOffset(j) == off) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) {
                self.buffer.destroyAnchor(self.cursors.items[i]);
                _ = self.cursors.orderedRemove(i);
                i -= 1;
            }
        }
        self.syncCursorCache();
    }

    /// Byte range covered by the selection, normalized, or null when there is
    /// none (or when it is empty).
    pub fn selectionRange(self: *const EditorState) ?Range {
        if (self.selection_anchor == null) return null;
        const length = self.buffer.length();
        const a = @min(self.buffer.anchorOffset(self.selection_anchor_handle), length);
        const b = @min(self.buffer.anchorOffset(self.cursors.items[0]), length);
        if (a == b) return null;
        return .{ .start = @min(a, b), .end = @max(a, b) };
    }

    pub const Range = struct { start: usize, end: usize };

    pub fn setSelectionAnchor(self: *EditorState, offset: usize) void {
        const target = @min(offset, self.buffer.length());
        self.buffer.moveAnchor(self.selection_anchor_handle, target) catch unreachable;
        self.selection_anchor = target;
    }

    pub fn clearSelection(self: *EditorState) void {
        self.selection_anchor = null;
    }

    /// Applies a transaction through History; all cursor movement comes from
    /// rope anchor gravity, including undo and redo.
    pub fn applyTransaction(self: *EditorState, tx: commands.Transaction, seam: Seam) !void {
        self.rebind();
        const previous_selection: ?SelectionSeam = if (self.selection_anchor != null) .{
            .anchor = self.buffer.anchorOffset(self.selection_anchor_handle),
            .cursor = self.cursorOffset(0),
        } else null;
        self.goal_column = null;
        try self.undo_seams.ensureUnusedCapacity(self.allocator, 1);
        try self.history.apply(tx);
        var recorded_seam = seam;
        recorded_seam.undo_selection = previous_selection;
        recorded_seam.redo_selection = null;
        self.undo_seams.appendAssumeCapacity(recorded_seam);
        self.redo_seams.clearRetainingCapacity();
        // The live selection is consumed by the edit. Keep its rope handle
        // around so the pre-edit endpoint can be reinstated by undo.
        self.selection_anchor = null;
        self.dedupeCursors();
    }

    pub fn setMutationObserver(self: *EditorState, observer: commands.MutationObserver) void {
        self.rebind();
        self.history.observer = observer;
    }

    fn applySingle(self: *EditorState, op: commands.EditOp) !void {
        const seam: Seam = switch (op) {
            .insert => |ins| .{ .undo_cursor = ins.at, .redo_cursor = ins.at + ins.text.len },
            .delete => |del| .{ .undo_cursor = del.end, .redo_cursor = del.start },
        };
        try self.applyTransaction(.{ .ops = &.{op} }, seam);
    }

    /// Delete the active primary selection as one command-layer operation.
    /// Returns true when a non-empty selection was consumed.
    fn deleteSelection(self: *EditorState) !bool {
        const range = self.selectionRange() orelse return false;
        try self.applyTransaction(
            .{ .ops = &.{.{ .delete = .{ .start = range.start, .end = range.end } }}, .label = "delete selection" },
            .{ .undo_cursor = range.end, .redo_cursor = range.start },
        );
        try self.cursorTo(range.start);
        return true;
    }

    /// Inserts `text` at every cursor in one transaction.
    pub fn insertText(self: *EditorState, text: []const u8) !void {
        if (self.tabs_for_indent and std.mem.eql(u8, text, " ") and self.selectionRange() == null) {
            const bytes = try self.buffer.bytes(self.allocator);
            defer self.allocator.free(bytes);
            if (self.cursor <= @import("python_indent.zig").prefix(bytes, self.cursor).end and !@import("python_indent.zig").inLiteral(bytes, self.cursor)) {
                try self.insertText("\t");
                return;
            }
        }
        self.rebind();
        if (text.len == 0) return;
        if (self.cursors.items.len == 1) if (self.selectionRange()) |range| {
            var ops = [_]commands.EditOp{
                .{ .delete = .{ .start = range.start, .end = range.end } },
                .{ .insert = .{ .at = range.start, .text = text } },
            };
            try self.applyTransaction(
                .{ .ops = &ops, .label = "replace selection" },
                .{ .undo_cursor = range.end, .redo_cursor = range.start + text.len },
            );
            try self.cursorTo(range.start + text.len);
            return;
        };
        var offsets: std.ArrayList(usize) = .empty;
        defer offsets.deinit(self.allocator);
        for (self.cursors.items) |anchor| try offsets.append(self.allocator, self.buffer.anchorOffset(anchor));
        std.mem.sort(usize, offsets.items, {}, descendingUsize);
        var ops: std.ArrayList(commands.EditOp) = .empty;
        defer ops.deinit(self.allocator);
        for (offsets.items) |at| try ops.append(self.allocator, .{ .insert = .{ .at = at, .text = text } });
        const primary = self.cursorOffset(0);
        try self.applyTransaction(.{ .ops = ops.items }, .{ .undo_cursor = primary, .redo_cursor = primary + text.len });
    }

    fn descendingUsize(_: void, a: usize, b: usize) bool {
        return a > b;
    }

    fn previousBoundary(self: *EditorState, cur: usize) !usize {
        if (cur == 0) return 0;
        const window_start = if (cur >= 4) cur - 4 else 0;
        const window = try self.buffer.slice(self.allocator, .{ .start = window_start, .end = cur });
        defer self.allocator.free(window);
        var local = window.len - 1;
        while (local > 0 and (window[local] & 0xC0) == 0x80) local -= 1;
        return window_start + local;
    }

    fn nextBoundary(self: *EditorState, cur: usize) !usize {
        const len = self.buffer.length();
        if (cur >= len) return len;
        const window = try self.buffer.slice(self.allocator, .{ .start = cur, .end = @min(len, cur + 4) });
        defer self.allocator.free(window);
        var local: usize = 1;
        while (local < window.len and (window[local] & 0xC0) == 0x80) local += 1;
        return cur + local;
    }

    fn applyDeletes(self: *EditorState, backwards: bool) !void {
        var offsets: std.ArrayList(usize) = .empty;
        defer offsets.deinit(self.allocator);
        for (self.cursors.items) |anchor| try offsets.append(self.allocator, self.buffer.anchorOffset(anchor));
        std.mem.sort(usize, offsets.items, {}, descendingUsize);
        var ops: std.ArrayList(commands.EditOp) = .empty;
        defer ops.deinit(self.allocator);
        const primary = self.cursorOffset(0);
        var primary_undo = primary;
        var primary_redo = primary;
        for (offsets.items) |cur| {
            const start = if (backwards) try self.previousBoundary(cur) else cur;
            const end = if (backwards) cur else try self.nextBoundary(cur);
            if (start == end) continue;
            if (cur == primary) {
                primary_undo = end;
                primary_redo = start;
            }
            try ops.append(self.allocator, .{ .delete = .{ .start = start, .end = end } });
        }
        if (ops.items.len == 0) return;
        try self.applyTransaction(.{ .ops = ops.items }, .{ .undo_cursor = primary_undo, .redo_cursor = primary_redo });
    }

    pub fn backspace(self: *EditorState) !void {
        self.rebind();
        if (try self.deleteSelection()) return;
        try self.applyDeletes(true);
    }

    pub fn deleteForward(self: *EditorState) !void {
        self.rebind();
        if (try self.deleteSelection()) return;
        try self.applyDeletes(false);
    }

    /// Emacs/readline-style backward-word deletion for insert-mode editing.
    /// Whitespace immediately before the cursor is consumed first, followed
    /// by the preceding non-whitespace run. All cursors share one transaction.
    pub fn deletePreviousWord(self: *EditorState) !void {
        self.rebind();
        if (try self.deleteSelection()) return;
        if (self.tabs_for_indent and try self.deleteIndentUnit()) return;
        const text = try self.buffer.bytes(self.allocator);
        defer self.allocator.free(text);
        var offsets: std.ArrayList(usize) = .empty;
        defer offsets.deinit(self.allocator);
        for (self.cursors.items) |anchor| try offsets.append(self.allocator, self.buffer.anchorOffset(anchor));
        std.mem.sort(usize, offsets.items, {}, descendingUsize);
        var ops: std.ArrayList(commands.EditOp) = .empty;
        defer ops.deinit(self.allocator);
        const primary = self.cursorOffset(0);
        var primary_undo = primary;
        var primary_redo = primary;
        for (offsets.items) |cursor| {
            var start = @min(cursor, text.len);
            while (start > 0 and std.ascii.isWhitespace(text[start - 1])) start -= 1;
            while (start > 0 and !std.ascii.isWhitespace(text[start - 1])) start -= 1;
            while (start > 0 and start < text.len and (text[start] & 0xc0) == 0x80) start -= 1;
            if (start == cursor) continue;
            if (cursor == primary) {
                primary_undo = cursor;
                primary_redo = start;
            }
            try ops.append(self.allocator, .{ .delete = .{ .start = start, .end = cursor } });
        }
        if (ops.items.len == 0) return;
        try self.applyTransaction(.{ .ops = ops.items, .label = "backward word" }, .{ .undo_cursor = primary_undo, .redo_cursor = primary_redo });
    }

    /// Removes one visual indentation unit when the primary cursor is inside
    /// leading whitespace. This makes Backspace in Python blocks land on the
    /// previous four-column stop instead of deleting one space at a time.
    /// Returns false when ordinary character deletion should be used.
    pub fn deleteIndentUnit(self: *EditorState) !bool {
        self.rebind();
        if (self.selectionRange() != null) return false;
        const text = try self.buffer.bytes(self.allocator);
        defer self.allocator.free(text);
        const cursor = self.cursorOffset(0);
        var line_start = cursor;
        while (line_start > 0 and text[line_start - 1] != '\n') line_start -= 1;
        var at = line_start;
        var column: usize = 0;
        while (at < cursor and (text[at] == ' ' or text[at] == '\t')) {
            if (text[at] == '\t') column += 4 - (column % 4) else column += 1;
            at += 1;
        }
        if (at != cursor or column == 0) return false;
        const remove_columns = @min(@as(usize, 4), if (column % 4 == 0) @as(usize, 4) else column % 4);
        const target_column = column - remove_columns;
        at = line_start;
        column = 0;
        while (at < cursor and column < target_column) {
            if (text[at] == '\t') column += 4 - (column % 4) else column += 1;
            at += 1;
        }
        const ops = [_]commands.EditOp{.{ .delete = .{ .start = at, .end = cursor } }};
        try self.applyTransaction(.{ .ops = &ops, .label = "outdent" }, .{ .undo_cursor = cursor, .redo_cursor = at });
        try self.cursorTo(at);
        return true;
    }

    fn lineStartForOffset(text: []const u8, offset: usize) usize {
        var at = @min(offset, text.len);
        while (at > 0 and text[at - 1] != '\n') at -= 1;
        return at;
    }

    fn lineEndForOffset(text: []const u8, offset: usize) usize {
        const at = @min(offset, text.len);
        return std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
    }

    /// Indents or outdents a whole-line range in one undoable transaction.
    /// The range is expected to include complete lines, as produced by modal
    /// `<<`/`>>`; a partial range is expanded defensively to line boundaries.
    pub fn indentLines(self: *EditorState, range: Range, direction: i8) !void {
        self.rebind();
        const text = try self.buffer.bytes(self.allocator);
        defer self.allocator.free(text);
        const start = lineStartForOffset(text, @min(range.start, text.len));
        const requested_end = @min(range.end, text.len);
        var end = if (requested_end == 0) 0 else lineEndForOffset(text, requested_end - 1);
        if (end < text.len and text[end] == '\n') end += 1;
        if (end <= start) return;
        var replacement: std.ArrayList(u8) = .empty;
        defer replacement.deinit(self.allocator);
        try replacement.ensureTotalCapacity(self.allocator, end - start + 16);
        const cursor = self.cursorOffset(0);
        var new_cursor: ?usize = null;
        var old_line = start;
        var new_line = start;
        while (old_line < end) {
            const old_end = if (std.mem.indexOfScalarPos(u8, text, old_line, '\n')) |nl|
                @min(nl + 1, end)
            else
                end;
            const content_end = if (old_end > old_line and text[old_end - 1] == '\n') old_end - 1 else old_end;
            var leading = old_line;
            while (leading < content_end and (text[leading] == ' ' or text[leading] == '\t')) leading += 1;
            const old_leading_len = leading - old_line;
            const removed_leading = if (old_leading_len > 0 and text[old_line] == '\t') @as(usize, 1) else @min(@as(usize, 4), old_leading_len);
            const added: usize = if (self.tabs_for_indent) 1 else 4;
            const new_leading_len: usize = if (direction > 0)
                old_leading_len + added
            else if (old_leading_len == 0)
                0
            else if (text[old_line] == '\t')
                old_leading_len - 1
            else
                old_leading_len - @min(@as(usize, 4), old_leading_len);
            if (new_cursor == null and cursor >= old_line and cursor <= old_end) {
                const local = cursor - old_line;
                const local_after = if (local <= old_leading_len)
                    if (direction > 0) local + added else if (local > removed_leading) local - removed_leading else 0
                else
                    new_leading_len + (local - old_leading_len);
                new_cursor = new_line + local_after;
            }
            if (direction > 0) {
                try replacement.appendSlice(self.allocator, text[old_line..leading]);
                try replacement.appendSlice(self.allocator, if (self.tabs_for_indent) "\t" else "    ");
            } else if (new_leading_len > 0) {
                // A leading tab is the unit being removed. Keep the bytes
                // after it; slicing the prefix would turn "\t  code" into
                // "\t code" instead of preserving the two spaces.
                const keep_start = if (old_leading_len > 0 and text[old_line] == '\t') old_line + 1 else old_line;
                const keep_end = if (old_leading_len > 0 and text[old_line] == '\t') leading else old_line + new_leading_len;
                try replacement.appendSlice(self.allocator, text[keep_start..keep_end]);
            }
            try replacement.appendSlice(self.allocator, text[leading..old_end]);
            new_line += (if (direction > 0) old_leading_len + added else new_leading_len) + old_end - leading;
            old_line = old_end;
        }
        const ops = [_]commands.EditOp{
            .{ .delete = .{ .start = start, .end = end } },
            .{ .insert = .{ .at = start, .text = replacement.items } },
        };
        try self.applyTransaction(.{ .ops = &ops, .label = if (direction > 0) "indent" else "outdent" }, .{ .undo_cursor = cursor, .redo_cursor = new_cursor orelse start });
        try self.cursorTo(new_cursor orelse start);
    }

    pub fn newline(self: *EditorState) !void {
        if (self.tabs_for_indent) {
            const bytes = try self.buffer.bytes(self.allocator);
            defer self.allocator.free(bytes);
            const p = @import("python_indent.zig").prefix(bytes, self.cursor);
            var out: [257]u8 = undefined;
            out[0] = '\n';
            const count = @min((p.columns + 3) / 4, out.len - 1);
            @memset(out[1..][0..count], '\t');
            try self.insertText(out[0 .. count + 1]);
            return;
        }
        try self.insertText("\n");
    }

    /// Moves the cursor by `delta` codepoints (the sign gives the
    /// direction), clamped to [0, buffer.length()]. Each step scans while
    /// `(byte & 0xC0) == 0x80` to land on the next codepoint boundary, so
    /// the cursor is always left on a boundary and the buffer content
    /// stays valid UTF-8 after any event sequence.
    pub fn moveCursor(self: *EditorState, delta: isize) !void {
        // Horizontal codepoint motion invalidates the vertical goal column.
        self.goal_column = null;
        const len = self.buffer.length();
        for (self.cursors.items) |anchor| {
            var cur = @min(self.buffer.anchorOffset(anchor), len);
            var steps: usize = @abs(delta);
            while (steps > 0) : (steps -= 1) {
                if (delta > 0) {
                    if (cur >= len) break;
                    cur = try self.nextBoundary(cur);
                } else {
                    if (cur == 0) break;
                    cur = try self.previousBoundary(cur);
                }
            }
            try self.buffer.moveAnchor(anchor, cur);
        }
        self.dedupeCursors();
    }

    /// Shift-selection movement keeps the original byte anchor while the
    /// primary cursor moves. Secondary cursors still move as a normal
    /// multi-cursor operation; the selection is intentionally primary-only.
    pub fn moveCursorSelect(self: *EditorState, delta: isize) !void {
        if (self.selection_anchor == null) self.setSelectionAnchor(self.cursorOffset(0));
        try self.moveCursor(delta);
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

    /// Moves the cursor `delta` lines, clamping to the end of a shorter
    /// target line. The byte column is remembered across presses as one
    /// global goal column: a press that starts a vertical sequence takes
    /// the primary cursor's current column, and later presses re-use it,
    /// so walking down past a short line and back restores the original
    /// column. The goal resets on every successful transaction and every
    /// non-vertical cursor motion.
    pub fn moveCursorLine(self: *EditorState, delta: isize) !void {
        if (delta == 0) return;
        const len = self.buffer.length();
        if (self.goal_column == null) {
            const primary = self.cursorOffset(0);
            self.goal_column = primary - try self.lineStartBefore(primary);
        }
        const goal = self.goal_column.?;
        for (self.cursors.items) |anchor| {
            const cur = @min(self.buffer.anchorOffset(anchor), len);
            var start = try self.lineStartBefore(cur);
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
            try self.buffer.moveAnchor(anchor, @min(start + goal, line_end));
        }
        self.dedupeCursors();
    }

    pub fn moveCursorLineSelect(self: *EditorState, delta: isize) !void {
        if (self.selection_anchor == null) self.setSelectionAnchor(self.cursorOffset(0));
        try self.moveCursorLine(delta);
    }

    pub fn moveCursorHome(self: *EditorState) !void {
        self.goal_column = null;
        for (self.cursors.items) |anchor| {
            try self.buffer.moveAnchor(anchor, try self.lineStartBefore(self.buffer.anchorOffset(anchor)));
        }
        self.dedupeCursors();
    }

    pub fn moveCursorHomeSelect(self: *EditorState) !void {
        if (self.selection_anchor == null) self.setSelectionAnchor(self.cursorOffset(0));
        try self.moveCursorHome();
    }

    pub fn moveCursorEnd(self: *EditorState) !void {
        self.goal_column = null;
        for (self.cursors.items) |anchor| {
            try self.buffer.moveAnchor(anchor, try self.lineEndAfter(self.buffer.anchorOffset(anchor)));
        }
        self.dedupeCursors();
    }

    pub fn moveCursorEndSelect(self: *EditorState) !void {
        if (self.selection_anchor == null) self.setSelectionAnchor(self.cursorOffset(0));
        try self.moveCursorEnd();
    }

    /// Programmatic movement intentionally targets only the primary cursor.
    pub fn cursorTo(self: *EditorState, offset: usize) !void {
        self.goal_column = null;
        var target = @min(offset, self.buffer.length());
        if (target < self.buffer.length()) {
            const window = try self.buffer.slice(self.allocator, .{ .start = target, .end = @min(self.buffer.length(), target + 4) });
            defer self.allocator.free(window);
            if ((window[0] & 0xC0) == 0x80) {
                var next: usize = 1;
                while (next < window.len and (window[next] & 0xC0) == 0x80) next += 1;
                target += next;
            }
        }
        try self.buffer.moveAnchor(self.cursors.items[0], target);
        self.syncCursorCache();
    }

    fn addCursorAdjacent(self: *EditorState, delta: isize) !void {
        self.clearSelection();
        const primary = self.cursorOffset(0);
        const line_start = try self.lineStartBefore(primary);
        const column = primary - line_start;
        const target_start = if (delta < 0) blk: {
            if (line_start == 0) return;
            break :blk try self.lineStartBefore(line_start - 1);
        } else blk: {
            const end = try self.lineEndAfter(line_start);
            if (end >= self.buffer.length()) return;
            break :blk end + 1;
        };
        const target = @min(target_start + column, try self.lineEndAfter(target_start));
        for (self.cursors.items) |anchor| if (self.buffer.anchorOffset(anchor) == target) return;
        const anchor = try self.buffer.createAnchor(target, .right);
        try self.cursors.append(self.allocator, anchor);
    }

    pub fn addCursorUp(self: *EditorState) !void {
        try self.addCursorAdjacent(-1);
    }

    pub fn addCursorDown(self: *EditorState) !void {
        try self.addCursorAdjacent(1);
    }

    pub fn removeCursor(self: *EditorState) void {
        if (self.cursors.items.len <= 1) return;
        const anchor = self.cursors.pop().?;
        self.buffer.destroyAnchor(anchor);
        self.syncCursorCache();
    }

    /// Makes the current text the bottom of undo: an opened file's seed
    /// insert is how its text arrives, not an edit, so undoing it must never
    /// empty the buffer. The generation is kept for async consumers.
    pub fn sealHistory(self: *EditorState) void {
        self.history.clearUndo();
        self.undo_seams.clearRetainingCapacity();
        self.redo_seams.clearRetainingCapacity();
    }

    /// Undoes one transaction and resynchronizes every cursor from its rope
    /// anchor. Anchor gravity makes the restored positions codepoint-safe.
    pub fn undo(self: *EditorState) !bool {
        self.rebind();
        try self.redo_seams.ensureUnusedCapacity(self.allocator, 1);
        const had_live_selection = self.selection_anchor != null;
        const undone = try self.history.undo();
        if (undone) {
            const seam = self.undo_seams.pop().?;
            self.redo_seams.appendAssumeCapacity(seam);
            const primary = self.cursors.items[0];
            if (had_live_selection) {
                // A selection made after the last edit is view state, not
                // part of that edit's seam. Let both rope endpoints follow
                // the inverse operation naturally instead of moving the
                // primary cursor to the edit seam.
                self.selection_anchor = @min(
                    self.buffer.anchorOffset(self.selection_anchor_handle),
                    self.buffer.length(),
                );
            } else {
                const undo_cursor = if (seam.undo_selection) |selection| selection.cursor else seam.undo_cursor;
                try self.buffer.moveAnchor(primary, @min(undo_cursor, self.buffer.length()));
                self.restoreSelection(seam.undo_selection);
            }
            self.syncCursorCache();
            self.goal_column = null;
            self.dedupeCursors();
        }
        return undone;
    }

    /// Re-applies one transaction and resynchronizes every cursor from its
    /// rope anchor.
    pub fn redo(self: *EditorState) !bool {
        self.rebind();
        try self.undo_seams.ensureUnusedCapacity(self.allocator, 1);
        const redone = try self.history.redo();
        if (redone) {
            const seam = self.redo_seams.pop().?;
            self.undo_seams.appendAssumeCapacity(seam);
            const primary = self.cursors.items[0];
            try self.buffer.moveAnchor(primary, @min(seam.redo_cursor, self.buffer.length()));
            self.restoreSelection(seam.redo_selection);
            self.syncCursorCache();
            self.goal_column = null;
            self.dedupeCursors();
        }
        return redone;
    }

    /// Restores the selection state recorded on a history seam. The content
    /// has already been moved to the target history frame when this runs, so
    /// the saved byte offsets are valid in that frame. The rope handle keeps
    /// this restoration allocation-free and codepoint-stable.
    fn restoreSelection(self: *EditorState, selection: ?SelectionSeam) void {
        if (selection) |saved| {
            const len = self.buffer.length();
            self.buffer.moveAnchor(self.selection_anchor_handle, @min(saved.anchor, len)) catch unreachable;
            self.selection_anchor = @min(saved.anchor, len);
        } else {
            self.selection_anchor = null;
        }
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

test "deletePreviousWord removes whitespace and the preceding UTF-8 word" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("alpha  café");
    try s.deletePreviousWord();
    try expectState(&s, "alpha  ", 7);
    try s.deletePreviousWord();
    try expectState(&s, "", 0);
    try testing.expect(try s.undo());
    try expectState(&s, "alpha  ", 7);
}

test "deleteIndentUnit removes one four-column Python indent" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("        return value");
    try s.cursorTo(8);
    try testing.expect(try s.deleteIndentUnit());
    try expectState(&s, "    return value", 4);
    try testing.expect(try s.deleteIndentUnit());
    try expectState(&s, "return value", 0);
    try testing.expect(!(try s.deleteIndentUnit()));
}

test "indentLines shifts complete lines in one undoable transaction" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("if ready:\n    first\n    second\n");
    try s.cursorTo(13);
    try s.indentLines(.{ .start = 10, .end = 31 }, 1);
    try expectState(&s, "if ready:\n        first\n        second\n", 17);
    try s.indentLines(.{ .start = 10, .end = 35 }, -1);
    try expectState(&s, "if ready:\n    first\n    second\n", 13);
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

test "tab indentation stays atomic through deletion and indent commands" {
    var s = EditorState.init(std.testing.allocator);
    defer s.deinit();
    s.tabs_for_indent = true;
    try s.insertText("\t\tvalue");
    try s.cursorTo(1);
    try s.deleteForward();
    try expectState(&s, "\tvalue", 1);
    try s.backspace();
    try expectState(&s, "value", 0);
    try s.insertText(" ");
    try expectState(&s, "\tvalue", 1);
    try s.indentLines(.{ .start = 0, .end = 6 }, 1);
    try expectState(&s, "\t\tvalue", 2);
    try s.indentLines(.{ .start = 0, .end = 7 }, -1);
    try expectState(&s, "\tvalue", 1);
}

test "outdent preserves mixed indentation after a leading tab" {
    var s = EditorState.init(std.testing.allocator);
    defer s.deinit();
    try s.insertText("\t  first\n\t\tsecond\n");
    try s.cursorTo(3);
    try s.indentLines(.{ .start = 0, .end = 18 }, -1);
    try expectState(&s, "  first\n\tsecond\n", 2);
}

test "Python-style outdent also removes the tab, not its prefix" {
    var s = EditorState.init(std.testing.allocator);
    defer s.deinit();
    s.tabs_for_indent = true;
    try s.insertText("\t  first\n");
    try s.indentLines(.{ .start = 0, .end = 9 }, -1);
    try expectState(&s, "  first\n", 8);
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
test "multi-cursor lifecycle and one-step UTF-8 edit undo" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("é\nz");
    try s.cursorTo(0);
    try s.addCursorDown();
    try testing.expectEqual(@as(usize, 2), s.cursorCount());
    try testing.expectEqual(@as(usize, 0), s.cursorOffset(0));
    try testing.expectEqual(@as(usize, 3), s.cursorOffset(1));
    try s.insertText("🚀");
    const bytes = try s.buffer.bytes(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("🚀é\n🚀z", bytes);
    try testing.expect(try s.undo());
    const restored = try s.buffer.bytes(testing.allocator);
    defer testing.allocator.free(restored);
    try testing.expectEqualStrings("é\nz", restored);
    try testing.expectEqual(@as(usize, 2), s.cursorCount());
    s.removeCursor();
    s.removeCursor();
    try testing.expectEqual(@as(usize, 1), s.cursorCount());
}

test "shift movement owns a stable selection anchor and plain movement clears it" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("abcd\nef");
    try s.cursorTo(1);
    try s.moveCursorSelect(2);
    try testing.expectEqual(EditorState.Range{ .start = 1, .end = 3 }, s.selectionRange().?);
    try s.moveCursorSelect(-1);
    try testing.expectEqual(EditorState.Range{ .start = 1, .end = 2 }, s.selectionRange().?);
    s.clearSelection();
    try s.moveCursor(1);
    try testing.expect(s.selectionRange() == null);
    try s.cursorTo(1);
    try s.moveCursorLineSelect(1);
    try testing.expectEqual(EditorState.Range{ .start = 1, .end = 6 }, s.selectionRange().?);
    try s.moveCursorHomeSelect();
    try testing.expectEqual(EditorState.Range{ .start = 1, .end = 5 }, s.selectionRange().?);
}

test "mouse-style selection replaces and deletes through one transaction" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("hello world");
    try s.cursorTo(11);
    s.setSelectionAnchor(0);
    try s.insertText("hi");
    try expectState(&s, "hi", 2);
    _ = try s.undo();
    try expectState(&s, "hello world", 11);
    try s.cursorTo(5);
    s.setSelectionAnchor(0);
    try s.deleteForward();
    try expectState(&s, " world", 0);
}

test "undo restores the selection consumed by a replacement and redo dismisses it" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("hello world");

    // Select in reverse so both the selected endpoints and the cursor's
    // orientation are covered by the history snapshot.
    try s.cursorTo(11);
    s.setSelectionAnchor(6);
    try s.cursorTo(0);
    try testing.expectEqual(EditorState.Range{ .start = 0, .end = 6 }, s.selectionRange().?);
    try s.insertText("hi");
    try expectState(&s, "hiworld", 2);
    try testing.expect(s.selectionRange() == null);

    try testing.expect(try s.undo());
    try expectState(&s, "hello world", 0);
    try testing.expectEqual(EditorState.Range{ .start = 0, .end = 6 }, s.selectionRange().?);

    try testing.expect(try s.redo());
    try expectState(&s, "hiworld", 2);
    try testing.expect(s.selectionRange() == null);
}

test "selection anchor follows rope history across a shifted replacement" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("prefix target suffix");
    try s.cursorTo(7);
    s.setSelectionAnchor(7);
    try s.cursorTo(13);
    try s.insertText("new");
    try expectState(&s, "prefix new suffix", 10);

    try testing.expect(try s.undo());
    try expectState(&s, "prefix target suffix", 13);
    try testing.expectEqual(EditorState.Range{ .start = 7, .end = 13 }, s.selectionRange().?);
}

test "a live selection follows bytes when undo shifts both rope endpoints" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("abcdef");
    try s.cursorTo(0);
    try s.insertText("XX");

    // The selection is made after the insertion, then undo removes bytes
    // before both endpoints. Its range should move from [2, 4) to [0, 2).
    try s.cursorTo(2);
    s.setSelectionAnchor(2);
    try s.cursorTo(4);
    try testing.expectEqual(EditorState.Range{ .start = 2, .end = 4 }, s.selectionRange().?);
    try testing.expect(try s.undo());
    try expectState(&s, "abcdef", 2);
    try testing.expectEqual(EditorState.Range{ .start = 0, .end = 2 }, s.selectionRange().?);

    try testing.expect(try s.redo());
    try expectState(&s, "XXabcdef", 2);
    try testing.expect(s.selectionRange() == null);
}

test "moveCursorLine keeps a global goal column across short lines, down and up" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("0123456789ABCDEFGHIJ\nabc\n0123456789abcdefghij");
    try s.cursorTo(10);
    try s.moveCursorLine(1); // clamps to the end of the 3-byte line
    try testing.expectEqual(@as(usize, 24), s.cursor);
    try s.moveCursorLine(1); // restored to column 10, not the clamp
    try testing.expectEqual(@as(usize, 35), s.cursor);
    try s.moveCursorLine(-1); // up through the short line again
    try testing.expectEqual(@as(usize, 24), s.cursor);
    try s.moveCursorLine(-1);
    try testing.expectEqual(@as(usize, 10), s.cursor);
}

test "typing between vertical moves re-derives the goal column" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("0123456789ABCDEFGHIJ\n0123456789abcdefghij\n0123456789ABCDEFGHIJ");
    try s.cursorTo(5);
    try s.moveCursorLine(1); // goal column 5 -> offset 26
    try testing.expectEqual(@as(usize, 26), s.cursor);
    try s.insertText("X"); // cursor 27 (column 6); the transaction cleared the goal
    try s.moveCursorLine(1); // re-derives goal 6 -> offset 49, not stale-goal 48
    try testing.expectEqual(@as(usize, 49), s.cursor);
    try s.moveCursorLine(-1);
    try testing.expectEqual(@as(usize, 27), s.cursor);
}

test "horizontal motion clears the goal column" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("0123456789ABCDEFGHIJ\n0123456789abcdefghij\n0123456789ABCDEFGHIJ");
    try s.cursorTo(5);
    try s.moveCursorLine(1); // goal column 5 -> offset 26
    try s.moveCursor(-2); // horizontal: offset 24 (column 3), goal cleared
    try s.moveCursorLine(1); // re-derives goal 3 -> offset 45, not 47
    try testing.expectEqual(@as(usize, 45), s.cursor);
}

test "multi-cursor vertical movement clamps per cursor and keeps shared intent" {
    var s = EditorState.init(testing.allocator);
    defer s.deinit();
    try s.insertText("0123456789ABCDEF\nabc\n0123456789ABCDEF\nabc\n0123456789ABCDEF");
    try s.cursorTo(25); // primary: line3 column 4
    try s.addCursorUp(); // secondary: line2 column 4, clamped to the line end (offset 20)
    try testing.expectEqual(@as(usize, 25), s.cursorOffset(0));
    try testing.expectEqual(@as(usize, 20), s.cursorOffset(1));
    try s.moveCursorLine(1); // each cursor clamps to its OWN short line's end
    try testing.expectEqual(@as(usize, 41), s.cursorOffset(0));
    try testing.expectEqual(@as(usize, 25), s.cursorOffset(1));
    try s.moveCursorLine(1); // both restored to the shared goal column 4 where lines allow
    try testing.expectEqual(@as(usize, 46), s.cursorOffset(0));
    try testing.expectEqual(@as(usize, 41), s.cursorOffset(1));
}

test "a sealed seed cannot be undone, later edits still can" {
    var s = EditorState.init(std.testing.allocator);
    defer s.deinit();
    try s.insertText("file text\n");
    s.sealHistory();
    const generation = s.history.generation();
    try std.testing.expect(!try s.undo());
    try std.testing.expectEqual(generation, s.history.generation());
    try s.cursorTo(0);
    try s.insertText("x");
    try std.testing.expect(try s.undo());
    const text = try s.buffer.bytes(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("file text\n", text);
    try std.testing.expect(!try s.undo());
}
