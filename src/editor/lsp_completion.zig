//! Owned, window-independent state for an LSP completion popup.
//!
//! Responses arrive on the LSP worker boundary and are adopted here once.
//! Drawing only reads the retained slice, so moving through suggestions and
//! rebuilding frames never allocates. Request triggering is deliberately
//! conservative: identifiers need two bytes, while member access after `.`
//! can ask immediately.
const std = @import("std");
const protocol = @import("../lsp/protocol.zig");
const fuzzy = @import("fuzzy.zig");

pub const max_visible: usize = 8;

pub const Menu = struct {
    allocator: std.mem.Allocator,
    storage: []protocol.CompletionItem = &.{},
    items: []protocol.CompletionItem = &.{},
    owns_items: bool = false,
    selected: usize = 0,
    scroll: usize = 0,
    generation: u64 = 0,
    cursor: usize = 0,
    prefix_start: usize = 0,
    revision: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) Menu {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Menu) void {
        self.release();
    }

    fn release(self: *Menu) void {
        for (self.items) |*item| item.deinit(self.allocator);
        if (self.owns_items) self.allocator.free(self.storage);
        self.storage = &.{};
        self.items = &.{};
        self.owns_items = false;
    }

    pub fn clear(self: *Menu) void {
        if (!self.owns_items) return;
        self.release();
        self.selected = 0;
        self.scroll = 0;
        self.revision +%= 1;
    }

    /// Takes ownership of `items` and replaces the previous response.
    pub fn adopt(self: *Menu, items: []protocol.CompletionItem, generation: u64, cursor: usize, prefix_start: usize) void {
        self.release();
        self.storage = items;
        self.items = items;
        self.owns_items = true;
        self.selected = 0;
        self.scroll = 0;
        self.generation = generation;
        self.cursor = cursor;
        self.prefix_start = prefix_start;
        self.revision +%= 1;
    }

    /// Applies the file picker's subsequence scorer. Fuzzy score is primary;
    /// LSP sortText and original response order break ties, retaining the
    /// server's knowledge of locals, scope, and expected symbol kinds.
    pub fn filterAndRank(self: *Menu, query: []const u8) !void {
        if (!self.owns_items or query.len == 0) return;
        const RankedItem = struct {
            item: protocol.CompletionItem,
            score: fuzzy.Score,
        };
        const ranked = try self.allocator.alloc(RankedItem, self.storage.len);
        defer self.allocator.free(ranked);
        var write: usize = 0;
        for (self.storage) |*item| {
            const candidate = item.filter_text orelse item.label;
            if (fuzzy.score(query, candidate)) |score| {
                ranked[write] = .{ .item = item.*, .score = score };
                write += 1;
            } else {
                item.deinit(self.allocator);
            }
        }
        std.mem.sort(RankedItem, ranked[0..write], {}, struct {
            fn lessThan(_: void, a: RankedItem, b: RankedItem) bool {
                // Tiny score differences describe similarly good acronym
                // matches. In that band, trust the server's semantic rank
                // (locals/scope/type expectation); outside it, the visibly
                // closer fuzzy match wins.
                const distance = @abs(a.score - b.score);
                if (distance > 8) return a.score > b.score;
                if (a.item.sort_text != null and b.item.sort_text != null) {
                    const order = std.mem.order(u8, a.item.sort_text.?, b.item.sort_text.?);
                    if (order != .eq) return order == .lt;
                }
                if (a.item.server_rank != b.item.server_rank) return a.item.server_rank < b.item.server_rank;
                return a.score > b.score;
            }
        }.lessThan);
        for (ranked[0..write], 0..) |entry, index| self.storage[index] = entry.item;
        self.items = self.storage[0..write];
        self.selected = 0;
        self.scroll = 0;
        self.revision +%= 1;
    }

    pub fn visible(self: *const Menu) bool {
        return self.items.len != 0;
    }

    pub fn validAt(self: *const Menu, generation: u64, cursor: usize) bool {
        return self.visible() and self.generation == generation and self.cursor == cursor;
    }

    pub fn move(self: *Menu, delta: isize) void {
        if (!self.visible()) return;
        const last = self.items.len - 1;
        var target = self.selected;
        if (delta < 0) {
            const step: usize = @intCast(-delta);
            target = if (target > step) target - step else 0;
        } else {
            target = @min(target + @as(usize, @intCast(delta)), last);
        }
        self.select(target);
    }

    /// Selects an absolute response row. Mouse hit testing uses this path so
    /// keyboard and pointer navigation share scrolling and redraw behavior.
    pub fn select(self: *Menu, index: usize) void {
        if (!self.visible()) return;
        const before = self.selected;
        self.selected = @min(index, self.items.len - 1);
        if (self.selected < self.scroll) self.scroll = self.selected;
        if (self.selected >= self.scroll + max_visible) self.scroll = self.selected - max_visible + 1;
        if (self.selected != before) self.revision +%= 1;
    }

    pub fn selectedItem(self: *const Menu) ?*const protocol.CompletionItem {
        if (!self.visible() or self.selected >= self.items.len) return null;
        return &self.items[self.selected];
    }
};

fn identifierByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

/// Beginning of the identifier immediately before `cursor`, relative to line.
pub fn prefixStart(line: []const u8, cursor: usize) usize {
    var start = @min(cursor, line.len);
    while (start > 0 and identifierByte(line[start - 1])) start -= 1;
    return start;
}

