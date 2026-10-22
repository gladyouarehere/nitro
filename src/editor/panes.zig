//! Persistent, headless pane layout model.
//!
//! A pane tree owns its nodes and its bounded layout history through the
//! allocator supplied to `init`.  Splits are binary and leaves carry only a
//! payload kind; editor buffers and terminal processes remain owned by the
//! integration layer.  All layout calculations are deterministic and do not
//! perform IO.

const std = @import("std");

pub const max_panes: usize = 64;
pub const max_history: usize = 64;
pub const max_workspaces: usize = 9;

pub const PaneKind = enum { editor, terminal, file_tree, chat };
pub const Orientation = enum { vertical, horizontal };
pub const Direction = enum { left, down, up, right };

/// Preorder metadata: a leaf has only a kind; a split has only an
/// orientation and is followed by its first and second children.
pub const SavedNode = struct {
    kind: ?PaneKind = null,
    orientation: ?Orientation = null,
};

pub const SavedLayout = struct {
    nodes: []const SavedNode,
    active_ordinal: usize = 0,
    fullscreen: bool = false,
};

/// Pixel-space rectangle. A vertical split places panes side by side; a
/// horizontal split places panes one above the other.
pub const Rect = struct { x: u32, y: u32, w: u32, h: u32 };

pub const PaneGeometry = struct {
    id: u64,
    kind: PaneKind,
    rect: Rect,
    active: bool,
};

const FRect = struct { x: f64, y: f64, w: f64, h: f64 };
pub const Geometry = PaneGeometry;

const Node = struct {
    parent: ?*Node,
    data: Data,

    const Data = union(enum) {
        leaf: Leaf,
        split: Split,
    };
    const Leaf = struct { id: u64, kind: PaneKind };
    const Split = struct {
        orientation: Orientation,
        first: *Node,
        second: *Node,
    };
};

const Snapshot = struct {
    root: *Node,
    active_ordinal: usize,
    fullscreen: bool,

    fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        freeNode(allocator, self.root);
    }
};

const Action = struct {
    before: Snapshot,
    after: Snapshot,

    fn deinit(self: *Action, allocator: std.mem.Allocator) void {
        self.before.deinit(allocator);
        self.after.deinit(allocator);
    }
};

