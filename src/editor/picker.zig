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
//!
//! Phase 6: the file list arrives in the background. `FileScan` walks the
//! tree on a worker thread and hands the picker bounded chunks through the
//! core SPSC ring (`src/core/spsc.zig`), so Ctrl+P opens immediately on the
//! cached/incoming results and a scan-count status line shows progress.
//! Every chunk carries a generation tag; a superseded scan's chunks are
//! dropped by comparing tags (risk #6), never by assumption. The walk itself
//! is shared with `scanFiles` (`walkPaths`), so directory pruning, hidden
//! files, symlink behavior, the 20000-file cap and the final sort cannot
//! drift between the synchronous and chunked paths.
const std = @import("std");
const fuzzy = @import("fuzzy.zig");
const spsc = @import("../core/spsc.zig");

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

    /// Opens the file picker with an empty list, so Ctrl+P never waits for a
    /// directory scan: the background `FileScan` fills the list in through
    /// `appendEntries` while the picker stays fully usable.
    pub fn showScanning(self: *Picker) !void {
        try self.show(.files, &[_]Entry{});
    }

    /// Stably appends one completed chunk of background-scan results: new
    /// entries go to the end, then the CURRENT query is re-ranked once.
    /// Nothing already in the list is re-sorted per chunk, and the selection
    /// stays on the same entry across that re-rank instead of jumping back
    /// to the top — a chunk arriving is not a keystroke.
    pub fn appendEntries(self: *Picker, entries: []const Entry) !void {
        if (entries.len == 0) return;
        const anchor: ?[]const u8 = if (self.selected < self.ranked.items.len)
            self.entries.items[self.ranked.items[self.selected].index].text
        else
            null;
        const arena = self.arena.allocator();
        for (entries) |entry| {
            try self.entries.append(self.allocator, .{
                .text = try arena.dupe(u8, entry.text),
                .detail = try arena.dupe(u8, entry.detail),
                .id = entry.id,
            });
        }
        try self.refilter();
        if (anchor) |text| {
            for (self.ranked.items, 0..) |ranked, i| {
                if (std.mem.eql(u8, self.entries.items[ranked.index].text, text)) {
                    self.selected = i;
                    self.scrollToSelection();
                    return;
                }
            }
        }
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
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    _ = try walkPaths(allocator, io, root, &paths, null, null);
    std.mem.sort([]const u8, paths.items, {}, lessThanPath);
    return paths.toOwnedSlice(allocator);
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The walk behind `scanFiles`, shared verbatim with the background
/// `FileScan` worker so directory pruning, hidden-file handling, the
/// walkSelectively symlink behavior and the `max_files` cap cannot drift
/// between the synchronous and chunked paths. Returns whether the cap cut
/// the walk short. `progress`, when given, is the worker's live file counter
/// for the status line; `owner`, when given, turns a stop or a queued
/// superseding request into `error.Cancelled` — a scan the picker no longer
/// wants.
fn walkPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    paths: *std.ArrayList([]const u8),
    progress: ?*std.atomic.Value(u32),
    owner: ?*const FileScan,
) !bool {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);

    var capped = false;
    var walker = try dir.walkSelectively(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (owner) |scan| {
            if (scan.stop.load(.acquire) or scan.requests.count() > 0)
                return error.Cancelled;
        }
        switch (entry.kind) {
            .directory => if (!skipDir(entry.basename)) try walker.enter(io, entry),
            .file => {
                if (paths.items.len >= max_files) {
                    capped = true;
                    break;
                }
                const copy = try allocator.dupe(u8, entry.path);
                // Display convention: forward slashes on every platform
                // (Windows' walker yields backslashes). Linux filenames may
                // legally contain a backslash, so this is Windows-only.
                if (@import("builtin").os.tag == .windows) {
                    for (copy) |*c| {
                        if (c.* == '\\') c.* = '/';
                    }
                }
                try paths.append(allocator, copy);
                if (progress) |counter| counter.store(@intCast(paths.items.len), .monotonic);
            },
            else => {},
        }
    }
    return capped;
}

/// One chunk of a background scan, handed from the worker to the frame
/// thread through the SPSC ring. The worker allocates `paths` and every
/// string in it; the consumer adopts or frees each exactly once. The final
/// marker carries no paths (a failed scan merges nothing, exactly like the
/// synchronous `null` cache that made the next open retry).
pub const Chunk = struct {
    generation: u64,
    paths: [][]const u8,
    final: bool = false,
    failed: bool = false,
    capped: bool = false,
};

