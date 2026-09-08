//! editor/find — the non-modal find bar behind Ctrl+F.
//!
//! A small state machine in the spirit of `picker.zig`/`modal.zig`: it owns
//! an open flag, a query string, and a bounded list of match offsets;
//! everything else (key bindings, where the bar draws, what a match does to
//! the cursor) belongs to the runner, exactly like the picker. That split is
//! what lets the whole interaction — typing, navigation, wrapping, the
//! count/status text — be tested without a window.
//!
//! Matching is the SAME literal, case-sensitive byte matcher the modal
//! search uses (`modal.zig`'s `search`: `std.mem.indexOfPos` over the whole
//! document with wrap-around). For valid UTF-8 a literal needle can never
//! match starting at a continuation byte — a lead or ASCII byte never equals
//! a 0x80..0xBF byte — so plain byte matching is codepoint-boundary safe and
//! needs no extra guards.
//!
//! Matches are collected once per query change into `offsets`, capped at
//! `max_matches` the way the picker caps its file list at `max_files`:
//! after the cap the count reads "N+" and navigation works within the
//! collected prefix. Navigation itself is then a pure walk over that sorted
//! list — no document access, no rescans — which is safe because the bar
//! owns the keyboard while open (the runner routes every key to it), so the
//! text cannot change under a live match list. `rescan` takes the document
//! bytes from the caller, who reads them through the same
//! `EditorState.buffer.bytes` access the modal search uses.
const std = @import("std");

/// Ceiling on collected matches, so a query like "e" in a 50 MB file cannot
/// grow the list (or the per-keystroke scan) without bound. Mirrors
/// `picker.max_files`; the status text shows "N+" when the cap bit.
pub const max_matches: usize = 10000;

