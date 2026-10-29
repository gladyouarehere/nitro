//! editor/file_tree — bounded, headless project tree model.
//!
//! Scanning is deliberately a seam: callers run a ScanFunction on a worker (or
//! provide batches from one) and hand entries to beginRefresh/appendScanBatch.
//! The tree is only rebuilt by finishRefresh, so drawing never performs IO.
//! Paths in ScanEntry are relative to the supplied refresh root and use '/'.
const std = @import("std");

/// Hard ceilings keep malformed or unexpectedly large projects from exhausting
/// persistent storage. A scanner can stop before either limit and report its
/// own truncation through its application protocol.
pub const max_nodes: usize = 16 * 1024;
pub const max_scan_entries: usize = max_nodes;
pub const max_path_bytes: usize = 4096;
pub const max_depth: usize = 256;

pub const NodeId = u32;
pub const RefreshId = u64;

pub const Kind = enum {
    directory,
    file,
};

pub const Key = enum {
    up,
    down,
    left,
    right,
    home,
    end,
    enter,
    space,
    toggle_visibility,
};

pub const ScanEntry = struct {
    /// Relative path below the refresh root. Intermediate directories may be
    /// omitted; the model creates them from file paths.
    path: []const u8,
    kind: Kind,
};

pub const ScanFunction = *const fn (ctx: *anyopaque, root_path: []const u8, sink: *ScanSink) anyerror!void;

pub const Node = struct {
    id: NodeId,
    parent: ?NodeId,
    kind: Kind,
    /// Owned by FileTree and valid until the next successful refresh/deinit.
    path: []const u8,
    expanded: bool = false,
    children: std.ArrayList(NodeId) = .empty,
};

