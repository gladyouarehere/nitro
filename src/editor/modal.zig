//! editor/modal — vim-style modal editing.
//!
//! A pure state machine: keys in, `Effect`s out. It never touches the rope,
//! so every motion, operator and count is tested against a plain string, and
//! the runner stays the only thing that mutates a document (decision #15 —
//! every effect it returns is applied through the command layer).
//!
//! Scope is normal, insert, visual (charwise and linewise) and command-line
//! mode: motions (h j k l, w b e, 0 ^ $, gg G) with counts, the d/c/y
//! operators over those motions and their doubled line forms, << / >>,
//! x/D/C/Y, p/P
//! through one unnamed register, the insert entries (i a I A o O), u, and
//! `:w`/`:q`/`:wq`/`:q!`. `v` and `V` select; motions extend the selection and
//! d/c/y/x act on it.
//!
//! The selection itself lives in `EditorState` (a single anchor offset that
//! any mutation clears), not here — the engine only says when to set and drop
//! it, so the view has one place to read from and a future non-modal
//! selection uses the same field.
const std = @import("std");

pub const Mode = enum { normal, insert, visual, visual_line, visual_block, command_line };

/// A line and byte-column point. Both coordinates are zero-based and are
/// clamped to the document line they are used with.
pub const Point = struct {
    line: usize,
    column: usize,
};

/// The document as the engine sees it: flat text, a byte cursor, and the
/// selection anchor the editor is holding (null outside visual mode).
// block_anchor is supplied by the runner for the origin of a visual block.
pub const View = struct {
    text: []const u8,
    cursor: usize,
    anchor: ?usize = null,
    block_anchor: ?Point = null,
    clipboard_text: ?[]const u8 = null,
};

/// What the runner should do. Byte ranges are document offsets, already
/// resolved from the motion and the count.
pub const Effect = union(enum) {
    /// The key was consumed and changed only engine state (a pending count,
    /// an operator waiting for its motion).
    none,
    /// The key is not a modal command; the runner handles it normally.
    passthrough,
    move: usize,
    /// Delete `[start, end)`; the cursor lands on `start`.
    delete: Range,
    /// Delete `[start, end)` and enter insert mode.
    change: Range,
    /// Insert `text` at `at`, leaving the cursor after it.
    insert: Insert,
    replace: struct { range: Range, text: []const u8 },
    /// Shift the affected whole lines left/right by one indentation unit.
    indent: struct { range: Range, direction: i8 },
    /// Insert `text` at `at` and enter insert mode (o, O).
    open: Insert,
    undo,
    redo,
    save,
    quit,
    save_and_quit,
    /// `gd` — the runner's goto-definition (LSP, or ctags in tags mode).
    goto_definition,
    /// `zz` — the runner centres the view on the caret line.
    scroll_center,
    /// `:q!` — leave without saving.
    quit_discard,
    /// A `:` line that is not a known command.
    unknown_command,
    /// A `:` line that parsed as a command but cannot run (a malformed
    /// range, an unterminated pattern, a pattern that matched nothing).
    /// The message goes to the same status feedback as every other
    /// command-line result.
    command_failed: []const u8,
    /// A computed `:s` substitution: replace the affected line span
    /// `[start, end)` with `text` in one transaction (one undo step), land
    /// the cursor on `cursor`, and report `count` substitutions spread over
    /// `lines` lines. `text` is owned by the engine and stays valid until
    /// the next substitution is submitted.
    substitute: struct { range: Range, text: []const u8, cursor: usize, count: usize, lines: usize, global: bool },
    /// Start selecting at the cursor.
    select_anchor,
    /// Drop the selection.
    select_clear,
    /// Operate on the independent ranges of a visual block. The ranges and
    /// text are borrowed and consumed synchronously by the runner. Paste
    /// replaces each range with text without publishing the removed bytes.
    block_operator: struct { ranges: []const Range, operator: u8, text: []const u8 },
    /// Copy the selected text to the editor's unnamed register and system
    /// clipboard, leaving the document unchanged.
    yank: struct { range: Range, text: []const u8 },

    pub const Range = struct { start: usize, end: usize };
    pub const Insert = struct { at: usize, text: []const u8 };
};

const CharClass = enum { space, word, punct };

fn objectClass(ch: u8, big: bool) CharClass {
    const kind = classOf(ch);
    return if (big and kind != .space) .word else kind;
}

/// Resolve a text object to a half-open byte range, shared by d/c/y.
fn textObject(text: []const u8, offset: usize, key: u8, around: bool, count: usize) ?Effect.Range {
    if (text.len == 0) return null;
    const cursor = @min(offset, text.len - 1);
    if (key == 'w' or key == 'W') {
        const big = key == 'W';
        var start = cursor;
        var end = cursor + 1;
        const kind = objectClass(text[cursor], big);
        while (start > 0 and objectClass(text[start - 1], big) == kind) start -= 1;
        while (end < text.len and objectClass(text[end], big) == kind) end += 1;
        var left = count;
        while (left > 1 and end < text.len) : (left -= 1) {
            while (end < text.len and classOf(text[end]) == .space) end += 1;
            if (end < text.len) {
                const next = objectClass(text[end], big);
                while (end < text.len and objectClass(text[end], big) == next) end += 1;
            }
        }
        if (around) {
            const before = end;
            while (end < text.len and (text[end] == ' ' or text[end] == '\t')) end += 1;
            if (end == before) while (start > 0 and (text[start - 1] == ' ' or text[start - 1] == '\t')) {
                start -= 1;
            };
        }
        return .{ .start = start, .end = end };
    }
    const pair: [2]u8 = switch (key) {
        '(', ')', 'b' => .{ '(', ')' },
        '[', ']' => .{ '[', ']' },
        '{', '}', 'B' => .{ '{', '}' },
        '<', '>' => .{ '<', '>' },
        '"', '\'', '`' => .{ key, key },
        else => return null,
    };
    if (pair[0] == pair[1]) {
        var at = lineStart(text, cursor);
        const limit = lineEnd(text, cursor);
        var start: ?usize = null;
        while (at < limit) : (at += 1) {
            if (text[at] == '\\') {
                at += 1;
                continue;
            }
            if (text[at] != pair[0]) continue;
            if (start) |begin| {
                if (cursor <= at) return .{ .start = begin + @intFromBool(!around), .end = at + @intFromBool(around) };
                start = null;
            } else start = at;
        }
        return null;
    }
    var start = cursor + 1;
    var depth: usize = 0;
    while (start > 0) {
        start -= 1;
        if (text[start] == pair[1] and start != cursor) depth += 1;
        if (text[start] != pair[0]) continue;
        if (depth != 0) {
            depth -= 1;
            continue;
        }
        var end = start + 1;
        var nested: usize = 0;
        while (end < text.len) : (end += 1) {
            if (text[end] == pair[0]) nested += 1;
            if (text[end] == pair[1]) {
                if (nested == 0) {
                    if (end >= cursor) return .{ .start = start + @intFromBool(!around), .end = end + @intFromBool(around) };
                    break;
                }
                nested -= 1;
            }
        }
    }
    return null;
}

fn classOf(ch: u8) CharClass {
    if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') return .space;
    if (std.ascii.isAlphanumeric(ch) or ch == '_') return .word;
    return .punct;
}

pub fn lineStart(text: []const u8, offset: usize) usize {
    const at = @min(offset, text.len);
    if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |nl| return nl + 1;
    return 0;
}

/// End of the line containing `offset`, not counting the newline itself.
pub fn lineEnd(text: []const u8, offset: usize) usize {
    const at = @min(offset, text.len);
    if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |nl| return nl;
    return text.len;
}

fn firstNonBlank(text: []const u8, offset: usize) usize {
    var at = lineStart(text, offset);
    const end = lineEnd(text, offset);
    while (at < end and (text[at] == ' ' or text[at] == '\t')) at += 1;
    return at;
}

/// Start of the next word, vim's `w`: skip the rest of the current run, then
/// any whitespace. Crosses lines, and stops at the end of the document.
pub fn nextWordStart(text: []const u8, offset: usize) usize {
    var at = @min(offset, text.len);
    if (at >= text.len) return text.len;
    const start_class = classOf(text[at]);
    if (start_class != .space) {
        while (at < text.len and classOf(text[at]) == start_class) at += 1;
    }
    while (at < text.len and classOf(text[at]) == .space) at += 1;
    return at;
}

/// Start of the previous word, vim's `b`.
pub fn prevWordStart(text: []const u8, offset: usize) usize {
    var at = @min(offset, text.len);
    if (at == 0) return 0;
    at -= 1;
    while (at > 0 and classOf(text[at]) == .space) at -= 1;
    if (classOf(text[at]) == .space) return at;
    const run = classOf(text[at]);
    while (at > 0 and classOf(text[at - 1]) == run) at -= 1;
    return at;
}

/// End of the current or next word, vim's `e` (the offset AFTER the last
/// character of the word, which is what a delete range wants).
pub fn wordEnd(text: []const u8, offset: usize) usize {
    var at = @min(offset, text.len);
    if (at >= text.len) return text.len;
    at += 1;
    while (at < text.len and classOf(text[at]) == .space) at += 1;
    if (at >= text.len) return text.len;
    const run = classOf(text[at]);
    while (at < text.len and classOf(text[at]) == run) at += 1;
    return at;
}

/// Byte offset of the start of line `index` (clamped to the last line).
fn startOfLine(text: []const u8, index: usize) usize {
    var at: usize = 0;
    var remaining = index;
    while (remaining > 0) : (remaining -= 1) {
        const nl = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse return lineStart(text, text.len);
        at = nl + 1;
    }
    return at;
}

fn lineIndexOf(text: []const u8, offset: usize) usize {
    return std.mem.countScalar(u8, text[0..@min(offset, text.len)], '\n');
}

fn lineCount(text: []const u8) usize {
    return std.mem.countScalar(u8, text, '\n') + 1;
}

