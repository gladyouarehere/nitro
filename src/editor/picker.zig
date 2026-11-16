//! editor/picker — the overlay list behind M-q (files) and M-x (commands).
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
//! core SPSC ring (`src/core/spsc.zig`), so M-q opens immediately on the
//! cached/incoming results and a scan-count status line shows progress.
//! Every chunk carries a generation tag; a superseded scan's chunks are
//! dropped by comparing tags (risk #6), never by assumption. The walk itself
//! is shared with `scanFiles` (`walkPaths`), so directory pruning, hidden
//! files, symlink behavior, the file cap and the final sort cannot
//! drift between the synchronous and chunked paths.
const std = @import("std");
const fuzzy = @import("fuzzy.zig");
const spsc = @import("../core/spsc.zig");

pub const Kind = enum { files, buffers, commands, workspaces, shell_commands, search, references, tags, symbols, languages };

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
    /// Index into `ranked` under the pointer, independent of keyboard selection.
    hovered: ?usize = null,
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
        self.hovered = null;
        self.scroll = 0;
        try self.refilter();
    }

    pub fn hide(self: *Picker) void {
        self.open = false;
        self.hovered = null;
        self.query.clearRetainingCapacity();
    }

    /// Opens the file picker with an empty list, so M-q never waits for a
    /// directory scan: the background `FileScan` fills the list in through
    /// `appendEntries` while the picker stays fully usable.
    pub fn showScanning(self: *Picker) !void {
        try self.show(.files, &[_]Entry{});
    }

    /// Stably appends one completed chunk of background-scan results. Existing
    /// entries keep their scores; only the new paths need fuzzy scoring.
    /// The selection stays on the same entry instead of jumping back to the
    /// top — a chunk arriving is not a keystroke.
    pub fn appendEntries(self: *Picker, entries: []const Entry) !void {
        if (entries.len == 0) return;
        const anchor: ?u32 = if (self.selected < self.ranked.items.len)
            self.ranked.items[self.selected].index
        else
            null;
        const first = self.entries.items.len;
        const ranked_before = self.ranked.items.len;
        const arena = self.arena.allocator();
        for (entries) |entry| {
            try self.entries.append(self.allocator, .{
                .text = try arena.dupe(u8, entry.text),
                .detail = try arena.dupe(u8, entry.detail),
                .id = entry.id,
            });
        }
        for (self.entries.items[first..], first..) |entry, i| {
            const score = self.scoreEntry(entry.text) orelse continue;
            try self.ranked.append(self.allocator, .{ .index = @intCast(i), .score = score });
        }
        if (self.ranked.items.len == ranked_before) return;
        if (!self.rankingQueryIsEmpty()) std.mem.sort(Ranked, self.ranked.items, {}, rankedLessThan);
        self.selected = 0;
        self.scroll = 0;
        if (anchor) |index| {
            for (self.ranked.items, 0..) |ranked, i| {
                if (ranked.index == index) {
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

    /// Loads the selected entry's text into the query for editing without
    /// accepting it. The selection follows the entry — an exact query keeps
    /// matching it, so Enter submits after edits. Shell-command history
    /// uses this: pick first, modify, then run.
    pub fn pick(self: *Picker) !void {
        const entry = self.selectedEntry() orelse return;
        const text = entry.text;
        self.query.clearRetainingCapacity();
        try self.query.appendSlice(self.allocator, text);
        try self.refilter();
        for (self.ranked.items, 0..) |ranked, index| {
            if (std.mem.eql(u8, self.entries.items[ranked.index].text, text)) {
                self.selected = index;
                break;
            }
        }
        self.scrollToSelection();
    }

    /// Selects an entry by its caller-owned id after the list has been shown.
    /// This is used by buffer-history navigation so it follows the exact same
    /// picker acceptance path as a user moving the selection and pressing
    /// Enter.
    pub fn selectId(self: *Picker, id: u32) bool {
        for (self.ranked.items, 0..) |ranked, index| {
            if (self.entries.items[ranked.index].id == id) {
                self.selected = index;
                self.scrollToSelection();
                return true;
            }
        }
        return false;
    }

    /// Rows to draw: `ranked[first .. first + count]`.
    pub fn window(self: *const Picker) struct { first: usize, count: usize } {
        const count = @min(max_visible, self.ranked.items.len -| self.scroll);
        return .{ .first = self.scroll, .count = count };
    }

    pub fn matchCount(self: *const Picker) usize {
        return self.ranked.items.len;
    }

    fn scoreEntry(self: *const Picker, text: []const u8) ?fuzzy.Score {
        return if (self.kind == .files or self.kind == .buffers)
            fuzzy.scoreIgnoringQueryWhitespace(self.query.items, text)
        else
            fuzzy.score(self.query.items, text);
    }

    fn rankingQueryIsEmpty(self: *const Picker) bool {
        if (self.kind != .files and self.kind != .buffers) return self.query.items.len == 0;
        for (self.query.items) |ch| {
            if (!std.ascii.isWhitespace(ch)) return false;
        }
        return true;
    }

    fn refilter(self: *Picker) !void {
        self.ranked.clearRetainingCapacity();
        for (self.entries.items, 0..) |entry, i| {
            const s = self.scoreEntry(entry.text) orelse continue;
            try self.ranked.append(self.allocator, .{ .index = @intCast(i), .score = s });
        }
        // Highest score first; equal scores keep source order, so an unfiltered
        // list reads exactly as the caller built it.
        if (!self.rankingQueryIsEmpty()) std.mem.sort(Ranked, self.ranked.items, {}, rankedLessThan);
        self.selected = 0;
        self.scroll = 0;
    }
};

fn rankedLessThan(_: void, a: Ranked, b: Ranked) bool {
    if (a.score != b.score) return a.score > b.score;
    return a.index < b.index;
}

/// Directories a file picker must never walk into. `.git` alone holds more
/// entries than the repository it belongs to.
const skipped_dirs = [_][]const u8{ "zig-out", "node_modules", "target" };
/// Session persistence sentinels are implementation details, not workspace
/// files. They must stay out of both the picker and the file tree.
const nitro_artifact_suffixes = [_][]const u8{
    ".nitro-lock",
    ".nitro-wal",
    ".nitro-wal.tmp-",
    ".nitro-tmp-",
};
/// Safety ceiling for unusually large roots. esp-idf has over 32,000 source
/// files, so a 20,000-path ceiling silently excluded its later directories.
pub const max_files: usize = 65536;

fn skipDir(name: []const u8) bool {
    if (name.len != 0 and name[0] == '.') return true;
    for (skipped_dirs) |dir| {
        if (std.mem.eql(u8, dir, name)) return true;
    }
    return false;
}

fn isNitroArtifact(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".nitro-lock") or
        std.mem.endsWith(u8, path, ".nitro-wal") or
        std.mem.indexOf(u8, path, ".nitro-wal.tmp-") != null or
        std.mem.indexOf(u8, path, ".nitro-tmp-") != null;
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
    _ = try walkPaths(allocator, io, root, &paths, null, WalkGate{});
    std.mem.sort([]const u8, paths.items, {}, lessThanPath);
    return paths.toOwnedSlice(allocator);
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
/// The walk behind `scanFiles`, shared verbatim with the background
/// `FileScan` and `SearchScan` workers so directory pruning, hidden-file
/// handling, the walkSelectively symlink behavior and the `max_files` cap
/// cannot drift between the synchronous and chunked paths. Returns whether
/// the cap cut the walk short. `progress`, when given, is the worker's live
/// file counter for the status line; `owner` turns a stop or a queued
/// superseding request into `error.Cancelled` — a scan the picker no longer
/// wants. The gate is duck-typed: any scan with a `stop` flag and a
/// `requests` ring qualifies; a synchronous caller passes `WalkGate{}`.
const GateRing = struct {
    items: usize = 0,

    pub fn count(self: *const GateRing) usize {
        return self.items;
    }
};

pub const WalkGate = struct {
    stop: std.atomic.Value(bool) = .init(false),
    requests: GateRing = .{},
};
fn walkPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    paths: *std.ArrayList([]const u8),
    progress: ?*std.atomic.Value(u32),
    owner: anytype,
) !bool {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);

    var capped = false;
    var walker = try dir.walkSelectively(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (owner.stop.load(.acquire) or owner.requests.count() > 0)
            return error.Cancelled;
        switch (entry.kind) {
            .directory => if (!skipDir(entry.basename)) try walker.enter(io, entry),
            .file => {
                if (isNitroArtifact(entry.path)) continue;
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

/// Background directory scan for the picker: M-q never blocks on it.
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
    const ScanRequest = struct {
        generation: u64,
        root: []u8,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    root: []u8,

    // -- handoff (frame thread <-> worker) --------------------------------
    requests: spsc.Spsc(ScanRequest, request_capacity) = .{},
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
    pending_request: ?ScanRequest = null,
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
    /// the first M-q usually opens on a finished cache. Tests pass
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
        if (self.pending_request) |request| self.allocator.free(request.root);
        while (self.requests.pop()) |request| self.allocator.free(request.root);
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
        self.rescanRoot(self.root) catch {
            self.failed = true;
        };
    }

    /// Rescans a different directory without stopping the worker. The root
    /// bytes travel with the request, so an in-flight walk never reads a path
    /// that the frame thread is changing underneath it.
    pub fn rescanRoot(self: *FileScan, root_path: []const u8) !void {
        if (root_path.len == 0 or root_path.len > std.Io.Dir.max_path_bytes)
            return error.InvalidRoot;
        const root = try self.allocator.dupe(u8, root_path);
        errdefer self.allocator.free(root);
        self.generation += 1;
        self.complete_generation = null;
        self.failed = false;
        self.capped = false;
        self.freeCache();
        self.cache_generation = 0;
        const request = ScanRequest{ .generation = self.generation, .root = root };
        self.requests.push(request) catch {
            if (self.pending_request) |old| self.allocator.free(old.root);
            self.pending_request = request;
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
        if (self.pending_request) |request| {
            if (self.requests.push(request)) {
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
        self.scanOnceAt(generation, self.root);
    }

    fn scanOnceAt(self: *FileScan, generation: u64, root: []const u8) void {
        self.scanned.store(0, .monotonic);
        var collected: std.ArrayList([]const u8) = .empty;
        defer collected.deinit(self.allocator);
        const capped = walkPaths(
            self.allocator,
            self.io,
            root,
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
            if (self.takeNewestRequest()) |request| {
                idle_ns = idle_poll_min_ns;
                self.scanOnceAt(request.generation, request.root);
                self.allocator.free(request.root);
            } else {
                sleepNs(idle_ns);
                idle_ns = @min(idle_ns * 2, idle_poll_max_ns);
            }
        }
    }

    /// Pops every queued request and keeps the newest: the owner bumps the
    /// generation before each push, so the largest tag is the only live one.
    /// Test/compatibility seam: consume the newest request and return only
    /// its generation, as the synchronous scan path does not need its root.
    /// The worker uses `takeNewestRequest` so a rescan of another directory
    /// keeps the request-owned root alive until that walk completes.
    fn takeRequest(self: *FileScan) ?u64 {
        const request = self.takeNewestRequest() orelse return null;
        const generation = request.generation;
        self.allocator.free(request.root);
        return generation;
    }

    fn takeNewestRequest(self: *FileScan) ?ScanRequest {
        var newest: ?ScanRequest = null;
        while (self.requests.pop()) |request| {
            if (newest) |old| self.allocator.free(old.root);
            newest = request;
        }
        return newest;
    }
};

/// One matched line of a project-wide text search (M-c).
pub const SearchHit = struct {
    /// Path relative to the search root; owned by the scan's cache.
    path: []u8,
    /// 1-based line number.
    line: u32,
    /// The matched line, trimmed and bounded for display; owned by the cache.
    text: []u8,
};

pub const SearchChunk = struct {
    generation: u64,
    hits: []SearchHit,
    final: bool = false,
    failed: bool = false,
    capped: bool = false,
};

const SearchRequest = struct {
    generation: u64,
    query: []u8,
};

/// Background project-wide text search for the picker (M-c). Plain Zig —
/// no external grep or ripgrep. The worker walks `root` with exactly the
/// pruning and cap of `FileScan` (`walkPaths`), reads each text file up to
/// `max_file_bytes` (binary files are skipped by a zero-byte probe), and
/// hands case-insensitive whole-line matches to the frame thread in bounded
/// chunks through the SPSC ring. A newer query supersedes an in-flight
/// search through the request ring; the same generation-tag discipline the
/// file scan uses drops stale chunks (risk #6).
pub const SearchScan = struct {
    pub const max_matches: usize = 2000;
    pub const max_file_bytes: usize = 1024 * 1024;
    const max_hit_text: usize = 200;
    const chunk_hits: usize = 64;
    /// Flush partial hits at least this often while scanning, so a few
    /// early matches reach the picker long before the walk ends.
    const flush_files: usize = 256;
    const request_capacity = 4;
    const result_capacity = 8;

    allocator: std.mem.Allocator,
    io: std.Io,
    root: []u8,

    requests: spsc.Spsc(SearchRequest, request_capacity) = .{},
    results: spsc.Spsc(SearchChunk, result_capacity) = .{},
    /// Frame -> worker: set by `destroy` to end the poll loop.
    stop: std.atomic.Value(bool) = .init(false),
    /// Live match count of the in-flight search; worker writes, frame reads.
    matched: std.atomic.Value(u32) = .init(0),
    // -- worker-only state below ------------------------------------------
    /// The walk runs once per session; every later query reuses this sorted
    /// path list instead of re-walking the tree per keystroke.
    cached_paths: std.ArrayList([]const u8) = .empty,
    cached_capped: bool = false,
    /// Spawned by `create` when threaded; joined by `destroy`.
    thread: ?std.Thread = null,

    // -- owner (frame thread) state below ---------------------------------
    /// Bumped by every `search`; the tag every chunk carries.
    generation: u64 = 0,
    /// A search the request ring could not take yet; `poll` keeps trying.
    pending_request: ?SearchRequest = null,
    /// Merged hits of the current generation, in file order; owned here.
    hits: std.ArrayList(SearchHit) = .empty,
    hits_generation: u64 = 0,
    complete_generation: ?u64 = null,
    failed: bool = false,
    capped: bool = false,

    pub fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        root: []const u8,
        threaded: bool,
    ) !*SearchScan {
        const self = try allocator.create(SearchScan);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .root = try allocator.dupe(u8, root) };
        errdefer allocator.free(self.root);
        if (threaded) self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        return self;
    }

    pub fn destroy(self: *SearchScan) void {
        if (self.thread) |thread| {
            self.stop.store(true, .release);
            thread.join();
            self.thread = null;
        }
        if (self.pending_request) |request| self.allocator.free(request.query);
        for (self.cached_paths.items) |path| self.allocator.free(path);
        self.cached_paths.deinit(self.allocator);
        while (self.requests.pop()) |request| self.allocator.free(request.query);
        while (self.results.pop()) |chunk| self.freeChunk(chunk);
        self.freeCache();
        self.hits.deinit(self.allocator);
        self.allocator.free(self.root);
        self.allocator.destroy(self);
    }

    /// Supersedes any in-flight search: bumps the generation, clears the
    /// merged hits and queues the new query. An empty query completes
    /// immediately with no matches without touching the filesystem.
    pub fn search(self: *SearchScan, query: []const u8) void {
        self.generation += 1;
        self.complete_generation = null;
        self.failed = false;
        self.capped = false;
        self.freeCache();
        self.hits_generation = 0;
        const copied = self.allocator.dupe(u8, query) catch return;
        const request = SearchRequest{ .generation = self.generation, .query = copied };
        self.requests.push(request) catch {
            if (self.pending_request) |old| self.allocator.free(old.query);
            self.pending_request = request;
        };
    }

    pub fn complete(self: *const SearchScan) bool {
        return if (self.complete_generation) |generation|
            generation == self.generation and !self.failed
        else
            false;
    }

    /// Status for the picker's count slot while the search is the news.
    pub fn statusText(self: *const SearchScan, buf: []u8) ?[]const u8 {
        if (self.failed) return "search failed";
        if (self.complete()) {
            if (!self.capped) return null;
            return std.fmt.bufPrint(buf, "capped at {d} matches", .{max_matches}) catch null;
        }
        return std.fmt.bufPrint(buf, "searching… {d} matches", .{self.matched.load(.monotonic)}) catch null;
    }

    /// Frame thread, once per frame: drains the result ring, drops chunks
    /// from superseded generations and merges the rest by stable append.
    /// Returns the hits that became part of the list this call — borrowed
    /// until the next `poll` or `search` (appending may reallocate the
    /// cache), so the caller turns them into picker entries at once.
    pub fn poll(self: *SearchScan) !?[]const SearchHit {
        if (self.pending_request) |request| {
            if (self.requests.push(request)) {
                self.pending_request = null;
            } else |_| {}
        }
        const before = self.hits.items.len;
        while (self.results.pop()) |chunk| {
            if (chunk.generation != self.generation) {
                self.freeChunk(chunk);
                continue;
            }
            if (self.hits_generation != self.generation) {
                self.freeCache();
                self.hits_generation = self.generation;
            }
            self.hits.ensureUnusedCapacity(self.allocator, chunk.hits.len) catch {
                self.freeChunk(chunk);
                return error.OutOfMemory;
            };
            for (chunk.hits) |hit| self.hits.appendAssumeCapacity(hit);
            if (chunk.hits.len > 0) self.allocator.free(chunk.hits);
            if (chunk.final) {
                self.complete_generation = chunk.generation;
                self.capped = chunk.capped;
                self.failed = chunk.failed;
                if (chunk.failed) self.freeCache();
            }
        }
        if (self.hits.items.len == before) return null;
        return self.hits.items[before..];
    }

    /// One full search for `generation`, delivered chunk by chunk into the
    /// result ring: the worker body without the idle loop, so tests drive it
    /// deterministically. Hits stream out every `chunk_hits` matches while
    /// the scan is still walking, so the picker fills in live.
    pub fn scanOnce(self: *SearchScan, generation: u64, query: []const u8) void {
        self.scanOnceAt(generation, query);
    }

    fn scanOnceAt(self: *SearchScan, generation: u64, query: []const u8) void {
        self.matched.store(0, .monotonic);
        if (query.len == 0) {
            self.pushFinal(generation, false, false);
            return;
        }
        // The walk runs once per session (worker-owned state; only this
        // thread touches it) and every later query reuses its sorted list,
        // so a keystroke costs only the file reads, never a re-walk.
        if (self.cached_paths.items.len == 0) {
            const walk_capped = walkPaths(
                self.allocator,
                self.io,
                self.root,
                &self.cached_paths,
                null,
                self,
            ) catch |err| {
                if (err == error.Cancelled) return;
                for (self.cached_paths.items) |path| self.allocator.free(path);
                self.cached_paths.clearRetainingCapacity();
                self.pushFinal(generation, true, false);
                return;
            };
            std.mem.sort([]const u8, self.cached_paths.items, {}, lessThanPath);
            self.cached_capped = walk_capped;
        }
        const paths: []const []const u8 = self.cached_paths.items;
        var hits: std.ArrayList(SearchHit) = .empty;
        defer hits.deinit(self.allocator);
        // Hits in [0..flushed) already moved into delivered chunks; only the
        // remainder is still owned here.
        var flushed: usize = 0;
        // A walk cut short by the cap still searches everything it found.
        var capped = self.cached_capped;
        var scanned: usize = 0;
        for (paths) |path| {
            if (self.stop.load(.acquire) or self.requests.count() > 0) {
                freeHits(self.allocator, hits.items[flushed..]);
                return;
            }
            if (hits.items.len >= max_matches) {
                capped = true;
                break;
            }
            self.searchFile(path, query, &hits) catch continue;
            scanned += 1;
            // Stream by match count and by file count, whichever comes
            // first: a rare match must not wait for the whole walk, and
            // a match-rich tree must not wait for 64 hits to pile up.
            while (hits.items.len - flushed >= chunk_hits or
                (scanned % flush_files == 0 and hits.items.len > flushed))
            {
                if (!self.flushChunk(generation, &hits, &flushed)) {
                    freeHits(self.allocator, hits.items[flushed..]);
                    return;
                }
            }
        }
        if (hits.items.len > flushed) _ = self.flushChunk(generation, &hits, &flushed);
        self.pushFinal(generation, false, capped);
    }

    /// Moves the next `chunk_hits` hits of `hits` into one delivered chunk.
    /// Returns false when a stop or a superseding request cancelled the
    /// search while the result ring was full.
    fn flushChunk(self: *SearchScan, generation: u64, hits: *std.ArrayList(SearchHit), flushed: *usize) bool {
        const take = @min(chunk_hits, hits.items.len - flushed.*);
        const chunk = self.allocator.alloc(SearchHit, take) catch {
            self.pushFinal(generation, true, false);
            return false;
        };
        // The strings move to the chunk; the list shell stays behind.
        @memcpy(chunk, hits.items[flushed.*..][0..take]);
        flushed.* += take;
        while (true) {
            self.results.push(.{ .generation = generation, .hits = chunk }) catch {
                if (self.stop.load(.acquire) or self.requests.count() > 0) {
                    for (chunk) |hit| {
                        self.allocator.free(hit.path);
                        self.allocator.free(hit.text);
                    }
                    self.allocator.free(chunk);
                    return false;
                }
                sleepNs(idle_poll_min_ns);
                continue;
            };
            return true;
        }
    }

    fn searchFile(
        self: *SearchScan,
        path: []const u8,
        query: []const u8,
        hits: *std.ArrayList(SearchHit),
    ) !void {
        const joined = try std.fs.path.join(self.allocator, &.{ self.root, path });
        defer self.allocator.free(joined);
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            joined,
            self.allocator,
            .limited(max_file_bytes),
        ) catch |err| switch (err) {
            error.FileNotFound,
            error.IsDir,
            error.AccessDenied,
            error.StreamTooLong,
            => return, // unreadable, a directory, or oversized: skipped
            else => return err,
        };
        defer self.allocator.free(bytes);
        // A zero byte inside the head is the cheapest text/binary split.
        if (std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, 8192)], 0) != null) return;
        var line_start: usize = 0;
        var line_number: u32 = 0;
        while (line_start < bytes.len) {
            const line_end = std.mem.indexOfScalarPos(u8, bytes, line_start, '\n') orelse bytes.len;
            line_number += 1;
            if (lineContains(bytes[line_start..line_end], query)) {
                const trimmed = std.mem.trim(u8, bytes[line_start..line_end], " \t\r");
                const taken = @min(trimmed.len, max_hit_text);
                var cut = taken;
                while (cut > 0 and cut < trimmed.len and (trimmed[cut] & 0xC0) == 0x80) cut -= 1;
                try hits.append(self.allocator, .{
                    .path = try self.allocator.dupe(u8, path),
                    .line = line_number,
                    .text = try self.allocator.dupe(u8, trimmed[0..cut]),
                });
                _ = self.matched.fetchAdd(1, .monotonic);
            }
            if (line_end == bytes.len) break;
            line_start = line_end + 1;
        }
    }

    fn pushFinal(self: *SearchScan, generation: u64, failed: bool, capped: bool) void {
        while (true) {
            self.results.push(.{
                .generation = generation,
                .hits = &.{},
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

    fn freeChunk(self: *SearchScan, chunk: SearchChunk) void {
        for (chunk.hits) |hit| {
            self.allocator.free(hit.path);
            self.allocator.free(hit.text);
        }
        if (chunk.hits.len > 0) self.allocator.free(chunk.hits);
    }

    fn freeCache(self: *SearchScan) void {
        freeHits(self.allocator, self.hits.items);
        self.hits.clearRetainingCapacity();
    }

    fn workerMain(self: *SearchScan) void {
        var idle_ns = idle_poll_min_ns;
        while (!self.stop.load(.acquire)) {
            if (self.takeNewestRequest()) |request| {
                idle_ns = idle_poll_min_ns;
                self.scanOnceAt(request.generation, request.query);
                self.allocator.free(request.query);
            } else {
                sleepNs(idle_ns);
                idle_ns = @min(idle_ns * 2, idle_poll_max_ns);
            }
        }
    }

    fn takeNewestRequest(self: *SearchScan) ?SearchRequest {
        var newest: ?SearchRequest = null;
        while (self.requests.pop()) |request| {
            if (newest) |old| self.allocator.free(old.query);
            newest = request;
        }
        return newest;
    }
};

fn lineContains(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn freeHits(allocator: std.mem.Allocator, hits: []SearchHit) void {
    for (hits) |hit| {
        allocator.free(hit.path);
        allocator.free(hit.text);
    }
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
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "README.md.nitro-lock", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/main.zig.nitro-wal", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/editor/picker.zig.nitro-wal.tmp-abc", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/gpu/vulkan.zig.nitro-tmp-abc", .data = "" });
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
    try whole.insertText("o");
    try picker.insertText("o");
    try testing.expectEqual(whole.ranked.items.len, picker.ranked.items.len);
    for (whole.ranked.items, picker.ranked.items) |want, got| {
        try testing.expectEqual(want.index, got.index);
        try testing.expectEqual(want.score, got.score);
    }
}

test "opening during a scan includes both delivered and later chunks" {
    const a = testing.allocator;
    var scan = try FileScan.create(a, testing.io, ".", false);
    defer scan.destroy();
    scan.generation = 1;
    try scan.results.push(.{ .generation = 1, .paths = try testChunk(a, &.{"components/a.c"}) });
    _ = try scan.poll();
    try testing.expect(!scan.complete());

    var picker = Picker.init(a);
    defer picker.deinit();
    const first = [_]Entry{.{ .text = scan.paths()[0] }};
    try picker.show(.files, &first);

    try scan.results.push(.{ .generation = 1, .paths = try testChunk(a, &.{"examples/b.c"}) });
    try scan.results.push(.{ .generation = 1, .paths = &.{}, .final = true });
    const fresh = (try scan.poll()).?;
    try testing.expect(scan.complete());
    const later = [_]Entry{.{ .text = fresh[0] }};
    try picker.appendEntries(&later);
    try picker.insertText("examples/b.c");
    try testing.expectEqual(@as(usize, 1), picker.matchCount());
    try testing.expectEqualStrings("examples/b.c", picker.selectedEntry().?.text);
    try picker.backspace();
    try testing.expectEqual(@as(usize, 2), picker.entries.items.len);
    try testing.expectEqualStrings("components/a.c", picker.entries.items[0].text);
}

test "file picker query spaces leave match order and streamed results unchanged" {
    const entries = [_]Entry{
        .{ .text = "src/hello-world.c" },
        .{ .text = "src/hello world.c" },
        .{ .text = "src/hello_world.c" },
        .{ .text = "src/helicopter/world.c" },
        .{ .text = "src/other.c" },
    };
    var compact = Picker.init(testing.allocator);
    defer compact.deinit();
    try compact.show(.files, &entries);
    try compact.insertText("helworldc");

    var spaced = Picker.init(testing.allocator);
    defer spaced.deinit();
    try spaced.showScanning();
    try spaced.insertText("hel world c");
    try spaced.appendEntries(entries[0..2]);
    try spaced.appendEntries(entries[2..]);

    try testing.expectEqual(compact.matchCount(), spaced.matchCount());
    for (compact.ranked.items, spaced.ranked.items) |want, got| {
        try testing.expectEqual(want.index, got.index);
        try testing.expectEqual(want.score, got.score);
    }
    try testing.expectEqualStrings(compact.selectedEntry().?.text, spaced.selectedEntry().?.text);

    var search = Picker.init(testing.allocator);
    defer search.deinit();
    try search.show(.search, &.{
        .{ .text = "hello world c" },
        .{ .text = "helloworldc" },
    });
    try search.insertText("hel world c");
    try testing.expectEqual(@as(usize, 1), search.matchCount());
    try testing.expectEqualStrings("hello world c", search.selectedEntry().?.text);
}

// --- shell-command pick-to-edit (M-U) ---------------------------------------

test "pick loads the selected entry for editing" {
    var picker = Picker.init(testing.allocator);
    defer picker.deinit();
    const commands = [_]Entry{
        .{ .text = "python3 main.py", .id = 0 },
        .{ .text = "cargo test", .id = 1 },
    };
    try picker.show(.shell_commands, &commands);

    // Pick loads the selected entry into the query without accepting it,
    // and the selection follows the entry: pressing Enter with the query
    // still equal to the text submits it.
    picker.move(1);
    try picker.pick();
    try testing.expectEqualStrings("cargo test", picker.query.items);
    try testing.expectEqualStrings("cargo test", picker.selectedEntry().?.text);
    try testing.expectEqual(Kind.shell_commands, picker.kind);

    // The query extends for editing. pick() never consumes the entry, so it
    // stays in the list for the runner's exact-equality submit check.
    try picker.insertText(" -v");
    try testing.expectEqualStrings("cargo test -v", picker.query.items);
    var entry_kept = false;
    for (picker.entries.items) |entry| {
        if (std.mem.eql(u8, entry.text, "cargo test")) entry_kept = true;
    }
    try testing.expect(entry_kept);
}

// --- SearchScan (M-c) --------------------------------------------------------

/// A tree for the search scan: mixed-case matches at known 1-based lines in
/// two text files, and a binary file (a zero byte in the head) that must
/// produce no hit even though it contains the needle.
fn testSeedSearchTree(tmp: *std.testing.TmpDir) !void {
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/alpha.zig", .data = "first line\n    // Needle here\nno match\n\tNEEDLE indented\nlast line\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "beta.txt", .data =
        \\needle lowercase
        \\nothing to see
        \\
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "blob.bin", .data = "\x00needle\x00" });
}

test "SearchScan finds case-insensitive matches and skips binaries" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testSeedSearchTree(&tmp);
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try testRealPath(&root_buf, &tmp);

    var scan = try SearchScan.create(a, testing.io, root, false);
    defer scan.destroy();

    // search() queues the worker's request; take it (freeing its query) and
    // run the worker body synchronously, the way the FileScan tests drive
    // their request seam.
    scan.search("needle");
    const first = scan.takeNewestRequest().?;
    scan.scanOnce(first.generation, first.query);
    a.free(first.query);

    var total: usize = 0;
    while (try scan.poll()) |fresh| total += fresh.len;
    try testing.expectEqual(@as(usize, 3), total);
    try testing.expect(scan.complete());

    // Relative paths, 1-based lines, trimmed text. The walk order is the
    // directory order, so the hits are asserted as a set.
    const expected = [_]struct { path: []const u8, line: u32, text: []const u8 }{
        .{ .path = "src/alpha.zig", .line = 2, .text = "// Needle here" },
        .{ .path = "src/alpha.zig", .line = 4, .text = "NEEDLE indented" },
        .{ .path = "beta.txt", .line = 1, .text = "needle lowercase" },
    };
    for (expected) |want| {
        var found = false;
        for (scan.hits.items) |hit| {
            found = found or (std.mem.eql(u8, hit.path, want.path) and
                hit.line == want.line and std.mem.eql(u8, hit.text, want.text));
        }
        try testing.expect(found);
    }
    // The binary file's zero byte excludes it: three hits, not four.

    // A superseding search clears the old hits and delivers only its own.
    scan.search("nothing");
    const second = scan.takeNewestRequest().?;
    scan.scanOnce(second.generation, second.query);
    a.free(second.query);
    while (try scan.poll()) |_| {}
    try testing.expect(scan.complete());
    try testing.expectEqual(@as(usize, 1), scan.hits.items.len);
    try testing.expectEqualStrings("beta.txt", scan.hits.items[0].path);
    try testing.expectEqual(@as(u32, 2), scan.hits.items[0].line);
    try testing.expectEqualStrings("nothing to see", scan.hits.items[0].text);
}

test "an empty search query completes with no matches" {
    const a = testing.allocator;
    var scan = try SearchScan.create(a, testing.io, ".", false);
    defer scan.destroy();
    scan.search("");
    // An empty query never walks the tree: the final marker arrives at once.
    scan.scanOnce(scan.generation, "");
    try testing.expectEqual(@as(?[]const SearchHit, null), try scan.poll());
    try testing.expect(scan.complete());
    try testing.expectEqual(@as(usize, 0), scan.hits.items.len);
}

test "lineContains is case-insensitive and rejects empty needles" {
    try testing.expect(lineContains("const Needle = 1;", "needle"));
    try testing.expect(lineContains("NEEDLE", "needle"));
    try testing.expect(!lineContains("nothing to find", "needle"));
    try testing.expect(!lineContains("", "needle"));
    try testing.expect(!lineContains("anything", ""));
}
