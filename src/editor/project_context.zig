//! Bounded, worker-fed project context for AI prompt assembly.
//!
//! This module deliberately does not walk the filesystem. A worker scans files and
//! submits `ScanEntry` values through `WorkerScanCallback`; selection and prompt
//! assembly only inspect cache-owned bytes and caller-provided output buffers.
const std = @import("std");

pub const Limits = struct {
    pub const max_entries: usize = 4096;
    pub const max_extensions: usize = 128;
    pub const max_path_bytes: usize = 16 * 1024;
    pub const max_file_bytes: usize = 16 * 1024 * 1024;
    pub const max_cache_bytes: usize = 64 * 1024 * 1024;
    pub const max_prompt_bytes: usize = 16 * 1024 * 1024;
};

pub const Config = struct {
    max_entries: usize = 256,
    max_file_bytes: usize = 64 * 1024,
    max_cache_bytes: usize = 4 * 1024 * 1024,
    max_prompt_bytes: usize = 64 * 1024,
    line_radius: usize = 40,
    max_extensions: usize = 32,
    /// Empty means all extensions. Extensions include their leading dot (for
    /// example `.zig`) and are compared byte-for-byte.
    allowed_extensions: []const []const u8 = &.{},
};

pub const FileMetadata = struct {
    /// Metadata is supplied by the worker, so the frame thread never stats a
    /// path or reads a file.
    size: u64,
    modified_ns: i64 = 0,
    content_hash: u64,
};

pub const ScanEntry = struct {
    /// Paths are project-root-relative, use `/`, and must not contain `..`.
    path: []const u8,
    metadata: FileMetadata,
    content: []const u8,
};

pub const ApplyResult = enum {
    accepted,
    replaced,
    evicted,
    ignored_extension,
    stale_generation,
};

pub const ContextError = error{
    InvalidConfig,
    InvalidPath,
    PathTooLong,
    FileTooLarge,
    CacheTooSmall,
    OutOfMemory,
};

pub const Query = struct {
    /// Also project-root-relative. A null path selects by extension/path only.
    current_path: ?[]const u8 = null,
    /// One-based line number. Zero is treated as line one.
    current_line: usize = 1,
    max_files: usize = 16,
};

pub const SelectedEntry = struct {
    path: []const u8,
    metadata: FileMetadata,
    /// A cache-owned full file or a line-local slice for current_path.
    content: []const u8,
    start_line: usize,
    end_line: usize,
};

pub const Selection = struct {
    items: []SelectedEntry,
    content_bytes: usize,
    omitted_files: usize,
};

pub const PromptResult = struct {
    bytes_written: usize,
    truncated: bool,
};

/// ABI-stable seam for a filesystem/LSP worker. The callback performs no I/O;
/// callers own the worker thread and must serialize submissions for a context.
pub const ScanCallback = struct {
    context: *anyopaque,
    generation: u64,
    on_file: *const fn (*anyopaque, u64, ScanEntry) ContextError!ApplyResult,

    pub fn submit(self: ScanCallback, entry: ScanEntry) ContextError!ApplyResult {
        return self.on_file(self.context, self.generation, entry);
    }
};

pub const WorkerScanCallback = struct {
    context: *ProjectContext,
    generation: u64,

    pub fn submit(self: WorkerScanCallback, entry: ScanEntry) ContextError!ApplyResult {
        return self.context.apply(self.generation, entry);
    }

    /// Ends this scan only when it is still the current generation. A stale
    /// worker cannot delete newer results.
    pub fn finish(self: WorkerScanCallback) bool {
        return self.context.finishScan(self.generation);
    }

    pub fn callback(self: WorkerScanCallback) ScanCallback {
        return .{
            .context = self.context,
            .generation = self.generation,
            .on_file = callbackFile,
        };
    }

    fn callbackFile(context: *anyopaque, generation: u64, entry: ScanEntry) ContextError!ApplyResult {
        const self: *ProjectContext = @ptrCast(@alignCast(context));
        return self.apply(generation, entry);
    }
};