pub const Find = struct {
    allocator: std.mem.Allocator,
    active: bool = false,
    query_buf: std.ArrayList(u8) = .empty,
    /// Byte offsets of every match, ascending. Collected per query change.
    offsets: std.ArrayList(usize) = .empty,
    /// Index into `offsets` of the match the cursor sits on.
    current: usize = 0,
    /// Set when the last navigation (or the initial jump) wrapped around a
    /// buffer end — vim `wrapscan`. Cleared by any navigation that did not.
    wrapped: bool = false,
    /// Whether the `max_matches` cap cut the last scan short.
    count_capped: bool = false,

    pub fn init(allocator: std.mem.Allocator) Find {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Find) void {
        self.query_buf.deinit(self.allocator);
        self.offsets.deinit(self.allocator);
    }

    /// Opens with a fresh query, exactly like `Picker.show` starts the
    /// picker with an empty one: reopening is a new search, not a resume.
    /// (The selection from a previous search stays where it is until the
    /// next query or navigation moves it.)
    pub fn open(self: *Find) void {
        self.query_buf.clearRetainingCapacity();
        self.offsets.clearRetainingCapacity();
        self.current = 0;
        self.wrapped = false;
        self.count_capped = false;
        self.active = true;
    }

    /// Closes the bar. The current match stays selected, like vim leaving
    /// its search highlights behind; Escape closes through the same path.
    pub fn close(self: *Find) void {
        self.active = false;
    }

    pub fn isOpen(self: *const Find) bool {
        return self.active;
    }

    pub fn query(self: *const Find) []const u8 {
        return self.query_buf.items;
    }

    /// Number of collected matches; `max_matches` when the scan was capped.
    pub fn matchCount(self: *const Find) usize {
        return self.offsets.items.len;
    }

    /// Ordinal (0-based) of the match under the cursor, or null when the
    /// query is empty or matched nothing.
    pub fn currentIndex(self: *const Find) ?usize {
        if (self.offsets.items.len == 0) return null;
        return self.current;
    }

    pub fn wrappedLast(self: *const Find) bool {
        return self.wrapped;
    }

    /// Appends one codepoint of typed text to the query. The caller must
    /// follow with `rescan` — the document lives in the runner, not here.
    pub fn insertText(self: *Find, bytes: []const u8) !void {
        try self.query_buf.appendSlice(self.allocator, bytes);
    }

    /// Deletes one codepoint, so a multi-byte character does not leave a
    /// broken tail in the query (same rule as the picker's backspace).
    pub fn backspace(self: *Find) !void {
        if (self.query_buf.items.len == 0) return;
        var cut = self.query_buf.items.len - 1;
        while (cut > 0 and (self.query_buf.items[cut] & 0xC0) == 0x80) cut -= 1;
        self.query_buf.shrinkRetainingCapacity(cut);
    }

    /// Empties the query. The caller follows with `rescan`.
    pub fn clear(self: *Find) void {
        self.query_buf.clearRetainingCapacity();
    }

    /// Re-collects matches for the current query over `document` (the same
    /// full-text read the modal search works from) and jumps to the first
    /// match at or after `from`, wrapping to the first match when every
    /// match sits before it — the initial jump behaves like one forward
    /// navigation. Returns that match's offset, or null for an empty query
    /// (cursor unmoved) or when nothing matches.
    pub fn rescan(self: *Find, document: []const u8, from: usize) !?usize {
        self.offsets.clearRetainingCapacity();
        self.wrapped = false;
        self.count_capped = false;
        if (self.query_buf.items.len == 0) return null;
        const pattern = self.query_buf.items;
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, document, at, pattern)) |found| {
            try self.offsets.append(self.allocator, found);
            if (self.offsets.items.len == max_matches) {
                self.count_capped = true;
                break;
            }
            at = found + pattern.len;
        }
        if (self.offsets.items.len == 0) return null;
        self.current = self.firstAtOrAfter(from) orelse blk: {
            self.wrapped = true;
            break :blk 0;
        };
        return self.offsets.items[self.current];
    }

    /// First collected offset strictly after `from`, wrapping to the first
    /// match — the same forward-with-wrap the modal search does with
    /// `indexOfPos(cursor + 1)` falling back to `indexOf`. Returns null when
    /// nothing is collected. The cursor does not move by itself; the runner
    /// parks it (and the selection anchor) on the returned offset.
    pub fn next(self: *Find, from: usize) ?usize {
        if (self.offsets.items.len == 0) return null;
        const index = self.firstStrictlyAfter(from) orelse {
            self.current = 0;
            self.wrapped = true;
            return self.offsets.items[0];
        };
        self.current = index;
        self.wrapped = false;
        return self.offsets.items[index];
    }

    /// Last collected offset strictly before `from`, wrapping to the last
    /// match — the backward twin (`lastIndexOf(text[0..cursor])` falling
    /// back to `lastIndexOf(text)` in the modal search).
    pub fn prev(self: *Find, from: usize) ?usize {
        if (self.offsets.items.len == 0) return null;
        const index = self.lastStrictlyBefore(from) orelse {
            self.current = self.offsets.items.len - 1;
            self.wrapped = true;
            return self.offsets.items[self.current];
        };
        self.current = index;
        self.wrapped = false;
        return self.offsets.items[index];
    }

    /// "3/17" for a hit, "no matches" for a live query that found none, and
    /// nothing for an empty query (the bar shows just the caret). A capped
    /// count reads "3/10000+" so the cap is visible instead of a lie.
    pub fn statusText(self: *const Find, buf: []u8) []const u8 {
        if (self.query_buf.items.len == 0) return "";
        if (self.offsets.items.len == 0) return "no matches";
        const suffix: []const u8 = if (self.count_capped) "+" else "";
        return std.fmt.bufPrint(buf, "{d}/{d}{s}", .{
            self.current + 1,
            self.offsets.items.len,
            suffix,
        }) catch "";
    }

    fn firstAtOrAfter(self: *const Find, from: usize) ?usize {
        for (self.offsets.items, 0..) |offset, i| {
            if (offset >= from) return i;
        }
        return null;
    }

    fn firstStrictlyAfter(self: *const Find, from: usize) ?usize {
        for (self.offsets.items, 0..) |offset, i| {
            if (offset > from) return i;
        }
        return null;
    }

    fn lastStrictlyBefore(self: *const Find, from: usize) ?usize {
        if (self.offsets.items.len == 0 or self.offsets.items[0] >= from) return null;
        var index: usize = 0;
        for (self.offsets.items, 0..) |offset, i| {
            if (offset >= from) break;
            index = i;
        }
        return index;
    }
};

// ---------------------------------------------------------------------------
// Tests — no window, no document core: query state, bounded matching,
// navigation order, wrap, and the status text.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "open starts a fresh query like the picker; close keeps the state" {
    var find = Find.init(testing.allocator);
    defer find.deinit();
    find.open();
    try testing.expect(find.isOpen());
    try find.insertText("ab");
    try testing.expectEqualStrings("ab", find.query());
    try find.backspace();
    try testing.expectEqualStrings("a", find.query());

    find.close();
    try testing.expect(!find.isOpen());
    // Closing keeps the query (and, once scanned, the matches) so the
    // selection left behind still describes the last search; reopening
    // starts over instead.
    try testing.expectEqualStrings("a", find.query());
    find.open();
    try testing.expectEqualStrings("", find.query());
    try testing.expectEqual(@as(usize, 0), find.matchCount());
    try testing.expectEqual(@as(?usize, null), find.currentIndex());
}

test "backspace and clear delete whole codepoints" {
    var find = Find.init(testing.allocator);
    defer find.deinit();
    try find.insertText("é日!");
    try find.backspace();
    try testing.expectEqualStrings("é日", find.query());
    try find.backspace();
    try testing.expectEqualStrings("é", find.query());
    find.clear();
    try testing.expectEqualStrings("", find.query());
    // Backspacing an empty query is a no-op.
    try find.backspace();
    try testing.expectEqualStrings("", find.query());
}

