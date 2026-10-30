//! Lazy tree snapshots: directory IO, sorting, model construction and retired
//! model destruction all belong to this worker. Only expanded directories are
//! read. A generation travels with each owned request/result. The worker checks
//! directory metadata every 250ms and publishes changed snapshots while idle.
const std = @import("std");
const model = @import("file_tree.zig");
const spsc = @import("../core/spsc.zig");
const refresh_ns = 250 * std.time.ns_per_ms;

pub const Scanner = struct {
    const Request = struct {
        generation: u64,
        root: []u8,
        expanded: std.ArrayList([]const u8) = .empty,
        fn deinit(self: *Request, a: std.mem.Allocator) void {
            a.free(self.root);
            for (self.expanded.items) |path| a.free(path);
            self.expanded.deinit(a);
        }
    };
    pub const Result = struct { generation: u64, tree: ?model.FileTree = null };
    allocator: std.mem.Allocator,
    io: std.Io,
    requests: spsc.Spsc(Request, 4) = .{},
    results: spsc.Spsc(Result, 4) = .{},
    retired: spsc.Spsc(model.FileTree, 8) = .{},
    wake_epoch: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    generation: u64 = 0,
    requested_revision: u64 = 0,
    pending: ?Request = null,

    pub fn create(a: std.mem.Allocator, io: std.Io) !*Scanner {
        const self = try a.create(Scanner);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .io = io };
        self.thread = try std.Thread.spawn(.{}, worker, .{self});
        return self;
    }
    pub fn destroy(self: *Scanner) void {
        self.stop.store(true, .release);
        self.wake();
        if (self.thread) |thread| thread.join();
        if (self.pending) |*req| req.deinit(self.allocator);
        while (self.requests.pop()) |r| {
            var req = r;
            req.deinit(self.allocator);
        }
        while (self.results.pop()) |r| {
            var result = r;
            if (result.tree) |*tree| tree.deinit();
        }
        self.drainRetired();
        self.allocator.destroy(self);
    }
    pub fn request(self: *Scanner, tree: *const model.FileTree, root: []const u8) !void {
        var next = Request{ .generation = self.generation +% 1, .root = try self.allocator.dupe(u8, root) };
        errdefer next.deinit(self.allocator);
        if (tree.rootPath()) |old_root| {
            if (std.mem.eql(u8, root, old_root)) for (tree.nodes.items) |node| {
                if (node.parent != null and node.kind == .directory and node.expanded) {
                    var parent = node.parent;
                    var visible = true;
                    while (parent) |id| {
                        const ancestor = tree.node(id).?;
                        if (!ancestor.expanded) {
                            visible = false;
                            break;
                        }
                        parent = ancestor.parent;
                    }
                    if (!visible) continue;
                    const path = try self.allocator.dupe(u8, node.path);
                    errdefer self.allocator.free(path);
                    try next.expanded.append(self.allocator, path);
                }
            };
        }
        self.generation = next.generation;
        self.requested_revision = tree.revision;
        if (self.pending) |*old| old.deinit(self.allocator);
        self.pending = next;
        self.flush();
    }
    fn flush(self: *Scanner) void {
        if (self.pending) |next| {
            self.requests.push(next) catch return;
            self.pending = null;
            self.wake();
        }
    }
    fn wake(self: *Scanner) void {
        _ = self.wake_epoch.fetchAdd(1, .release);
        if (@import("builtin").os.tag == .linux)
            _ = std.os.linux.futex_3arg(&self.wake_epoch.raw, .{ .cmd = .WAKE, .private = true }, 1);
    }
    /// An old snapshot is retired alongside every accepted or stale result;
    /// backpressure leaves results queued instead of freeing on the UI thread.
    pub fn poll(self: *Scanner, tree: *model.FileTree) ?bool {
        self.flush();
        while (self.retired.count() < 8) {
            var result = self.results.pop() orelse return null;
            if (result.generation != self.generation) {
                if (result.tree) |old| {
                    self.retired.push(old) catch unreachable;
                    self.wake();
                }
                continue;
            }
            if (result.tree) |*next| {
                next.visible = tree.visible;
                next.focused = tree.focused;
                if (tree.selectedPath()) |path| _ = next.selectPath(path);
                next.revision = tree.revision +% 1;
                self.retired.push(tree.*) catch unreachable;
                self.wake();
                tree.* = next.*;
                self.requested_revision = tree.revision;
                return true;
            }
            return false;
        }
        return null;
    }
    fn drainRetired(self: *Scanner) void {
        while (self.retired.pop()) |old| {
            var tree = old;
            tree.deinit();
        }
    }
    fn cancelled(self: *Scanner) bool {
        return self.stop.load(.acquire) or self.requests.count() != 0;
    }
    fn build(self: *Scanner, req: *const Request) !model.FileTree {
        var tree = model.FileTree.init(self.allocator);
        errdefer tree.deinit();
        const id = try tree.beginRefresh(req.root);
        // Always read the root. Expanded descendants are requested explicitly;
        // closed subtrees (including enormous caches) are never traversed.
        try self.readDirectory(&tree, id, req.root, req.root);
        for (req.expanded.items) |path| {
            self.readDirectory(&tree, id, req.root, path) catch |err| switch (err) {
                // Expanded folders can disappear or become files between scans.
                error.FileNotFound, error.NotDir => continue,
                else => return err,
            };
        }
        if (self.cancelled()) return error.Cancelled;
        try tree.finishRefresh(id);
        for (req.expanded.items) |path| {
            if (tree.lookup(path)) |node| _ = tree.setExpanded(node, true);
        }
        return tree;
    }
    fn readDirectory(self: *Scanner, tree: *model.FileTree, id: model.RefreshId, root: []const u8, path: []const u8) !void {
        if (self.cancelled()) return error.Cancelled;
        var dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (self.cancelled()) return error.Cancelled;
            if (std.mem.eql(u8, entry.name, ".git") or std.mem.indexOf(u8, entry.name, ".nitro-") != null) continue;
            if (entry.kind != .directory and entry.kind != .file) continue;
            const prefix = if (std.mem.eql(u8, root, path)) "" else path[root.len + @intFromBool(!std.mem.endsWith(u8, root, "/")) ..];
            const relative = if (prefix.len == 0) try self.allocator.dupe(u8, entry.name) else try std.mem.concat(self.allocator, u8, &.{ prefix, "/", entry.name });
            defer self.allocator.free(relative);
            try tree.appendScanEntry(id, .{ .path = relative, .kind = if (entry.kind == .directory) .directory else .file });
        }
    }
    fn worker(self: *Scanner) void {
        var active: ?Request = null;
        defer if (active) |*req| req.deinit(self.allocator);
        var observed: u64 = 0;
        var published: u64 = 0;
        var next_check: i128 = 0;
        while (!self.stop.load(.acquire)) {
            const epoch = self.wake_epoch.load(.acquire);
            self.drainRetired();
            var newest: ?Request = null;
            while (self.requests.pop()) |next| {
                if (newest) |*old| old.deinit(self.allocator);
                newest = next;
            }
            if (newest) |*req| {
                defer if (newest) |*remaining| remaining.deinit(self.allocator);
                // Sample before scanning so changes during a scan are retried.
                const stamp = self.directoryFingerprint(req);
                var result = Result{ .generation = req.generation };
                result.tree = self.build(req) catch |err| blk: {
                    if (err == error.Cancelled) continue;
                    break :blk null;
                };
                if (result.tree) |*tree| {
                    observed = stamp;
                    published = treeFingerprint(tree);
                    if (active) |*old| old.deinit(self.allocator);
                    active = req.*;
                    newest = null;
                } else if (active) |*old| {
                    // Failed navigation leaves the previous root visible and watched.
                    old.generation = req.generation;
                }
                next_check = std.Io.Timestamp.now(self.io, .awake).nanoseconds + refresh_ns;
                self.publish(result);
            } else if (active) |*req| {
                const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                if (now < next_check) {
                    self.wait(epoch, @intCast(next_check - now));
                    continue;
                }
                next_check = now + refresh_ns;
                const stamp = self.directoryFingerprint(req);
                if (stamp == observed) continue;
                var tree = self.build(req) catch continue;
                const fingerprint = treeFingerprint(&tree);
                observed = stamp;
                if (fingerprint == published) {
                    // Ignored temp files/metadata changes must not wake the GPU.
                    tree.deinit();
                    continue;
                }
                published = fingerprint;
                self.publish(.{ .generation = req.generation, .tree = tree });
            } else {
                self.wait(epoch, null);
            }
        }
    }
    fn publish(self: *Scanner, value: Result) void {
        var result = value;
        while (true) {
            self.drainRetired();
            self.results.push(result) catch {
                if (self.cancelled()) {
                    if (result.tree) |*tree| tree.deinit();
                    return;
                }
                sleep();
                continue;
            };
            return;
        }
    }
    fn wait(self: *Scanner, epoch: u32, ns: ?u64) void {
        if (self.stop.load(.acquire)) return;
        if (@import("builtin").os.tag == .linux) {
            var timeout: std.os.linux.timespec = if (ns) |n| .{
                .sec = @intCast(n / std.time.ns_per_s),
                .nsec = @intCast(n % std.time.ns_per_s),
            } else undefined;
            _ = std.os.linux.futex_4arg(&self.wake_epoch.raw, .{ .cmd = .WAIT, .private = true }, epoch, if (ns != null) &timeout else null);
        } else {
            // Bound request/shutdown latency on platforms without Linux futexes.
            std.Io.sleep(self.io, .fromNanoseconds(@min(ns orelse refresh_ns, 10 * std.time.ns_per_ms)), .awake) catch {};
        }
    }
    fn directoryFingerprint(self: *Scanner, req: *const Request) u64 {
        var hash = std.hash.Wyhash.init(0);
        hashDirectory(self.io, req.root, &hash);
        for (req.expanded.items) |path| hashDirectory(self.io, path, &hash);
        return hash.final();
    }
};

