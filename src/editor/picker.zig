//! editor/picker — the overlay list behind Ctrl+P (files) and M-x (commands).
//!
//! One widget, two sources. It owns a query string, a set of entries, and a
//! ranked view of them; everything else (drawing, key bindings, what an
//! accepted entry does) belongs to the runner. That split is what lets the
//! whole interaction — typing, ranking, moving the selection, scrolling the
//! window — be tested without a window.
//!
//! Ranking is `fuzzy.score`, so `ve.c` finds `vector.cpp`, and ties break
//! toward the shorter path. Entries are re-ranked on every keystroke: the
//! cheap subsequence test rejects most candidates before the scoring pass, so
//! a few thousand files stay comfortably inside a frame.
const std = @import("std");
const fuzzy = @import("fuzzy.zig");

pub const Kind = enum { files, buffers, commands };

pub const Entry = struct {
    /// Matched and displayed.
    text: []const u8,
    /// Right-aligned hint: a key binding, a directory, a description.
    detail: []const u8 = "",
    /// Caller payload — a command's action, a file's index.
    id: u32 = 0,
};

pub const Ranked = struct { index: u32, score: fuzzy.Score };

pub const Picker = struct {
    allocator: std.mem.Allocator,
    /// Owns the entry strings, so a caller can hand over a temporary list.
    arena: std.heap.ArenaAllocator,
    open: bool = false,
    kind: Kind = .files,
    query: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    ranked: std.ArrayList(Ranked) = .empty,
    /// Index into `ranked`, not into `entries`.
    selected: usize = 0,
    /// First visible row, so the selection can move past the window.
    scroll: usize = 0,

    /// Rows drawn at once. The list scrolls; the panel does not grow.
    pub const max_visible: usize = 12;

    pub fn init(allocator: std.mem.Allocator) Picker {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Picker) void {
        self.query.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.ranked.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Opens with a fresh entry set, copied into the picker's arena. The query
    /// starts empty, which shows the source list in its own order.
    pub fn show(self: *Picker, kind: Kind, entries: []const Entry) !void {
        _ = self.arena.reset(.retain_capacity);
        self.entries.clearRetainingCapacity();
        self.query.clearRetainingCapacity();
        const arena = self.arena.allocator();
        for (entries) |entry| {
            try self.entries.append(self.allocator, .{
                .text = try arena.dupe(u8, entry.text),
                .detail = try arena.dupe(u8, entry.detail),
                .id = entry.id,
            });
        }
        self.kind = kind;
        self.open = true;
        self.selected = 0;
        self.scroll = 0;
        try self.refilter();
    }

    pub fn hide(self: *Picker) void {
        self.open = false;
        self.query.clearRetainingCapacity();
    }

    pub fn insertText(self: *Picker, bytes: []const u8) !void {
        try self.query.appendSlice(self.allocator, bytes);
        try self.refilter();
    }

    /// Deletes one codepoint, so a multi-byte character does not leave a
    /// broken tail in the query.
    pub fn backspace(self: *Picker) !void {
        if (self.query.items.len == 0) return;
        var cut = self.query.items.len - 1;
        while (cut > 0 and (self.query.items[cut] & 0xC0) == 0x80) cut -= 1;
        self.query.shrinkRetainingCapacity(cut);
        try self.refilter();
    }

    /// Moves the selection, clamped at both ends (no wrap: a list that jumps
    /// from the bottom to the top under a held key is disorienting).
    pub fn move(self: *Picker, delta: isize) void {
        if (self.ranked.items.len == 0) return;
        const last = self.ranked.items.len - 1;
        if (delta < 0) {
            const step: usize = @intCast(-delta);
            self.selected = if (self.selected > step) self.selected - step else 0;
        } else {
            self.selected = @min(self.selected + @as(usize, @intCast(delta)), last);
        }
        self.scrollToSelection();
    }

    fn scrollToSelection(self: *Picker) void {
        if (self.selected < self.scroll) self.scroll = self.selected;
        if (self.selected >= self.scroll + max_visible)
            self.scroll = self.selected - max_visible + 1;
    }

    pub fn selectedEntry(self: *const Picker) ?Entry {
        if (self.selected >= self.ranked.items.len) return null;
        return self.entries.items[self.ranked.items[self.selected].index];
    }

    /// Rows to draw: `ranked[first .. first + count]`.
    pub fn window(self: *const Picker) struct { first: usize, count: usize } {
        const count = @min(max_visible, self.ranked.items.len -| self.scroll);
        return .{ .first = self.scroll, .count = count };
    }

    pub fn matchCount(self: *const Picker) usize {
        return self.ranked.items.len;
    }

    fn refilter(self: *Picker) !void {
        self.ranked.clearRetainingCapacity();
        for (self.entries.items, 0..) |entry, i| {
            const s = fuzzy.score(self.query.items, entry.text) orelse continue;
            try self.ranked.append(self.allocator, .{ .index = @intCast(i), .score = s });
        }
        // Highest score first; equal scores keep source order, so an unfiltered
        // list reads exactly as the caller built it.
        std.mem.sort(Ranked, self.ranked.items, {}, struct {
            fn lessThan(_: void, a: Ranked, b: Ranked) bool {
                if (a.score != b.score) return a.score > b.score;
                return a.index < b.index;
            }
        }.lessThan);
        self.selected = 0;
        self.scroll = 0;
    }
};

/// Directories a file picker must never walk into. `.git` alone holds more
/// entries than the repository it belongs to.
const skipped_dirs = [_][]const u8{ "zig-out", "node_modules", "target" };
/// Ceiling on a scan, so opening the picker in a home directory cannot hang.
pub const max_files: usize = 20000;

fn skipDir(name: []const u8) bool {
    if (name.len != 0 and name[0] == '.') return true;
    for (skipped_dirs) |dir| {
        if (std.mem.eql(u8, dir, name)) return true;
    }
    return false;
}

/// Every file under `root`, as paths relative to it, sorted. Sorting is what
/// makes an empty query show a stable list, and makes the scan reproducible.
/// The caller owns the returned slice and each path.
pub fn scanFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
) ![][]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);

    var paths: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    var walker = try dir.walkSelectively(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => if (!skipDir(entry.basename)) try walker.enter(io, entry),
            .file => {
                if (paths.items.len >= max_files) break;
                try paths.append(allocator, try allocator.dupe(u8, entry.path));
            },
            else => {},
        }
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return paths.toOwnedSlice(allocator);
}