/// Lines as `:s` ranges count them: a trailing newline ends the last line
/// rather than opening an empty one (`"a\nb\n"` is two lines, like vim).
fn rangeLineCount(text: []const u8) usize {
    if (text.len == 0) return 1;
    return std.mem.countScalar(u8, text, '\n') + @intFromBool(text[text.len - 1] != '\n');
}

pub const Modal = struct {
    allocator: std.mem.Allocator,
    enabled: bool = false,
    mode: Mode = .normal,
    /// Digits typed before a command (`3`, `12`). 0 means "no count given",
    /// which is not the same as 1 for `G`.
    count: usize = 0,
    /// A `d`, `c` or `y` waiting for its motion.
    operator: ?u8 = null,
    /// A `g` waiting for its second key.
    pending_g: bool = false,
    /// A `z` waiting for its second key.
    pending_z: bool = false,
    pending_object: ?bool = null,
    operator_count: usize = 1,
    pending_find: ?u8 = null,
    last_find: ?struct { kind: u8, target: u8 } = null,
    pending_replace: bool = false,
    replacement: [1]u8 = undefined,
    search_direction: ?bool = null,
    /// Where the caret was when `/` or `?` opened the search line. Matches
    /// are found from here as the pattern is typed (incremental search),
    /// Enter lands on that match and Escape returns here.
    search_origin: usize = 0,
    last_search: std.ArrayList(u8) = .empty,
    search_forward: bool = true,
    /// The unnamed register, and whether it holds whole lines.
    register: std.ArrayList(u8) = .empty,
    register_linewise: bool = false,
    /// Output of the last parsed substitution: the rewritten line span the
    /// `substitute` effect's `text` borrows, and formatted feedback such as
    /// the not-found message. Both stay valid until the next substitution
    /// is submitted; the runner consumes them before any other key runs.
    sub_text: std.ArrayList(u8) = .empty,
    sub_message: std.ArrayList(u8) = .empty,
    /// The `:` line being typed, without the colon.
    command: std.ArrayList(u8) = .empty,
    /// Scratch ranges for the current visual block, in document order.
    block_ranges: std.ArrayList(Effect.Range) = .empty,

    pub fn init(allocator: std.mem.Allocator) Modal {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Modal) void {
        self.register.deinit(self.allocator);
        self.command.deinit(self.allocator);
        self.last_search.deinit(self.allocator);
        self.sub_text.deinit(self.allocator);
        self.sub_message.deinit(self.allocator);
        self.block_ranges.deinit(self.allocator);
    }

    /// Name for the status bar. Empty when modal editing is off, so the bar
    /// shows nothing rather than a mode nobody is in.
    pub fn modeName(self: *const Modal) []const u8 {
        if (!self.enabled) return "";
        return switch (self.mode) {
            .normal => "NORMAL",
            .insert => "INSERT",
            .visual => "VISUAL",
            .visual_line => "VISUAL LINE",
            .visual_block => "VISUAL BLOCK",
            .command_line => "COMMAND",
        };
    }

    pub fn selecting(self: *const Modal) bool {
        return self.mode == .visual or self.mode == .visual_line or self.mode == .visual_block;
    }

    /// Read the clipboard only when p/P is a paste command, including visual
    /// replacement. Pending commands may consume the same letter as data.
    pub fn readsClipboard(self: *const Modal, ch: u8) bool {
        return self.enabled and (self.mode == .normal or self.selecting()) and (ch == 'p' or ch == 'P') and
            !self.pending_replace and self.pending_find == null and self.pending_object == null and !self.pending_g;
    }

    /// Escape: back to normal mode, dropping any pending state. From insert
    /// mode the cursor steps left, the way vim leaves it.
    pub fn escape(self: *Modal, view: View) Effect {
        const was_searching = self.mode == .command_line and self.search_direction != null;
        const was_insert = self.mode == .insert;
        const was_visual = self.selecting();
        self.mode = .normal;
        self.count = 0;
        self.operator = null;
        self.pending_g = false;
        self.pending_z = false;
        self.pending_object = null;
        self.operator_count = 1;
        self.pending_find = null;
        self.pending_replace = false;
        self.search_direction = null;
        self.command.clearRetainingCapacity();
        // Abandoning a search returns to where it started.
        if (was_searching) return .{ .move = @min(self.search_origin, view.text.len) };
        if (was_visual) return .select_clear;
        if (was_insert and view.cursor > lineStart(view.text, view.cursor)) {
            return .{ .move = view.cursor - 1 };
        }
        return .none;
    }

    /// One key. In insert mode everything passes through to the document; in
    /// normal mode nothing does.
    pub fn key(self: *Modal, view: View, ch: u8) !Effect {
        if (!self.enabled) return .passthrough;
        return switch (self.mode) {
            .insert => .passthrough,
            .command_line => try self.commandKey(ch),
            .normal, .visual, .visual_line, .visual_block => try self.normalKey(view, ch),
        };
    }

    fn commandKey(self: *Modal, ch: u8) !Effect {
        try self.command.append(self.allocator, ch);
        return .none;
    }

    /// Backspace in the command line; true when it consumed the key.
    pub fn commandBackspace(self: *Modal) bool {
        if (self.mode != .command_line) return false;
        if (self.command.items.len == 0) {
            self.mode = .normal;
            self.search_direction = null;
            return true;
        }
        _ = self.command.pop();
        return true;
    }

    /// Enter in the command line runs it.
    pub fn commandSubmit(self: *Modal) Effect {
        if (self.mode != .command_line) return .passthrough;
        const line = std.mem.trim(u8, self.command.items, " \t");
        const effect: Effect = if (std.mem.eql(u8, line, "w") or std.mem.eql(u8, line, "w!") or std.mem.eql(u8, line, "write"))
            .save
        else if (std.mem.eql(u8, line, "q"))
            .quit
        else if (std.mem.eql(u8, line, "q!"))
            .quit_discard
        else if (std.mem.eql(u8, line, "wq") or std.mem.eql(u8, line, "x") or std.mem.eql(u8, line, "wq!") or std.mem.eql(u8, line, "x!"))
            .save_and_quit
        else
            .unknown_command;
        return self.finishCommand(effect);
    }

    /// Leaves command-line mode with `effect`, the way every `:` line ends.
    fn finishCommand(self: *Modal, effect: Effect) Effect {
        self.command.clearRetainingCapacity();
        self.mode = .normal;
        return effect;
    }

    pub fn submit(self: *Modal, view: View) !Effect {
        if (self.search_direction) |direction| {
            self.search_direction = null;
            self.mode = .normal;
            self.search_forward = direction;
            if (self.command.items.len != 0) {
                self.last_search.clearRetainingCapacity();
                try self.last_search.appendSlice(self.allocator, self.command.items);
            }
            self.command.clearRetainingCapacity();
            // From the origin, so Enter keeps the match incremental search
            // already showed instead of stepping past it.
            return self.search(.{ .text = view.text, .cursor = @min(self.search_origin, view.text.len) }, direction);
        }
        if (try self.substituteEffect(view)) |effect| return self.finishCommand(effect);
        return self.commandSubmit();
    }

    /// One `sep`-terminated section of a substitution command, unfolding
    /// `\<sep>` into a literal separator. Returns the offset one past the
    /// terminator, or null when the section never terminates.
    fn scanSection(
        line: []const u8,
        from: usize,
        sep: u8,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
    ) !?usize {
        var at = from;
        while (at < line.len) {
            if (line[at] == sep) return at + 1;
            if (line[at] == '\\' and at + 1 < line.len and line[at + 1] == sep) {
                try out.append(allocator, sep);
                at += 2;
                continue;
            }
            try out.append(allocator, line[at]);
            at += 1;
        }
        return null;
    }

    /// One side of a `,` line range: `.` (cursor line), `$` (last line) or a
    /// 1-based number. Null when there is nothing address-like here.
    fn parseAddress(text: []const u8, at: *usize, cursor_line: usize, last_line: usize) ?usize {
        if (at.* >= text.len) return null;
        switch (text[at.*]) {
            '.' => {
                at.* += 1;
                return cursor_line;
            },
            '$' => {
                at.* += 1;
                return last_line;
            },
            '0'...'9' => {
                var value: usize = 0;
                while (at.* < text.len and text[at.*] >= '0' and text[at.*] <= '9') : (at.* += 1) {
                    value = @min(value * 10 + (text[at.*] - '0'), 100000);
                }
                return if (value == 0) 0 else value - 1;
            },
            else => return null,
        }
    }

    /// `a` or `a,b`, with vim's defaults: no range means the cursor line,
    /// a missing second address means the first, and a backwards range is
    /// swapped. Null for anything else (a malformed range).
    fn parseLineRange(text: []const u8, cursor_line: usize, last_line: usize) ?struct { first: usize, last: usize } {
        var at: usize = 0;
        const first = (parseAddress(text, &at, cursor_line, last_line)) orelse cursor_line;
        var last = first;
        if (at < text.len) {
            if (text[at] != ',') return null;
            at += 1;
            last = (parseAddress(text, &at, cursor_line, last_line)) orelse cursor_line;
        }
        if (at != text.len) return null;
        if (first > last) return .{ .first = last, .last = first };
        return .{ .first = first, .last = last };
    }

    /// Parses `:[range]s[ubstitute]/pat/rep/[flags]` from the submitted
    /// command line and computes the edit. The pattern matches literally,
    /// with the same matcher and the same last-pattern storage the `/` and
    /// `?` search use — an empty pattern reuses the last search pattern.
    /// Returns null when the line is not a substitution command at all, so
    /// the plain command words still run.
    fn substituteEffect(self: *Modal, view: View) !?Effect {
        const line = std.mem.trim(u8, self.command.items, " \t");
        const text = view.text;
        const cursor_line = lineIndexOf(text, view.cursor);
        const last_line = rangeLineCount(text) - 1;

        // The range prefix is the leading run of address characters (or `%`
        // for the whole buffer, or `'<,'>` for the visual selection); the
        // command word starts at the first alphabetic byte after it.
        var at: usize = 0;
        var first: usize = cursor_line;
        var last: usize = cursor_line;
        if (std.mem.startsWith(u8, line, "%")) {
            at = 1;
            first = 0;
            last = last_line;
        } else blk: {
            if (std.mem.startsWith(u8, line, "'<,'>")) {
                at = 5;
                const anchor = view.anchor orelse
                    return .{ .command_failed = "'< without a visual selection" };
                first = @min(lineIndexOf(text, anchor), cursor_line);
                last = @max(lineIndexOf(text, anchor), cursor_line);
                break :blk;
            }
            while (at < line.len and std.mem.indexOfScalar(u8, "0123456789.$,", line[at]) != null) at += 1;
            if (at > 0) {
                const resolved = parseLineRange(line[0..at], cursor_line, last_line) orelse
                    return .{ .command_failed = "invalid range" };
                first = resolved.first;
                last = resolved.last;
            }
        }
        // Ranges past the end of the buffer clamp, as in vim.
        first = @min(first, last_line);
        last = @min(last, last_line);

        // The command word is `s` or any prefix of "substitute".
        var word_end = at;
        while (word_end < line.len and std.ascii.isAlphabetic(line[word_end])) word_end += 1;
        const word = line[at..word_end];
        if (word.len == 0 or word[0] != 's' or !std.mem.startsWith(u8, "substitute", word)) return null;
        if (word_end >= line.len) return .{ .command_failed = "unterminated substitution" };

        const sep = line[word_end];
        var pattern_buf: std.ArrayList(u8) = .empty;
        defer pattern_buf.deinit(self.allocator);
        var replacement: std.ArrayList(u8) = .empty;
        defer replacement.deinit(self.allocator);

        const after_pattern = (try scanSection(line, word_end + 1, sep, &pattern_buf, self.allocator)) orelse
            return .{ .command_failed = "unterminated pattern" };
        // A line ending at the pattern's separator terminates an empty
        // replacement (`:s/a/` deletes); anything longer must carry the
        // second separator too (`:s/a/b` is unterminated, not a deletion).
        const after_replacement = if (after_pattern >= line.len)
            after_pattern
        else
            ((try scanSection(line, after_pattern, sep, &replacement, self.allocator)) orelse
                return .{ .command_failed = "unterminated replacement" });
        for (line[after_replacement..]) |flag| {
            if (flag != 'g') return .{ .command_failed = "unsupported substitution flag" };
        }
        const global = after_replacement < line.len;

        // An empty pattern reuses the last `/` or `?` search, as in vim.
        const pattern: []const u8 = if (pattern_buf.items.len != 0)
            pattern_buf.items
        else if (self.last_search.items.len != 0)
            self.last_search.items
        else
            return .{ .command_failed = "no previous pattern" };

        // Rewrite the affected lines into `sub_text`. Each line is scanned
        // with the same literal matcher the `/` search uses, and matches
        // never see the replacements, so `s/a/aa/g` cannot loop.
        const span_start = startOfLine(text, first);
        const span_end = lineEnd(text, startOfLine(text, last));
        self.sub_text.clearRetainingCapacity();
        var count: usize = 0;
        var changed_lines: usize = 0;
        var last_changed_at: usize = 0; // last changed line's start inside sub_text
        var index = first;
        while (true) {
            const contents = text[startOfLine(text, index)..lineEnd(text, startOfLine(text, index))];
            const out_start = self.sub_text.items.len;
            var scan: usize = 0;
            var found_here: usize = 0;
            while (std.mem.indexOfPos(u8, contents, scan, pattern)) |found| {
                try self.sub_text.appendSlice(self.allocator, contents[scan..found]);
                try self.sub_text.appendSlice(self.allocator, replacement.items);
                count += 1;
                found_here += 1;
                scan = found + pattern.len;
                if (!global) break;
            }
            try self.sub_text.appendSlice(self.allocator, contents[scan..]);
            if (found_here != 0) {
                changed_lines += 1;
                last_changed_at = out_start;
            }
            if (index == last) break;
            try self.sub_text.append(self.allocator, '\n');
            index += 1;
        }
        if (count == 0) {
            self.sub_message.clearRetainingCapacity();
            try self.sub_message.appendSlice(self.allocator, "E486: Pattern not found: ");
            try self.sub_message.appendSlice(self.allocator, pattern);
            return .{ .command_failed = self.sub_message.items };
        }
        return .{
            .substitute = .{
                .range = .{ .start = span_start, .end = span_end },
                .text = self.sub_text.items,
                // Vim leaves the cursor on the last line a substitution touched.
                .cursor = span_start + last_changed_at,
                .count = count,
                .lines = changed_lines,
                .global = global,
            },
        };
    }

    fn search(self: *Modal, view: View, direction: bool) Effect {
        const pattern = self.last_search.items;
        if (pattern.len == 0 or view.text.len == 0) return .none;
        const cursor = @min(view.cursor, view.text.len);
        const target = if (direction)
            std.mem.indexOfPos(u8, view.text, @min(cursor + 1, view.text.len), pattern) orelse std.mem.indexOf(u8, view.text, pattern)
        else
            std.mem.lastIndexOf(u8, view.text[0..cursor], pattern) orelse std.mem.lastIndexOf(u8, view.text, pattern);
        return if (target) |at| .{ .move = at } else .none;
    }

    /// Whether the command line is a `/` or `?` search.
    pub fn searching(self: *const Modal) bool {
        return self.mode == .command_line and self.search_direction != null;
    }

    /// Incremental search: the match nearest the search origin, in the
    /// search's direction and wrapping, for the pattern typed so far. Null
    /// when nothing is typed or nothing matches (the caret then rests at
    /// the origin).
    pub fn incrementalTarget(self: *const Modal, text: []const u8) ?usize {
        const ahead = self.search_direction orelse return null;
        const pattern = self.command.items;
        if (self.mode != .command_line or pattern.len == 0 or text.len == 0) return null;
        const origin = @min(self.search_origin, text.len);
        return if (ahead)
            std.mem.indexOfPos(u8, text, @min(origin + 1, text.len), pattern) orelse std.mem.indexOf(u8, text, pattern)
        else
            std.mem.lastIndexOf(u8, text[0..origin], pattern) orelse std.mem.lastIndexOf(u8, text, pattern);
    }

    /// The `:` line as typed, for the status bar.
    pub fn commandText(self: *const Modal) []const u8 {
        return self.command.items;
    }

    /// Compute the half-open byte ranges represented by a visual block.
    /// Empty lines are omitted; every returned range excludes its newline.
    pub fn blockRanges(self: *Modal, view: View) []const Effect.Range {
        self.block_ranges.clearRetainingCapacity();
        const anchor = view.block_anchor orelse return self.block_ranges.items;
        const text = view.text;
        const cursor = @min(view.cursor, text.len);
        const cursor_line = lineIndexOf(text, cursor);
        const cursor_column = cursor - lineStart(text, cursor);
        const last_line = lineCount(text) - 1;
        const anchor_line = @min(anchor.line, last_line);
        const first_line = @min(anchor_line, cursor_line);
        const final_line = @max(anchor_line, cursor_line);
        const left_column = @min(anchor.column, cursor_column);
        const right_column = @max(anchor.column, cursor_column);

        var line = first_line;
        while (line <= final_line) : (line += 1) {
            const start = startOfLine(text, line);
            const end = lineEnd(text, start);
            const length = end - start;
            const range_start = start + @min(left_column, length);
            const range_end = start + @min(right_column +| 1, length);
            if (range_end > range_start) {
                self.block_ranges.append(self.allocator, .{ .start = range_start, .end = range_end }) catch unreachable;
            }
        }
        return self.block_ranges.items;
    }

    /// The selected byte range, for the view. It must be the SAME range the
    /// operators below consume: highlighting one span and deleting another
    /// tells the user a lie about what the next key will do.
    pub fn highlightRange(self: *const Modal, view: View) ?Effect.Range {
        if (!self.selecting() or self.mode == .visual_block) return null;
        return selectionSpan(view, self.mode == .visual_line);
    }

    fn takeCount(self: *Modal, default: usize) usize {
        const value = @min(100000, (if (self.count == 0) default else self.count) *| self.operator_count);
        self.count = 0;
        self.operator_count = 1;
        return value;
    }

    fn normalKey(self: *Modal, view: View, ch: u8) !Effect {
        const text = view.text;
        const cursor = @min(view.cursor, text.len);

        if (self.pending_replace) {
            self.pending_replace = false;
            if (ch >= 128 or cursor >= lineEnd(text, cursor)) return .none;
            self.replacement[0] = ch;
            return .{ .replace = .{ .range = .{ .start = cursor, .end = forward(text, cursor, 1) }, .text = &self.replacement } };
        }
        if (self.pending_find) |kind| {
            self.pending_find = null;
            self.last_find = .{ .kind = kind, .target = ch };
            return self.findCharacter(view, kind, ch);
        }

        if (self.pending_object) |around| {
            self.pending_object = null;
            const op = self.operator orelse return .none;
            self.operator = null;
            const amount = self.takeCount(1);
            const range = textObject(text, cursor, ch, around, amount) orelse return .none;
            return self.rangeOperator(view, op, range, false);
        }
        if (self.operator != null and (ch == 'i' or ch == 'a')) {
            self.pending_object = ch == 'a';
            return .none;
        }

        if (self.pending_g) {
            self.pending_g = false;
            if (ch == 'g') {
                const target = startOfLine(text, self.takeCount(1) - 1);
                return self.applyMotion(view, target, true);
            }
            if (ch == 'd' and self.operator == null) {
                self.count = 0;
                return .goto_definition;
            }
            return .none;
        }
        if (self.pending_z) {
            self.pending_z = false;
            if (ch == 'z' and self.operator == null) {
                self.count = 0;
                return .scroll_center;
            }
            return .none;
        }
        // A leading zero is the "start of line" motion; later zeros are digits.
        if (ch >= '1' and ch <= '9' or (ch == '0' and self.count != 0)) {
            self.count = @min(100000, self.count *| 10 +| (ch - '0'));
            return .none;
        }

        switch (ch) {
            'f', 'F', 't', 'T' => {
                self.pending_find = ch;
                return .none;
            },
            ';', ',' => {
                const previous = self.last_find orelse return .none;
                const kind = if (ch == ';') previous.kind else switch (previous.kind) {
                    'f' => @as(u8, 'F'),
                    'F' => @as(u8, 'f'),
                    't' => @as(u8, 'T'),
                    else => @as(u8, 't'),
                };
                return self.findCharacter(view, kind, previous.target);
            },
            'r' => {
                self.pending_replace = true;
                return .none;
            },
            '/', '?' => {
                self.mode = .command_line;
                self.search_direction = ch == '/';
                self.search_origin = cursor;
                self.command.clearRetainingCapacity();
                return .none;
            },
            'n', 'N' => return self.search(view, if (ch == 'n') self.search_forward else !self.search_forward),
            '*', '#' => {
                const range = textObject(text, cursor, 'w', false, 1) orelse return .none;
                self.last_search.clearRetainingCapacity();
                try self.last_search.appendSlice(self.allocator, text[range.start..range.end]);
                self.search_forward = ch == '*';
                return self.search(view, self.search_forward);
            },
            'J' => {
                const end = lineEnd(text, cursor);
                if (end >= text.len) return .none;
                var next = end + 1;
                while (next < text.len and (text[next] == ' ' or text[next] == '\t')) next += 1;
                return .{ .replace = .{ .range = .{ .start = end, .end = next }, .text = " " } };
            },
            '%' => {
                var at = cursor;
                while (at < lineEnd(text, cursor) and std.mem.indexOfScalar(u8, "()[]{}", text[at]) == null) at += 1;
                if (at >= text.len) return .none;
                const pair_index = std.mem.indexOfScalar(u8, "()[]{}", text[at]) orelse return .none;
                const opening = pair_index % 2 == 0;
                const partner = "()[]{}"[if (opening) pair_index + 1 else pair_index - 1];
                const original = text[at];
                var depth: usize = 0;
                while (true) {
                    if (opening) {
                        if (at + 1 >= text.len) break;
                        at += 1;
                    } else {
                        if (at == 0) break;
                        at -= 1;
                    }
                    if (text[at] == original) depth += 1;
                    if (text[at] == partner) {
                        if (depth == 0) return self.applyMotion(view, if (self.operator != null and opening) at + 1 else at, false);
                        depth -= 1;
                    }
                }
                return .none;
            },
            'g' => {
                self.pending_g = true;
                return .none;
            },
            'z' => {
                self.pending_z = true;
                return .none;
            },
            'h' => return self.applyMotion(view, backward(text, cursor, self.takeCount(1)), false),
            'l' => return self.applyMotion(view, forward(text, cursor, self.takeCount(1)), false),
            'j' => return self.verticalMotion(view, @intCast(self.takeCount(1))),
            'k' => return self.verticalMotion(view, -@as(isize, @intCast(self.takeCount(1)))),
            '0' => return self.applyMotion(view, lineStart(text, cursor), false),
            '^' => return self.applyMotion(view, firstNonBlank(text, cursor), false),
            '$' => return self.applyMotion(view, lineEnd(text, cursor), false),
            'G' => {
                const line = if (self.count == 0) lineCount(text) - 1 else self.takeCount(1) - 1;
                self.count = 0;
                return self.applyMotion(view, startOfLine(text, line), true);
            },
            'w' => {
                var target = cursor;
                var steps = self.takeCount(1);
                while (steps > 0) : (steps -= 1) target = nextWordStart(text, target);
                return self.applyMotion(view, target, false);
            },
            'b' => {
                var target = cursor;
                var steps = self.takeCount(1);
                while (steps > 0) : (steps -= 1) target = prevWordStart(text, target);
                return self.applyMotion(view, target, false);
            },
            'e' => {
                var target = cursor;
                var steps = self.takeCount(1);
                while (steps > 0) : (steps -= 1) target = wordEnd(text, target);
                return self.applyMotion(view, target, false);
            },
            0x16 => {
                if (self.mode == .visual_block) {
                    self.mode = .normal;
                    return .select_clear;
                }
                const already = self.selecting();
                self.mode = .visual_block;
                // A runner-provided block anchor survives mode switches.
                return if (already) .none else .select_anchor;
            },
            'v', 'V' => {
                const wanted: Mode = if (ch == 'v') .visual else .visual_line;
                if (self.mode == wanted) {
                    // Pressing the same key again leaves visual mode.
                    self.mode = .normal;
                    return .select_clear;
                }
                const already = self.selecting();
                self.mode = wanted;
                // Switching between charwise and linewise keeps the anchor.
                return if (already) .none else .select_anchor;
            },
            'd', 'c', 'y', '<', '>' => {
                if (self.mode == .visual_block) return try self.blockOperator(view, ch);
                if (ch == '<' or ch == '>') {
                    if (self.selecting()) {
                        const range = selectionSpan(view, true) orelse {
                            self.mode = .normal;
                            return .select_clear;
                        };
                        self.mode = .normal;
                        return .{ .indent = .{ .range = range, .direction = if (ch == '>') 1 else -1 } };
                    }
                    if (self.operator) |pending_indent| {
                        self.operator = null;
                        if (pending_indent != ch) return .none;
                        return self.indentOperator(view, if (ch == '>') 1 else -1, self.takeCount(1));
                    }
                    self.operator = ch;
                    self.operator_count = self.takeCount(1);
                    return .none;
                }
                if (self.selecting()) {
                    const linewise = self.mode == .visual_line;
                    const range = selectionSpan(view, linewise) orelse {
                        self.mode = .normal;
                        return .select_clear;
                    };
                    self.mode = .normal;
                    return try self.rangeOperator(view, ch, range, linewise);
                }
                if (self.operator) |pending| {
                    // Doubled operator: whole lines (dd, cc, yy).
                    self.operator = null;
                    if (pending != ch) return .none;
                    return try self.lineOperator(view, ch, self.takeCount(1));
                }
                self.operator = ch;
                self.operator_count = self.takeCount(1);
                return .none;
            },
            'D' => return try self.rangeOperator(view, 'd', .{ .start = cursor, .end = lineEnd(text, cursor) }, false),
            'C' => return try self.rangeOperator(view, 'c', .{ .start = cursor, .end = lineEnd(text, cursor) }, false),
            's' => return try self.rangeOperator(view, 'c', .{ .start = cursor, .end = forward(text, cursor, self.takeCount(1)) }, false),
            'S' => return try self.lineOperator(view, 'c', self.takeCount(1)),
            'X' => return try self.rangeOperator(view, 'd', .{ .start = backward(text, cursor, self.takeCount(1)), .end = cursor }, false),
            'Y' => return try self.lineOperator(view, 'y', self.takeCount(1)),
            'x' => {
                if (self.mode == .visual_block) return try self.blockOperator(view, 'x');
                if (self.selecting()) {
                    const linewise = self.mode == .visual_line;
                    const range = selectionSpan(view, linewise) orelse {
                        self.mode = .normal;
                        return .select_clear;
                    };
                    self.mode = .normal;
                    return try self.rangeOperator(view, 'd', range, linewise);
                }
                const end = @min(forward(text, cursor, self.takeCount(1)), lineEnd(text, cursor));
                if (end <= cursor) return .none;
                return try self.rangeOperator(view, 'd', .{ .start = cursor, .end = end }, false);
            },
            'i' => {
                self.mode = .insert;
                return .none;
            },
            'a' => {
                self.mode = .insert;
                return .{ .move = forward(text, cursor, 1) };
            },
            'I' => {
                self.mode = .insert;
                return .{ .move = firstNonBlank(text, cursor) };
            },
            'A' => {
                self.mode = .insert;
                return .{ .move = lineEnd(text, cursor) };
            },
            'o' => {
                self.mode = .insert;
                return .{ .open = .{ .at = lineEnd(text, cursor), .text = "\n" } };
            },
            'O' => {
                self.mode = .insert;
                return .{ .open = .{ .at = lineStart(text, cursor), .text = "\n" } };
            },
            'p', 'P' => {
                const paste = view.clipboard_text orelse self.register.items;
                if (paste.len == 0) return .none;
                if (self.selecting()) {
                    _ = self.takeCount(1);
                    if (self.mode == .visual_block) {
                        const ranges = self.blockRanges(view);
                        self.mode = .normal;
                        if (ranges.len == 0) return .select_clear;
                        return .{ .block_operator = .{ .ranges = ranges, .operator = 'p', .text = paste } };
                    }
                    const range = selectionSpan(view, self.mode == .visual_line);
                    self.mode = .normal;
                    return if (range) |selected|
                        .{ .replace = .{ .range = selected, .text = paste } }
                    else
                        .select_clear;
                }
                const linewise = if (std.mem.eql(u8, paste, self.register.items))
                    self.register_linewise
                else
                    std.mem.endsWith(u8, paste, "\n");
                const at = if (linewise)
                    (if (ch == 'p') @min(lineEnd(text, cursor) + 1, text.len) else lineStart(text, cursor))
                else
                    (if (ch == 'p') forward(text, cursor, 1) else cursor);
                return .{ .insert = .{ .at = at, .text = paste } };
            },
            'u' => return .undo,
            ':' => {
                self.mode = .command_line;
                self.command.clearRetainingCapacity();
                return .none;
            },
            else => {
                self.operator = null;
                self.count = 0;
                self.operator_count = 1;
                return .none;
            },
        }
    }

    /// Applies a motion, or completes a pending operator over the span from
    /// the cursor to the motion target.
    fn applyMotion(self: *Modal, view: View, target: usize, linewise_motion: bool) !Effect {
        const cursor = @min(view.cursor, view.text.len);
        const operator = self.operator orelse return .{ .move = target };
        self.operator = null;
        const start = @min(cursor, target);
        const end = @max(cursor, target);
        if (linewise_motion) {
            // gg/G with an operator take whole lines, inclusive of both ends.
            const first = lineStart(view.text, start);
            const last = @min(lineEnd(view.text, end) + 1, view.text.len);
            return try self.rangeOperator(view, operator, .{ .start = first, .end = last }, true);
        }
        return try self.rangeOperator(view, operator, .{ .start = start, .end = end }, false);
    }

    fn findCharacter(self: *Modal, view: View, kind: u8, target: u8) !Effect {
        var at = @min(view.cursor, view.text.len);
        const positive = kind == 'f' or kind == 't';
        var steps = self.takeCount(1);
        while (steps > 0) : (steps -= 1) {
            if (positive) {
                at = std.mem.indexOfScalarPos(u8, view.text[0..lineEnd(view.text, at)], @min(at + 1, view.text.len), target) orelse {
                    self.operator = null;
                    return .none;
                };
            } else {
                const start = lineStart(view.text, at);
                const found = std.mem.lastIndexOfScalar(u8, view.text[start..at], target) orelse {
                    self.operator = null;
                    return .none;
                };
                at = start + found;
            }
        }
        if (kind == 't') at = backward(view.text, at, 1);
        if (kind == 'T') at = forward(view.text, at, 1);
        if (self.operator != null and positive) at = forward(view.text, at, 1);
        return self.applyMotion(view, at, false);
    }

    fn verticalMotion(self: *Modal, view: View, delta: isize) !Effect {
        const text = view.text;
        const cursor = @min(view.cursor, text.len);
        const current = lineIndexOf(text, cursor);
        const column = cursor - lineStart(text, cursor);
        const total = lineCount(text);
        var target_line: usize = current;
        if (delta < 0) {
            const step: usize = @intCast(-delta);
            target_line = if (current > step) current - step else 0;
        } else {
            target_line = @min(current + @as(usize, @intCast(delta)), total - 1);
        }
        if (self.operator != null) {
            // dj/dk take whole lines, the way vim does.
            const from = @min(current, target_line);
            const to = @max(current, target_line);
            const operator = self.operator.?;
            self.operator = null;
            const start = startOfLine(text, from);
            const end = @min(lineEnd(text, startOfLine(text, to)) + 1, text.len);
            return try self.rangeOperator(view, operator, .{ .start = start, .end = end }, true);
        }
        const start = startOfLine(text, target_line);
        const target = @min(start + column, lineEnd(text, start));
        return .{ .move = target };
    }

    fn lineOperator(self: *Modal, view: View, operator: u8, lines: usize) !Effect {
        const text = view.text;
        const cursor = @min(view.cursor, text.len);
        const start = lineStart(text, cursor);
        var end = start;
        var remaining = lines;
        while (remaining > 0) : (remaining -= 1) {
            end = @min(lineEnd(text, end) + 1, text.len);
            if (end >= text.len) break;
        }
        return try self.rangeOperator(view, operator, .{ .start = start, .end = end }, true);
    }

    fn indentOperator(self: *Modal, view: View, direction: i8, lines: usize) Effect {
        const cursor = @min(view.cursor, view.text.len);
        const start = lineStart(view.text, cursor);
        var end = start;
        var remaining = lines;
        while (remaining > 0) : (remaining -= 1) {
            end = @min(lineEnd(view.text, end) + 1, view.text.len);
            if (end >= view.text.len) break;
        }
        self.mode = .normal;
        return .{ .indent = .{ .range = .{ .start = start, .end = end }, .direction = direction } };
    }

    /// Fill the unnamed register and produce a multi-range visual-block
    /// operator effect. The returned ranges borrow `block_ranges`.
    pub fn blockOperator(self: *Modal, view: View, operator: u8) !Effect {
        const ranges = self.blockRanges(view);
        if (ranges.len == 0) {
            self.mode = .normal;
            return .select_clear;
        }
        self.register.clearRetainingCapacity();
        for (ranges, 0..) |range, index| {
            if (index != 0) try self.register.append(self.allocator, '\n');
            try self.register.appendSlice(self.allocator, view.text[range.start..range.end]);
        }
        self.register_linewise = false;
        self.mode = if (operator == 'c') .insert else .normal;
        return .{ .block_operator = .{ .ranges = ranges, .operator = operator, .text = self.register.items } };
    }

    /// Fills the register and produces the operator's effect.
    fn rangeOperator(
        self: *Modal,
        view: View,
        operator: u8,
        range: Effect.Range,
        linewise: bool,
    ) !Effect {
        const clamped: Effect.Range = .{
            .start = @min(range.start, view.text.len),
            .end = @min(range.end, view.text.len),
        };
        if (clamped.end <= clamped.start) {
            if (operator == 'c') self.mode = .insert;
            return .none;
        }
        self.register.clearRetainingCapacity();
        try self.register.appendSlice(self.allocator, view.text[clamped.start..clamped.end]);
        self.register_linewise = linewise;
        return switch (operator) {
            'd' => .{ .delete = clamped },
            'y' => .{ .yank = .{ .range = clamped, .text = self.register.items } },
            'c' => blk: {
                self.mode = .insert;
                // `cc` keeps the line itself: vim leaves you on an empty line
                // rather than joining with the next one.
                if (linewise and clamped.end > clamped.start and
                    view.text[clamped.end - 1] == '\n')
                {
                    break :blk .{ .change = .{ .start = clamped.start, .end = clamped.end - 1 } };
                }
                break :blk .{ .change = clamped };
            },
            else => .none,
        };
    }
};