pub const FileTree = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
    selected: ?NodeId = null,
    revision: u64 = 0,
    /// Visible row index under the pointer, independent of selection.
    hovered_row: ?usize = null,
    visible: bool = true,
    focused: bool = false,

    pending: std.ArrayList(PendingEntry) = .empty,
    refresh_root: ?[]u8 = null,
    refresh_id: RefreshId = 0,
    root_path: ?[]u8 = null,

    const PendingEntry = struct {
        path: []u8,
        kind: Kind,
    };

    pub fn init(allocator: std.mem.Allocator) FileTree {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *FileTree) void {
        self.clearTree();
        self.clearPending();
        self.nodes.deinit(self.allocator);
        self.pending.deinit(self.allocator);
    }

    /// Starts a staged refresh. The old tree remains drawable until
    /// finishRefresh succeeds. A second active refresh is rejected so a stale
    /// worker cannot silently replace a newer request.
    pub fn beginRefresh(self: *FileTree, root_path: []const u8) !RefreshId {
        if (self.refresh_root != null) return error.RefreshActive;
        if (root_path.len == 0 or root_path.len > max_path_bytes) return error.InvalidRoot;

        const owned_root = try self.allocator.dupe(u8, root_path);
        errdefer self.allocator.free(owned_root);
        self.refresh_root = owned_root;
        self.refresh_id +%= 1;
        if (self.refresh_id == 0) self.refresh_id = 1;
        return self.refresh_id;
    }

    /// Adds one worker-produced entry to the staged refresh. Entry bytes are
    /// copied immediately, so a scanner may reuse its own batch buffer.
    pub fn appendScanEntry(self: *FileTree, id: RefreshId, entry: ScanEntry) !void {
        if (self.refresh_root == null) return error.NoRefresh;
        if (id != self.refresh_id) return error.StaleRefresh;
        if (self.pending.items.len >= max_scan_entries) return error.TooManyEntries;
        try validateRelativePath(entry.path);
        const copy = try self.allocator.dupe(u8, entry.path);
        errdefer self.allocator.free(copy);
        try self.pending.append(self.allocator, .{ .path = copy, .kind = entry.kind });
    }

    /// Adds a bounded batch. This is the intended handoff API for an
    /// incremental/asynchronous scanner.
    pub fn appendScanBatch(self: *FileTree, id: RefreshId, entries: []const ScanEntry) !void {
        if (entries.len > max_scan_entries -| self.pending.items.len) return error.TooManyEntries;
        for (entries) |entry| try self.appendScanEntry(id, entry);
    }

    /// Completes a staged refresh and atomically makes the rebuilt model the
    /// current model. On failure, the previous tree and staged entries remain
    /// available for cancellation/retry.
    pub fn finishRefresh(self: *FileTree, id: RefreshId) !void {
        const refresh_root_path = self.refresh_root orelse return error.NoRefresh;
        if (id != self.refresh_id) return error.StaleRefresh;
        try self.rebuild(refresh_root_path, self.pending.items);
        self.clearPending();
    }

    pub fn cancelRefresh(self: *FileTree, id: RefreshId) bool {
        if (self.refresh_root == null or id != self.refresh_id) return false;
        self.clearPending();
        return true;
    }

    /// One-shot convenience around the same staged seam used by async code.
    /// The scanner itself owns all filesystem/remote IO; this function only
    /// collects its entries and commits the model.
    pub fn refresh(self: *FileTree, root_path: []const u8, scan: ScanFunction, ctx: *anyopaque) !void {
        const id = try self.beginRefresh(root_path);
        errdefer _ = self.cancelRefresh(id);
        var sink = ScanSink{ .tree = self, .id = id };
        try scan(ctx, root_path, &sink);
        try self.finishRefresh(id);
    }

    pub fn hasRefresh(self: *const FileTree) bool {
        return self.refresh_root != null;
    }

    pub fn root(self: *const FileTree) ?NodeId {
        if (self.nodes.items.len == 0) return null;
        return 0;
    }
    pub fn rootPath(self: *const FileTree) ?[]const u8 {
        return self.root_path;
    }

    pub fn name(self: *const FileTree, id: NodeId) ?[]const u8 {
        const n = self.node(id) orelse return null;
        return nodeName(n.path);
    }

    pub fn node(self: *const FileTree, id: NodeId) ?*const Node {
        const index: usize = @intCast(id);
        if (index >= self.nodes.items.len) return null;
        return &self.nodes.items[index];
    }

    pub fn childCount(self: *const FileTree, id: NodeId) usize {
        const n = self.node(id) orelse return 0;
        return n.children.items.len;
    }

    pub fn childAt(self: *const FileTree, id: NodeId, index: usize) ?NodeId {
        const n = self.node(id) orelse return null;
        if (index >= n.children.items.len) return null;
        return n.children.items[index];
    }

    pub fn lookup(self: *const FileTree, path: []const u8) ?NodeId {
        for (self.nodes.items, 0..) |n, index| {
            if (std.mem.eql(u8, n.path, path)) return @intCast(index);
        }
        return null;
    }

    pub fn selectedId(self: *const FileTree) ?NodeId {
        return self.selected;
    }

    pub fn selectedPath(self: *const FileTree) ?[]const u8 {
        const id = self.selected orelse return null;
        const n = self.node(id) orelse return null;
        return n.path;
    }

    /// Selects and reveals a path. Revealing means expanding all directory
    /// ancestors, which is useful when a worker opened a file by path.
    pub fn selectPath(self: *FileTree, path: []const u8) bool {
        const id = self.lookup(path) orelse return false;
        self.selected = id;
        var current = id;
        while (self.nodes.items[@intCast(current)].parent) |parent| {
            _ = self.setExpanded(parent, true);
            current = parent;
        }
        return true;
    }

    pub fn setExpanded(self: *FileTree, id: NodeId, expanded: bool) bool {
        const n = self.nodeMutable(id) orelse return false;
        if (n.kind != .directory) return false;
        if (n.expanded != expanded) self.revision +%= 1;
        n.expanded = expanded;
        return true;
    }

    pub fn toggleExpanded(self: *FileTree, id: NodeId) bool {
        const n = self.nodeMutable(id) orelse return false;
        if (n.kind != .directory) return false;
        self.revision +%= 1;
        n.expanded = !n.expanded;
        return true;
    }
    pub fn setVisible(self: *FileTree, is_visible: bool) void {
        self.visible = is_visible;
        self.focused = is_visible;
    }

    pub fn isVisible(self: *const FileTree) bool {
        return self.visible;
    }

    pub fn toggleVisibility(self: *FileTree) void {
        self.visible = !self.visible;
        self.focused = self.visible;
    }

    pub fn visibleCount(self: *const FileTree) usize {
        const root_id = self.root() orelse return 0;
        return self.visibleCountFrom(root_id, 0);
    }

    /// Returns a row in preorder without allocating. `index` is a visible row
    /// index, suitable for a virtualized/tree viewport.
    pub fn visibleNodeAt(self: *const FileTree, index: usize) ?NodeId {
        const root_id = self.root() orelse return null;
        var remaining = index;
        return self.visibleAt(root_id, &remaining, 0);
    }

    /// Returns visible rows below the synthetic view root. The root itself is
    /// rendered by the runner's back/forward toolbar, so this is the list a
    /// user sees inside the current directory.
    pub fn visibleChildCount(self: *const FileTree) usize {
        return self.visibleCount() -| 1;
    }

    pub fn visibleChildAt(self: *const FileTree, index: usize) ?NodeId {
        return self.visibleNodeAt(index + 1);
    }

    /// One bounded preorder walk for a viewport. Looking up every row from
    /// the root separately becomes quadratic when scrolled deep into a tree.
    pub const VisibleChildren = struct {
        tree: *const FileTree,
        frames: [max_depth + 1]Frame = undefined,
        len: usize = 0,
        const Frame = struct { id: NodeId, next_child: usize = 0 };

        pub fn next(self: *VisibleChildren) ?NodeId {
            while (self.len > 0) {
                const frame = &self.frames[self.len - 1];
                const parent = self.tree.node(frame.id).?;
                if (frame.next_child == parent.children.items.len) {
                    self.len -= 1;
                    continue;
                }
                const id = parent.children.items[frame.next_child];
                frame.next_child += 1;
                const child = self.tree.node(id).?;
                if (child.expanded and child.kind == .directory and self.len < self.frames.len) {
                    self.frames[self.len] = .{ .id = id };
                    self.len += 1;
                }
                return id;
            }
            return null;
        }
    };

    pub const FindDirection = enum { forward, backward };

    /// Whether a node's name contains `query`, ignoring ASCII case. An empty
    /// query matches nothing, so idle rows never look found.
    pub fn nameMatches(self: *const FileTree, id: NodeId, query: []const u8) bool {
        if (query.len == 0) return false;
        const node_name = self.name(id) orelse return false;
        if (query.len > node_name.len) return false;
        for (0..node_name.len - query.len + 1) |start| {
            if (std.ascii.eqlIgnoreCase(node_name[start..][0..query.len], query)) return true;
        }
        return false;
    }

    /// Type-to-find: selects the visible row (below the view root) whose name
    /// contains `query`, walking from the selection in `direction` and
    /// wrapping. The selection itself is a candidate unless `skip_current`,
    /// so a growing query stays put while it still matches. Returns false,
    /// leaving the selection alone, when no visible row matches.
    pub fn selectMatch(self: *FileTree, query: []const u8, direction: FindDirection, skip_current: bool) bool {
        var rows = self.visibleChildren();
        var index: usize = 0;
        var current: ?usize = null;
        var first: ?NodeId = null;
        var last: ?NodeId = null;
        var before: ?NodeId = null;
        var after: ?NodeId = null;
        while (rows.next()) |id| : (index += 1) {
            if (self.selected == id) current = index;
            if (!self.nameMatches(id, query)) continue;
            if (first == null) first = id;
            last = id;
            if (current != null and current.? == index) {
                if (!skip_current) {
                    before = id;
                    if (after == null) after = id;
                }
            } else if (current == null) {
                before = id;
            } else if (after == null) {
                after = id;
            }
        }
        // Without a selected row every match counts as "after" it.
        if (current == null) after = first;
        const found = switch (direction) {
            .forward => after orelse first,
            .backward => before orelse last,
        } orelse return false;
        self.selected = found;
        return true;
    }

    pub fn visibleChildren(self: *const FileTree) VisibleChildren {
        var iterator = VisibleChildren{ .tree = self };
        if (self.root()) |id| if (self.node(id).?.expanded) {
            iterator.frames[0] = .{ .id = id };
            iterator.len = 1;
        };
        return iterator;
    }

    pub fn depth(self: *const FileTree, id: NodeId) usize {
        var current = id;
        var result: usize = 0;
        while (self.node(current)) |n| {
            if (n.parent) |parent| {
                result += 1;
                current = parent;
            } else break;
        }
        return result;
    }

    pub fn selectedVisibleIndex(self: *const FileTree) ?usize {
        const selected = self.selected orelse return null;
        var i: usize = 0;
        while (self.visibleNodeAt(i)) |id| : (i += 1) {
            if (id == selected) return i;
        }
        return null;
    }

    /// Applies tree navigation and returns whether the key was consumed.
    /// Navigation never allocates and only visits the already-built model.
    pub fn handleKey(self: *FileTree, key: Key) bool {
        if (self.nodes.items.len == 0) {
            if (key == .toggle_visibility) self.toggleVisibility();
            return key == .toggle_visibility;
        }
        switch (key) {
            .up => return self.moveSelection(-1),
            .down => return self.moveSelection(1),
            .home => return self.moveSelectionTo(0),
            .end => return self.moveSelectionTo(self.visibleCount() - 1),
            .left => return self.collapseOrParent(),
            .right => return self.expandOrChild(),
            .enter, .space => {
                const id = self.selected orelse return false;
                return self.toggleExpanded(id);
            },
            .toggle_visibility => {
                self.toggleVisibility();
                return true;
            },
        }
    }

    fn nodeMutable(self: *FileTree, id: NodeId) ?*Node {
        const index: usize = @intCast(id);
        if (index >= self.nodes.items.len) return null;
        return &self.nodes.items[index];
    }

    fn moveSelection(self: *FileTree, delta: isize) bool {
        const count = self.visibleCount();
        if (count == 0) return false;
        const current = self.selectedVisibleIndex() orelse 0;
        const next: usize = if (delta < 0)
            if (current == 0) 0 else current - 1
        else
            @min(current + 1, count - 1);
        self.selected = self.visibleNodeAt(next);
        return true;
    }

    fn moveSelectionTo(self: *FileTree, index: usize) bool {
        const id = self.visibleNodeAt(index) orelse return false;
        self.selected = id;
        return true;
    }

    fn collapseOrParent(self: *FileTree) bool {
        const id = self.selected orelse return false;
        const n = self.nodes.items[@intCast(id)];
        if (n.kind == .directory and n.expanded) {
            _ = self.setExpanded(id, false);
            return true;
        }
        if (n.parent) |parent| {
            self.selected = parent;
            return true;
        }
        return true;
    }

    fn expandOrChild(self: *FileTree) bool {
        const id = self.selected orelse return false;
        const n = self.nodes.items[@intCast(id)];
        if (n.kind != .directory) return true;
        if (!n.expanded) {
            _ = self.setExpanded(id, true);
        } else if (n.children.items.len > 0) {
            self.selected = n.children.items[0];
        }
        return true;
    }

    fn visibleCountFrom(self: *const FileTree, id: NodeId, walk_depth: usize) usize {
        if (walk_depth > max_depth) return 0;
        const n = &self.nodes.items[@intCast(id)];
        var count: usize = 1;
        if (n.kind == .directory and n.expanded) {
            for (n.children.items) |child| count += self.visibleCountFrom(child, walk_depth + 1);
        }
        return count;
    }

    fn visibleAt(self: *const FileTree, id: NodeId, remaining: *usize, walk_depth: usize) ?NodeId {
        if (walk_depth > max_depth) return null;
        if (remaining.* == 0) return id;
        remaining.* -= 1;
        const n = &self.nodes.items[@intCast(id)];
        if (n.kind == .directory and n.expanded) {
            for (n.children.items) |child| {
                if (self.visibleAt(child, remaining, walk_depth + 1)) |found| return found;
            }
        }
        return null;
    }

    fn rebuild(self: *FileTree, root_path: []const u8, entries: []const PendingEntry) !void {
        var next = FileTree.init(self.allocator);
        errdefer next.deinit();
        next.visible = self.visible;
        next.focused = self.focused;
        try next.rebuildInPlace(root_path, entries);
        self.clearTree();
        self.nodes.deinit(self.allocator);
        self.nodes = next.nodes;
        self.root_path = next.root_path;
        self.selected = next.selected;
        self.hovered_row = null;
        self.revision +%= 1;
        self.visible = next.visible;
        next.nodes = .empty;
        next.root_path = null;
    }

    fn rebuildInPlace(self: *FileTree, root_path: []const u8, entries: []const PendingEntry) !void {
        self.root_path = try self.allocator.dupe(u8, root_path);

        const root_node_path = try self.allocator.dupe(u8, root_path);
        self.nodes.append(self.allocator, .{
            .id = 0,
            .parent = null,
            .kind = .directory,
            .path = root_node_path,
            .expanded = true,
        }) catch |err| {
            self.allocator.free(root_node_path);
            return err;
        };
        for (entries) |entry| {
            try self.addEntry(entry);
        }
        for (self.nodes.items) |*n| {
            std.mem.sort(NodeId, n.children.items, self, childLess);
        }
        self.selected = 0;
    }

    fn addEntry(self: *FileTree, entry: PendingEntry) !void {
        var components: [max_depth][]const u8 = undefined;
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, entry.path, '/');
        while (it.next()) |component| {
            if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) {
                return error.InvalidEntryPath;
            }
            if (count >= max_depth) return error.TooDeep;
            components[count] = component;
            count += 1;
        }
        if (count == 0) return error.InvalidEntryPath;

        var parent: NodeId = 0;
        for (components[0..count], 0..) |component, index| {
            const last = index + 1 == count;
            const found = self.findChild(parent, component);
            if (found) |child| {
                const existing = self.nodes.items[@intCast(child)].kind;
                if (!last and existing != .directory) return error.PathConflict;
                if (last and existing != entry.kind) return error.PathConflict;
                parent = child;
                continue;
            }

            const child_kind: Kind = if (last) entry.kind else .directory;
            const parent_path = self.nodes.items[@intCast(parent)].path;
            const child_path = try joinPath(self.allocator, parent_path, component);
            const child = try self.addNode(child_path, child_kind, parent);
            try self.nodes.items[@intCast(parent)].children.append(self.allocator, child);
            parent = child;
        }
    }

    fn addNode(self: *FileTree, path: []u8, kind: Kind, parent: NodeId) !NodeId {
        if (self.nodes.items.len >= max_nodes) {
            self.allocator.free(path);
            return error.TooManyNodes;
        }
        const id: NodeId = @intCast(self.nodes.items.len);
        self.nodes.append(self.allocator, .{
            .id = id,
            .parent = parent,
            .kind = kind,
            .path = path,
        }) catch |err| {
            self.allocator.free(path);
            return err;
        };
        return id;
    }

    fn findChild(self: *const FileTree, parent: NodeId, component_name: []const u8) ?NodeId {
        const p = self.nodes.items[@intCast(parent)];
        for (p.children.items) |child| {
            const n = self.nodes.items[@intCast(child)];
            if (std.mem.eql(u8, nodeName(n.path), component_name)) return child;
        }
        return null;
    }

    fn clearTree(self: *FileTree) void {
        for (self.nodes.items) |*n| {
            n.children.deinit(self.allocator);
            self.allocator.free(n.path);
        }
        self.nodes.clearRetainingCapacity();
        self.selected = null;
        self.hovered_row = null;
        if (self.root_path) |path| self.allocator.free(path);
        self.root_path = null;
    }

    fn clearPending(self: *FileTree) void {
        for (self.pending.items) |entry| self.allocator.free(entry.path);
        self.pending.clearRetainingCapacity();
        if (self.refresh_root) |pending_root| self.allocator.free(pending_root);
        self.refresh_root = null;
    }
};
pub const ScanSink = struct {
    tree: *FileTree,
    id: RefreshId,

    pub fn append(self: *ScanSink, path: []const u8, kind: Kind) !void {
        try self.tree.appendScanEntry(self.id, .{ .path = path, .kind = kind });
    }

    pub fn appendBatch(self: *ScanSink, entries: []const ScanEntry) !void {
        try self.tree.appendScanBatch(self.id, entries);
    }
};