pub const PaneTree = struct {
    allocator: std.mem.Allocator,
    root: *Node,
    active: *Node,
    fullscreen: bool,
    next_id: u64,
    history: std.ArrayList(Action),
    history_cursor: usize,

    pub fn init(allocator: std.mem.Allocator) !PaneTree {
        const root = try allocator.create(Node);
        root.* = .{
            .parent = null,
            .data = .{ .leaf = .{ .id = 1, .kind = .editor } },
        };
        var history: std.ArrayList(Action) = .empty;
        errdefer {
            allocator.destroy(root);
            history.deinit(allocator);
        }
        try history.ensureTotalCapacity(allocator, max_history);
        return .{
            .allocator = allocator,
            .root = root,
            .active = root,
            .fullscreen = false,
            .next_id = 2,
            .history = history,
            .history_cursor = 0,
        };
    }

    /// Produces an independently owned copy of the visible pane layout.
    /// Workspace creation uses this once: geometry, active leaf, fullscreen
    /// state, and the next stable pane id are copied, while undo history
    /// starts empty so later edits in either workspace cannot cross boundaries.
    pub fn cloneCurrent(self: *const PaneTree) !PaneTree {
        const ordinal = activeOrdinal(self.root, self.active, 0) orelse return error.InvalidTree;
        const root = try cloneNode(self.allocator, self.root, null);
        errdefer freeNode(self.allocator, root);
        const active = leafAt(root, ordinal, 0) orelse return error.InvalidTree;
        var history: std.ArrayList(Action) = .empty;
        errdefer history.deinit(self.allocator);
        try history.ensureTotalCapacity(self.allocator, max_history);
        return .{
            .allocator = self.allocator,
            .root = root,
            .active = active,
            .fullscreen = self.fullscreen,
            .next_id = self.next_id,
            .history = history,
            .history_cursor = 0,
        };
    }

    /// The caller owns the exported node slice. Payload identities are local
    /// to a live tree; persisted focus uses the leaf's preorder ordinal.
    pub fn exportLayout(self: *const PaneTree, allocator: std.mem.Allocator) !SavedLayout {
        const count = self.paneCount();
        if (count == 0 or count > max_panes) return error.InvalidSavedLayout;
        const ordinal = activeOrdinal(self.root, self.active, 0) orelse return error.InvalidTree;
        const nodes = try allocator.alloc(SavedNode, count * 2 - 1);
        errdefer allocator.free(nodes);
        var at: usize = 0;
        exportNode(self.root, nodes, &at);
        return .{ .nodes = nodes, .active_ordinal = ordinal, .fullscreen = self.fullscreen };
    }

    /// Restores independently owned nodes with deterministic preorder leaf
    /// ids and no undo history. Validate the complete bounded stream before
    /// allocating or descending into it.
    pub fn fromSaved(allocator: std.mem.Allocator, saved: SavedLayout) !PaneTree {
        try validateSavedLayout(saved);
        var at: usize = 0;
        var next_id: u64 = 1;
        const root = try importNode(allocator, saved.nodes, &at, &next_id, null);
        errdefer freeNode(allocator, root);
        const active = leafAt(root, saved.active_ordinal, 0) orelse return error.InvalidSavedLayout;
        var history: std.ArrayList(Action) = .empty;
        errdefer history.deinit(allocator);
        try history.ensureTotalCapacity(allocator, max_history);
        return .{
            .allocator = allocator,
            .root = root,
            .active = active,
            .fullscreen = saved.fullscreen,
            .next_id = next_id,
            .history = history,
            .history_cursor = 0,
        };
    }

    pub fn deinit(self: *PaneTree) void {
        freeNode(self.allocator, self.root);
        for (self.history.items) |*action| action.deinit(self.allocator);
        self.history.deinit(self.allocator);
    }

    pub fn paneCount(self: *const PaneTree) usize {
        return countLeaves(self.root);
    }

    pub fn activeId(self: *const PaneTree) u64 {
        return self.active.data.leaf.id;
    }

    pub fn activeKind(self: *const PaneTree) PaneKind {
        return self.active.data.leaf.kind;
    }

    /// Selects an existing pane for startup without allocating or recording an
    /// interactive layout action. Fullscreen follows the selected pane.
    pub fn focusInitialKind(self: *PaneTree, kind: PaneKind) bool {
        if (self.activeKind() == kind) return true;
        self.active = firstLeafOfKind(self.root, kind) orelse return false;
        return true;
    }

    pub fn isFullscreen(self: *const PaneTree) bool {
        return self.fullscreen;
    }

    /// Splits the active leaf. The original leaf remains the first child and
    /// the newly-created leaf is second and receives focus.
    pub fn split(self: *PaneTree, orientation: Orientation, kind: PaneKind) !void {
        if (self.paneCount() >= max_panes) return error.CapacityExceeded;
        var before = try self.capture();
        errdefer before.deinit(self.allocator);

        const old = self.active;
        const parent = old.parent;
        const child = try self.allocator.create(Node);
        child.* = .{
            .parent = undefined,
            .data = .{ .leaf = .{ .id = self.next_id, .kind = kind } },
        };
        const branch = self.allocator.create(Node) catch |err| {
            self.allocator.destroy(child);
            return err;
        };
        var attached = false;
        defer if (!attached) {
            self.allocator.destroy(branch);
            self.allocator.destroy(child);
        };
        branch.* = .{
            .parent = parent,
            .data = .{ .split = .{
                .orientation = orientation,
                .first = old,
                .second = child,
            } },
        };
        old.parent = branch;
        child.parent = branch;
        if (parent) |p| {
            replaceChild(p, old, branch);
        } else {
            self.root = branch;
        }
        self.next_id += 1;
        self.active = child;
        attached = true;
        self.finishAction(before) catch |err| {
            if (parent) |p| {
                replaceChild(p, branch, old);
            } else {
                self.root = old;
            }
            old.parent = parent;
            self.active = old;
            self.next_id -= 1;
            attached = false;
            return err;
        };
    }

    pub fn splitActive(self: *PaneTree, orientation: Orientation, kind: PaneKind) !void {
        return self.split(orientation, kind);
    }

    /// Closes the active leaf and focuses its sibling. The last remaining pane
    /// cannot be closed.
    pub fn close(self: *PaneTree) !void {
        if (self.paneCount() == 1) return error.CannotCloseLastPane;
        var before = try self.capture();
        errdefer before.deinit(self.allocator);

        const leaf = self.active;
        const parent = leaf.parent orelse return error.CannotCloseLastPane;
        const sibling = siblingOf(parent, leaf);
        const grandparent = parent.parent;
        sibling.parent = grandparent;
        if (grandparent) |p| {
            replaceChild(p, parent, sibling);
        } else {
            self.root = sibling;
        }
        self.active = sibling;
        self.finishAction(before) catch |err| {
            if (grandparent) |p| {
                replaceChild(p, sibling, parent);
            } else {
                self.root = parent;
            }
            parent.parent = grandparent;
            sibling.parent = parent;
            leaf.parent = parent;
            self.active = leaf;
            return err;
        };
        self.allocator.destroy(leaf);
        self.allocator.destroy(parent);
    }
    pub fn closeActive(self: *PaneTree) !void {
        return self.close();
    }
    /// Moves focus to the nearest leaf in a direction. h/j/k/l map to
    /// left/down/up/right through `focusKey`.
    pub fn focusDirection(self: *PaneTree, direction: Direction) !bool {
        const target = self.directionalTarget(direction) orelse return false;
        if (target == self.active) return false;
        var before = try self.capture();
        errdefer before.deinit(self.allocator);
        const old_active = self.active;
        self.active = target;
        self.finishAction(before) catch |err| {
            self.active = old_active;
            return err;
        };
        return true;
    }

    pub fn focusKey(self: *PaneTree, key: u8) !bool {
        return self.focusDirection(directionForKey(key) orelse return false);
    }

    /// Swaps the active leaf payload with the nearest leaf in a direction and
    /// follows the moved payload to its new location.
    pub fn swapDirection(self: *PaneTree, direction: Direction) !bool {
        const target = self.directionalTarget(direction) orelse return false;
        if (target == self.active) return false;
        var before = try self.capture();
        errdefer before.deinit(self.allocator);
        const old_active = self.active;
        std.mem.swap(Node.Data, &self.active.data, &target.data);
        self.active = target;
        self.finishAction(before) catch |err| {
            std.mem.swap(Node.Data, &old_active.data, &target.data);
            self.active = old_active;
            return err;
        };
        return true;
    }

    pub fn swapKey(self: *PaneTree, key: u8) !bool {
        return self.swapDirection(directionForSwapKey(key) orelse return false);
    }
    pub fn focus(self: *PaneTree, direction: Direction) !bool {
        return self.focusDirection(direction);
    }

    pub fn swap(self: *PaneTree, direction: Direction) !bool {
        return self.swapDirection(direction);
    }

    pub fn toggleFullscreen(self: *PaneTree) !void {
        var before = try self.capture();
        errdefer before.deinit(self.allocator);
        self.fullscreen = !self.fullscreen;
        self.finishAction(before) catch |err| {
            self.fullscreen = !self.fullscreen;
            return err;
        };
    }

    pub fn undo(self: *PaneTree) !void {
        if (self.history_cursor == 0) return error.NoUndo;
        const action = &self.history.items[self.history_cursor - 1];
        try self.restore(action.before);
        self.history_cursor -= 1;
    }

    pub fn redo(self: *PaneTree) !void {
        if (self.history_cursor >= self.history.items.len) return error.NoRedo;
        const action = &self.history.items[self.history_cursor];
        try self.restore(action.after);
        self.history_cursor += 1;
    }

    /// Reopening is the explicit close/undo spelling used by integrations.
    pub fn reopen(self: *PaneTree) !void {
        return self.undo();
    }

    pub fn canUndo(self: *const PaneTree) bool {
        return self.history_cursor != 0;
    }

    pub fn canRedo(self: *const PaneTree) bool {
        return self.history_cursor < self.history.items.len;
    }

    /// Writes leaf geometry in stable depth-first order. Returns the number of
    /// entries written, or `error.OutputTooSmall` when the caller's bounded
    /// output slice cannot hold the layout.
    pub fn layout(self: *const PaneTree, bounds: Rect, out: []PaneGeometry) !usize {
        if (self.fullscreen) {
            if (out.len == 0) return error.OutputTooSmall;
            out[0] = .{
                .id = self.active.data.leaf.id,
                .kind = self.active.data.leaf.kind,
                .rect = bounds,
                .active = true,
            };
            return 1;
        }
        var at: usize = 0;
        try layoutNode(self.root, bounds, self.active, out, &at);
        return at;
    }

    pub fn geometry(self: *const PaneTree, allocator: std.mem.Allocator, bounds: Rect) ![]PaneGeometry {
        const count = if (self.fullscreen) 1 else self.paneCount();
        const result = try allocator.alloc(PaneGeometry, count);
        errdefer allocator.free(result);
        const used = try self.layout(bounds, result);
        return result[0..used];
    }

    fn finishAction(self: *PaneTree, before: Snapshot) !void {
        var after = self.capture() catch |err| {
            return err;
        };
        errdefer after.deinit(self.allocator);

        while (self.history.items.len > self.history_cursor) {
            var discarded = self.history.pop().?;
            discarded.deinit(self.allocator);
        }
        if (self.history.items.len == max_history) {
            var discarded = self.history.orderedRemove(0);
            discarded.deinit(self.allocator);
            self.history_cursor -= 1;
        }
        self.history.appendAssumeCapacity(.{ .before = before, .after = after });
        self.history_cursor = self.history.items.len;
    }

    fn capture(self: *const PaneTree) !Snapshot {
        const ordinal = activeOrdinal(self.root, self.active, 0) orelse return error.InvalidTree;
        const root = try cloneNode(self.allocator, self.root, null);
        return .{ .root = root, .active_ordinal = ordinal, .fullscreen = self.fullscreen };
    }

    fn restore(self: *PaneTree, snapshot: Snapshot) !void {
        const root = try cloneNode(self.allocator, snapshot.root, null);
        const active = leafAt(root, snapshot.active_ordinal, 0) orelse {
            freeNode(self.allocator, root);
            return error.InvalidTree;
        };
        freeNode(self.allocator, self.root);
        self.root = root;
        self.active = active;
        self.fullscreen = snapshot.fullscreen;
    }

    fn directionalTarget(self: *const PaneTree, direction: Direction) ?*Node {
        const unit = FRect{ .x = 0, .y = 0, .w = 1, .h = 1 };
        const active_rect = findNormalizedRect(self.root, self.active, unit) orelse return null;
        const acx = active_rect.x + active_rect.w / 2;
        const acy = active_rect.y + active_rect.h / 2;
        var best: ?*Node = null;
        var best_primary: f64 = std.math.inf(f64);
        var best_cross: f64 = std.math.inf(f64);
        directionalScan(self.root, unit, self.active, direction, acx, acy, &best, &best_primary, &best_cross);
        return best;
    }
};