/// Visual selection as a byte range: inclusive of the character under the
/// cursor, because that is what vim shows selected and what its operators
/// consume. Linewise selections round out to whole lines.
fn selectionSpan(view: View, linewise: bool) ?Effect.Range {
    const anchor = view.anchor orelse return null;
    const text = view.text;
    const a = @min(anchor, text.len);
    const b = @min(view.cursor, text.len);
    var start = @min(a, b);
    var end = @max(a, b);
    if (linewise) {
        start = lineStart(text, start);
        end = @min(lineEnd(text, end) + 1, text.len);
    } else {
        // One codepoint past the far end, so the character the cursor sits on
        // is included; `forward` stops at the line end, so a selection ending
        // on the last character of a line does not swallow the newline.
        const extended = forward(text, end, 1);
        end = if (extended > end) extended else @min(end + 1, text.len);
    }
    if (end <= start) return null;
    return .{ .start = start, .end = end };
}

/// Cursor movement within the line, in bytes, stopping at the line's edges.
fn forward(text: []const u8, offset: usize, count: usize) usize {
    const end = lineEnd(text, offset);
    var at = offset;
    var steps = count;
    while (steps > 0 and at < end) : (steps -= 1) {
        at += 1;
        while (at < end and (text[at] & 0xC0) == 0x80) at += 1;
    }
    return at;
}

