//! ctags-backed symbol index. Disk IO, process execution, parsing and sorting
//! run on one worker; the editor only swaps completed immutable indexes.
const std = @import("std");
const spsc = @import("../core/spsc.zig");

pub const Entry = struct {
    name: []const u8,
    path: []const u8,
    line: usize,
    kind: []const u8,
};

pub const Index = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(allocator: std.mem.Allocator) Index {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }
    pub fn deinit(self: *Index) void {
        self.arena.deinit();
    }
    pub fn matches(self: *const Index, name: []const u8) []const Entry {
        var lo: usize = 0;
        var hi = self.entries.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, self.entries.items[mid].name, name) == .lt)
                lo = mid + 1
            else
                hi = mid;
        }
        const first = lo;
        while (lo < self.entries.items.len and std.mem.eql(u8, self.entries.items[lo].name, name)) : (lo += 1) {}
        return self.entries.items[first..lo];
    }
};

fn less(_: void, a: Entry, b: Entry) bool {
    const name_order = std.mem.order(u8, a.name, b.name);
    if (name_order != .eq) return name_order == .lt;
    const path_order = std.mem.order(u8, a.path, b.path);
    if (path_order != .eq) return path_order == .lt;
    return a.line < b.line;
}

pub fn parse(allocator: std.mem.Allocator, root: []const u8, bytes: []const u8) !Index {
    var index = Index.init(allocator);
    errdefer index.deinit();
    const a = index.arena.allocator();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        if (raw.len == 0 or raw[0] == '!') continue;
        const first = std.mem.indexOfScalar(u8, raw, '\t') orelse continue;
        const second_rel = std.mem.indexOfScalar(u8, raw[first + 1 ..], '\t') orelse continue;
        const second = first + 1 + second_rel;
        const name = raw[0..first];
        const path = raw[first + 1 .. second];
        if (name.len == 0 or path.len == 0) continue;
        const address = raw[second + 1 ..];
        const digits = std.mem.indexOfScalar(u8, address, ';') orelse address.len;
        const line = std.fmt.parseInt(usize, address[0..digits], 10) catch continue;
        if (line == 0) continue;
        const kind_start = if (std.mem.indexOf(u8, address, ";\"\t")) |at| at + 3 else address.len;
        const kind_end = if (kind_start < address.len) std.mem.indexOfScalarPos(u8, address, kind_start, '\t') orelse address.len else address.len;
        const absolute = if (std.fs.path.isAbsolute(path))
            try a.dupe(u8, path)
        else
            try std.fs.path.join(a, &.{ root, path });
        try index.entries.append(a, .{
            .name = try a.dupe(u8, name),
            .path = absolute,
            .line = line,
            .kind = try a.dupe(u8, address[kind_start..kind_end]),
        });
        if (index.entries.items.len == 1_000_000) return error.TooManyTags;
    }
    std.mem.sort(Entry, index.entries.items, {}, less);
    return index;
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
        if (operation == .generate) {
            const temp = std.fmt.allocPrint(self.allocator, ".nitro-tags-{x}.tmp", .{(if (@import("builtin").os.tag == .windows) std.os.windows.GetCurrentProcessId() else std.os.linux.getpid())}) catch return .{ .operation = operation, .outcome = .failed };
            defer self.allocator.free(temp);
            var dir = std.Io.Dir.cwd().openDir(self.io, self.root, .{}) catch return .{ .operation = operation, .outcome = .failed };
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
            if (process.term != .exited or process.term.exited != 0) return .{ .operation = operation, .outcome = .failed };
            dir.rename(temp, dir, "tags", self.io) catch return .{ .operation = operation, .outcome = .failed };
        }
        var dir = std.Io.Dir.cwd().openDir(self.io, self.root, .{}) catch return .{ .operation = operation, .outcome = .failed };
        defer dir.close(self.io);
        const bytes = dir.readFileAlloc(self.io, "tags", self.allocator, .limited(64 * 1024 * 1024)) catch |err| return .{
            .operation = operation,
            .outcome = if (err == error.FileNotFound) .missing else if (err == error.StreamTooLong) .too_large else .failed,
        };
        defer self.allocator.free(bytes);
        const index = parse(self.allocator, self.root, bytes) catch |err| return .{
            .operation = operation,
            .outcome = if (err == error.TooManyTags) .too_large else .failed,
        };
        return .{ .operation = operation, .outcome = .ready, .index = index };
    }
};

test "numeric ctags entries parse and exact names are sorted" {
    const t = std.testing;
    var index = try parse(t.allocator, "/tmp/demo", "!_TAG_FILE_FORMAT\t2\nzed\tsrc/z.c\t14;\"\tf\na\tsrc/a.c\t3;\"\tv\na\tsrc/b.c\t9;\"\tf\nbad\tsrc/a.c\t/^pattern$/;\"\tf\n");
    defer index.deinit();
    try t.expectEqual(@as(usize, 3), index.entries.items.len);
    const found = index.matches("a");
    try t.expectEqual(@as(usize, 2), found.len);
    try t.expectEqualStrings("/tmp/demo/src/a.c", found[0].path);
    try t.expectEqual(@as(usize, 9), found[1].line);
    try t.expectEqual(@as(usize, 0), index.matches("missing").len);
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
    try t.expectEqual(@as(usize, 1), completed.index.?.entries.items.len);
    try t.expectEqualStrings("thing", completed.index.?.entries.items[0].name);
    try t.expectEqual(@as(usize, 7), completed.index.?.entries.items[0].line);
    const disk = try tmp.dir.readFileAlloc(t.io, "tags", t.allocator, .limited(1024));
    defer t.allocator.free(disk);
    try t.expect(std.mem.indexOf(u8, disk, "thing") != null);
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
            const matches = result.index.?.matches("compute");
            try t.expectEqual(@as(usize, 1), matches.len);
            try t.expect(std.mem.endsWith(u8, matches[0].path, "main.c"));
            try t.expectEqual(@as(usize, 1), matches[0].line);
            const disk = try tmp.dir.readFileAlloc(t.io, "tags", t.allocator, .limited(4096));
            defer t.allocator.free(disk);
            try t.expect(std.mem.indexOf(u8, disk, "compute\tmain.c\t1;\"") != null);
            return;
        }
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    return error.TagWorkerTimeout;
}