/// Nine independently owned pane trees. Visiting an empty slot deep-clones
/// the currently active layout once; subsequent switches restore that slot's
/// exact geometry, focused leaf, fullscreen state, and private undo history.
pub const WorkspaceLayouts = struct {
    allocator: std.mem.Allocator,
    slots: [max_workspaces]?*PaneTree = .{ null, null, null, null, null, null, null, null, null },
    active: usize = 0,

    pub fn init(allocator: std.mem.Allocator) !WorkspaceLayouts {
        var result = WorkspaceLayouts{ .allocator = allocator };
        const first = try allocator.create(PaneTree);
        errdefer allocator.destroy(first);
        first.* = try PaneTree.init(allocator);
        result.slots[0] = first;
        return result;
    }

    pub fn deinit(self: *WorkspaceLayouts) void {
        for (&self.slots) |*slot| {
            if (slot.*) |tree| {
                tree.deinit();
                self.allocator.destroy(tree);
                slot.* = null;
            }
        }
    }

    pub fn current(self: *const WorkspaceLayouts) *PaneTree {
        return self.slots[self.active] orelse unreachable;
    }

    pub fn switchTo(self: *WorkspaceLayouts, target: usize) !*PaneTree {
        if (target >= self.slots.len) return error.InvalidWorkspace;
        if (self.slots[target] == null) {
            const tree = try self.allocator.create(PaneTree);
            errdefer self.allocator.destroy(tree);
            tree.* = try self.current().cloneCurrent();
            self.slots[target] = tree;
        }
        self.active = target;
        return self.current();
    }
};