fn backward(text: []const u8, offset: usize, count: usize) usize {
    const start = lineStart(text, offset);
    var at = offset;
    var steps = count;
    while (steps > 0 and at > start) : (steps -= 1) {
        at -= 1;
        while (at > start and (text[at] & 0xC0) == 0x80) at -= 1;
    }
    return at;
}

const testing = std.testing;

fn press(modal: *Modal, text: []const u8, cursor: usize, keys: []const u8) !Effect {
    var last: Effect = .none;
    var at = cursor;
    for (keys) |ch| {
        last = try modal.key(.{ .text = text, .cursor = at }, ch);
        switch (last) {
            .move => |target| at = target,
            .yank => |yank| at = yank.range.start,
            else => {},
        }
    }
    return last;
}

test "modal editing is inert until it is enabled" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    try testing.expectEqual(Effect.passthrough, try modal.key(.{ .text = "abc", .cursor = 0 }, 'i'));
    try testing.expectEqualStrings("", modal.modeName());
}

test "hjkl move by character and line, clamped at the edges" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "hello\nworld\n";

    try testing.expectEqual(@as(usize, 1), (try press(&modal, text, 0, "l")).move);
    try testing.expectEqual(@as(usize, 3), (try press(&modal, text, 0, "lll")).move);
    // Clamped to the end of the line, never onto the newline.
    try testing.expectEqual(@as(usize, 5), (try press(&modal, text, 0, "llllllll")).move);
    try testing.expectEqual(@as(usize, 0), (try press(&modal, text, 3, "hhh")).move);
    // j keeps the column; k comes back.
    try testing.expectEqual(@as(usize, 8), (try press(&modal, text, 2, "j")).move);
    try testing.expectEqual(@as(usize, 2), (try press(&modal, text, 8, "k")).move);
    // Past the last line is a clamp, not a wrap.
    try testing.expectEqual(@as(usize, 12), (try press(&modal, text, 8, "j")).move);
}