pub const ProjectContext = struct {
    allocator: std.mem.Allocator,
    root_key: []u8,
    config: Config,
    allowed_extensions: std.ArrayList([]u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    cached_bytes: usize = 0,
    generation: u64 = 1,
    scan_active: bool = false,
    access_clock: u64 = 0,

    const Entry = struct {
        path: []u8,
        metadata: FileMetadata,
        content: []u8,
        generation: u64,
        last_used: u64,
    };

    pub fn init(allocator: std.mem.Allocator, root: []const u8, config: Config) ContextError!ProjectContext {
        if (root.len == 0 or root.len > Limits.max_path_bytes) return error.InvalidConfig;
        if (config.max_entries == 0 or config.max_entries > Limits.max_entries or
            config.max_file_bytes == 0 or config.max_file_bytes > Limits.max_file_bytes or
            config.max_cache_bytes == 0 or config.max_cache_bytes > Limits.max_cache_bytes or
            config.max_prompt_bytes == 0 or config.max_prompt_bytes > Limits.max_prompt_bytes or
            config.max_extensions > Limits.max_extensions or
            config.allowed_extensions.len > config.max_extensions or
            config.max_file_bytes > config.max_cache_bytes)
            return error.InvalidConfig;
        for (config.allowed_extensions) |extension| {
            if (extension.len == 0 or extension.len > Limits.max_path_bytes) return error.InvalidConfig;
        }

        var self: ProjectContext = .{
            .allocator = allocator,
            .root_key = try allocator.dupe(u8, root),
            .config = config,
        };
        errdefer self.deinit();
        try self.allowed_extensions.ensureTotalCapacity(allocator, config.allowed_extensions.len);
        for (config.allowed_extensions) |extension| {
            try self.allowed_extensions.append(allocator, try allocator.dupe(u8, extension));
        }
        try self.entries.ensureTotalCapacity(allocator, config.max_entries);
        return self;
    }

    pub fn deinit(self: *ProjectContext) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.path);
            self.allocator.free(entry.content);
        }
        self.entries.deinit(self.allocator);
        for (self.allowed_extensions.items) |extension| self.allocator.free(extension);
        self.allowed_extensions.deinit(self.allocator);
        self.allocator.free(self.root_key);
        self.* = undefined;
    }

    pub fn rootKey(self: *const ProjectContext) []const u8 {
        return self.root_key;
    }

    pub fn generationId(self: *const ProjectContext) u64 {
        return self.generation;
    }

    pub fn cachedFileCount(self: *const ProjectContext) usize {
        return self.entries.items.len;
    }

    pub fn cachedByteCount(self: *const ProjectContext) usize {
        return self.cached_bytes;
    }

    pub fn scanActive(self: *const ProjectContext) bool {
        return self.scan_active;
    }

    /// Starts a worker scan. Existing entries remain allocated but are hidden
    /// until refreshed, and are removed by finishScan if absent from the scan.
    pub fn beginScan(self: *ProjectContext) WorkerScanCallback {
        self.generation = nextGeneration(self.generation);
        self.scan_active = true;
        return .{ .context = self, .generation = self.generation };
    }

    /// Explicit generation invalidation. This is useful after a project-root
    /// change or when a worker reports an unrecoverable scan failure.
    pub fn invalidate(self: *ProjectContext) void {
        self.generation = nextGeneration(self.generation);
        self.scan_active = false;
        self.clearEntries();
    }

    /// Applies one worker-produced entry. Stale generations never mutate the
    /// cache, including when their path collides with a current result.
    pub fn apply(self: *ProjectContext, entry_generation: u64, source: ScanEntry) ContextError!ApplyResult {
        if (entry_generation != self.generation) return .stale_generation;
        if (!validRelativePath(source.path)) return error.InvalidPath;
        if (source.path.len > Limits.max_path_bytes) return error.PathTooLong;
        if (source.metadata.size > @as(u64, @intCast(self.config.max_file_bytes)) or
            source.content.len > self.config.max_file_bytes) return error.FileTooLarge;
        if (source.content.len > self.config.max_cache_bytes) return error.CacheTooSmall;

        if (!self.extensionAllowed(source.path)) {
            if (self.findIndex(source.path)) |index| self.removeAt(index);
            return .ignored_extension;
        }

        self.access_clock +%= 1;
        const now = self.access_clock;
        if (self.findIndex(source.path)) |index| {
            const old = &self.entries.items[index];
            const old_size = old.content.len;
            const replacement = try self.allocator.dupe(u8, source.content);
            errdefer self.allocator.free(replacement);
            const replacement_path = try self.allocator.dupe(u8, source.path);
            errdefer self.allocator.free(replacement_path);
            if (self.cached_bytes - old_size + replacement.len > self.config.max_cache_bytes) {
                return error.CacheTooSmall;
            }
            self.allocator.free(old.path);
            self.allocator.free(old.content);
            old.* = .{
                .path = replacement_path,
                .metadata = source.metadata,
                .content = replacement,
                .generation = self.generation,
                .last_used = now,
            };
            self.cached_bytes = self.cached_bytes - old_size + replacement.len;
            return .replaced;
        }

        var evicted = false;
        while (self.cached_bytes + source.content.len > self.config.max_cache_bytes) {
            if (self.entries.items.len == 0) return error.CacheTooSmall;
            self.removeAt(self.oldestIndex());
            evicted = true;
        }
        const path = try self.allocator.dupe(u8, source.path);
        errdefer self.allocator.free(path);
        const content = try self.allocator.dupe(u8, source.content);
        errdefer self.allocator.free(content);
        if (self.entries.items.len == self.config.max_entries) {
            self.removeAt(self.oldestIndex());
            evicted = true;
        }
        try self.entries.append(self.allocator, .{
            .path = path,
            .metadata = source.metadata,
            .content = content,
            .generation = self.generation,
            .last_used = now,
        });
        self.cached_bytes += content.len;
        return if (evicted) .evicted else .accepted;
    }

    /// Removes entries not reported by a current worker scan. Returns false
    /// when called by an old worker generation.
    pub fn finishScan(self: *ProjectContext, scan_generation: u64) bool {
        if (scan_generation != self.generation) return false;
        var index = self.entries.items.len;
        while (index != 0) {
            index -= 1;
            if (self.entries.items[index].generation != scan_generation) self.removeAt(index);
        }
        self.scan_active = false;
        return true;
    }

    pub fn workerCallback(self: *ProjectContext, scan_generation: u64) WorkerScanCallback {
        return .{ .context = self, .generation = scan_generation };
    }

    /// Selects entries into caller-owned storage. No allocator or filesystem
    /// operation is used. Results are sorted by relevance, then path, so scan
    /// traversal order cannot affect prompts.
    pub fn select(self: *ProjectContext, query: Query, output: []SelectedEntry) Selection {
        var result = Selection{ .items = output[0..0], .content_bytes = 0, .omitted_files = 0 };
        if (output.len == 0 or query.max_files == 0) return result;
        const requested = @min(output.len, query.max_files);
        var selected_count: usize = 0;
        for (self.entries.items) |*entry| {
            if (entry.generation != self.generation) continue;
            const rank = self.score(entry.path, query.current_path);
            const line_span = self.contentSpan(entry.content, rank == 0, query.current_line);
            const item = SelectedEntry{
                .path = entry.path,
                .metadata = entry.metadata,
                .content = line_span.bytes,
                .start_line = line_span.start,
                .end_line = line_span.end,
            };

            // Insert into the bounded top-k set as we walk the cache. This
            // avoids depending on filesystem traversal order without a
            // temporary allocation or an unbounded sort scratch buffer.
            var insertion: usize = 0;
            while (insertion < selected_count and
                !lessSelected(rank, item.path, self.score(output[insertion].path, query.current_path), output[insertion].path))
                insertion += 1;
            if (selected_count < requested) {
                var move = selected_count;
                while (move > insertion) : (move -= 1) output[move] = output[move - 1];
                output[insertion] = item;
                selected_count += 1;
            } else if (insertion < requested) {
                var move = requested - 1;
                while (move > insertion) : (move -= 1) output[move] = output[move - 1];
                output[insertion] = item;
                result.omitted_files += 1;
            } else {
                result.omitted_files += 1;
            }
        }

        // Apply the prompt byte budget after relevance sorting. Current-file
        // context can be shortened; unrelated entries are omitted when no
        // bytes remain.
        var used: usize = 0;
        var kept_count: usize = 0;
        while (kept_count < selected_count) {
            const remaining = self.config.max_prompt_bytes -| used;
            if (remaining == 0) {
                result.omitted_files += selected_count - kept_count;
                break;
            }
            var item = output[kept_count];
            if (item.content.len > remaining) item.content = item.content[0..remaining];
            output[kept_count] = item;
            used += item.content.len;
            kept_count += 1;
        }
        result.items = output[0..kept_count];
        result.content_bytes = used;
        return result;
    }

    /// Writes a prompt representation into caller-owned storage. This method
    /// performs bounded copies only and reports truncation instead of growing.
    pub fn assemblePrompt(_: *const ProjectContext, selection: Selection, output: []u8) PromptResult {
        var written: usize = 0;
        var truncated = false;
        for (selection.items) |item| {
            if (!appendBytes(output, &written, "\n--- ") or
                !appendBytes(output, &written, item.path) or
                !appendBytes(output, &written, " (lines ") or
                !appendDecimal(output, &written, item.start_line) or
                !appendBytes(output, &written, "-") or
                !appendDecimal(output, &written, item.end_line) or
                !appendBytes(output, &written, ") ---\n") or
                !appendBytes(output, &written, item.content) or
                !appendBytes(output, &written, "\n"))
            {
                truncated = true;
                break;
            }
        }
        return .{ .bytes_written = written, .truncated = truncated or selection.omitted_files != 0 };
    }

    fn clearEntries(self: *ProjectContext) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.path);
            self.allocator.free(entry.content);
        }
        self.entries.clearRetainingCapacity();
        self.cached_bytes = 0;
    }

    fn removeAt(self: *ProjectContext, index: usize) void {
        const entry = self.entries.items[index];
        self.cached_bytes -= entry.content.len;
        self.allocator.free(entry.path);
        self.allocator.free(entry.content);
        _ = self.entries.swapRemove(index);
    }

    fn findIndex(self: *const ProjectContext, path: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.path, path)) return index;
        }
        return null;
    }

    fn oldestIndex(self: *const ProjectContext) usize {
        std.debug.assert(self.entries.items.len != 0);
        var result: usize = 0;
        for (self.entries.items[1..], 1..) |entry, index| {
            const oldest = self.entries.items[result];
            if (entry.last_used < oldest.last_used or
                (entry.last_used == oldest.last_used and std.mem.lessThan(u8, entry.path, oldest.path))) result = index;
        }
        return result;
    }

    fn extensionAllowed(self: *const ProjectContext, path: []const u8) bool {
        if (self.allowed_extensions.items.len == 0) return true;
        const extension = extensionOf(path);
        for (self.allowed_extensions.items) |allowed| {
            if (std.mem.eql(u8, extension, allowed)) return true;
        }
        return false;
    }

    fn score(_: *const ProjectContext, path: []const u8, current: ?[]const u8) u8 {
        const current_path = current orelse return 2;
        if (std.mem.eql(u8, path, current_path)) return 0;
        if (std.mem.eql(u8, extensionOf(path), extensionOf(current_path))) return 1;
        return 2;
    }

    const Span = struct { bytes: []const u8, start: usize, end: usize };

    fn contentSpan(self: *const ProjectContext, content: []const u8, current: bool, line: usize) Span {
        const total_lines = lineCount(content);
        if (!current or total_lines == 0) return .{ .bytes = content, .start = 1, .end = total_lines };
        const wanted = @min(if (line == 0) 1 else line, total_lines);
        const first = if (wanted > self.config.line_radius) wanted - self.config.line_radius else 1;
        const last = @min(wanted +| self.config.line_radius, total_lines);
        var start_offset: usize = 0;
        var current_line: usize = 1;
        var end_offset: usize = content.len;
        var cursor: usize = 0;
        while (cursor < content.len) : (cursor += 1) {
            if (content[cursor] == '\n') {
                current_line += 1;
                if (current_line == first) start_offset = cursor + 1;
                if (current_line > last) {
                    end_offset = cursor;
                    break;
                }
            }
        }
        return .{ .bytes = content[start_offset..end_offset], .start = first, .end = last };
    }
};