fn directionForKey(key: u8) ?Direction {
    return switch (key) {
        'h' => .left,
        'j' => .down,
        'k' => .up,
        'l' => .right,
        else => null,
    };
}

fn directionForSwapKey(key: u8) ?Direction {
    return switch (key) {
        'H' => .left,
        'J' => .down,
        'K' => .up,
        'L' => .right,
        else => null,
    };
}

fn validateSavedLayout(saved: SavedLayout) !void {
    if (saved.nodes.len == 0 or saved.nodes.len > max_panes * 2 - 1)
        return error.InvalidSavedLayout;
    var pending: usize = 1;
    var leaves: usize = 0;
    for (saved.nodes) |node| {
        if (pending == 0) return error.InvalidSavedLayout;
        pending -= 1;
        if (node.kind != null and node.orientation == null) {
            leaves += 1;
            if (leaves > max_panes) return error.InvalidSavedLayout;
        } else if (node.kind == null and node.orientation != null) {
            pending += 2;
        } else {
            return error.InvalidSavedLayout;
        }
    }
    if (pending != 0 or saved.active_ordinal >= leaves) return error.InvalidSavedLayout;
}

fn exportNode(node: *const Node, out: []SavedNode, at: *usize) void {
    const index = at.*;
    at.* += 1;
    switch (node.data) {
        .leaf => |leaf| out[index] = .{ .kind = leaf.kind },
        .split => |split| {
            out[index] = .{ .orientation = split.orientation };
            exportNode(split.first, out, at);
            exportNode(split.second, out, at);
        },
    }
}