/// Worker-thread idle poll, backing off exactly like the highlighter's
/// worker; the rings are lock-free, so this replaces a semaphore.
const idle_poll_min_ns: u64 = 1 * std.time.ns_per_ms;
const idle_poll_max_ns: u64 = 50 * std.time.ns_per_ms;

/// Clock sleep without an Io instance (worker-thread idle wait); the raw
/// syscall, so no libc dependency rides along.
extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;

fn sleepNs(ns: u64) void {
    if (@import("builtin").os.tag == .windows) {
        Sleep(@intCast(ns / 1_000_000));
        return;
    }
    var request: std.os.linux.timespec = .{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    var remaining: std.os.linux.timespec = undefined;
    _ = std.os.linux.nanosleep(&request, &remaining);
}

/// Background directory scan for the picker: Ctrl+P never blocks on it.
///
/// The worker walks `root` (same pruning, cap and sort as `scanFiles` —
/// they share `walkPaths`), then hands the sorted list to the frame thread
/// in bounded chunks through the SPSC result ring. The frame thread calls
/// `poll` once per frame: chunks whose generation no longer matches are
/// freed and dropped (risk #6), the rest merge by stable append, so the
/// merged cache is exactly the synchronous scan's list. `scanned` is a plain
/// atomic the frame thread reads for the live "scanning… N" status.
///
/// Ownership: the frame thread creates the scan and keeps it at one address
/// for the session (the worker retains pointers into the rings, like
/// `persistence.Journal`); `destroy` stops and joins the worker, then frees
/// everything both sides may still own.
pub const FileScan = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []u8,

    // -- handoff (frame thread <-> worker) --------------------------------
    requests: spsc.Spsc(u64, request_capacity) = .{},
    results: spsc.Spsc(Chunk, result_capacity) = .{},
    /// Frame -> worker: set by `destroy` to end the poll loop.
    stop: std.atomic.Value(bool) = .init(false),
    /// Live file count of the in-flight walk; worker writes, frame reads.
    scanned: std.atomic.Value(u32) = .init(0),
    /// Spawned by `create` when threaded; joined by `destroy`.
    thread: ?std.Thread = null,

    // -- owner (frame thread) state below ---------------------------------
    /// Bumped by every `rescan`; the tag every chunk carries.
    generation: u64 = 0,
    /// A rescan the request ring could not take yet; `poll` keeps trying.
    pending_request: ?u64 = null,
    /// Merged paths of the current generation, sorted; owned here.
    cache: std.ArrayList([]const u8) = .empty,
    cache_generation: u64 = 0,
    complete_generation: ?u64 = null,
    failed: bool = false,
    capped: bool = false,

    /// Chunking of the sorted list; chunks arrive over several frames so
    /// ingestion and the per-chunk re-rank never blow a frame budget.
    pub const chunk_paths: usize = 256;
    const request_capacity = 4;
    const result_capacity = 8;

    /// Prepares a scan of `root`. With `threaded` — the editor's choice —
    /// the worker spawns right away and generation 1 begins immediately, so
    /// the first Ctrl+P usually opens on a finished cache. Tests pass
    /// `false` and drive `scanOnce` themselves.
    pub fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        root: []const u8,
        threaded: bool,
    ) !*FileScan {
        const self = try allocator.create(FileScan);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .root = try allocator.dupe(u8, root) };
        errdefer allocator.free(self.root);
        if (threaded) {
            self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
            self.rescan();
        }
        return self;
    }

    pub fn destroy(self: *FileScan) void {
        if (self.thread) |thread| {
            self.stop.store(true, .release);
            thread.join();
            self.thread = null;
        }
        while (self.results.pop()) |chunk| self.freeChunk(chunk);
        self.freeCache();
        self.cache.deinit(self.allocator);
        self.allocator.free(self.root);
        self.allocator.destroy(self);
    }

    /// Supersedes any in-flight scan: bumps the generation, clears the
    /// merged cache and asks the worker to rescan. Stale chunks are dropped
    /// by generation in `poll`. Rescan triggers stay what they were before
    /// the background scan: session start, and a retry after a failed scan.
    pub fn rescan(self: *FileScan) void {
        self.generation += 1;
        self.complete_generation = null;
        self.failed = false;
        self.capped = false;
        self.freeCache();
        self.cache_generation = 0;
        self.requests.push(self.generation) catch {
            self.pending_request = self.generation;
        };
    }

    /// Retries a failed scan — the same "no cache → scan again on the next
    /// open" rule the synchronous picker had. A scan in flight or a
    /// completed cache is never restarted.
    pub fn retry(self: *FileScan) void {
        if (self.failed) self.rescan();
    }

    pub fn complete(self: *const FileScan) bool {
        return if (self.complete_generation) |generation|
            generation == self.generation and !self.failed
        else
            false;
    }

    pub fn paths(self: *const FileScan) []const []const u8 {
        return self.cache.items;
    }

    pub fn progress(self: *const FileScan) u32 {
        return self.scanned.load(.monotonic);
    }

    /// Status for the picker's count slot while the scan is the news; null
    /// when the ordinary "{matches}/{entries}" display says it all.
    pub fn statusText(self: *const FileScan, buf: []u8) ?[]const u8 {
        if (self.failed) return "could not scan this directory";
        if (self.complete()) {
            if (!self.capped) return null;
            return std.fmt.bufPrint(buf, "capped at {d} files", .{max_files}) catch null;
        }
        return std.fmt.bufPrint(buf, "scanning… {d} files", .{self.progress()}) catch null;
    }

    /// Frame thread, once per frame: drains the result ring, drops chunks
    /// from superseded generations and merges the rest by stable append.
    /// Returns the paths that became part of the list this call — borrowed
    /// until the next `poll` or `rescan` (appending may reallocate the
    /// cache), so the caller feeds them to `Picker.appendEntries` at once.
    pub fn poll(self: *FileScan) !?[]const []const u8 {
        if (self.pending_request) |generation| {
            if (self.requests.push(generation)) {
                self.pending_request = null;
            } else |_| {}
        }
        const before = self.cache.items.len;
        while (self.results.pop()) |chunk| {
            // Superseded while in flight (risk #6): merge nothing, free it.
            if (chunk.generation != self.generation) {
                self.freeChunk(chunk);
                continue;
            }
            if (self.cache_generation != self.generation) {
                self.freeCache();
                self.cache_generation = self.generation;
            }
            self.cache.ensureUnusedCapacity(self.allocator, chunk.paths.len) catch {
                self.freeChunk(chunk);
                return error.OutOfMemory;
            };
            for (chunk.paths) |path| self.cache.appendAssumeCapacity(path);
            if (chunk.paths.len > 0) self.allocator.free(chunk.paths);
            if (chunk.final) {
                self.complete_generation = chunk.generation;
                self.capped = chunk.capped;
                self.failed = chunk.failed;
                if (chunk.failed) self.freeCache();
            }
        }
        if (self.cache.items.len == before) return null;
        return self.cache.items[before..];
    }

    /// One full scan of `root` for `generation`, chunk by chunk into the
    /// result ring: the worker body without the idle loop, so tests drive it
    /// deterministically. It waits on the ring only while the frame thread
    /// keeps draining (a dropped chunk would silently lose entries), and it
    /// discards everything the moment a newer request is queued or `destroy`
    /// stops the worker.
    pub fn scanOnce(self: *FileScan, generation: u64) void {
        self.scanned.store(0, .monotonic);
        var collected: std.ArrayList([]const u8) = .empty;
        defer collected.deinit(self.allocator);
        const capped = walkPaths(
            self.allocator,
            self.io,
            self.root,
            &collected,
            &self.scanned,
            self,
        ) catch |err| {
            for (collected.items) |path| self.allocator.free(path);
            if (err != error.Cancelled) self.pushFinal(generation, true, false);
            return;
        };
        self.deliver(generation, &collected, capped);
    }

    fn deliver(self: *FileScan, generation: u64, collected: *std.ArrayList([]const u8), capped: bool) void {
        if (collected.items.len == 0) {
            self.pushFinal(generation, false, capped);
            return;
        }
        // The deterministic order: exactly what `scanFiles` returns.
        std.mem.sort([]const u8, collected.items, {}, lessThanPath);
        var index: usize = 0;
        while (index < collected.items.len) {
            const end = @min(index + chunk_paths, collected.items.len);
            const chunk = self.allocator.alloc([]const u8, end - index) catch {
                for (collected.items[index..]) |path| self.allocator.free(path);
                self.pushFinal(generation, true, false);
                return;
            };
            // The strings move to the chunk; the list shell stays behind.
            @memcpy(chunk, collected.items[index..end]);
            index = end;
            while (true) {
                self.results.push(.{ .generation = generation, .paths = chunk }) catch {
                    // The frame thread keeps draining; wait rather than
                    // drop, a dropped chunk would silently lose entries. A
                    // stop or a queued superseding request ends the wait.
                    if (self.stop.load(.acquire) or self.requests.count() > 0) {
                        for (chunk) |path| self.allocator.free(path);
                        self.allocator.free(chunk);
                        for (collected.items[index..]) |path| self.allocator.free(path);
                        return;
                    }
                    sleepNs(idle_poll_min_ns);
                    continue;
                };
                break;
            }
        }
        self.pushFinal(generation, false, capped);
    }

    fn pushFinal(self: *FileScan, generation: u64, failed: bool, capped: bool) void {
        while (true) {
            self.results.push(.{
                .generation = generation,
                .paths = &.{},
                .final = true,
                .failed = failed,
                .capped = capped,
            }) catch {
                if (self.stop.load(.acquire) or self.requests.count() > 0) return;
                sleepNs(idle_poll_min_ns);
                continue;
            };
            break;
        }
    }

    fn freeChunk(self: *FileScan, chunk: Chunk) void {
        for (chunk.paths) |path| self.allocator.free(path);
        if (chunk.paths.len > 0) self.allocator.free(chunk.paths);
    }

    fn freeCache(self: *FileScan) void {
        for (self.cache.items) |path| self.allocator.free(path);
        self.cache.clearRetainingCapacity();
    }

    fn workerMain(self: *FileScan) void {
        var idle_ns = idle_poll_min_ns;
        while (!self.stop.load(.acquire)) {
            if (self.takeRequest()) |generation| {
                idle_ns = idle_poll_min_ns;
                self.scanOnce(generation);
            } else {
                sleepNs(idle_ns);
                idle_ns = @min(idle_ns * 2, idle_poll_max_ns);
            }
        }
    }

    /// Pops every queued request and keeps the newest: the owner bumps the
    /// generation before each push, so the largest tag is the only live one.
    fn takeRequest(self: *FileScan) ?u64 {
        var newest: ?u64 = null;
        while (self.requests.pop()) |generation| newest = generation;
        return newest;
    }
};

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