fn childLess(tree: *FileTree, a: NodeId, b: NodeId) bool {
    const left = tree.nodes.items[@intCast(a)];
    const right = tree.nodes.items[@intCast(b)];
    if (left.kind != right.kind) return left.kind == .directory;
    return std.mem.lessThan(u8, nodeName(left.path), nodeName(right.path));
}

fn nodeName(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
}

fn joinPath(allocator: std.mem.Allocator, parent: []const u8, child_name: []const u8) ![]u8 {
    const separator: []const u8 = if (parent.len != 0 and parent[parent.len - 1] != '/') "/" else "";
    if (parent.len + separator.len + child_name.len > max_path_bytes) return error.PathTooLong;
    return std.mem.concat(allocator, u8, &.{ parent, separator, child_name });
}

fn validateRelativePath(path: []const u8) !void {
    if (path.len == 0 or path.len > max_path_bytes or path[0] == '/') return error.InvalidEntryPath;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return error.InvalidEntryPath;
        count += 1;
        if (count > max_depth) return error.TooDeep;
    }
}

test "fixture refresh builds deterministic tree and lookup" {
    const testing = std.testing;
    const Fixture = struct {
        entries: []const ScanEntry,
    };
    const fixtureScan = struct {
        fn run(ctx: *anyopaque, _: []const u8, sink: *ScanSink) !void {
            const fixture: *Fixture = @ptrCast(@alignCast(ctx));
            try sink.appendBatch(fixture.entries);
        }
    }.run;

    const entries = [_]ScanEntry{
        .{ .path = "src/z.zig", .kind = .file },
        .{ .path = "README", .kind = .file },
        .{ .path = "assets/icon", .kind = .file },
        .{ .path = "src/a.zig", .kind = .file },
    };
    var fixture = Fixture{ .entries = &entries };
    var tree = FileTree.init(testing.allocator);
    defer tree.deinit();
    try tree.refresh("/project", fixtureScan, @ptrCast(&fixture));

    try testing.expectEqual(@as(usize, 3), tree.childCount(tree.root().?));
    try testing.expectEqualStrings("assets", nodeName(tree.node(tree.childAt(0, 0).?).?.path));
    try testing.expectEqualStrings("src", nodeName(tree.node(tree.childAt(0, 1).?).?.path));
    try testing.expectEqualStrings("README", nodeName(tree.node(tree.childAt(0, 2).?).?.path));
    try testing.expectEqual(@as(usize, 2), tree.childCount(tree.lookup("/project/src").?));
    try testing.expect(tree.lookup("/project/src/a.zig") != null);
}

