//! ctags-backed symbol index. Disk IO, process execution, parsing and sorting
//! run on one worker; the editor only swaps completed immutable indexes.
const std = @import("std");
const spsc = @import("../core/spsc.zig");

/// Large trees (ESP-IDF: 1.5M tags, 225 MiB) must load; record offsets are u32.
pub const max_bytes: usize = 1 << 30;

/// One tags-file record, borrowed from the index bytes.
pub const Entry = struct {
    name: []const u8,
    /// As written: relative to `Index.root` unless absolute.
    path: []const u8,
    /// Escaped search-pattern body (between the delimiters) or empty.
    pattern: []const u8,
    /// Numeric address (`ctags -n`) or `line:` field.
    line: ?usize,
    kind: []const u8,
};

pub const Span = struct { start: usize, end: usize };

/// One tags file's slice of `Index.bytes`; relative paths resolve against `root`.
pub const Source = struct { root: []u8, start: u32 };

pub const Index = struct {
    allocator: std.mem.Allocator,
    /// Tags files, nearest first, in byte order.
    sources: []Source,
    bytes: []u8,
    /// Byte offsets of valid records, sorted by tag name, then nearest file.
    records: []u32,

    pub fn deinit(self: *Index) void {
        freeSources(self.allocator, self.sources);
        self.allocator.free(self.bytes);
        self.allocator.free(self.records);
    }
    pub fn matches(self: *const Index, name: []const u8) Span {
        var lo: usize = 0;
        var hi = self.records.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, nameAt(self.bytes, self.records[mid]), name) == .lt) lo = mid + 1 else hi = mid;
        }
        var end = lo;
        while (end < self.records.len and std.mem.eql(u8, nameAt(self.bytes, self.records[end]), name)) : (end += 1) {}
        return .{ .start = lo, .end = end };
    }
    pub fn entry(self: *const Index, i: usize) Entry {
        return parseRecord(lineAt(self.bytes, self.records[i])).?;
    }
    /// Absolute path of record `i`'s file.
    pub fn path(self: *const Index, a: std.mem.Allocator, i: usize) ![]u8 {
        const e = self.entry(i);
        if (std.fs.path.isAbsolute(e.path)) return a.dupe(u8, e.path);
        var root = self.sources[0].root;
        for (self.sources) |source| {
            if (source.start <= self.records[i]) root = source.root;
        }
        return std.fs.path.join(a, &.{ root, e.path });
    }
};

fn freeSources(a: std.mem.Allocator, sources: []Source) void {
    for (sources) |source| a.free(source.root);
    a.free(sources);
}

fn lineAt(bytes: []const u8, offset: u32) []const u8 {
    const end = std.mem.indexOfScalarPos(u8, bytes, offset, '\n') orelse bytes.len;
    return std.mem.trimEnd(u8, bytes[offset..end], "\r");
}

fn nameAt(bytes: []const u8, offset: u32) []const u8 {
    const end = std.mem.indexOfScalarPos(u8, bytes, offset, '\t') orelse bytes.len;
    return bytes[offset..end];
}