test "counts multiply motions, and 0 is a motion only when it leads" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "alpha beta gamma delta\n";

    try testing.expectEqual(@as(usize, 3), (try press(&modal, text, 0, "3l")).move);
    try testing.expectEqual(@as(usize, 11), (try press(&modal, text, 0, "2w")).move);
    // "10l" is ten, not one then zero-as-motion.
    try testing.expectEqual(@as(usize, 10), (try press(&modal, text, 0, "10l")).move);
    // A leading 0 is the start-of-line motion.
    try testing.expectEqual(@as(usize, 0), (try press(&modal, text, 7, "0")).move);
}

test "word motions cross runs and lines the way vim does" {
    const text = "foo bar(baz)\nqux\n";
    try testing.expectEqual(@as(usize, 4), nextWordStart(text, 0)); // foo -> bar
    try testing.expectEqual(@as(usize, 7), nextWordStart(text, 4)); // bar -> (
    try testing.expectEqual(@as(usize, 8), nextWordStart(text, 7)); // ( -> baz
    try testing.expectEqual(@as(usize, 13), nextWordStart(text, 11)); // ) -> next line
    try testing.expectEqual(@as(usize, 0), prevWordStart(text, 4));
    try testing.expectEqual(@as(usize, 3), wordEnd(text, 0)); // end of foo
    // At the very end, motions stop rather than run off.
    try testing.expectEqual(text.len, nextWordStart(text, text.len));
    try testing.expectEqual(@as(usize, 0), prevWordStart(text, 0));
}