fn importNode(
    allocator: std.mem.Allocator,
    nodes: []const SavedNode,
    at: *usize,
    next_id: *u64,
    parent: ?*Node,
) std.mem.Allocator.Error!*Node {
    const saved = nodes[at.*];
    at.* += 1;
    const result = try allocator.create(Node);
    errdefer allocator.destroy(result);
    if (saved.kind) |kind| {
        result.* = .{ .parent = parent, .data = .{ .leaf = .{ .id = next_id.*, .kind = kind } } };
        next_id.* += 1;
    } else {
        const first = try importNode(allocator, nodes, at, next_id, result);
        errdefer freeNode(allocator, first);
        const second = try importNode(allocator, nodes, at, next_id, result);
        result.* = .{ .parent = parent, .data = .{ .split = .{
            .orientation = saved.orientation.?,
            .first = first,
            .second = second,
        } } };
    }
    return result;
}

fn freeNode(allocator: std.mem.Allocator, node: *Node) void {
    switch (node.data) {
        .leaf => {},
        .split => |split| {
            freeNode(allocator, split.first);
            freeNode(allocator, split.second);
        },
    }
    allocator.destroy(node);
}

fn cloneNode(allocator: std.mem.Allocator, source: *const Node, parent: ?*Node) !*Node {
    const result = try allocator.create(Node);
    errdefer allocator.destroy(result);
    switch (source.data) {
        .leaf => |leaf| {
            result.* = .{ .parent = parent, .data = .{ .leaf = leaf } };
        },
        .split => |split| {
            result.* = .{ .parent = parent, .data = .{ .split = .{
                .orientation = split.orientation,
                .first = undefined,
                .second = undefined,
            } } };
            const first = try cloneNode(allocator, split.first, result);
            errdefer freeNode(allocator, first);
            const second = try cloneNode(allocator, split.second, result);
            result.data.split.first = first;
            result.data.split.second = second;
        },
    }
    return result;
}

fn firstLeafOfKind(node: *Node, kind: PaneKind) ?*Node {
    return switch (node.data) {
        .leaf => |leaf| if (leaf.kind == kind) node else null,
        .split => |split| firstLeafOfKind(split.first, kind) orelse firstLeafOfKind(split.second, kind),
    };
}

fn countLeaves(node: *const Node) usize {
    return switch (node.data) {
        .leaf => 1,
        .split => |split| countLeaves(split.first) + countLeaves(split.second),
    };
}

fn activeOrdinal(node: *const Node, target: *const Node, ordinal: usize) ?usize {
    return switch (node.data) {
        .leaf => if (node == target) ordinal else null,
        .split => |split| activeOrdinal(split.first, target, ordinal) orelse activeOrdinal(split.second, target, ordinal + countLeaves(split.first)),
    };
}

fn leafAt(node: *Node, wanted: usize, ordinal: usize) ?*Node {
    return switch (node.data) {
        .leaf => if (ordinal == wanted) node else null,
        .split => |split| leafAt(split.first, wanted, ordinal) orelse leafAt(split.second, wanted, ordinal + countLeaves(split.first)),
    };
}

fn replaceChild(parent: *Node, old: *Node, replacement: *Node) void {
    switch (parent.data) {
        .leaf => unreachable,
        .split => |*split| {
            if (split.first == old) {
                split.first = replacement;
            } else {
                std.debug.assert(split.second == old);
                split.second = replacement;
            }
        },
    }
}

fn siblingOf(parent: *Node, child: *Node) *Node {
    return switch (parent.data) {
        .leaf => unreachable,
        .split => |split| if (split.first == child) split.second else split.first,
    };
}

fn splitRect(rect: Rect, orientation: Orientation) struct { first: Rect, second: Rect } {
    return switch (orientation) {
        .vertical => blk: {
            const first_w = rect.w / 2;
            break :blk .{
                .first = .{ .x = rect.x, .y = rect.y, .w = first_w, .h = rect.h },
                .second = .{ .x = rect.x + first_w, .y = rect.y, .w = rect.w - first_w, .h = rect.h },
            };
        },
        .horizontal => blk: {
            const first_h = rect.h / 2;
            break :blk .{
                .first = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = first_h },
                .second = .{ .x = rect.x, .y = rect.y + first_h, .w = rect.w, .h = rect.h - first_h },
            };
        },
    };
}

fn layoutNode(node: *const Node, rect: Rect, active: *const Node, out: []PaneGeometry, at: *usize) !void {
    switch (node.data) {
        .leaf => |leaf| {
            if (at.* >= out.len) return error.OutputTooSmall;
            out[at.*] = .{ .id = leaf.id, .kind = leaf.kind, .rect = rect, .active = node == active };
            at.* += 1;
        },
        .split => |split| {
            const parts = splitRect(rect, split.orientation);
            try layoutNode(split.first, parts.first, active, out, at);
            try layoutNode(split.second, parts.second, active, out, at);
        },
    }
}