fn parseRecord(raw: []const u8) ?Entry {
    if (std.mem.startsWith(u8, raw, "!_")) return null;
    const first = std.mem.indexOfScalar(u8, raw, '\t') orelse return null;
    const second = std.mem.indexOfScalarPos(u8, raw, first + 1, '\t') orelse return null;
    const name = raw[0..first];
    const file = raw[first + 1 .. second];
    if (name.len == 0 or file.len == 0) return null;
    const rest = raw[second + 1 ..];
    // Address forms: `12`, `/^pat$/`, `?^pat$?`, or `12;/^pat$/` (--excmd=combine).
    var i: usize = 0;
    while (i < rest.len and std.ascii.isDigit(rest[i])) i += 1;
    var line: ?usize = if (i == 0) null else std.fmt.parseInt(usize, rest[0..i], 10) catch null;
    if (i > 0 and i + 1 < rest.len and rest[i] == ';' and (rest[i + 1] == '/' or rest[i + 1] == '?')) i += 1;
    var pattern: []const u8 = "";
    if (i < rest.len and (rest[i] == '/' or rest[i] == '?')) {
        const delim = rest[i];
        const start = i + 1;
        i = start;
        while (i < rest.len and rest[i] != delim) : (i += 1) {
            if (rest[i] == '\\') i += 1;
        }
        i = @min(i, rest.len);
        pattern = rest[start..i];
        i = @min(i + 1, rest.len);
    }
    if (line == null and pattern.len == 0) return null;
    var kind: []const u8 = "";
    if (std.mem.startsWith(u8, rest[i..], ";\"\t")) {
        var fields = std.mem.splitScalar(u8, rest[i + 3 ..], '\t');
        var first_field = true;
        while (fields.next()) |field| : (first_field = false) {
            if (first_field and std.mem.indexOfScalar(u8, field, ':') == null) kind = field;
            if (std.mem.startsWith(u8, field, "kind:")) kind = field[5..];
            if (line == null and std.mem.startsWith(u8, field, "line:")) line = std.fmt.parseInt(usize, field[5..], 10) catch null;
        }
    }
    if (line == 0) line = null;
    return .{ .name = name, .path = file, .pattern = pattern, .line = line, .kind = kind };
}

/// Takes ownership of `sources` and `bytes`, also on error.
pub fn parse(allocator: std.mem.Allocator, sources: []Source, bytes: []u8) !Index {
    errdefer freeSources(allocator, sources);
    errdefer allocator.free(bytes);
    if (bytes.len > max_bytes) return error.TooLarge;
    var records: std.ArrayList(u32) = .empty;
    errdefer records.deinit(allocator);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = std.mem.indexOfScalarPos(u8, bytes, offset, '\n') orelse bytes.len;
        if (parseRecord(std.mem.trimEnd(u8, bytes[offset..end], "\r")) != null) try records.append(allocator, @intCast(offset));
        offset = end + 1;
    }
    // Each ctags file is usually sorted already, where pdqsort is linear; the
    // concatenation is not (1.4s vs 0.5s for ESP-IDF). Sort per file, then merge.
    var scratch: []u32 = &.{};
    defer allocator.free(scratch);
    if (sources.len > 1) scratch = try allocator.alloc(u32, records.items.len);
    var merged: usize = 0;
    for (sources, 0..) |_, s| {
        var end = merged;
        while (end < records.items.len and (s + 1 == sources.len or records.items[end] < sources[s + 1].start)) end += 1;
        std.mem.sortUnstable(u32, records.items[merged..end], @as([]const u8, bytes), recordLess);
        if (merged != 0) {
            var left: usize = 0;
            var right = merged;
            for (scratch[0..end]) |*slot| {
                const take_right = left == merged or (right < end and recordLess(bytes, records.items[right], records.items[left]));
                slot.* = records.items[if (take_right) right else left];
                if (take_right) right += 1 else left += 1;
            }
            @memcpy(records.items[0..end], scratch[0..end]);
        }
        merged = end;
    }
    return .{ .allocator = allocator, .sources = sources, .bytes = bytes, .records = try records.toOwnedSlice(allocator) };
}

fn recordLess(bytes: []const u8, x: u32, y: u32) bool {
    return switch (std.mem.order(u8, nameAt(bytes, x), nameAt(bytes, y))) {
        .lt => true,
        .gt => false,
        .eq => x < y,
    };
}

/// Byte offset of the start of the tag's line in `source`: its pattern when it
/// still matches, otherwise its recorded line, otherwise the file start.
pub fn locate(e: Entry, source: []const u8) usize {
    if (e.pattern.len != 0) if (findPattern(e.pattern, source)) |at| return at;
    const wanted = e.line orelse return 0;
    var offset: usize = 0;
    var line: usize = 1;
    while (line < wanted) : (line += 1) {
        offset = (std.mem.indexOfScalarPos(u8, source, offset, '\n') orelse return offset) + 1;
    }
    return offset;
}