fn hashDirectory(io: std.Io, path: []const u8, hash: *std.hash.Wyhash) void {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch {
        hash.update("missing");
        return;
    };
    hash.update(std.mem.asBytes(&stat.inode));
    hash.update(std.mem.asBytes(&stat.mtime.nanoseconds));
    hash.update(std.mem.asBytes(&stat.ctime.nanoseconds));
}

fn treeFingerprint(tree: *const model.FileTree) u64 {
    var hash = std.hash.Wyhash.init(0);
    hash.update(tree.rootPath().?);
    var rows = tree.visibleChildren();
    while (rows.next()) |id| {
        const node = tree.node(id).?;
        hash.update(node.path);
        hash.update(&.{ @backingInt(node.kind), @intFromBool(node.expanded), 0 });
    }
    return hash.final();
}

fn sleep() void {
    if (@import("builtin").os.tag == .windows) {
        Sleep(1);
    } else {
        const delay: std.c.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
        _ = std.c.nanosleep(&delay, null);
    }
}
extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;

fn awaitResult(scanner: *Scanner, tree: *model.FileTree) !bool {
    for (0..5000) |_| {
        if (scanner.poll(tree)) |success| return success;
        sleep();
    }
    return error.TestScanTimeout;
}

test "lazy worker publishes empty directories and only scans expanded descendants" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "empty", .default_dir);
    try tmp.dir.createDir(t.io, "child", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "child/inside.txt", .data = "hello" });
    var path_buf: [4096]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(t.io, &path_buf)];
    const child = try std.mem.concat(t.allocator, u8, &.{ root, "/child" });
    defer t.allocator.free(child);
    const inside = try std.mem.concat(t.allocator, u8, &.{ child, "/inside.txt" });
    defer t.allocator.free(inside);
    var tree = model.FileTree.init(t.allocator);
    defer tree.deinit();
    const scanner = try Scanner.create(t.allocator, t.io);
    defer scanner.destroy();
    try scanner.request(&tree, root);
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqual(@as(usize, 2), tree.visibleChildCount());
    try t.expect(tree.lookup(inside) == null);
    try t.expect(tree.setExpanded(tree.lookup(child).?, true));
    try scanner.request(&tree, root);
    try t.expect(try awaitResult(scanner, &tree));
    try t.expect(tree.lookup(inside) != null);
    try t.expectEqual(@as(usize, 3), tree.visibleChildCount());
    // Collapsing immediately changes the visible rows, before worker delivery.
    try t.expect(tree.setExpanded(tree.lookup(child).?, false));
    try t.expectEqual(@as(usize, 2), tree.visibleChildCount());
    try scanner.request(&tree, root);
    try t.expect(try awaitResult(scanner, &tree));
    try t.expect(tree.lookup(inside) == null);
}