fn findNormalizedRect(node: *const Node, target: *const Node, rect: FRect) ?FRect {
    return switch (node.data) {
        .leaf => if (node == target) rect else null,
        .split => |split| {
            const first_extent = if (split.orientation == .vertical) rect.w / 2 else rect.h / 2;
            const first = if (split.orientation == .vertical)
                FRect{ .x = rect.x, .y = rect.y, .w = first_extent, .h = rect.h }
            else
                FRect{ .x = rect.x, .y = rect.y, .w = rect.w, .h = first_extent };
            const second = if (split.orientation == .vertical)
                FRect{ .x = rect.x + first_extent, .y = rect.y, .w = rect.w - first_extent, .h = rect.h }
            else
                FRect{ .x = rect.x, .y = rect.y + first_extent, .w = rect.w, .h = rect.h - first_extent };
            return findNormalizedRect(split.first, target, first) orelse findNormalizedRect(split.second, target, second);
        },
    };
}

fn directionalScan(
    node: *const Node,
    rect: FRect,
    active: *const Node,
    direction: Direction,
    acx: f64,
    acy: f64,
    best: *?*Node,
    best_primary: *f64,
    best_cross: *f64,
) void {
    switch (node.data) {
        .leaf => {
            if (node == active) return;
            const cx = rect.x + rect.w / 2;
            const cy = rect.y + rect.h / 2;
            var primary: f64 = 0;
            var cross: f64 = if (cy >= acy) cy - acy else acy - cy;
            const in_direction = switch (direction) {
                .left => blk: {
                    if (cx >= acx) break :blk false;
                    primary = acx - cx;
                    break :blk true;
                },
                .right => blk: {
                    if (cx <= acx) break :blk false;
                    primary = cx - acx;
                    break :blk true;
                },
                .up => blk: {
                    if (cy >= acy) break :blk false;
                    primary = acy - cy;
                    cross = if (cx >= acx) cx - acx else acx - cx;
                    break :blk true;
                },
                .down => blk: {
                    if (cy <= acy) break :blk false;
                    primary = cy - acy;
                    cross = if (cx >= acx) cx - acx else acx - cx;
                    break :blk true;
                },
            };
            if (in_direction and (primary < best_primary.* or (primary == best_primary.* and cross < best_cross.*))) {
                best.* = @constCast(node);
                best_primary.* = primary;
                best_cross.* = cross;
            }
        },
        .split => |split| {
            const first_extent = if (split.orientation == .vertical) rect.w / 2 else rect.h / 2;
            const first = if (split.orientation == .vertical)
                FRect{ .x = rect.x, .y = rect.y, .w = first_extent, .h = rect.h }
            else
                FRect{ .x = rect.x, .y = rect.y, .w = rect.w, .h = first_extent };
            const second = if (split.orientation == .vertical)
                FRect{ .x = rect.x + first_extent, .y = rect.y, .w = rect.w - first_extent, .h = rect.h }
            else
                FRect{ .x = rect.x, .y = rect.y + first_extent, .w = rect.w, .h = rect.h - first_extent };
            directionalScan(split.first, first, active, direction, acx, acy, best, best_primary, best_cross);
            directionalScan(split.second, second, active, direction, acx, acy, best, best_primary, best_cross);
        },
    }
}
test "workspace clone owns an independent exact layout" {
    var original = try PaneTree.init(std.testing.allocator);
    defer original.deinit();
    try original.split(.vertical, .terminal);
    try original.split(.horizontal, .chat);
    try original.toggleFullscreen();

    var cloned = try original.cloneCurrent();
    defer cloned.deinit();
    try std.testing.expectEqual(original.paneCount(), cloned.paneCount());
    try std.testing.expectEqual(original.activeId(), cloned.activeId());
    try std.testing.expectEqual(original.activeKind(), cloned.activeKind());
    try std.testing.expectEqual(original.isFullscreen(), cloned.isFullscreen());
    try std.testing.expect(!cloned.canUndo());

    try cloned.toggleFullscreen();
    try cloned.close();
    try std.testing.expect(original.isFullscreen());
    try std.testing.expectEqual(@as(usize, 3), original.paneCount());
    try std.testing.expect(!cloned.isFullscreen());
    try std.testing.expectEqual(@as(usize, 2), cloned.paneCount());
}