// --- background scan (Phase 6) ---------------------------------------------

fn testRealPath(buf: []u8, tmp: *std.testing.TmpDir) ![]const u8 {
    const len = try tmp.dir.realPath(testing.io, buf);
    return buf[0..len];
}

/// A tree exercising the shared walk semantics: nested directories, a hidden
/// directory, a hidden file and a pruned one.
fn testSeedTree(tmp: *std.testing.TmpDir) !void {
    try tmp.dir.createDirPath(testing.io, "src/editor");
    try tmp.dir.createDirPath(testing.io, "src/gpu");
    try tmp.dir.createDirPath(testing.io, ".hidden");
    try tmp.dir.createDirPath(testing.io, "zig-out/bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "README.md", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/main.zig", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/editor/picker.zig", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/gpu/vulkan.zig", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zig-out/bin/nitro", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".hidden/secret.zig", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".dotfile", .data = "" });
}

const test_tree_paths = [_][]const u8{
    ".dotfile",
    "README.md",
    "src/editor/picker.zig",
    "src/gpu/vulkan.zig",
    "src/main.zig",
};

fn testFreePaths(a: std.mem.Allocator, paths: [][]const u8) void {
    for (paths) |path| a.free(path);
    a.free(paths);
}

fn testChunk(a: std.mem.Allocator, paths: []const []const u8) ![][]const u8 {
    const chunk = try a.alloc([]const u8, paths.len);
    for (paths, 0..) |path, i| chunk[i] = try a.dupe(u8, path);
    return chunk;
}

test "chunked delivery merges the same list as a synchronous scan" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testSeedTree(&tmp);
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try testRealPath(&root_buf, &tmp);

    const expected = try scanFiles(a, testing.io, root);
    defer testFreePaths(a, expected);

    var scan = try FileScan.create(a, testing.io, root, false);
    defer scan.destroy();
    try testing.expectEqual(@as(?[]const []const u8, null), try scan.poll()); // not started
    scan.rescan(); // the worker's request, driven synchronously here
    scan.scanOnce(scan.takeRequest().?);

    const fresh = try scan.poll();

    // The sorted chunk order must equal the synchronous scan's order.
    try testing.expect(fresh != null);
    try testing.expect(scan.complete());
    try testing.expect(!scan.capped);
    try testing.expectEqual(@as(usize, test_tree_paths.len), scan.paths().len);
    // The worker already delivered in sorted order, so the chunk fed to the
    // picker is the same order a synchronous scan would have produced.
    for (expected, scan.paths()) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqual(@as(usize, test_tree_paths.len), fresh.?.len);
    // Pruning and hidden-file handling agree with the synchronous walk.
    for (fresh.?, test_tree_paths) |got, want| try testing.expectEqualStrings(want, got);
}