fn lessSelected(a_score: u8, a_path: []const u8, b_score: u8, b_path: []const u8) bool {
    if (a_score != b_score) return a_score < b_score;
    return std.mem.lessThan(u8, a_path, b_path);
}

fn nextGeneration(current: u64) u64 {
    const next = current +% 1;
    return if (next == 0) 1 else next;
}

fn validRelativePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var segment_start: usize = 0;
    var i: usize = 0;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const segment = path[segment_start..i];
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return false;
        segment_start = i + 1;
    }
    return true;
}

fn extensionOf(path: []const u8) []const u8 {
    var base = path.len;
    while (base != 0) {
        base -= 1;
        if (path[base] == '/') {
            base += 1;
            break;
        }
    }
    var dot: ?usize = null;
    var i = base;
    while (i < path.len) : (i += 1) {
        if (path[i] == '.') dot = i;
    }
    if (dot == null or dot.? == base or dot.? + 1 >= path.len) return "";
    return path[dot.?..];
}

fn lineCount(content: []const u8) usize {
    var count: usize = if (content.len == 0) 0 else 1;
    for (content) |byte| {
        if (byte == '\n') count += 1;
    }
    return count;
}

fn appendBytes(output: []u8, written: *usize, bytes: []const u8) bool {
    if (bytes.len > output.len -| written.*) return false;
    @memcpy(output[written.* .. written.* + bytes.len], bytes);
    written.* += bytes.len;
    return true;
}