test "workspace layouts clone once and restore independent pane state" {
    var layouts = try WorkspaceLayouts.init(std.testing.allocator);
    defer layouts.deinit();

    const first = layouts.current();
    try first.split(.vertical, .terminal);
    _ = try first.focusDirection(.left);
    const first_active = first.activeId();

    const second = try layouts.switchTo(1);
    try std.testing.expect(first != second);
    try std.testing.expectEqual(@as(usize, 2), second.paneCount());
    try std.testing.expectEqual(first_active, second.activeId());
    try second.split(.horizontal, .chat);
    try second.toggleFullscreen();

    try std.testing.expectEqual(first, try layouts.switchTo(0));
    try std.testing.expectEqual(@as(usize, 2), first.paneCount());
    try std.testing.expect(!first.isFullscreen());

    try std.testing.expectEqual(second, try layouts.switchTo(1));
    try std.testing.expectEqual(@as(usize, 3), second.paneCount());
    try std.testing.expect(second.isFullscreen());
}
test "split, directional focus, and deterministic geometry" {
    var panes = try PaneTree.init(std.testing.allocator);
    defer panes.deinit();

    try panes.split(.vertical, .terminal);
    try std.testing.expectEqual(@as(usize, 2), panes.paneCount());
    try std.testing.expectEqual(PaneKind.terminal, panes.activeKind());
    try std.testing.expect(try panes.focusKey('h'));
    try std.testing.expectEqual(PaneKind.editor, panes.activeKind());

    var output: [2]PaneGeometry = undefined;
    try std.testing.expectEqual(@as(usize, 2), try panes.layout(.{ .x = 0, .y = 0, .w = 101, .h = 40 }, &output));
    try std.testing.expectEqual(@as(u32, 50), output[0].rect.w);
    try std.testing.expectEqual(@as(u32, 51), output[1].rect.w);
    try std.testing.expect(output[0].active);
}

test "swap and fullscreen are exact undoable actions" {
    var panes = try PaneTree.init(std.testing.allocator);
    defer panes.deinit();

    try panes.split(.vertical, .terminal);
    _ = try panes.focusKey('h');
    const editor_id = panes.activeId();
    try std.testing.expect(try panes.swapKey('L'));
    try std.testing.expectEqual(PaneKind.editor, panes.activeKind());
    try std.testing.expectEqual(editor_id, panes.activeId());
    try panes.undo();
    try std.testing.expectEqual(PaneKind.editor, panes.activeKind());
    try std.testing.expectEqual(editor_id, panes.activeId());

    try panes.toggleFullscreen();
    try std.testing.expect(panes.isFullscreen());
    try panes.undo();
    try std.testing.expect(!panes.isFullscreen());
    try panes.redo();
    try std.testing.expect(panes.isFullscreen());
}

test "close undo reopens exact tree and redo closes it again" {
    var panes = try PaneTree.init(std.testing.allocator);
    defer panes.deinit();

    try panes.split(.horizontal, .chat);
    const reopened_id = panes.activeId();
    try panes.closeActive();
    try std.testing.expectEqual(@as(usize, 1), panes.paneCount());
    try std.testing.expectEqual(PaneKind.editor, panes.activeKind());
    try panes.reopen();
    try std.testing.expectEqual(@as(usize, 2), panes.paneCount());
    try std.testing.expectEqual(reopened_id, panes.activeId());
    try std.testing.expectEqual(PaneKind.chat, panes.activeKind());
    try panes.redo();
    try std.testing.expectEqual(@as(usize, 1), panes.paneCount());
    try std.testing.expectEqual(PaneKind.editor, panes.activeKind());
}

test "saved nested layout restores geometry focus and mutable independent nodes" {
    const allocator = std.testing.allocator;
    var original = try PaneTree.init(allocator);
    defer original.deinit();
    try original.split(.vertical, .terminal);
    try original.split(.horizontal, .chat);
    const saved = try original.exportLayout(allocator);
    defer allocator.free(saved.nodes);
    var restored = try PaneTree.fromSaved(allocator, saved);
    defer restored.deinit();
    try std.testing.expect(!restored.canUndo());
    try std.testing.expect(!restored.canRedo());
    try std.testing.expect(restored.root != original.root);
    const bounds = Rect{ .x = 7, .y = 11, .w = 101, .h = 81 };
    var before: [3]PaneGeometry = undefined;
    var after: [3]PaneGeometry = undefined;
    _ = try original.layout(bounds, &before);
    _ = try restored.layout(bounds, &after);
    for (before, after) |expected, actual| {
        try std.testing.expectEqualDeep(expected, actual);
    }
    try std.testing.expectEqualDeep(Rect{ .x = 7, .y = 11, .w = 50, .h = 81 }, after[0].rect);
    try std.testing.expectEqualDeep(Rect{ .x = 57, .y = 11, .w = 51, .h = 40 }, after[1].rect);
    try std.testing.expectEqualDeep(Rect{ .x = 57, .y = 51, .w = 51, .h = 41 }, after[2].rect);
    try std.testing.expect(try restored.focusDirection(.left));
    try std.testing.expect(try restored.focusDirection(.right));
    try std.testing.expectEqual(PaneKind.terminal, restored.activeKind());
    const terminal_id = restored.activeId();
    try std.testing.expect(try restored.swapDirection(.left));
    try std.testing.expectEqual(terminal_id, restored.activeId());
    _ = try restored.layout(bounds, &after);
    try std.testing.expectEqual(PaneKind.terminal, after[0].kind);
    try std.testing.expect(after[0].active);
    try restored.split(.horizontal, .file_tree);
    try std.testing.expectEqual(@as(u64, 4), restored.activeId());
    try restored.close();
    try restored.undo();
    try std.testing.expectEqual(@as(usize, 4), restored.paneCount());
    try std.testing.expectEqual(@as(usize, 3), original.paneCount());
    try std.testing.expectEqual(PaneKind.chat, original.activeKind());
}