test "viewport iterator follows sorted expanded children through folding and refresh" {
    const testing = std.testing;
    var tree = FileTree.init(testing.allocator);
    defer tree.deinit();
    const id = try tree.beginRefresh("/p");
    try tree.appendScanBatch(id, &.{
        .{ .path = "dir/nested/deep.txt", .kind = .file },
        .{ .path = "dir/a.txt", .kind = .file },
        .{ .path = "z.txt", .kind = .file },
    });
    try tree.finishRefresh(id);
    for ([_]bool{ false, true, false }) |expanded| {
        _ = tree.setExpanded(tree.lookup("/p/dir").?, expanded);
        _ = tree.setExpanded(tree.lookup("/p/dir/nested").?, true);
        var rows = tree.visibleChildren();
        var index: usize = 0;
        while (rows.next()) |node_id| : (index += 1) try testing.expectEqual(tree.visibleChildAt(index).?, node_id);
        try testing.expectEqual(tree.visibleChildCount(), index);
    }
    const refresh = try tree.beginRefresh("/other");
    try tree.appendScanEntry(refresh, .{ .path = "fresh", .kind = .file });
    try tree.finishRefresh(refresh);
    var rows = tree.visibleChildren();
    try testing.expectEqualStrings("fresh", tree.name(rows.next().?).?);
    try testing.expect(rows.next() == null);
}