/// Completion replaces an identifier, including the suffix to the right of
/// the caret. Servers without InsertReplaceEdit often send only its prefix.
pub fn identifierEnd(line: []const u8, cursor: usize) usize {
    var end = @min(cursor, line.len);
    while (end < line.len and identifierByte(line[end])) end += 1;
    return end;
}

pub const Replacement = struct { start: usize, end: usize, is_insert_replace: bool = false };

pub fn replacement(line: []const u8, line_start: usize, cursor: usize, server: ?Replacement) Replacement {
    const col = cursor -| line_start;
    const prefix = line_start + prefixStart(line, col);
    var range = server orelse Replacement{ .start = prefix, .end = cursor };
    // Preserve edits outside the current identifier (e.g. imports), and
    // already-complete replacement ranges supplied by the language server.
    if (!range.is_insert_replace and range.start == prefix and range.end == cursor) {
        range.end = line_start + identifierEnd(line, col);
    }
    return range;
}

/// Automatic requests begin after two identifier bytes or immediately after
/// member access. Ctrl+Space bypasses this predicate.
pub fn shouldAutoRequest(line: []const u8, cursor: usize) bool {
    const at = @min(cursor, line.len);
    if (at == 0) return false;
    if (line[at - 1] == '.') return true;
    const start = prefixStart(line, at);
    return at - start >= 2;
}

pub fn insertionText(item: *const protocol.CompletionItem) []const u8 {
    if (item.text_edit) |edit| return edit.new_text;
    return item.insert_text orelse item.label;
}

test "automatic request threshold and prefix" {
    try std.testing.expect(!shouldAutoRequest("", 0));
    try std.testing.expect(!shouldAutoRequest("p", 1));
    try std.testing.expect(shouldAutoRequest("pr", 2));
    try std.testing.expect(shouldAutoRequest("value.", 6));
    try std.testing.expect(!shouldAutoRequest("value ", 6));
    try std.testing.expectEqual(@as(usize, 4), prefixStart("x = pri", 7));
}

test "completion replaces typo suffixes and preserves explicit server edits" {
    const t = std.testing;
    try t.expectEqual(Replacement{ .start = 0, .end = 5 }, replacement("impot", 0, 4, null));
    try t.expectEqual(Replacement{ .start = 10, .end = 15 }, replacement("impot", 10, 14, .{ .start = 10, .end = 14 }));
    try t.expectEqual(Replacement{ .start = 6, .end = 10 }, replacement("value.prnt()", 0, 8, null));
    try t.expectEqual(Replacement{ .start = 6, .end = 10 }, replacement("value.prnt()", 0, 6, null));
    try t.expectEqual(Replacement{ .start = 0, .end = 8 }, replacement("préfixe", 0, 4, null));
    try t.expectEqual(Replacement{ .start = 0, .end = 2 }, replacement("x = impot", 0, 8, .{ .start = 0, .end = 2 }));
    try t.expectEqual(Replacement{ .start = 4, .end = 9 }, replacement("x = impot", 0, 8, .{ .start = 4, .end = 9 }));
    try t.expectEqual(Replacement{ .start = 0, .end = 4, .is_insert_replace = true }, replacement("impot", 0, 4, .{ .start = 0, .end = 4, .is_insert_replace = true }));
}

test "menu clamps movement and releases adopted items" {
    const allocator = std.testing.allocator;
    var menu = Menu.init(allocator);
    defer menu.deinit();
    var items = try allocator.alloc(protocol.CompletionItem, 2);
    items[0] = .{ .label = try allocator.dupe(u8, "print") };
    items[1] = .{ .label = try allocator.dupe(u8, "property") };
    menu.adopt(items, 9, 12, 10);
    try std.testing.expect(menu.validAt(9, 12));
    menu.move(1);
    try std.testing.expectEqualStrings("property", menu.selectedItem().?.label);
    menu.move(20);
    try std.testing.expectEqual(@as(usize, 1), menu.selected);
    menu.move(-20);
    try std.testing.expectEqual(@as(usize, 0), menu.selected);
    menu.select(999);
    try std.testing.expectEqual(@as(usize, 1), menu.selected);
    menu.clear();
    try std.testing.expect(!menu.visible());
}

test "fuzzy ranking narrows broad results and preserves server context ties" {
    const allocator = std.testing.allocator;
    var menu = Menu.init(allocator);
    defer menu.deinit();
    var items = try allocator.alloc(protocol.CompletionItem, 4);
    items[0] = .{ .label = try allocator.dupe(u8, "__name__"), .server_rank = 0 };
    // The LSP ranks the in-scope function first. Both labels are strong
    // acronym matches for `sip`, so semantic context resolves the near tie.
    items[1] = .{ .label = try allocator.dupe(u8, "SaveIfPositive"), .server_rank = 1 };
    items[2] = .{ .label = try allocator.dupe(u8, "SlowInputParser"), .server_rank = 2 };
    items[3] = .{ .label = try allocator.dupe(u8, "property"), .server_rank = 3 };
    menu.adopt(items, 1, 3, 0);
    try menu.filterAndRank("sip");
    try std.testing.expectEqual(@as(usize, 2), menu.items.len);
    try std.testing.expectEqualStrings("SaveIfPositive", menu.items[0].label);
}