test "rescan counts matches and jumps to the first at or after the cursor" {
    var find = Find.init(testing.allocator);
    defer find.deinit();
    find.open();
    try find.insertText("ab");
    const document = "ab x ab\nabab"; // matches: 0, 5, 8, 10
    // Cursor at the very end: the initial jump wraps to the first match.
    try testing.expectEqual(@as(?usize, 0), try find.rescan(document, document.len));
    try testing.expect(find.wrappedLast());
    try testing.expectEqual(@as(usize, 4), find.matchCount());
    try testing.expectEqual(@as(usize, 0), find.currentIndex().?);

    // Cursor at offset 6: the first match at or after it is 8.
    try testing.expectEqual(@as(?usize, 8), try find.rescan(document, 6));
    try testing.expect(!find.wrappedLast());
    try testing.expectEqual(@as(usize, 2), find.currentIndex().?);
}

test "empty query matches nothing and no-match queries leave no state" {
    var find = Find.init(testing.allocator);
    defer find.deinit();
    find.open();
    try find.insertText("ab");
    _ = try find.rescan("ab ab", 0);
    try testing.expectEqual(@as(usize, 2), find.matchCount());

    find.clear();
    try testing.expectEqual(@as(?usize, null), try find.rescan("ab ab", 0));
    try testing.expectEqual(@as(usize, 0), find.matchCount());

    try find.insertText("zz");
    try testing.expectEqual(@as(?usize, null), try find.rescan("ab ab", 0));
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("no matches", find.statusText(&buf));
}

test "next and prev walk the matches in document order and wrap" {
    var find = Find.init(testing.allocator);
    defer find.deinit();
    find.open();
    try find.insertText("ab");
    const document = "ab x ab\nabab"; // matches: 0, 5, 8, 10
    _ = try find.rescan(document, 0);

    // Forward from the first match walks 0 -> 5 -> 8 -> 10, then wraps to 0.
    try testing.expectEqual(@as(?usize, 5), find.next(0));
    try testing.expectEqual(@as(?usize, 8), find.next(5));
    try testing.expectEqual(@as(usize, 2), find.currentIndex().?);
    try testing.expectEqual(@as(?usize, 10), find.next(8));
    try testing.expectEqual(@as(?usize, 0), find.next(10));
    try testing.expect(find.wrappedLast());

    // Backward from the first match wraps to the last, then walks down.
    try testing.expectEqual(@as(?usize, 10), find.prev(0));
    try testing.expect(find.wrappedLast());
    try testing.expectEqual(@as(?usize, 8), find.prev(10));
    try testing.expectEqual(@as(?usize, 5), find.prev(8));
    try testing.expectEqual(@as(?usize, 0), find.prev(5));
    try testing.expect(!find.wrappedLast());

    // Navigation past the document end wraps forward; before the start,
    // backward.
    try testing.expectEqual(@as(?usize, 0), find.next(document.len));
    try testing.expectEqual(@as(?usize, 10), find.prev(0));
}

test "navigation with no matches is a no-op" {
    var find = Find.init(testing.allocator);
    defer find.deinit();
    find.open();
    try find.insertText("zz");
    _ = try find.rescan("ab ab", 3);
    try testing.expectEqual(@as(?usize, null), find.next(3));
    try testing.expectEqual(@as(?usize, null), find.prev(3));
    try testing.expectEqual(@as(?usize, null), find.currentIndex());
}

test "the match cap bounds the list and the status text shows it" {
    var find = Find.init(testing.allocator);
    defer find.deinit();
    find.open();
    try find.insertText("a");
    // max_matches + 1 matches, separated so the scan cannot coalesce them.
    const document = try testing.allocator.alloc(u8, 2 * (max_matches + 1));
    defer testing.allocator.free(document);
    @memset(document, ' ');
    for (0..max_matches + 1) |i| document[i * 2] = 'a';

    try testing.expectEqual(@as(?usize, 0), try find.rescan(document, 0));
    try testing.expectEqual(max_matches, find.matchCount());
    try testing.expect(find.count_capped);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("1/10000+", find.statusText(&buf));
}

test "status text tracks the query and the current match" {
    var find = Find.init(testing.allocator);
    defer find.deinit();
    find.open();
    var buf: [32]u8 = undefined;
    // Empty query: the bar shows nothing but the caret.
    try testing.expectEqualStrings("", find.statusText(&buf));

    try find.insertText("ab");
    _ = try find.rescan("ab x ab", 0);
    try testing.expectEqualStrings("1/2", find.statusText(&buf));
    _ = find.next(0);
    try testing.expectEqualStrings("2/2", find.statusText(&buf));
    _ = find.next(5);
    try testing.expectEqualStrings("1/2", find.statusText(&buf));

    try find.insertText("c");
    _ = try find.rescan("ab x ab", 0);
    try testing.expectEqualStrings("no matches", find.statusText(&buf));
}
