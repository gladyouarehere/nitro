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

    /// Enriches a retained response with root modules. Server entries win by
    /// label, including their filter text and explicit replacement ranges.
    /// Only live items are copied: storage's filtered tail no longer owns data.
    /// Unrelated cached names are rejected before allocating owned items.
    /// On allocation failure the original menu remains completely unchanged.
    pub fn addModules(self: *Menu, names: []const []const u8, query: []const u8) !void {
        if (names.len == 0) return;
        var labels = std.StringHashMap(bool).init(self.allocator);
        defer labels.deinit();
        try labels.ensureTotalCapacity(@intCast(self.items.len));
        for (self.items) |item| try labels.put(item.label, true);
        var added: usize = 0;
        for (names) |name| {
            if (!fuzzy.matches(query, name) and correctionScore(query, name) == null) continue;
            const entry = try labels.getOrPut(name);
            if (!entry.found_existing) {
                entry.value_ptr.* = false;
                added += 1;
            }
        }
        if (added == 0) return;
        const merged = try self.allocator.alloc(protocol.CompletionItem, self.items.len + added);
        var initialized = self.items.len;
        errdefer {
            for (merged[self.items.len..initialized]) |*item| item.deinit(self.allocator);
            self.allocator.free(merged);
        }
        @memcpy(merged[0..self.items.len], self.items);
        for (names) |name| {
            const present = labels.getPtr(name) orelse continue;
            if (present.*) continue;
            merged[initialized] = .{
                .label = try self.allocator.dupe(u8, name),
                // CompletionItem.kind stores the LSP numeric kind: Module = 9.
                .kind = 9,
                // insertText falls back to this owned label; no server range.
                .server_rank = std.math.maxInt(u32),
            };
            initialized += 1;
            present.* = true;
        }
        if (self.owns_items) self.allocator.free(self.storage);
        self.storage = merged;
        self.items = merged;
        self.owns_items = true;
        self.revision +%= 1;
    }

    /// Normal subsequence matches always precede bounded identifier corrections.
    /// Within either tier, near score ties retain the server's semantic order.
    pub fn filterAndRank(self: *Menu, query: []const u8) !void {
        if (!self.owns_items or query.len == 0) return;
        const RankedItem = struct {
            item: protocol.CompletionItem,
            score: fuzzy.Score,
            correction: bool,
            order: usize,
        };
        const ranked = try self.allocator.alloc(RankedItem, self.items.len);
        defer self.allocator.free(ranked);
        var write: usize = 0;
        for (self.items, 0..) |*item, order| {
            const candidate = item.filter_text orelse item.label;
            const normal = fuzzy.score(query, candidate);
            if (normal orelse correctionScore(query, candidate)) |score| {
                ranked[write] = .{ .item = item.*, .score = score, .correction = normal == null, .order = order };
                write += 1;
            } else {
                item.deinit(self.allocator);
            }
        }
        std.mem.sort(RankedItem, ranked[0..write], {}, struct {
            fn lessThan(_: void, a: RankedItem, b: RankedItem) bool {
                if (a.correction != b.correction) return !a.correction;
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
                if (a.score != b.score) return a.score > b.score;
                return a.order < b.order;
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
// Fallback matching is ASCII identifier-only and bounded independently of the
// generic scorer. Never truncate UTF-8 into byte-level typo candidates.
const max_correction_len = 64;

fn asciiIdentifier(text: []const u8) bool {
    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

fn correctionScore(query: []const u8, candidate: []const u8) ?fuzzy.Score {
    if (query.len > max_correction_len or candidate.len > max_correction_len) return null;
    if (!asciiIdentifier(query) or !asciiIdentifier(candidate)) return null;
    var best: ?fuzzy.Score = null;
    // Drop at most two leading extra characters, requiring a substantial
    // contiguous candidate prefix (e.g. pytorch -> torch, without special names).
    for (1..3) |extra| {
        if (query.len < extra + 3) continue;
        const suffix = query[extra..];
        if (candidate.len < suffix.len) continue;
        if (std.ascii.eqlIgnoreCase(suffix, candidate[0..suffix.len])) {
            best = 120 - @as(fuzzy.Score, @intCast(extra * 16 + @min(candidate.len - suffix.len, 16)));
        }
    }
    // Short identifiers cannot justify a typo. Longer ones allow two edits,
    // but only against a similarly-sized prefix, never an arbitrary substring.
    if (query.len < 4 or candidate.len < 4) return best;
    const limit: u8 = if (query.len >= 8) 2 else 1;
    const prefix_len = @min(candidate.len, query.len + limit);
    const infinity: u8 = limit + 1;
    var rows: [3][max_correction_len + 1]u8 = undefined;
    var older = &rows[0];
    var previous = &rows[1];
    var current = &rows[2];
    @memset(previous, infinity);
    for (0..@min(prefix_len, limit) + 1) |j| previous[j] = @intCast(j);
    for (query, 1..) |byte, i| {
        @memset(current, infinity);
        if (i <= limit) current[0] = @intCast(i);
        const first = @max(1, i -| limit);
        const last = @min(prefix_len, i + limit);
        if (first <= last) {
            for (first..last + 1) |j| {
                const same = std.ascii.toLower(byte) == std.ascii.toLower(candidate[j - 1]);
                var distance = @min(previous[j] + 1, current[j - 1] + 1);
                distance = @min(distance, previous[j - 1] + @as(u8, if (same) 0 else 1));
                if (i > 1 and j > 1 and
                    std.ascii.toLower(byte) == std.ascii.toLower(candidate[j - 2]) and
                    std.ascii.toLower(query[i - 2]) == std.ascii.toLower(candidate[j - 1]))
                {
                    distance = @min(distance, older[j - 2] + 1);
                }
                current[j] = @min(distance, infinity);
            }
        }
        const reuse = older;
        older = previous;
        previous = current;
        current = reuse;
    }
    const first = @max(4, query.len - limit);
    if (first <= prefix_len) {
        for (first..prefix_len + 1) |j| {
            if (previous[j] > limit) continue;
            const length_distance = if (j > query.len) j - query.len else query.len - j;
            const score: fuzzy.Score = 112 - @as(fuzzy.Score, @intCast(previous[j] * 24 + length_distance * 4 + @min(candidate.len - j, 16)));
            if (best == null or score > best.?) best = score;
        }
    }
    return best;
}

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
    // Member and scope access: `.`, Rust/C++ `::` and C/C++ `->` list the
    // members with nothing typed after them yet.
    if (line[at - 1] == '.') return true;
    if (at >= 2 and (std.mem.eql(u8, line[at - 2 .. at], "::") or std.mem.eql(u8, line[at - 2 .. at], "->"))) return true;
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
    try std.testing.expect(shouldAutoRequest("Color::", 7));
    try std.testing.expect(shouldAutoRequest("node->", 6));
    try std.testing.expect(!shouldAutoRequest("a:", 2));
    try std.testing.expect(!shouldAutoRequest("a -", 3));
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

fn adoptTestLabels(allocator: std.mem.Allocator, menu: *Menu, labels: []const []const u8) !void {
    const items = try allocator.alloc(protocol.CompletionItem, labels.len);
    var initialized: usize = 0;
    errdefer {
        for (items[0..initialized]) |*item| item.deinit(allocator);
        allocator.free(items);
    }
    for (labels, 0..) |label, i| {
        items[i] = .{ .label = try allocator.dupe(u8, label), .server_rank = @intCast(i) };
        initialized += 1;
    }
    menu.adopt(items, 1, 7, 0);
}

test "normal subsequences always precede suffix corrections" {
    var menu = Menu.init(std.testing.allocator);
    defer menu.deinit();
    try adoptTestLabels(menu.allocator, &menu, &.{ "torch", "p_x_y_t_o_r_c_h", "torchvision", "unrelated" });
    try menu.filterAndRank("pytorch");
    try std.testing.expectEqual(@as(usize, 3), menu.items.len);
    try std.testing.expectEqualStrings("p_x_y_t_o_r_c_h", menu.items[0].label);
    try std.testing.expectEqualStrings("torch", menu.items[1].label);
    try std.testing.expectEqualStrings("torchvision", menu.items[2].label);
}

test "completion corrects ASCII typos transpositions and candidate prefixes" {
    const cases = [_]struct { query: []const u8, candidate: []const u8 }{
        .{ .query = "xtorch", .candidate = "torch" },
        .{ .query = "PYTORCH", .candidate = "torch" },
        .{ .query = "pront", .candidate = "print" },
        .{ .query = "pritn", .candidate = "print" },
        .{ .query = "loggin", .candidate = "logging" },
        .{ .query = "loggni", .candidate = "logging" },
        .{ .query = "loggim", .candidate = "logging_config" },
        .{ .query = "configurtaoin", .candidate = "configuration" },
    };
    for (cases) |case| {
        var menu = Menu.init(std.testing.allocator);
        defer menu.deinit();
        try adoptTestLabels(menu.allocator, &menu, &.{case.candidate});
        try menu.filterAndRank(case.query);
        try std.testing.expectEqual(@as(usize, 1), menu.items.len);
        try std.testing.expectEqualStrings(case.candidate, insertionText(menu.selectedItem().?));
    }
}

test "completion corrections reject short unrelated nonidentifier and Unicode edits" {
    const cases = [_]struct { query: []const u8, candidate: []const u8 }{
        .{ .query = "cat", .candidate = "car" },
        .{ .query = "pyto", .candidate = "to" },
        .{ .query = "pytorch", .candidate = "threading" },
        .{ .query = "törch", .candidate = "torch" },
        .{ .query = "pytorch", .candidate = "törch" },
        .{ .query = "pré", .candidate = "pre" },
        .{ .query = "log-ni", .candidate = "logging" },
        .{ .query = "pytorch", .candidate = "torch" ++ &@as([60]u8, @splat('_')) },
        .{ .query = "x" ++ &@as([64]u8, @splat('a')), .candidate = &@as([64]u8, @splat('a')) },
    };
    for (cases) |case| {
        var menu = Menu.init(std.testing.allocator);
        defer menu.deinit();
        try adoptTestLabels(menu.allocator, &menu, &.{case.candidate});
        try menu.filterAndRank(case.query);
        try std.testing.expect(!menu.visible());
    }
    var menu = Menu.init(std.testing.allocator);
    defer menu.deinit();
    try adoptTestLabels(menu.allocator, &menu, &.{"préfixe"});
    try menu.filterAndRank("pré");
    try std.testing.expectEqualStrings("préfixe", menu.selectedItem().?.label);
}

test "server filter text is authoritative for correction without changing insertion" {
    var menu = Menu.init(std.testing.allocator);
    defer menu.deinit();
    try adoptTestLabels(menu.allocator, &menu, &.{ "torch", "display-only" });
    menu.items[0].filter_text = try menu.allocator.dupe(u8, "unrelated");
    menu.items[1].filter_text = try menu.allocator.dupe(u8, "torch");
    menu.items[1].insert_text = try menu.allocator.dupe(u8, "server insertion");
    try menu.filterAndRank("pytorch");
    try std.testing.expectEqual(@as(usize, 1), menu.items.len);
    try std.testing.expectEqualStrings("display-only", menu.selectedItem().?.label);
    try std.testing.expectEqualStrings("server insertion", insertionText(menu.selectedItem().?));
}

test "module enrichment deduplicates live entries and preserves explicit server edit" {
    var menu = Menu.init(std.testing.allocator);
    defer menu.deinit();
    try adoptTestLabels(menu.allocator, &menu, &.{ "torch", "discarded" });
    const range = protocol.Range{
        .start = .{ .line = 2, .character = 3 },
        .end = .{ .line = 2, .character = 8 },
    };
    menu.items[0].text_edit = .{
        .range = range,
        .new_text = try menu.allocator.dupe(u8, "server replacement"),
        .is_insert_replace = true,
    };
    try menu.filterAndRank("torch");
    try menu.addModules(&.{ "torch", "torch", "torchvision", "torchvision" }, "torch");
    try std.testing.expectEqual(@as(usize, 2), menu.items.len);
    try std.testing.expectEqual(range, menu.items[0].text_edit.?.range);
    try std.testing.expect(menu.items[0].text_edit.?.is_insert_replace);
    try std.testing.expectEqualStrings("server replacement", insertionText(&menu.items[0]));
    try std.testing.expectEqual(@as(?u8, 9), menu.items[1].kind);
    try std.testing.expect(menu.items[1].text_edit == null);
    try std.testing.expectEqualStrings("torchvision", insertionText(&menu.items[1]));
    try menu.filterAndRank("pytorch");
    try menu.addModules(&.{ "torch", "torchvision", "torchaudio" }, "pytorch");
    try menu.filterAndRank("pytorch");
    try std.testing.expectEqual(@as(usize, 3), menu.items.len);
    try std.testing.expectEqualStrings("torch", menu.items[0].label);
    try std.testing.expectEqualStrings("server replacement", insertionText(&menu.items[0]));
}

fn moduleMergeAllocationFailures(allocator: std.mem.Allocator, with_server: bool) !void {
    var menu = Menu.init(allocator);
    defer menu.deinit();
    if (with_server) {
        try adoptTestLabels(allocator, &menu, &.{ "torch", "discarded" });
        menu.items[0].detail = try allocator.dupe(u8, "server detail");
        menu.items[0].filter_text = try allocator.dupe(u8, "torch");
        menu.items[0].sort_text = try allocator.dupe(u8, "001");
        menu.items[0].insert_text = try allocator.dupe(u8, "server insertion");
        const replacement_text = try allocator.dupe(u8, "server replacement");
        menu.items[0].text_edit = .{
            .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 7 } },
            .new_text = replacement_text,
        };
        try menu.filterAndRank("torch");
    }
    const before_items = menu.items;
    const before_storage = menu.storage;
    const before_revision = menu.revision;
    menu.addModules(&.{ "torch", "logging", "logging", "json", "torch" }, "") catch |err| {
        try std.testing.expectEqual(before_items.ptr, menu.items.ptr);
        try std.testing.expectEqual(before_storage.ptr, menu.storage.ptr);
        try std.testing.expectEqual(before_items.len, menu.items.len);
        try std.testing.expectEqual(before_revision, menu.revision);
        if (with_server) try std.testing.expectEqualStrings("server replacement", insertionText(&menu.items[0]));
        return err;
    };
    try std.testing.expectEqual(@as(usize, 3), menu.items.len);
    if (with_server) try std.testing.expectEqualStrings("server replacement", insertionText(&menu.items[0]));
    try menu.addModules(&.{ "torch", "logging", "json" }, "");
    try std.testing.expectEqual(@as(usize, 3), menu.items.len);
    try menu.addModules(&.{ "pathlib", "logging", "pathlib" }, "");
    try std.testing.expectEqual(@as(usize, 4), menu.items.len);
}

test "module enrichment survives every allocation failure with and without server items" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, moduleMergeAllocationFailures, .{true});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, moduleMergeAllocationFailures, .{false});
}