test "rapid root changes discard stale results and a failed scan preserves the old model" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "child", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "parent.txt", .data = "parent" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "child/inside.txt", .data = "child" });
    var path_buf: [4096]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(t.io, &path_buf)];
    const child = try std.mem.concat(t.allocator, u8, &.{ root, "/child" });
    defer t.allocator.free(child);
    var tree = model.FileTree.init(t.allocator);
    defer tree.deinit();
    const scanner = try Scanner.create(t.allocator, t.io);
    defer scanner.destroy();
    for (0..20) |i| try scanner.request(&tree, if (i % 2 == 0) root else child);
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqualStrings(child, tree.rootPath().?);
    try t.expectEqual(@as(usize, 1), tree.visibleChildCount());
    try t.expectEqualStrings("inside.txt", tree.name(tree.visibleChildAt(0).?).?);
    try scanner.request(&tree, root);
    // Root and rows stay coherent while waiting for the parent.
    try t.expectEqualStrings(child, tree.rootPath().?);
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqualStrings(root, tree.rootPath().?);
    try t.expectEqual(@as(usize, 2), tree.visibleChildCount());
    const previous_revision = tree.revision;
    try scanner.request(&tree, "/definitely/not/a/nitro-tree-directory");
    try t.expect(!try awaitResult(scanner, &tree));
    try t.expectEqualStrings(root, tree.rootPath().?);
    try t.expectEqual(previous_revision, tree.revision);
}