fn findPattern(raw: []const u8, source: []const u8) ?usize {
    var body = raw;
    const anchored_start = std.mem.startsWith(u8, body, "^");
    if (anchored_start) body = body[1..];
    var anchored_end = body.len != 0 and body[body.len - 1] == '$' and (body.len < 2 or body[body.len - 2] != '\\');
    if (anchored_end) body = body[0 .. body.len - 1];
    // ctags escapes only `\` and the delimiter: a backslash quotes the next byte.
    var buf: [1024]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < body.len and n < buf.len) : (i += 1) {
        if (body[i] == '\\' and i + 1 < body.len) i += 1;
        buf[n] = body[i];
        n += 1;
    }
    if (i < body.len) anchored_end = false; // truncated: prefix match only
    const text = buf[0..n];
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, source, pos, text)) |at| : (pos = at + 1) {
        const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..at], '\n')) |nl| nl + 1 else 0;
        if (anchored_start and line_start != at) continue;
        const after = at + text.len;
        if (anchored_end and after < source.len and source[after] != '\n' and source[after] != '\r') continue;
        return line_start;
    }
    return null;
}

pub const Operation = enum { load, generate };
pub const Outcome = enum { ready, missing, ctags_missing, failed, too_large };
pub const Result = struct { operation: Operation, outcome: Outcome, index: ?Index = null };