const testing = std.testing;

fn testEntries() [4]Entry {
    return .{
        .{ .text = "src/gpu/vulkan.zig", .id = 0 },
        .{ .text = "src/editor/run.zig", .id = 1 },
        .{ .text = "vector.cpp", .id = 2 },
        .{ .text = "README.md", .id = 3 },
    };
}

test "an empty query keeps every entry in source order" {
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const entries = testEntries();
    try picker.show(.files, &entries);

    try testing.expect(picker.open);
    try testing.expectEqual(@as(usize, 4), picker.matchCount());
    try testing.expectEqualStrings("src/gpu/vulkan.zig", picker.selectedEntry().?.text);
    try testing.expectEqual(@as(usize, 0), picker.window().first);
    try testing.expectEqual(@as(usize, 4), picker.window().count);
}

test "typing filters and ranks; ve.c finds vector.cpp" {
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const entries = testEntries();
    try picker.show(.files, &entries);

    try picker.insertText("ve.c");
    try testing.expectEqual(@as(usize, 1), picker.matchCount());
    try testing.expectEqualStrings("vector.cpp", picker.selectedEntry().?.text);

    // Backspacing re-widens the result set and resets the selection.
    try picker.backspace();
    try testing.expect(picker.matchCount() >= 1);
    try testing.expectEqual(@as(usize, 0), picker.selected);

    // A query nothing matches leaves no selection rather than a stale one.
    try picker.insertText("qqqq");
    try testing.expectEqual(@as(usize, 0), picker.matchCount());
    try testing.expectEqual(@as(?Entry, null), picker.selectedEntry());
}

test "selection is clamped at both ends and never wraps" {
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const entries = testEntries();
    try picker.show(.files, &entries);

    picker.move(-1);
    try testing.expectEqual(@as(usize, 0), picker.selected);
    picker.move(1);
    try testing.expectEqual(@as(usize, 1), picker.selected);
    picker.move(100);
    try testing.expectEqual(@as(usize, 3), picker.selected);
    picker.move(1);
    try testing.expectEqual(@as(usize, 3), picker.selected);
}

test "the visible window scrolls to follow a selection past its end" {
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    var many: [40]Entry = undefined;
    var names: [40][8]u8 = undefined;
    for (&many, 0..) |*entry, i| {
        entry.* = .{ .text = std.fmt.bufPrint(&names[i], "f{d}.zig", .{i}) catch unreachable };
    }
    try picker.show(.files, &many);

    try testing.expectEqual(@as(usize, Picker.max_visible), picker.window().count);
    picker.move(@intCast(Picker.max_visible)); // one past the window
    try testing.expectEqual(@as(usize, 1), picker.window().first);
    try testing.expectEqual(@as(usize, Picker.max_visible), picker.window().count);
    picker.move(-100);
    try testing.expectEqual(@as(usize, 0), picker.window().first);
}

test "backspace deletes whole codepoints" {
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const entries = [_]Entry{.{ .text = "naïve.zig" }};
    try picker.show(.files, &entries);
    try picker.insertText("naï");
    try testing.expectEqual(@as(usize, 4), picker.query.items.len); // ï is two bytes
    try picker.backspace();
    try testing.expectEqualStrings("na", picker.query.items);
}

test "show replaces the previous entry set and its strings" {
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    {
        var scratch: [32]u8 = undefined;
        const owned = try std.fmt.bufPrint(&scratch, "temporary.zig", .{});
        const entries = [_]Entry{.{ .text = owned }};
        try picker.show(.files, &entries);
        @memset(&scratch, 'X'); // the caller's buffer is reused
    }
    // The picker copied the text, so it is still intact.
    try testing.expectEqualStrings("temporary.zig", picker.entries.items[0].text);

    const commands = [_]Entry{.{ .text = "save", .detail = "Ctrl+S", .id = 7 }};
    try picker.show(.commands, &commands);
    try testing.expectEqual(Kind.commands, picker.kind);
    try testing.expectEqual(@as(usize, 1), picker.entries.items.len);
    try testing.expectEqual(@as(u32, 7), picker.selectedEntry().?.id);
}