test "idle tree follows external create rename and delete without a request" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(t.io, &path_buf)];
    var tree = model.FileTree.init(t.allocator);
    defer tree.deinit();
    const scanner = try Scanner.create(t.allocator, t.io);
    defer scanner.destroy();
    try scanner.request(&tree, root);
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqual(@as(usize, 0), tree.visibleChildCount());
    const generation = scanner.generation;

    try tmp.dir.writeFile(t.io, .{ .sub_path = "created.txt", .data = "new" });
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqualStrings("created.txt", tree.name(tree.visibleChildAt(0).?).?);
    try tmp.dir.rename("created.txt", tmp.dir, "renamed.txt", t.io);
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqualStrings("renamed.txt", tree.name(tree.visibleChildAt(0).?).?);
    try tmp.dir.deleteFile(t.io, "renamed.txt");
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqual(@as(usize, 0), tree.visibleChildCount());
    try t.expectEqual(generation, scanner.generation);
}

test "external nested changes retain expansion selection and focus and tolerate removed folders" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "child", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "child/keep.txt", .data = "keep" });
    var path_buf: [4096]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(t.io, &path_buf)];
    const child = try std.mem.concat(t.allocator, u8, &.{ root, "/child" });
    defer t.allocator.free(child);
    const keep = try std.mem.concat(t.allocator, u8, &.{ child, "/keep.txt" });
    defer t.allocator.free(keep);
    var tree = model.FileTree.init(t.allocator);
    defer tree.deinit();
    const scanner = try Scanner.create(t.allocator, t.io);
    defer scanner.destroy();
    try scanner.request(&tree, root);
    try t.expect(try awaitResult(scanner, &tree));
    _ = tree.setExpanded(tree.lookup(child).?, true);
    try scanner.request(&tree, root);
    try t.expect(try awaitResult(scanner, &tree));
    try t.expect(tree.selectPath(keep));
    tree.focused = true;
    tree.visible = false;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "child/new.txt", .data = "new" });
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqual(@as(usize, 3), tree.visibleChildCount());
    try t.expectEqualStrings(keep, tree.selectedPath().?);
    try t.expect(tree.node(tree.lookup(child).?).?.expanded);
    try t.expect(tree.focused);
    try t.expect(!tree.visible);
    try tmp.dir.deleteTree(t.io, "child");
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqual(@as(usize, 0), tree.visibleChildCount());
    // Replacing the formerly expanded directory with a file must also work.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "child", .data = "file" });
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqual(model.Kind.file, tree.node(tree.lookup(child).?).?.kind);
}

test "unchanged rows and collapsed subtrees do not publish idle refreshes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "closed", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "keep.txt", .data = "keep" });
    var path_buf: [4096]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(t.io, &path_buf)];
    var tree = model.FileTree.init(t.allocator);
    defer tree.deinit();
    const scanner = try Scanner.create(t.allocator, t.io);
    defer scanner.destroy();
    try scanner.request(&tree, root);
    try t.expect(try awaitResult(scanner, &tree));
    const revision = tree.revision;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "closed/hidden.txt", .data = "hidden" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "keep.txt", .data = "updated contents" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".nitro-temp", .data = "ignored" });
    for (0..700) |_| {
        try t.expect(scanner.poll(&tree) == null);
        sleep();
    }
    try t.expectEqual(revision, tree.revision);
    try t.expectEqual(@as(usize, 2), tree.visibleChildCount());
    // Expanding later must see the file created while the directory was closed.
    _ = tree.setExpanded(tree.visibleChildAt(0).?, true);
    try scanner.request(&tree, root);
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqual(@as(usize, 3), tree.visibleChildCount());
}

test "directory watching follows navigation and survives a failed root request" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "child", .default_dir);
    var path_buf: [4096]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(t.io, &path_buf)];
    const child = try std.mem.concat(t.allocator, u8, &.{ root, "/child" });
    defer t.allocator.free(child);
    var tree = model.FileTree.init(t.allocator);
    defer tree.deinit();
    const scanner = try Scanner.create(t.allocator, t.io);
    defer scanner.destroy();
    try scanner.request(&tree, root);
    try t.expect(try awaitResult(scanner, &tree));
    try scanner.request(&tree, child);
    try t.expect(try awaitResult(scanner, &tree));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "child/new.txt", .data = "new" });
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqualStrings(child, tree.rootPath().?);
    try scanner.request(&tree, "/definitely/not/a/nitro-tree-directory");
    try t.expect(!try awaitResult(scanner, &tree));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "child/second.txt", .data = "second" });
    try t.expect(try awaitResult(scanner, &tree));
    try t.expectEqualStrings(child, tree.rootPath().?);
    try t.expectEqual(@as(usize, 2), tree.visibleChildCount());
}