test "synthetic chunks merge in order and a stale generation is dropped" {
    const a = testing.allocator;
    var scan = try FileScan.create(a, testing.io, ".", false);
    defer scan.destroy();
    scan.rescan(); // generation 1
    _ = scan.takeRequest();

    // Two chunks plus the final marker, in the worker's sorted order.
    try scan.results.push(.{ .generation = 1, .paths = try testChunk(a, &.{ "b.zig", "c.zig" }) });
    try scan.results.push(.{ .generation = 1, .paths = try testChunk(a, &.{"d.zig"}) });
    try scan.results.push(.{ .generation = 1, .paths = &.{}, .final = true });

    const fresh = (try scan.poll()).?;
    try testing.expect(scan.complete());
    try testing.expectEqual(@as(usize, 3), fresh.len);
    try testing.expectEqualStrings("b.zig", fresh[0]);
    try testing.expectEqualStrings("c.zig", fresh[1]);
    try testing.expectEqualStrings("d.zig", fresh[2]);

    // A late chunk from a superseded generation merges nothing — and its
    // strings are freed, not leaked.
    try scan.results.push(.{ .generation = 0, .paths = try testChunk(a, &.{"a.zig"}) });
    try testing.expectEqual(@as(?[]const []const u8, null), try scan.poll());
    try testing.expectEqual(@as(usize, 3), scan.paths().len);
}