fn appendDecimal(output: []u8, written: *usize, value: usize) bool {
    var scratch: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&scratch, "{}", .{value}) catch return false;
    return appendBytes(output, written, text);
}

test "project context enforces file, extension, entry, and cache bounds" {
    const allocator = std.testing.allocator;
    const config = Config{ .max_entries = 2, .max_file_bytes = 4, .max_cache_bytes = 7, .max_prompt_bytes = 6, .allowed_extensions = &.{".zig"} };
    var context = try ProjectContext.init(allocator, "/workspace/project", config);
    defer context.deinit();
    const generation = context.generationId();
    try std.testing.expectEqual(ApplyResult.accepted, try context.apply(generation, .{ .path = "b.zig", .metadata = .{ .size = 3, .content_hash = 1 }, .content = "bbb" }));
    try std.testing.expectEqual(ApplyResult.accepted, try context.apply(generation, .{ .path = "a.zig", .metadata = .{ .size = 3, .content_hash = 2 }, .content = "aaa" }));
    try std.testing.expectEqual(ApplyResult.ignored_extension, try context.apply(generation, .{ .path = "note.txt", .metadata = .{ .size = 2, .content_hash = 3 }, .content = "no" }));
    try std.testing.expectError(error.FileTooLarge, context.apply(generation, .{ .path = "big.zig", .metadata = .{ .size = 5, .content_hash = 4 }, .content = "12345" }));
    try std.testing.expectEqual(@as(usize, 6), context.cachedByteCount());
    try std.testing.expectEqual(ApplyResult.evicted, try context.apply(generation, .{ .path = "c.zig", .metadata = .{ .size = 1, .content_hash = 5 }, .content = "c" }));
    try std.testing.expectEqual(@as(usize, 2), context.cachedFileCount());
}