test "keyboard navigation expands collapses and toggles visibility" {
    const testing = std.testing;
    var tree = FileTree.init(testing.allocator);
    defer tree.deinit();
    const id = try tree.beginRefresh("/p");
    try tree.appendScanBatch(id, &.{
        .{ .path = "dir/file", .kind = .file },
        .{ .path = "other", .kind = .file },
    });
    try tree.finishRefresh(id);

    try testing.expectEqualStrings("/p", tree.selectedPath().?);
    _ = tree.handleKey(.down);
    try testing.expectEqualStrings("/p/dir", tree.selectedPath().?);
    _ = tree.handleKey(.right);
    _ = tree.handleKey(.down);
    try testing.expectEqualStrings("/p/dir/file", tree.selectedPath().?);
    _ = tree.handleKey(.left);
    try testing.expectEqualStrings("/p/dir", tree.selectedPath().?);
    _ = tree.handleKey(.left);
    try testing.expect(!tree.node(tree.lookup("/p/dir").?).?.expanded);
    _ = tree.handleKey(.toggle_visibility);
    try testing.expect(!tree.isVisible());
    try testing.expectEqual(@as(usize, 3), tree.visibleCount());
}

test "type-to-find selects visible matches, wraps, and ignores case" {
    const testing = std.testing;
    var tree = FileTree.init(testing.allocator);
    defer tree.deinit();
    const id = try tree.beginRefresh("/p");
    try tree.appendScanBatch(id, &.{
        .{ .path = "src/main.zig", .kind = .file },
        .{ .path = "Makefile", .kind = .file },
        .{ .path = "readme.md", .kind = .file },
        .{ .path = "notes.md", .kind = .file },
    });
    try tree.finishRefresh(id);
    // Rows: src, Makefile, notes.md, readme.md (directories first, then names).
    try testing.expect(tree.selectMatch("MD", .forward, false));
    const first = tree.selectedId().?;
    try testing.expect(tree.nameMatches(first, "md"));
    // A growing query keeps a selection that still matches.
    try testing.expect(tree.selectMatch(".md", .forward, false));
    try testing.expectEqual(first, tree.selectedId().?);
    // Next skips the current row; next again wraps back.
    try testing.expect(tree.selectMatch(".md", .forward, true));
    const second = tree.selectedId().?;
    try testing.expect(second != first);
    try testing.expect(tree.selectMatch(".md", .forward, true));
    try testing.expectEqual(first, tree.selectedId().?);
    try testing.expect(tree.selectMatch(".md", .backward, true));
    try testing.expectEqual(second, tree.selectedId().?);
    // Collapsed directories hide their children from the search.
    try testing.expect(!tree.selectMatch("main", .forward, false));
    try testing.expectEqual(second, tree.selectedId().?);
    _ = tree.setExpanded(tree.lookup("/p/src").?, true);
    try testing.expect(tree.selectMatch("main", .forward, false));
    try testing.expectEqualStrings("main.zig", tree.name(tree.selectedId().?).?);
    try testing.expect(!tree.nameMatches(first, ""));
}