test "dw deletes a word, dd a line, and both fill the register" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "alpha beta\ngamma\n";

    const dw = try press(&modal, text, 0, "dw");
    try testing.expectEqual(@as(usize, 0), dw.delete.start);
    try testing.expectEqual(@as(usize, 6), dw.delete.end);
    try testing.expectEqualStrings("alpha ", modal.register.items);
    try testing.expect(!modal.register_linewise);

    const dd = try press(&modal, text, 2, "dd");
    try testing.expectEqual(@as(usize, 0), dd.delete.start);
    try testing.expectEqual(@as(usize, 11), dd.delete.end);
    try testing.expectEqualStrings("alpha beta\n", modal.register.items);
    try testing.expect(modal.register_linewise);

    // A count applies to the doubled form too.
    const two = try press(&modal, text, 0, "2dd");
    try testing.expectEqual(@as(usize, 17), two.delete.end);
}

test "d$ and x delete to the line end and one character" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "hello world\nnext\n";

    const to_end = try press(&modal, text, 5, "d$");
    try testing.expectEqual(@as(usize, 5), to_end.delete.start);
    try testing.expectEqual(@as(usize, 11), to_end.delete.end);

    const one = try press(&modal, text, 0, "x");
    try testing.expectEqual(@as(usize, 1), one.delete.end);
    // x never eats the newline, so a line cannot silently join the next.
    const at_end = try press(&modal, text, 11, "x");
    try testing.expectEqual(Effect.none, at_end);
}

test "c enters insert mode and cc keeps the line" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "alpha beta\ngamma\n";

    const cw = try press(&modal, text, 0, "cw");
    try testing.expectEqual(Mode.insert, modal.mode);
    try testing.expectEqual(@as(usize, 6), cw.change.end);

    modal.mode = .normal;
    const cc = try press(&modal, text, 2, "cc");
    try testing.expectEqual(Mode.insert, modal.mode);
    // The newline survives: vim leaves an empty line, it does not join.
    try testing.expectEqual(@as(usize, 10), cc.change.end);
}

test "yank fills the register without changing the document, then p pastes" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "alpha\nbeta\n";

    const yy = try press(&modal, text, 0, "yy");
    try testing.expectEqual(@as(usize, 0), yy.yank.range.start); // cursor only
    try testing.expectEqualStrings("alpha\n", modal.register.items);

    // Linewise paste goes after the current line.
    const p = try press(&modal, text, 2, "p");
    try testing.expectEqual(@as(usize, 6), p.insert.at);
    try testing.expectEqualStrings("alpha\n", p.insert.text);
    // P goes before it.
    const before = try press(&modal, text, 2, "P");
    try testing.expectEqual(@as(usize, 0), before.insert.at);
    // An empty register pastes nothing rather than an empty edit.
    modal.register.clearRetainingCapacity();
    try testing.expectEqual(Effect.none, try press(&modal, text, 0, "p"));
}

test "clipboard paste overrides stale registers and preserves linewise yanks" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "alpha\nlast";
    _ = try press(&modal, text, 0, "yy");
    const character = try modal.key(.{ .text = text, .cursor = 1, .clipboard_text = "λ" }, 'p');
    try testing.expectEqual(@as(usize, 2), character.insert.at);
    try testing.expectEqualStrings("λ", character.insert.text);
    const line = try modal.key(.{ .text = text, .cursor = 1, .clipboard_text = "external\n" }, 'P');
    try testing.expectEqual(@as(usize, 0), line.insert.at);
    try testing.expectEqualStrings("external\n", line.insert.text);
    try testing.expectEqual(Effect.none, try modal.key(.{ .text = text, .cursor = 1, .clipboard_text = "" }, 'p'));
    _ = try press(&modal, text, 6, "yy");
    const last = try modal.key(.{ .text = text, .cursor = 1, .clipboard_text = "last" }, 'p');
    try testing.expectEqual(@as(usize, 6), last.insert.at);
    try testing.expectEqualStrings("last", last.insert.text);
}

test "visual p and P replace the highlighted span with clipboard text" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "alpha beta\ngamma\n";
    _ = try press(&modal, text, 0, "yy");

    for ([_]Mode{ .visual, .visual_line }) |mode| {
        for ([_]u8{ 'p', 'P' }) |ch| {
            for ([_]bool{ false, true }) |reversed| {
                modal.mode = mode;
                const view: View = .{
                    .text = text,
                    .cursor = if (reversed) 0 else 4,
                    .anchor = if (reversed) 4 else 0,
                    .clipboard_text = "λ\nreplacement\n",
                };
                const highlighted = modal.highlightRange(view).?;
                const effect = try modal.key(view, ch);
                try testing.expect(effect == .replace);
                try testing.expectEqual(highlighted, effect.replace.range);
                try testing.expectEqualStrings(view.clipboard_text.?, effect.replace.text);
                try testing.expectEqual(Mode.normal, modal.mode);
                // Consuming the selection must not replace the paste source.
                try testing.expectEqualStrings("alpha beta\n", modal.register.items);
            }
        }
    }
}

test "visual paste handles one codepoint and empty or unavailable clipboard" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "aλz\n";
    _ = try press(&modal, text, 0, "yl");
    modal.mode = .visual;
    var view: View = .{ .text = text, .cursor = 1, .anchor = 1, .clipboard_text = "" };
    try testing.expectEqual(Effect.none, try modal.key(view, 'p'));
    try testing.expectEqual(Mode.visual, modal.mode);
    view.clipboard_text = null;
    const fallback = try modal.key(view, 'p');
    try testing.expect(fallback == .replace);
    try testing.expectEqual(Effect.Range{ .start = 1, .end = 3 }, fallback.replace.range);
    try testing.expectEqualStrings("a", fallback.replace.text);
    modal.mode = .visual;
    view.anchor = null;
    view.clipboard_text = "external";
    try testing.expectEqual(Effect.select_clear, try modal.key(view, 'p'));
    try testing.expectEqual(Mode.normal, modal.mode);
}

test "clipboard reads follow paste commands rather than pending command letters" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    for ([_]Mode{ .normal, .visual, .visual_line, .visual_block }) |mode| {
        modal.mode = mode;
        try testing.expect(modal.readsClipboard('p'));
        try testing.expect(modal.readsClipboard('P'));
        try testing.expect(!modal.readsClipboard('y'));
    }
    modal.mode = .insert;
    try testing.expect(!modal.readsClipboard('p'));
    modal.mode = .command_line;
    try testing.expect(!modal.readsClipboard('p'));
    modal.mode = .normal;
    for ([_][]const u8{ "r", "f", "F", "t", "T", "di", "g" }) |pending| {
        _ = modal.escape(.{ .text = "alpha", .cursor = 0 });
        _ = try press(&modal, "alpha", 0, pending);
        try testing.expect(!modal.readsClipboard('p'));
    }
}

test "visual block paste replaces each selected range without changing the source" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    for ([_]u8{ 'p', 'P' }) |ch| {
        modal.mode = .visual_block;
        const effect = try modal.key(.{
            .text = "abcd\nefgh\n",
            .cursor = 7,
            .block_anchor = .{ .line = 0, .column = 1 },
            .clipboard_text = "λ",
        }, ch);
        try testing.expect(effect == .block_operator);
        try testing.expectEqual(@as(u8, 'p'), effect.block_operator.operator);
        try testing.expectEqualSlices(Effect.Range, &.{ .{ .start = 1, .end = 3 }, .{ .start = 6, .end = 8 } }, effect.block_operator.ranges);
        try testing.expectEqualStrings("λ", effect.block_operator.text);
        try testing.expectEqual(Mode.normal, modal.mode);
    }
}

test "insert entries put the cursor where vim puts it" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "    indented\n";

    _ = try press(&modal, text, 6, "i");
    try testing.expectEqual(Mode.insert, modal.mode);
    modal.mode = .normal;

    try testing.expectEqual(@as(usize, 7), (try press(&modal, text, 6, "a")).move);
    modal.mode = .normal;
    try testing.expectEqual(@as(usize, 4), (try press(&modal, text, 6, "I")).move);
    modal.mode = .normal;
    try testing.expectEqual(@as(usize, 12), (try press(&modal, text, 6, "A")).move);
    modal.mode = .normal;

    const o = try press(&modal, text, 6, "o");
    try testing.expectEqual(@as(usize, 12), o.open.at);
    modal.mode = .normal;
    const big_o = try press(&modal, text, 6, "O");
    try testing.expectEqual(@as(usize, 0), big_o.open.at);
}

test "gg and G jump to the first and last line, and take operators" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "one\ntwo\nthree\n";

    try testing.expectEqual(@as(usize, 0), (try press(&modal, text, 9, "gg")).move);
    try testing.expectEqual(@as(usize, 14), (try press(&modal, text, 0, "G")).move);
    try testing.expectEqual(@as(usize, 4), (try press(&modal, text, 0, "2G")).move);
    // dG deletes from the cursor's line to the end, whole lines.
    const dG = try press(&modal, text, 5, "dG");
    try testing.expectEqual(@as(usize, 4), dG.delete.start);
    try testing.expectEqual(@as(usize, 14), dG.delete.end);
}

/// Drives keys the way the runner does: it holds the anchor, applies moves,
/// and hands both back to the engine on every key.
fn pressSelecting(modal: *Modal, text: []const u8, cursor: usize, keys: []const u8) !Effect {
    var last: Effect = .none;
    var at = cursor;
    var anchor: ?usize = null;
    for (keys) |ch| {
        last = try modal.key(.{ .text = text, .cursor = at, .anchor = anchor }, ch);
        switch (last) {
            .move => |target| at = target,
            .yank => |yank| at = yank.range.start,
            .select_anchor => anchor = at,
            .select_clear => anchor = null,
            else => {},
        }
    }
    return last;
}