test "correction near ties retain server ranks and sort text after repeated filtering" {
    var menu = Menu.init(std.testing.allocator);
    defer menu.deinit();
    try adoptTestLabels(menu.allocator, &menu, &.{ "prints", "print" });
    try menu.filterAndRank("pritn");
    try std.testing.expectEqualStrings("prints", menu.items[0].label);
    menu.items[0].sort_text = try menu.allocator.dupe(u8, "002");
    menu.items[1].sort_text = try menu.allocator.dupe(u8, "001");
    try menu.filterAndRank("pritn");
    try std.testing.expectEqualStrings("print", menu.items[0].label);
}

test "module enrichment filters cached names before creating completion items" {
    var menu = Menu.init(std.testing.allocator);
    defer menu.deinit();
    try menu.addModules(&.{ "unrelated", "torch", "torchvision", "p_x_y_t_o_r_c_h", "törch" }, "pytorch");
    try std.testing.expectEqual(@as(usize, 3), menu.items.len);
    try menu.filterAndRank("pytorch");
    try std.testing.expectEqualStrings("p_x_y_t_o_r_c_h", menu.items[0].label);
    try std.testing.expectEqualStrings("torch", menu.items[1].label);
    try std.testing.expectEqualStrings("torchvision", menu.items[2].label);
    const revision = menu.revision;
    try menu.addModules(&.{ "car", "dog", "törch" }, "cat");
    try std.testing.expectEqual(revision, menu.revision);
    try std.testing.expectEqual(@as(usize, 3), menu.items.len);
}