pub const Worker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []u8,
    command: []u8,
    requests: spsc.Spsc(Operation, 4) = .{},
    results: spsc.Spsc(Result, 4) = .{},
    retired: spsc.Spsc(Index, 8) = .{},
    wake_epoch: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn create(a: std.mem.Allocator, io: std.Io, root: []const u8, command: []const u8) !*Worker {
        const self = try a.create(Worker);
        errdefer a.destroy(self);
        const owned_root = try a.dupe(u8, root);
        errdefer a.free(owned_root);
        const owned_command = try a.dupe(u8, command);
        errdefer a.free(owned_command);
        self.* = .{ .allocator = a, .io = io, .root = owned_root, .command = owned_command };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    pub fn destroy(self: *Worker) void {
        self.stop.store(true, .release);
        self.wake();
        if (self.thread) |thread| thread.join();
        while (self.results.pop()) |result| if (result.index) |index| {
            var old = index;
            old.deinit();
        };
        while (self.retired.pop()) |index| {
            var old = index;
            old.deinit();
        }
        self.allocator.free(self.root);
        self.allocator.free(self.command);
        self.allocator.destroy(self);
    }
    pub fn request(self: *Worker, operation: Operation) bool {
        self.requests.push(operation) catch return false;
        self.wake();
        return true;
    }
    pub fn poll(self: *Worker) ?Result {
        return self.results.pop();
    }
    pub fn retire(self: *Worker, index: Index) void {
        // At most four completed results can await the UI. The worker drains
        // retired indexes before producing each result, so eight never fills.
        self.retired.push(index) catch unreachable;
        self.wake();
    }
    fn wake(self: *Worker) void {
        _ = self.wake_epoch.fetchAdd(1, .release);
        if (@import("builtin").os.tag == .linux)
            _ = std.os.linux.futex_3arg(&self.wake_epoch.raw, .{ .cmd = .WAKE, .private = true }, 1);
    }
    fn run(self: *Worker) void {
        while (!self.stop.load(.acquire)) {
            while (self.retired.pop()) |index| {
                var old = index;
                old.deinit();
            }
            const operation = self.requests.pop() orelse {
                const epoch = self.wake_epoch.load(.acquire);
                if (@import("builtin").os.tag == .linux) {
                    _ = std.os.linux.futex_4arg(&self.wake_epoch.raw, .{ .cmd = .WAIT, .private = true }, epoch, null);
                } else {
                    std.Io.sleep(self.io, .fromMilliseconds(1), .awake) catch {};
                }
                continue;
            };
            var result = self.execute(operation);
            while (!self.stop.load(.acquire)) {
                self.results.push(result) catch {
                    std.Io.sleep(self.io, .fromMilliseconds(1), .awake) catch {};
                    continue;
                };
                break;
            } else if (result.index) |*index| index.deinit();
        }
    }
    fn execute(self: *Worker, operation: Operation) Result {
        const failed: Result = .{ .operation = operation, .outcome = .failed };
        if (operation == .generate) {
            const temp = std.fmt.allocPrint(self.allocator, ".nitro-tags-{x}.tmp", .{(if (@import("builtin").os.tag == .windows) std.os.windows.GetCurrentProcessId() else std.os.linux.getpid())}) catch return failed;
            defer self.allocator.free(temp);
            var dir = std.Io.Dir.cwd().openDir(self.io, self.root, .{}) catch return failed;
            defer dir.close(self.io);
            defer dir.deleteFile(self.io, temp) catch {};
            const process = std.process.run(self.allocator, self.io, .{
                .argv = &.{ self.command, "-R", "-n", "-f", temp, "." },
                .cwd = .{ .path = self.root },
                .stdout_limit = .limited(4096),
                .stderr_limit = .limited(16 * 1024),
            }) catch |err| return .{ .operation = operation, .outcome = if (err == error.FileNotFound) .ctags_missing else .failed };
            defer self.allocator.free(process.stdout);
            defer self.allocator.free(process.stderr);
            if (process.term != .exited or process.term.exited != 0) return failed;
            dir.rename(temp, dir, "tags", self.io) catch return failed;
        }
        // Like Vim's `tags=./tags;`: every `tags` from the root upward, nearest
        // first, so a small nested tags file does not hide the project's.
        const real = std.Io.Dir.cwd().realPathFileAlloc(self.io, self.root, self.allocator) catch return failed;
        defer self.allocator.free(real);
        var sources: std.ArrayList(Source) = .empty;
        var bytes: std.ArrayList(u8) = .empty;
        var dir_path: ?[]const u8 = real;
        while (dir_path) |dir| : (dir_path = std.fs.path.dirname(dir)) {
            self.append(dir, &sources, &bytes) catch |err| {
                for (sources.items) |source| self.allocator.free(source.root);
                sources.deinit(self.allocator);
                bytes.deinit(self.allocator);
                return .{ .operation = operation, .outcome = if (err == error.StreamTooLong) .too_large else .failed };
            };
        }
        if (sources.items.len == 0) {
            bytes.deinit(self.allocator);
            return .{ .operation = operation, .outcome = .missing };
        }
        const owned_sources = sources.toOwnedSlice(self.allocator) catch {
            for (sources.items) |source| self.allocator.free(source.root);
            sources.deinit(self.allocator);
            bytes.deinit(self.allocator);
            return failed;
        };
        const owned_bytes = bytes.toOwnedSlice(self.allocator) catch {
            freeSources(self.allocator, owned_sources);
            bytes.deinit(self.allocator);
            return failed;
        };
        const index = parse(self.allocator, owned_sources, owned_bytes) catch |err| return .{
            .operation = operation,
            .outcome = if (err == error.TooLarge) .too_large else .failed,
        };
        return .{ .operation = operation, .outcome = .ready, .index = index };
    }
    /// Appends `dir/tags` to the index input when it exists.
    fn append(self: *Worker, dir: []const u8, sources: *std.ArrayList(Source), bytes: *std.ArrayList(u8)) !void {
        const tags_path = try std.fs.path.join(self.allocator, &.{ dir, "tags" });
        defer self.allocator.free(tags_path);
        var file = std.Io.Dir.cwd().openFile(self.io, tags_path, .{ .allow_directory = false }) catch |err| switch (err) {
            error.FileNotFound, error.IsDir => return,
            else => return err,
        };
        defer file.close(self.io);
        const size = try file.length(self.io);
        if (bytes.items.len + size >= max_bytes) return error.StreamTooLong;
        try bytes.ensureUnusedCapacity(self.allocator, @intCast(size + 1));
        const root = try self.allocator.dupe(u8, dir);
        sources.append(self.allocator, .{ .root = root, .start = @intCast(bytes.items.len) }) catch |err| {
            self.allocator.free(root);
            return err;
        };
        var reader = file.reader(self.io, &.{});
        try reader.interface.appendRemaining(self.allocator, bytes, .limited(max_bytes - bytes.items.len));
        if (bytes.items.len != 0 and bytes.items[bytes.items.len - 1] != '\n') try bytes.append(self.allocator, '\n');
    }
};