test "v starts a selection, motions extend it, and v again drops it" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "alpha beta\ngamma\n";

    try testing.expectEqual(Effect.select_anchor, try pressSelecting(&modal, text, 0, "v"));
    try testing.expectEqual(Mode.visual, modal.mode);
    try testing.expectEqualStrings("VISUAL", modal.modeName());
    try testing.expect(modal.selecting());

    // A motion inside visual mode moves the cursor; it does not operate.
    // (Each `pressSelecting` starts a fresh sequence, so reset the mode the
    // previous one left behind.)
    modal.mode = .normal;
    const moved = try pressSelecting(&modal, text, 0, "vll");
    try testing.expectEqual(@as(usize, 2), moved.move);
    try testing.expectEqual(Mode.visual, modal.mode);

    // Pressing v again leaves visual mode and drops the selection.
    modal.mode = .normal;
    try testing.expectEqual(Effect.select_clear, try pressSelecting(&modal, text, 0, "vv"));
    try testing.expectEqual(Mode.normal, modal.mode);
}

test "d in visual mode deletes the selection, inclusive of the cursor" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "alpha beta\ngamma\n";

    // v then two l's selects "alp"; d removes exactly that.
    const effect = try pressSelecting(&modal, text, 0, "vlld");
    try testing.expectEqual(@as(usize, 0), effect.delete.start);
    try testing.expectEqual(@as(usize, 3), effect.delete.end);
    try testing.expectEqualStrings("alp", modal.register.items);
    try testing.expect(!modal.register_linewise);
    try testing.expectEqual(Mode.normal, modal.mode);

    // A selection of one character still deletes that character.
    const single = try pressSelecting(&modal, text, 4, "vd");
    try testing.expectEqual(@as(usize, 4), single.delete.start);
    try testing.expectEqual(@as(usize, 5), single.delete.end);
}

test "V selects whole lines and yanks them linewise" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "alpha\nbeta\ngamma\n";

    const effect = try pressSelecting(&modal, text, 7, "Vy");
    try testing.expectEqual(@as(usize, 6), effect.yank.range.start); // cursor to range start
    try testing.expectEqualStrings("beta\n", modal.register.items);
    try testing.expect(modal.register_linewise);
    try testing.expectEqual(Mode.normal, modal.mode);

    // Extending down the document takes both lines whole.
    const two = try pressSelecting(&modal, text, 0, "Vjd");
    try testing.expectEqual(@as(usize, 0), two.delete.start);
    try testing.expectEqual(@as(usize, 11), two.delete.end);
    try testing.expectEqualStrings("alpha\nbeta\n", modal.register.items);
}

test "c from visual mode enters insert, x deletes, escape just clears" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "alpha beta\n";

    const change = try pressSelecting(&modal, text, 0, "vlc");
    try testing.expectEqual(Mode.insert, modal.mode);
    try testing.expectEqual(@as(usize, 2), change.change.end);

    modal.mode = .normal;
    const cut = try pressSelecting(&modal, text, 6, "vlx");
    try testing.expectEqual(@as(usize, 6), cut.delete.start);
    try testing.expectEqual(@as(usize, 8), cut.delete.end);

    // Escape from visual mode drops the selection and changes nothing else.
    modal.mode = .visual;
    const effect = modal.escape(.{ .text = text, .cursor = 3, .anchor = 0 });
    try testing.expectEqual(Effect.select_clear, effect);
    try testing.expectEqual(Mode.normal, modal.mode);
}

test "visual block mode and ranges preserve rectangular byte columns" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "abcd\n12345\n";
    const enter: View = .{ .text = text, .cursor = 1 };
    try testing.expectEqual(Effect.select_anchor, try modal.key(enter, 0x16));
    try testing.expectEqual(Mode.visual_block, modal.mode);
    try testing.expectEqualStrings("VISUAL BLOCK", modal.modeName());
    try testing.expectEqual(Effect.select_clear, try modal.key(enter, 0x16));
    try testing.expectEqual(Mode.normal, modal.mode);

    modal.mode = .visual_block;
    const view: View = .{
        .text = text,
        .cursor = 5 + 3,
        .block_anchor = .{ .line = 0, .column = 1 },
    };
    const ranges = modal.blockRanges(view);
    try testing.expectEqual(@as(usize, 2), ranges.len);
    try testing.expectEqual(Effect.Range{ .start = 1, .end = 4 }, ranges[0]);
    try testing.expectEqual(Effect.Range{ .start = 6, .end = 9 }, ranges[1]);
    try testing.expect(modal.highlightRange(view) == null);

    const reversed = modal.blockRanges(.{
        .text = text,
        .cursor = 1,
        .block_anchor = .{ .line = 1, .column = 3 },
    });
    try testing.expectEqual(@as(usize, 2), reversed.len);
    try testing.expectEqual(Effect.Range{ .start = 1, .end = 4 }, reversed[0]);
    try testing.expectEqual(Effect.Range{ .start = 6, .end = 9 }, reversed[1]);
}

test "visual block clamps short lines and joins register text for d" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    modal.mode = .visual_block;
    const text = "abcd\n\nxy\n";
    const view: View = .{
        .text = text,
        .cursor = 6 + 2,
        .block_anchor = .{ .line = 0, .column = 1 },
    };
    const ranges = modal.blockRanges(view);
    try testing.expectEqual(@as(usize, 2), ranges.len);
    try testing.expectEqual(Effect.Range{ .start = 1, .end = 3 }, ranges[0]);
    try testing.expectEqual(Effect.Range{ .start = 7, .end = 8 }, ranges[1]);

    const effect = try modal.key(view, 'd');
    switch (effect) {
        .block_operator => |block| {
            try testing.expectEqual(@as(u8, 'd'), block.operator);
            try testing.expectEqual(@as(usize, 2), block.ranges.len);
        },
        else => return error.UnexpectedEffect,
    }
    try testing.expectEqualStrings("bc\ny", modal.register.items);
    try testing.expect(!modal.register_linewise);
    try testing.expectEqual(Mode.normal, modal.mode);
}

test "visual mode without an anchor cannot produce an edit" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    modal.mode = .visual; // forced, as if the anchor were lost to an edit
    const effect = try modal.key(.{ .text = "abc\n", .cursor = 1, .anchor = null }, 'd');
    try testing.expectEqual(Effect.select_clear, effect);
    try testing.expectEqual(Mode.normal, modal.mode);
}

test "double angle operators produce whole-line indent effects" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const view: View = .{ .text = "one\ntwo\n", .cursor = 4 };

    _ = try modal.key(view, '>');
    const right = try modal.key(view, '>');
    switch (right) {
        .indent => |effect| {
            try testing.expectEqual(Effect.Range{ .start = 4, .end = 8 }, effect.range);
            try testing.expectEqual(@as(i8, 1), effect.direction);
        },
        else => return error.UnexpectedEffect,
    }

    _ = try modal.key(view, '<');
    const left = try modal.key(view, '<');
    switch (left) {
        .indent => |effect| try testing.expectEqual(@as(i8, -1), effect.direction),
        else => return error.UnexpectedEffect,
    }
}

test "escape leaves insert mode and steps the cursor back" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    modal.mode = .insert;
    const text = "abc\n";

    const effect = modal.escape(.{ .text = text, .cursor = 2 });
    try testing.expectEqual(Mode.normal, modal.mode);
    try testing.expectEqual(@as(usize, 1), effect.move);
    // At the start of a line there is nowhere to step back to.
    modal.mode = .insert;
    try testing.expectEqual(Effect.none, modal.escape(.{ .text = text, .cursor = 0 }));
    // Escape also drops a half-typed operator and count.
    modal.enabled = true;
    _ = try press(&modal, text, 0, "2d");
    _ = modal.escape(.{ .text = text, .cursor = 0 });
    try testing.expectEqual(@as(?u8, null), modal.operator);
    try testing.expectEqual(@as(usize, 0), modal.count);
}

test "gd requests goto definition without moving; dgd is not an operator motion" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    try testing.expectEqual(Effect.goto_definition, try press(&modal, "foo bar\n", 4, "gd"));
    try testing.expectEqual(Mode.normal, modal.mode);
    try testing.expectEqual(Effect.none, try press(&modal, "foo bar\n", 4, "dgd"));
}

test "zz centres the view without moving; z then another key does nothing" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    try testing.expectEqual(Effect.scroll_center, try press(&modal, "foo bar\n", 4, "zz"));
    try testing.expectEqual(Mode.normal, modal.mode);
    try testing.expectEqual(Effect.none, try press(&modal, "foo bar\n", 4, "zx"));
    try testing.expectEqual(Effect.none, try press(&modal, "foo bar\n", 4, "dzz"));
}

test "the colon line runs w, q, wq and reports anything else" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const view: View = .{ .text = "x\n", .cursor = 0 };

    _ = try modal.key(view, ':');
    try testing.expectEqual(Mode.command_line, modal.mode);
    _ = try modal.key(view, 'w');
    try testing.expectEqualStrings("w", modal.commandText());
    try testing.expectEqual(Effect.save, modal.commandSubmit());
    try testing.expectEqual(Mode.normal, modal.mode);

    _ = try modal.key(view, ':');
    _ = try modal.key(view, 'w');
    _ = try modal.key(view, 'q');
    try testing.expectEqual(Effect.save_and_quit, modal.commandSubmit());

    _ = try modal.key(view, ':');
    _ = try modal.key(view, 'q');
    _ = try modal.key(view, '!');
    try testing.expectEqual(Effect.quit_discard, modal.commandSubmit());

    _ = try modal.key(view, ':');
    _ = try modal.key(view, 'z');
    try testing.expectEqual(Effect.unknown_command, modal.commandSubmit());

    // Backspacing past the start of the line leaves command mode.
    _ = try modal.key(view, ':');
    try testing.expect(modal.commandBackspace());
    try testing.expectEqual(Mode.normal, modal.mode);
}

test "insert mode passes every key through to the document" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    modal.mode = .insert;
    const view: View = .{ .text = "", .cursor = 0 };
    for ("dwiG:0") |ch| {
        try testing.expectEqual(Effect.passthrough, try modal.key(view, ch));
    }
}