test "cancel-then-rescan leaves no duplicates and no lost entries" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testSeedTree(&tmp);
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try testRealPath(&root_buf, &tmp);

    var scan = try FileScan.create(a, testing.io, root, false);
    defer scan.destroy();

    // Generation 1 completes into the ring but is superseded before the
    // frame thread ever polls it.
    scan.rescan();
    scan.scanOnce(scan.takeRequest().?);
    scan.rescan(); // generation 2: bump, cache clear, queued request

    // Everything from generation 1 is stale: dropped by generation.
    try testing.expectEqual(@as(?[]const []const u8, null), try scan.poll());
    try testing.expect(!scan.complete());
    try testing.expectEqual(@as(usize, 0), scan.paths().len);

    // The superseding scan delivers the full tree exactly once.
    scan.scanOnce(scan.takeRequest().?);
    while (try scan.poll()) |_| {}
    try testing.expect(scan.complete());
    const expected = try scanFiles(a, testing.io, root);
    defer testFreePaths(a, expected);
    try testing.expectEqual(@as(usize, expected.len), scan.paths().len);
    for (expected, scan.paths()) |want, got| try testing.expectEqualStrings(want, got);
}

test "a superseded generation aborts its walk without pushing chunks" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testSeedTree(&tmp);
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try testRealPath(&root_buf, &tmp);

    var scan = try FileScan.create(a, testing.io, root, false);
    defer scan.destroy();
    scan.rescan(); // generation 1, queued
    scan.rescan(); // generation 2 supersedes it before the worker looked

    // A scan for the superseded generation sees the queued newer request and
    // cancels immediately: no chunks, no final marker.
    scan.scanOnce(1);
    try testing.expectEqual(@as(?[]const []const u8, null), try scan.poll());

    // The worker itself only ever picks the newest request.
    try testing.expectEqual(@as(u64, 2), scan.takeRequest().?);
    scan.scanOnce(2);
    while (try scan.poll()) |_| {}
    try testing.expect(scan.complete());
    try testing.expectEqual(@as(usize, test_tree_paths.len), scan.paths().len);
    for (test_tree_paths, scan.paths()) |want, got| try testing.expectEqualStrings(want, got);
}