fn testIndex(text: []const u8) !Index {
    const a = std.testing.allocator;
    const sources = try a.alloc(Source, 1);
    sources[0] = .{ .root = try a.dupe(u8, "/tmp/demo"), .start = 0 };
    return parse(a, sources, try a.dupe(u8, text));
}

test "numeric and pattern ctags entries parse and exact names are sorted" {
    const t = std.testing;
    var index = try testIndex("!_TAG_FILE_FORMAT\t2\nzed\tsrc/z.c\t14;\"\tf\na\tsrc/a.c\t3;\"\tv\na\tsrc/b.c\t9;\"\tf\npat\tsrc/a.c\t/^int pat(void)$/;\"\tf\tline:5\nbad\tsrc/a.c\t;\"\tf\n");
    defer index.deinit();
    try t.expectEqual(@as(usize, 4), index.records.len);
    const found = index.matches("a");
    try t.expectEqual(@as(usize, 2), found.end - found.start);
    const path = try index.path(t.allocator, found.start);
    defer t.allocator.free(path);
    try t.expectEqualStrings("/tmp/demo/src/a.c", path);
    try t.expectEqual(@as(?usize, 9), index.entry(found.start + 1).line);
    const pat = index.entry(index.matches("pat").start);
    try t.expectEqualStrings("^int pat(void)$", pat.pattern);
    try t.expectEqual(@as(?usize, 5), pat.line);
    try t.expectEqualStrings("f", pat.kind);
    const missing = index.matches("missing");
    try t.expectEqual(missing.start, missing.end);
}

test "pattern addresses locate the definition even after the line moved" {
    const t = std.testing;
    var index = try testIndex(
        "esp_init\tc/a.c\t/^esp_err_t esp_init(void)$/;\"\tf\n" ++
            "path\tc/a.c\t/^\\/\\* a\\\\b \\/ *\\/$/;\"\tv\n" ++
            "trunc\tc/a.c\t/^static int trunc(int a,/;\"\tf\n" ++
            "gone\tc/a.c\t/^void gone(void)$/;\"\tf\tline:2\n",
    );
    defer index.deinit();
    const source = "// esp_err_t esp_init(void)\nesp_err_t esp_init(void) {}\n/* a\\b / */\n" ++
        "esp_err_t esp_init(void)\n{\nstatic int trunc(int a, int b)\n";
    // Skips the commented mention (not at line start) and the `{}` line (not at line end).
    try t.expectEqual(std.mem.indexOf(u8, source, "\nesp_err_t esp_init(void)\n").? + 1, locate(index.entry(index.matches("esp_init").start), source));
    try t.expectEqual(std.mem.indexOf(u8, source, "/* a").?, locate(index.entry(index.matches("path").start), source));
    try t.expectEqual(std.mem.indexOf(u8, source, "static").?, locate(index.entry(index.matches("trunc").start), source));
    try t.expectEqual(@as(usize, 28), locate(index.entry(index.matches("gone").start), source));
}

test "generation uses installed-style ctags executable and atomically loads tags" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const command = try std.fs.path.join(t.allocator, &.{ root, "fake-ctags" });
    defer t.allocator.free(command);
    var script = try tmp.dir.createFile(t.io, "fake-ctags", .{});
    try script.writeStreamingAll(t.io, "#!/bin/sh\nprintf 'thing\\tsrc/a.c\\t7;\"\\tf\\n' > \"$4\"\n");
    try script.setPermissions(t.io, .fromMode(0o755));
    script.close(t.io);
    const worker = try Worker.create(t.allocator, t.io, root, command);
    defer worker.destroy();
    try t.expect(worker.request(.generate));
    var result: ?Result = null;
    for (0..5000) |_| {
        result = worker.poll();
        if (result != null) break;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    var completed = result orelse return error.TagWorkerTimeout;
    defer if (completed.index) |*index| index.deinit();
    try t.expectEqual(Outcome.ready, completed.outcome);
    try t.expectEqual(@as(usize, 1), completed.index.?.records.len);
    const thing = completed.index.?.entry(0);
    try t.expectEqualStrings("thing", thing.name);
    try t.expectEqual(@as(?usize, 7), thing.line);
    const disk = try tmp.dir.readFileAlloc(t.io, "tags", t.allocator, .limited(1024));
    defer t.allocator.free(disk);
    try t.expect(std.mem.indexOf(u8, disk, "thing") != null);
}