test "operators and motions survive an empty document" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const empty = "";
    for ("hjkl0$wbexdDpu") |ch| {
        const effect = try modal.key(.{ .text = empty, .cursor = 0 }, ch);
        switch (effect) {
            .move => |target| try testing.expectEqual(@as(usize, 0), target),
            else => {},
        }
    }
    try testing.expectEqual(Mode.normal, modal.mode);
}

test "operator text objects preserve separators and multiply counts" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const change = try press(&modal, "one two three", 5, "ciw");
    try testing.expectEqual(Effect.Range{ .start = 4, .end = 7 }, change.change);
    try testing.expectEqual(Mode.insert, modal.mode);
    try testing.expectEqualStrings("two", modal.register.items);
    _ = modal.escape(.{ .text = "", .cursor = 0 });
    const around = try press(&modal, "one two three", 5, "daw");
    try testing.expectEqual(Effect.Range{ .start = 4, .end = 8 }, around.delete);
    const multiple = try press(&modal, "a b c d e f g", 0, "2d3w");
    try testing.expectEqualStrings("a b c d e f ", modal.register.items);
    try testing.expectEqual(@as(usize, 12), multiple.delete.end);
    const nested = try press(&modal, "f(a, (b + c))", 7, "di(");
    try testing.expectEqualStrings("b + c", modal.register.items);
    try testing.expectEqual(Effect.Range{ .start = 6, .end = 11 }, nested.delete);
    const quoted = try press(&modal, "x = \"hello\";", 7, "ci\"");
    try testing.expectEqualStrings("hello", modal.register.items);
    try testing.expectEqual(Effect.Range{ .start = 5, .end = 10 }, quoted.change);
}

test "search wraps and find operators include their target" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const found = try press(&modal, "abc.def", 0, "df.");
    try testing.expectEqual(Effect.Range{ .start = 0, .end = 4 }, found.delete);
    _ = try press(&modal, "one two one", 0, "/one");
    try testing.expectEqual(@as(usize, 8), (try modal.submit(.{ .text = "one two one", .cursor = 0 })).move);
    try testing.expectEqual(@as(usize, 0), (try press(&modal, "one two one", 8, "n")).move);
    try testing.expectEqual(@as(usize, 8), (try press(&modal, "one two one", 0, "N")).move);
    _ = try press(&modal, "", 0, ":w!");
    try testing.expectEqual(Effect.save, modal.commandSubmit());
}

test ":s substitutes the cursor line by default" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "cat a cat\na dog\n";
    // Cursor on line 2 ("a dog"), which starts at byte 10.
    _ = try press(&modal, text, 10, ":s/a/b/");
    try testing.expectEqual(Mode.command_line, modal.mode);

    const effect = try modal.submit(.{ .text = text, .cursor = 10 });
    try testing.expectEqual(Mode.normal, modal.mode);
    try testing.expectEqual(@as(usize, 1), effect.substitute.count);
    try testing.expectEqual(@as(usize, 1), effect.substitute.lines);
    try testing.expect(!effect.substitute.global);
    // The range is exactly the cursor line: "a dog" without its newline.
    try testing.expectEqual(Effect.Range{ .start = 10, .end = 15 }, effect.substitute.range);
    try testing.expectEqualStrings("b dog", effect.substitute.text);
    try testing.expectEqual(@as(usize, 10), effect.substitute.cursor);
}

test ":%s with an empty replacement and the g flag rewrites the whole buffer" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "xax\nx\n";
    _ = try press(&modal, text, 0, ":%s/x//g");

    const effect = try modal.submit(.{ .text = text, .cursor = 0 });
    try testing.expect(effect == .substitute);
    try testing.expect(effect.substitute.global);
    try testing.expectEqual(Effect.Range{ .start = 0, .end = 5 }, effect.substitute.range);
    try testing.expectEqualStrings("a\n", effect.substitute.text);
    try testing.expectEqual(@as(usize, 3), effect.substitute.count);
    try testing.expectEqual(@as(usize, 2), effect.substitute.lines);
}

test "an escaped separator matches literally and a range limits the lines" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "a/a\nb/b\nc/c\nd/d\n";
    _ = try press(&modal, text, 0, ":1,3s/\\//X/");

    const effect = try modal.submit(.{ .text = text, .cursor = 0 });
    try testing.expectEqualStrings("aXa\nbXb\ncXc", effect.substitute.text);
    try testing.expectEqual(@as(usize, 3), effect.substitute.count);
    try testing.expectEqual(@as(usize, 3), effect.substitute.lines);
    // Lines 1-3 only: the fourth line keeps its slash.
    try testing.expectEqual(Effect.Range{ .start = 0, .end = 11 }, effect.substitute.range);
}

test "a pattern that matches nothing reports not found instead of editing" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "nothing here\n";
    _ = try press(&modal, text, 0, ":s/zzz/b/");

    const effect = try modal.submit(.{ .text = text, .cursor = 0 });
    try testing.expect(effect == .command_failed);
    try testing.expectEqualStrings("E486: Pattern not found: zzz", effect.command_failed);
    try testing.expectEqual(Mode.normal, modal.mode);
}

test "g replaces every occurrence on a line, without it only the first" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "banana\n";

    _ = try press(&modal, text, 0, ":s/a/-/");
    const first = try modal.submit(.{ .text = text, .cursor = 0 });
    try testing.expectEqualStrings("b-nana", first.substitute.text);
    try testing.expectEqual(@as(usize, 1), first.substitute.count);

    _ = try press(&modal, text, 0, ":s/a/-/g");
    const all = try modal.submit(.{ .text = text, .cursor = 0 });
    try testing.expectEqualStrings("b-n-n-", all.substitute.text);
    try testing.expectEqual(@as(usize, 1), all.substitute.lines);
}

test "unterminated patterns, bad flags and malformed ranges are rejected" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "abc\n";

    _ = try press(&modal, text, 0, ":s/a/b");
    try testing.expect((try modal.submit(.{ .text = text, .cursor = 0 })) == .command_failed);

    _ = try press(&modal, text, 0, ":1,,3s/a/b/");
    try testing.expect((try modal.submit(.{ .text = text, .cursor = 0 })) == .command_failed);

    _ = try press(&modal, text, 0, ":s/a/b/gq");
    try testing.expect((try modal.submit(.{ .text = text, .cursor = 0 })) == .command_failed);
}

test "an empty pattern reuses the last search and '$' addresses the last line" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "one two one\nthree\n";

    _ = try press(&modal, text, 0, "/one");
    _ = try modal.submit(.{ .text = text, .cursor = 0 });
    _ = try press(&modal, text, 0, ":s//N/g");
    const effect = try modal.submit(.{ .text = text, .cursor = 0 });
    try testing.expectEqualStrings("N two N", effect.substitute.text);
    try testing.expectEqual(@as(usize, 2), effect.substitute.count);

    _ = try press(&modal, text, 0, ":$s/three/four/");
    const tail = try modal.submit(.{ .text = text, .cursor = 0 });
    try testing.expectEqualStrings("four", tail.substitute.text);
    try testing.expectEqual(Effect.Range{ .start = 12, .end = 17 }, tail.substitute.range);
}

test "'<,'> substitutes the selected lines and needs the selection" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "a a\nb b\nc c\n";

    // V then j selects lines 1-2; the runner keeps holding the anchor while
    _ = try pressSelecting(&modal, text, 0, "Vj:'<,'>s/b/-/g");
    const effect = try modal.submit(.{ .text = text, .cursor = 4, .anchor = 0 });
    try testing.expectEqualStrings("a a\n- -", effect.substitute.text);
    try testing.expectEqual(@as(usize, 2), effect.substitute.count);
    try testing.expectEqual(@as(usize, 1), effect.substitute.lines);
    try testing.expectEqual(@as(usize, 4), effect.substitute.cursor);

    // Without a held anchor the visual range is refused, not guessed.
    _ = try press(&modal, text, 0, ":'<,'>s/b/-/");
    const refused = try modal.submit(.{ .text = text, .cursor = 0 });
    try testing.expect(refused == .command_failed);
}

test "incremental search tracks the typed pattern from its origin" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "alpha beta\nalpine gamma\nbeta alps\n";
    _ = try press(&modal, text, 2, "/");
    try testing.expect(modal.searching());
    try testing.expectEqual(@as(?usize, null), modal.incrementalTarget(text));
    _ = try press(&modal, text, 2, "a");
    // Nearest 'a' after the origin (byte 2), not the one under the caret.
    try testing.expectEqual(@as(?usize, 4), modal.incrementalTarget(text));
    _ = try press(&modal, text, 4, "lp");
    try testing.expectEqual(@as(?usize, 11), modal.incrementalTarget(text));
    _ = try press(&modal, text, 11, "s");
    try testing.expectEqual(@as(?usize, 29), modal.incrementalTarget(text));
    try testing.expect(modal.commandBackspace());
    try testing.expectEqual(@as(?usize, 11), modal.incrementalTarget(text));
    // Enter lands on the match already shown, even with the caret moved there.
    try testing.expectEqual(Effect{ .move = 11 }, try modal.submit(.{ .text = text, .cursor = 11 }));
    try testing.expect(!modal.searching());
    // n continues from there.
    try testing.expectEqual(Effect{ .move = 29 }, try press(&modal, text, 11, "n"));
}

test "escape and backspace abandon an incremental search" {
    var modal = Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    const text = "one two three two\n";
    _ = try press(&modal, text, 1, "?two");
    // Backward from byte 1 wraps to the last occurrence.
    try testing.expectEqual(@as(?usize, 14), modal.incrementalTarget(text));
    try testing.expectEqual(Effect{ .move = 1 }, modal.escape(.{ .text = text, .cursor = 14 }));
    try testing.expect(!modal.searching());
    _ = try press(&modal, text, 1, "/");
    try testing.expect(modal.commandBackspace());
    try testing.expect(!modal.searching());
    try testing.expectEqual(Mode.normal, modal.mode);
}