test "scan generations reject stale workers and invalidate absent files" {
    const allocator = std.testing.allocator;
    var context = try ProjectContext.init(allocator, "project", .{});
    defer context.deinit();
    const old = context.generationId();
    try std.testing.expectEqual(ApplyResult.accepted, try context.apply(old, .{ .path = "old.zig", .metadata = .{ .size = 3, .content_hash = 1 }, .content = "old" }));
    const worker = context.beginScan();
    try std.testing.expect(worker.generation != old);
    try std.testing.expectEqual(ApplyResult.stale_generation, try context.apply(old, .{ .path = "new.zig", .metadata = .{ .size = 3, .content_hash = 2 }, .content = "new" }));
    try std.testing.expect(worker.finish());
    var selected: [4]SelectedEntry = undefined;
    const selection = context.select(.{}, &selected);
    try std.testing.expectEqual(@as(usize, 0), selection.items.len);
    context.invalidate();
    try std.testing.expectEqual(@as(usize, 0), context.cachedFileCount());
}

test "selection is deterministic and current line is localized" {
    const allocator = std.testing.allocator;
    var first = try ProjectContext.init(allocator, "project", .{ .line_radius = 1 });
    defer first.deinit();
    var second = try ProjectContext.init(allocator, "project", .{ .line_radius = 1 });
    defer second.deinit();
    const files = [_]ScanEntry{
        .{ .path = "z.zig", .metadata = .{ .size = 3, .content_hash = 1 }, .content = "z\n1\n2" },
        .{ .path = "a.zig", .metadata = .{ .size = 3, .content_hash = 2 }, .content = "a\n1\n2" },
        .{ .path = "main.zig", .metadata = .{ .size = 11, .content_hash = 3 }, .content = "0\n1\n2\n3\n4" },
    };
    for (files) |file| _ = try first.apply(first.generationId(), file);
    var reverse = files;
    std.mem.reverse(ScanEntry, &reverse);
    for (reverse) |file| _ = try second.apply(second.generationId(), file);
    var left: [2]SelectedEntry = undefined;
    var right: [2]SelectedEntry = undefined;
    const a = first.select(.{ .current_path = "main.zig", .current_line = 3 }, &left);
    const b = second.select(.{ .current_path = "main.zig", .current_line = 3 }, &right);
    try std.testing.expectEqual(a.items.len, b.items.len);
    for (a.items, b.items) |x, y| {
        try std.testing.expectEqualStrings(x.path, y.path);
        try std.testing.expectEqualStrings(x.content, y.content);
    }
    try std.testing.expectEqualStrings("1\n2\n3", a.items[0].content);
    try std.testing.expectEqual(@as(usize, 2), a.items[0].start_line);
    try std.testing.expectEqualStrings("a.zig", a.items[1].path);
    var prompt: [256]u8 = undefined;
    const prompt_result = first.assemblePrompt(a, &prompt);
    try std.testing.expect(prompt_result.truncated);
    try std.testing.expect(std.mem.indexOf(u8, prompt[0..prompt_result.bytes_written], "--- main.zig (lines 2-4) ---") != null);
}