test "saved fullscreen keeps hidden split geometry and focus" {
    const allocator = std.testing.allocator;
    var original = try PaneTree.init(allocator);
    defer original.deinit();
    try original.split(.vertical, .terminal);
    try original.split(.horizontal, .chat);
    _ = try original.focusDirection(.left);
    _ = try original.focusDirection(.right);
    try original.toggleFullscreen();
    const saved = try original.exportLayout(allocator);
    defer allocator.free(saved.nodes);
    var restored = try PaneTree.fromSaved(allocator, saved);
    defer restored.deinit();
    const bounds = Rect{ .x = 2, .y = 3, .w = 91, .h = 71 };
    var output: [3]PaneGeometry = undefined;
    try std.testing.expect(restored.isFullscreen());
    try std.testing.expectEqual(@as(usize, 1), try restored.layout(bounds, &output));
    try std.testing.expectEqual(PaneKind.terminal, output[0].kind);
    try std.testing.expectEqualDeep(bounds, output[0].rect);
    try std.testing.expect(output[0].active);
    try restored.toggleFullscreen();
    try std.testing.expectEqual(@as(usize, 3), try restored.layout(bounds, &output));
    try std.testing.expect(output[1].active);
    try std.testing.expectEqual(@as(u32, 35), output[1].rect.h);
    try std.testing.expectEqual(@as(u32, 36), output[2].rect.h);
}

test "saved layout rejects malformed bounded streams without leaks" {
    const allocator = std.testing.allocator;
    const cases = [_][]const SavedNode{
        &.{},
        &.{.{}},
        &.{.{ .kind = .editor, .orientation = .vertical }},
        &.{.{ .orientation = .vertical }},
        &.{ .{ .orientation = .horizontal }, .{ .kind = .editor } },
        &.{ .{ .kind = .editor }, .{ .kind = .chat } },
        &.{ .{ .orientation = .vertical }, .{ .kind = .editor }, .{} },
    };
    for (cases) |nodes| {
        try std.testing.expectError(error.InvalidSavedLayout, PaneTree.fromSaved(allocator, .{ .nodes = nodes }));
    }
    try std.testing.expectError(error.InvalidSavedLayout, PaneTree.fromSaved(allocator, .{
        .nodes = &.{.{ .kind = .editor }},
        .active_ordinal = 1,
    }));
    const oversized: [max_panes * 2]SavedNode = @splat(.{ .orientation = .vertical });
    try std.testing.expectError(error.InvalidSavedLayout, PaneTree.fromSaved(allocator, .{ .nodes = &oversized }));
    const incomplete: [max_panes * 2 - 1]SavedNode = @splat(.{ .orientation = .horizontal });
    try std.testing.expectError(error.InvalidSavedLayout, PaneTree.fromSaved(allocator, .{ .nodes = &incomplete }));
}

fn savedLayoutAllocationFailures(allocator: std.mem.Allocator) !void {
    var nodes: [max_panes * 2 - 1]SavedNode = undefined;
    for (0..max_panes - 1) |i| nodes[i] = .{ .orientation = .horizontal };
    for (max_panes - 1..nodes.len) |i| nodes[i] = .{ .kind = .editor };
    var tree = try PaneTree.fromSaved(allocator, .{ .nodes = &nodes, .active_ordinal = max_panes - 1 });
    defer tree.deinit();
    try std.testing.expectEqual(max_panes, tree.paneCount());
    try std.testing.expectEqual(@as(u64, max_panes), tree.activeId());
    const saved = try tree.exportLayout(allocator);
    defer allocator.free(saved.nodes);
    try std.testing.expectEqualDeep(@as([]const SavedNode, &nodes), saved.nodes);
}

test "saved layout releases partial allocations at every failure point" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, savedLayoutAllocationFailures, .{});
}