test "a failed scan merges nothing and retries on the next open" {
    const a = testing.allocator;
    var scan = try FileScan.create(a, testing.io, "/definitely/not/a/dir", false);
    defer scan.destroy();
    scan.rescan();
    scan.scanOnce(scan.takeRequest().?);
    // The failed final marker is what tells the frame thread; it merges
    // nothing, like the synchronous scan's null cache.
    try testing.expectEqual(@as(?[]const []const u8, null), try scan.poll());

    try testing.expect(scan.failed);
    try testing.expect(!scan.complete());
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "could not scan this directory",
        scan.statusText(&buf).?,
    );

    // Today's semantics: the next open scans again.
    scan.retry();
    try testing.expect(!scan.failed);
}

test "the threaded worker delivers every file through bounded chunks" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // More files than one chunk holds and more chunks than the ring does, so
    // the worker waits on the frame thread's drain instead of dropping.
    const file_count = FileScan.result_capacity * FileScan.chunk_paths + 1;
    var name_buf: [16]u8 = undefined;
    for (0..file_count) |i| {
        const name = std.fmt.bufPrint(&name_buf, "f{d:0>6}.zig", .{i}) catch unreachable;
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "" });
    }
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try testRealPath(&root_buf, &tmp);

    var scan = try FileScan.create(a, testing.io, root, true);
    defer scan.destroy();

    var polls: usize = 0;
    while (!scan.complete()) {
        _ = try scan.poll();
        polls += 1;
        if (polls > 10_000) return error.TestUnexpectedResult; // stuck scan
        sleepNs(std.time.ns_per_ms);
    }
    try testing.expect(polls > 1); // the file count is delivered in chunks
    try testing.expectEqual(file_count, scan.paths().len);
    try testing.expectEqual(@as(u32, file_count), scan.progress());
    // Deterministic order: identical to the synchronous scan of the tree.
    const expected = try scanFiles(a, testing.io, root);
    defer testFreePaths(a, expected);
    for (expected, scan.paths()) |want, got| try testing.expectEqualStrings(want, got);
}

test "appendEntries stably appends chunks, re-ranks the current query and keeps the selection" {
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    try picker.showScanning();
    try testing.expect(picker.open);
    try testing.expectEqual(@as(usize, 0), picker.matchCount());

    // Typing filters what has arrived; with nothing arrived, nothing matches.
    try picker.insertText("o");
    try testing.expectEqual(@as(usize, 0), picker.matchCount());

    try picker.appendEntries(&[_]Entry{
        .{ .text = "aone.zig" },
        .{ .text = "btwo.zig" },
    });
    try testing.expectEqual(@as(usize, 2), picker.matchCount());
    picker.move(1);
    try testing.expectEqualStrings("btwo.zig", picker.selectedEntry().?.text);

    // A chunk arriving is not a keystroke: the selection stays on btwo.zig.
    try picker.appendEntries(&[_]Entry{
        .{ .text = "cthree.zig" },
        .{ .text = "dfour.zig" },
    });
    try testing.expectEqual(@as(usize, 3), picker.matchCount()); // only "o" matches
    try testing.expectEqualStrings("btwo.zig", picker.selectedEntry().?.text);

    // Widening back shows the stable append order: chunk 1 then chunk 2.
    try picker.backspace();
    try testing.expectEqual(@as(usize, 4), picker.matchCount());
    try testing.expectEqualStrings("aone.zig", picker.selectedEntry().?.text);
    try testing.expectEqualStrings("cthree.zig", picker.entries.items[2].text);

    // One show() with everything up front ranks identically to the chunked
    // arrival — the chunked merge is the same list.
    var whole = Picker.init(testing.allocator);
    defer whole.deinit();
    try whole.show(.files, &[_]Entry{
        .{ .text = "aone.zig" },
        .{ .text = "btwo.zig" },
        .{ .text = "cthree.zig" },
        .{ .text = "dfour.zig" },
    });
    try testing.expectEqual(whole.ranked.items.len, picker.ranked.items.len);
    for (whole.ranked.items, picker.ranked.items) |want, got| {
        try testing.expectEqual(want.index, got.index);
        try testing.expectEqual(want.score, got.score);
    }
}