test "load merges ancestor tags files, nearest first, without nested shadowing" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "components/x");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "tags", .data = "shared\tlib/s.c\t/^int shared;$/;\"\tv\nthing\tcomponents/x/a.c\t/^int thing;$/;\"\tv\n" });
    // No trailing newline: concatenation must not fuse it with the next file.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "components/x/tags", .data = "shared\tlocal.c\t/^int shared;$/;\"\tv" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const nested = try std.fs.path.join(t.allocator, &.{ root, "components", "x" });
    defer t.allocator.free(nested);
    const worker = try Worker.create(t.allocator, t.io, nested, "ctags");
    defer worker.destroy();
    try t.expect(worker.request(.load));
    for (0..5000) |_| {
        if (worker.poll()) |completed| {
            var result = completed;
            defer if (result.index) |*index| index.deinit();
            try t.expectEqual(Outcome.ready, result.outcome);
            const index = &result.index.?;
            const thing = index.matches("thing");
            try t.expectEqual(@as(usize, 1), thing.end - thing.start);
            const thing_path = try index.path(t.allocator, thing.start);
            defer t.allocator.free(thing_path);
            try t.expect(std.mem.startsWith(u8, thing_path, nested));
            const shared = index.matches("shared");
            try t.expectEqual(@as(usize, 2), shared.end - shared.start);
            const near = try index.path(t.allocator, shared.start);
            defer t.allocator.free(near);
            const far = try index.path(t.allocator, shared.start + 1);
            defer t.allocator.free(far);
            try t.expect(std.mem.startsWith(u8, near, nested) and std.mem.endsWith(u8, near, "local.c"));
            try t.expect(std.mem.startsWith(u8, far, root) and std.mem.endsWith(u8, far, "lib/s.c"));
            return;
        }
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    return error.TagWorkerTimeout;
}

test "missing ctags executable reports a specific outcome" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const worker = try Worker.create(t.allocator, t.io, root, "/definitely/not/installed/ctags");
    defer worker.destroy();
    try t.expect(worker.request(.generate));
    for (0..5000) |_| {
        if (worker.poll()) |result| {
            try t.expectEqual(Outcome.ctags_missing, result.outcome);
            return;
        }
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    return error.TagWorkerTimeout;
}

test "installed ctags generates definitions through the editor worker" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const probe = std.process.run(t.allocator, t.io, .{
        .argv = &.{ "ctags", "--version" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch |err| {
        if (err == error.FileNotFound) return error.SkipZigTest;
        return err;
    };
    defer t.allocator.free(probe.stdout);
    defer t.allocator.free(probe.stderr);
    if (probe.term != .exited or probe.term.exited != 0) return error.CtagsVersionFailed;

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "main.c",
        .data = "int compute(int value) { return value + 1; }\nint main(void) { return compute(3); }\n",
    });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const worker = try Worker.create(t.allocator, t.io, root, "ctags");
    defer worker.destroy();
    try t.expect(worker.request(.generate));
    for (0..5000) |_| {
        if (worker.poll()) |completed| {
            var result = completed;
            defer if (result.index) |*index| index.deinit();
            try t.expectEqual(Outcome.ready, result.outcome);
            const index = &result.index.?;
            const matches = index.matches("compute");
            try t.expectEqual(@as(usize, 1), matches.end - matches.start);
            const compute = index.entry(matches.start);
            try t.expect(std.mem.endsWith(u8, compute.path, "main.c"));
            try t.expectEqual(@as(?usize, 1), compute.line);
            const disk = try tmp.dir.readFileAlloc(t.io, "tags", t.allocator, .limited(4096));
            defer t.allocator.free(disk);
            try t.expect(std.mem.indexOf(u8, disk, "compute\tmain.c\t1;\"") != null);
            return;
        }
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    return error.TagWorkerTimeout;
}
