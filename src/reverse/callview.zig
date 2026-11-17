//! reverse/callview — the call-chain canvas.
//!
//! Time runs upward: the program's entry functions sit at the bottom, the
//! centered function D is marked in the middle, and what D calls (the
//! future) grows above it. Callers fan out downward, callees upward, each
//! branch capped so a hub function does not bury the view; a `+N` badge on
//! a node's outer edge expands it. The tree is rebuilt only when expansion
//! or the center changes; nodes then glide to their new places on springs.
//!
//! Pure model + drawing. `ui.zig` owns tabs, input routing, previews and the
//! decompiler pane; agents read the same tree through `writeText`/`writeJson`.
const std = @import("std");
const callgraph = @import("callgraph.zig");
const dataflow = @import("dataflow.zig");
const model = @import("model.zig");
const batcher_mod = @import("../ui/batcher.zig");
const spring_mod = @import("../ui/spring.zig");
const outline_mod = @import("../text/outline.zig");
const shape = @import("../text/shape.zig");

const Rect = batcher_mod.Rect;
const Spring = spring_mod.Spring;

pub const Direction = enum(u2) { center, caller, callee };

/// How far each side unrolls before the user expands it by hand. A node with
/// one caller keeps unrolling (a chain costs one row per hop); branches draw
/// from a per-side budget, nearest levels first.
pub const Limits = struct {
    up: u8 = 10,
    down: u8 = 3,
    budget_callers: u16 = 36,
    budget_callees: u16 = 40,
    center_fanout: u16 = 8,
    branch_fanout: u16 = 4,
    max_nodes: u16 = 600,
};

pub const Node = struct {
    graph_node: u32,
    direction: Direction,
    depth: u8,
    parent: ?u32,
    /// Path identity (center → … → node): stable across rebuilds, so
    /// expansion state and animation follow the node.
    key: u64,
    /// Call instruction of the edge to `parent`, in the caller.
    site: u64 = 0,
    /// Outward neighbours not shown (callers for caller-side nodes, callees
    /// for callee-side nodes). The center tracks both in `Tab`.
    hidden: u32 = 0,
    /// First/count of shown outward children in `Tab.nodes`.
    first: u32 = 0,
    count: u32 = 0,
    /// Already an ancestor on this path: drawn, never expanded.
    cycle: bool = false,
    // Layout target in world pixels (center of the card).
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    /// Subtree reach left and right of the card's center.
    ext_left: f32 = 0,
    ext_right: f32 = 0,
};

const Anim = struct { x: Spring, y: Spring, alpha: Spring, graph_node: u32, seen: u32 };

const Range = struct { first: u32 = 0, count: u32 = 0, hidden: u32 = 0 };

/// The session's call graph (or one value trace) plus lazily resolved
/// import targets.
pub const Graph = struct {
    data: callgraph.CallGraph,
    resolved: []Resolution,
    /// Present for a value trace: edges are data moving from → to; callers
    /// are where it comes from, callees where it goes.
    flow: ?dataflow.Flow = null,

    pub const Resolution = struct {
        state: enum(u8) { unknown, missing, found } = .unknown,
        library: ?usize = null,
        address: u64 = 0,
    };

    pub fn init(allocator: std.mem.Allocator, data: callgraph.CallGraph) !Graph {
        const resolved = try allocator.alloc(Resolution, data.externals.len);
        @memset(resolved, .{});
        return .{ .data = data, .resolved = resolved };
    }

    /// Takes ownership of `trace` on success.
    pub fn initTrace(allocator: std.mem.Allocator, trace: dataflow.Trace) !Graph {
        var graph = try init(allocator, trace.graph);
        graph.flow = trace.flow;
        return graph;
    }

    pub fn deinit(self: *Graph, allocator: std.mem.Allocator) void {
        self.data.deinit(allocator);
        allocator.free(self.resolved);
        if (self.flow) |*flow| flow.deinit(allocator);
    }

    pub fn isSeed(self: *const Graph, node: u32) bool {
        const flow = self.flow orelse return false;
        return flow.seed_node == node;
    }

    /// Forward (callee side) or backward (caller side) trace edge.
    pub fn edgeInfo(self: *const Graph, from: u32, to: u32, backward: bool) ?dataflow.EdgeInfo {
        const flow = if (self.flow) |*value| value else return null;
        return if (backward) flow.edgeIn(&self.data, from, to) else flow.edge(&self.data, from, to);
    }

    /// Jump target for a node: the analysed function, or the library export
    /// an import resolves to (null when no indexed library exports it).
    pub fn target(self: *Graph, project: *const model.Project, node: u32) ?model.Target {
        if (self.isSeed(node)) return null;
        if (!self.data.isExternal(node)) {
            if (node >= project.app_symbols.len) return null;
            return model.targetOf(&project.app_symbols[node], null);
        }
        const slot = &self.resolved[node - self.data.function_count];
        if (slot.state == .unknown) {
            slot.state = .missing;
            if (project.findSymbol(self.data.externalName(node))) |found| {
                slot.* = .{ .state = .found, .library = found.library_index, .address = found.address };
            }
        }
        if (slot.state != .found) return null;
        return project.targetByLocation(slot.address, slot.library);
    }

    /// Display name; an import keeps its plain name (`printf`, not
    /// `printf@@GLIBC_2.2.5`) unless the user renamed it.
    pub fn label(self: *Graph, project: *const model.Project, node: u32) []const u8 {
        const found = self.target(project, node) orelse return self.data.externalName(node);
        if (self.data.isExternal(node) and std.mem.eql(u8, found.display_name, found.raw_name)) return self.data.externalName(node);
        return found.display_name;
    }

    pub fn libraryName(self: *Graph, project: *const model.Project, node: u32) ?[]const u8 {
        if (!self.data.isExternal(node)) return null;
        const found = self.target(project, node) orelse return null;
        const index = found.library_index orelse return null;
        return project.libraries[index].name;
    }

    /// Graph node for a function the UI points at. Aliases at one address
    /// map to the lowest symbol index, matching `callgraph.build`.
    pub fn nodeFor(self: *const Graph, project: *const model.Project, location: model.CodeLocation, raw_name: []const u8) ?u32 {
        if (location.library == null) {
            for (project.app_symbols, 0..) |symbol, index| {
                if (index >= self.data.function_count) break;
                if (symbol.address == location.address) return @intCast(index);
            }
            return null;
        }
        return self.data.findExternal(raw_name);
    }
};

/// Mixes a parent key with one step; never zero (zero marks "no key").
fn childKey(parent: u64, node: u32, direction: Direction) u64 {
    var bytes: [13]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], parent, .little);
    std.mem.writeInt(u32, bytes[8..12], node, .little);
    bytes[12] = @intFromEnum(direction);
    return std.hash.Wyhash.hash(0x6e69_7472_6f63_616c, &bytes) | 1;
}

pub const Move = enum { up, down, left, right };

pub const Tab = struct {
    center: u32,
    limits: Limits = .{},
    nodes: std.ArrayList(Node) = .empty,
    /// User overrides: how many outward children a node shows.
    expanded: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    anim: std.AutoHashMapUnmanaged(u64, Anim) = .empty,
    callers_range: Range = .{},
    callees_range: Range = .{},
    selected: u32 = 0,
    selected_key: u64 = 0,
    hovered: ?u32 = null,
    cam_x: Spring = Spring.init(0, .{ .frequency_hz = 7 }),
    cam_y: Spring = Spring.init(0, .{ .frequency_hz = 7 }),
    zoom: Spring = Spring.init(1, .{ .frequency_hz = 8 }),
    time: f32 = 0,
    generation: u32 = 0,
    layout_unit: f32 = 0,
    dirty: bool = true,
    framed: bool = false,
    /// Selection changed since the UI last looked (preview trigger).
    selection_changed: bool = true,

    pub fn init(center: u32) Tab {
        return .{ .center = center };
    }

    pub fn deinit(self: *Tab, allocator: std.mem.Allocator) void {
        self.nodes.deinit(allocator);
        self.expanded.deinit(allocator);
        self.anim.deinit(allocator);
    }

    pub fn selectedNode(self: *const Tab) ?*const Node {
        if (self.selected >= self.nodes.items.len) return null;
        return &self.nodes.items[self.selected];
    }

    // ---- tree ------------------------------------------------------------

    pub fn ensureBuilt(self: *Tab, allocator: std.mem.Allocator, graph: *Graph, project: *const model.Project, unit: f32) !void {
        if (!self.dirty and self.layout_unit == unit) return;
        try self.build(allocator, &graph.data);
        self.layout(graph, project, unit);
        try self.syncAnimations(allocator);
        self.dirty = false;
    }

    fn build(self: *Tab, allocator: std.mem.Allocator, graph: *const callgraph.CallGraph) !void {
        self.nodes.clearRetainingCapacity();
        const center_key: u64 = childKey(0, self.center, .center);
        try self.nodes.append(allocator, .{ .graph_node = self.center, .direction = .center, .depth = 0, .parent = null, .key = center_key });
        self.callees_range = try self.grow(allocator, graph, .callee);
        self.callers_range = try self.grow(allocator, graph, .caller);
        // Keep the selection on the same path when it survived the rebuild.
        self.selected = 0;
        for (self.nodes.items, 0..) |node, index| {
            if (node.key == self.selected_key) {
                self.selected = @intCast(index);
                break;
            }
        }
        if (self.nodes.items[self.selected].key != self.selected_key) self.selection_changed = true;
        self.selected_key = self.nodes.items[self.selected].key;
        self.hovered = null;
    }

    fn neighbours(graph: *const callgraph.CallGraph, node: u32, direction: Direction) struct { nodes: []const u32, sites: []const u64 } {
        return if (direction == .callee)
            .{ .nodes = graph.callees(node), .sites = graph.calleeSites(node) }
        else
            .{ .nodes = graph.callers(node), .sites = graph.callerSites(node) };
    }

    fn onPath(self: *const Tab, from: u32, graph_node: u32) bool {
        var cursor: ?u32 = from;
        while (cursor) |index| {
            const node = self.nodes.items[index];
            if (node.graph_node == graph_node) return true;
            cursor = node.parent;
        }
        return false;
    }

    /// Breadth-first growth of one side; returns the center's range on it.
    fn grow(self: *Tab, allocator: std.mem.Allocator, graph: *const callgraph.CallGraph, direction: Direction) !Range {
        const max_depth = if (direction == .callee) self.limits.down else self.limits.up;
        var budget: u32 = if (direction == .callee) self.limits.budget_callees else self.limits.budget_callers;
        var center_range = Range{};
        var queue: std.ArrayList(u32) = .empty;
        defer queue.deinit(allocator);
        try queue.append(allocator, 0);
        var order: std.ArrayList(u32) = .empty;
        defer order.deinit(allocator);
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const index = queue.items[head];
            const parent = self.nodes.items[index];
            if (parent.cycle) continue;
            const next = neighbours(graph, parent.graph_node, direction);
            if (next.nodes.len == 0) continue;
            const auto: u32 = if (parent.depth >= max_depth)
                0
            else if (parent.depth == 0)
                self.limits.center_fanout
            else if (next.nodes.len == 1)
                1
            else
                @min(self.limits.branch_fanout, budget);
            const limit = self.overrideFor(index, direction) orelse auto;
            const room = @as(u32, self.limits.max_nodes) -| @as(u32, @intCast(self.nodes.items.len));
            const shown: u32 = @min(@min(@as(u32, @intCast(next.nodes.len)), limit), room);
            // Program order: the call sites as they appear in the body.
            order.clearRetainingCapacity();
            for (0..next.nodes.len) |i| try order.append(allocator, @intCast(i));
            std.mem.sort(u32, order.items, next.sites, struct {
                fn lessThan(sites: []const u64, a: u32, b: u32) bool {
                    // Trace hops through a global have no site: after direct transfers.
                    return sites[a] -% 1 < sites[b] -% 1;
                }
            }.lessThan);
            const first: u32 = @intCast(self.nodes.items.len);
            for (order.items[0..shown]) |slot| {
                const graph_node = next.nodes[slot];
                try self.nodes.append(allocator, .{
                    .graph_node = graph_node,
                    .direction = direction,
                    .depth = parent.depth + 1,
                    .parent = index,
                    .key = childKey(parent.key, graph_node, direction),
                    .site = next.sites[slot],
                    .cycle = self.onPath(index, graph_node),
                });
                try queue.append(allocator, @intCast(self.nodes.items.len - 1));
                budget -|= 1;
            }
            const hidden: u32 = @as(u32, @intCast(next.nodes.len)) - shown;
            if (index == 0) {
                center_range = .{ .first = first, .count = shown, .hidden = hidden };
            } else {
                self.nodes.items[index].first = first;
                self.nodes.items[index].count = shown;
                self.nodes.items[index].hidden = hidden;
            }
        }
        return center_range;
    }

    fn childRange(self: *const Tab, index: u32, direction: Direction) Range {
        if (index == 0) return if (direction == .callee) self.callees_range else self.callers_range;
        const node = self.nodes.items[index];
        if (node.direction != direction) return .{};
        return .{ .first = node.first, .count = node.count, .hidden = node.hidden };
    }

    // ---- layout ----------------------------------------------------------

    pub fn nodeHeight(unit: f32) f32 {
        return unit * 2.75;
    }
    fn levelGap(unit: f32) f32 {
        return unit * 6.2;
    }
    fn siblingGap(unit: f32) f32 {
        return unit * 1.1;
    }
    pub const max_label_cells: usize = 26;

    fn cellsOf(text: []const u8) usize {
        return std.unicode.utf8CountCodepoints(text) catch text.len;
    }

    fn layout(self: *Tab, graph: *Graph, project: *const model.Project, unit: f32) void {
        self.layout_unit = unit;
        const cell = unit * 0.6;
        for (self.nodes.items) |*node| {
            const name_cells = @min(cellsOf(graph.label(project, node.graph_node)), max_label_cells);
            const cells = @max(name_cells, @as(usize, if (graph.flow != null) 20 else 14));
            node.w = @as(f32, @floatFromInt(cells)) * cell + unit * 2.6;
            node.h = nodeHeight(unit);
        }
        // Subtree extents bottom-up: children always follow their parent.
        var i = self.nodes.items.len;
        while (i > 1) {
            i -= 1;
            const half = (self.nodes.items[i].w + siblingGap(unit)) * 0.5;
            const sides = self.sideExtents(self.childRange(@intCast(i), self.nodes.items[i].direction));
            self.nodes.items[i].ext_left = @max(half, sides[0]);
            self.nodes.items[i].ext_right = @max(half, sides[1]);
        }
        const center = &self.nodes.items[0];
        center.x = 0;
        center.y = 0;
        self.place(0, .callee, unit);
        self.place(0, .caller, unit);
    }

    /// Siblings are arranged around a lead — the first live call — that
    /// stands straight above or below its parent, so every first-call chain
    /// is a vertical spine and D's main story reads as one column. Later
    /// siblings fill the right side (in program order), the rest the left.
    fn lead(self: *const Tab, range: Range) u32 {
        return self.firstLive(range) orelse range.first;
    }

    fn rightCount(range: Range) u32 {
        return range.count / 2;
    }

    /// Ordinal among the non-lead siblings, in program order.
    fn ordinal(child: u32, range: Range, lead_index: u32) u32 {
        return child - range.first - @intFromBool(lead_index < child);
    }

    fn sideExtents(self: *const Tab, range: Range) [2]f32 {
        if (range.count == 0) return .{ 0, 0 };
        const lead_index = self.lead(range);
        const lead_node = self.nodes.items[lead_index];
        var sides: [2]f32 = .{ lead_node.ext_left, lead_node.ext_right };
        for (range.first..range.first + range.count) |child_usize| {
            const child: u32 = @intCast(child_usize);
            if (child == lead_index) continue;
            const node = self.nodes.items[child];
            const width = node.ext_left + node.ext_right;
            if (ordinal(child, range, lead_index) < rightCount(range)) sides[1] += width else sides[0] += width;
        }
        return sides;
    }

    fn place(self: *Tab, index: u32, direction: Direction, unit: f32) void {
        const range = self.childRange(index, direction);
        if (range.count == 0) return;
        const parent = self.nodes.items[index];
        // Past is below (screen y grows down), future above.
        const y = parent.y + if (direction == .caller) levelGap(unit) else -levelGap(unit);
        const lead_index = self.lead(range);
        const lead_node = &self.nodes.items[lead_index];
        lead_node.x = parent.x;
        lead_node.y = y;
        var right = parent.x + lead_node.ext_right;
        var left = parent.x - lead_node.ext_left;
        self.place(lead_index, direction, unit);
        for (range.first..range.first + range.count) |child_usize| {
            const child: u32 = @intCast(child_usize);
            if (child == lead_index or ordinal(child, range, lead_index) >= rightCount(range)) continue;
            const node = &self.nodes.items[child];
            node.x = right + node.ext_left;
            node.y = y;
            right = node.x + node.ext_right;
            self.place(child, direction, unit);
        }
        // The left group grows outward from the lead, so it keeps program
        // order reading left to right.
        var child_usize = range.first + range.count;
        while (child_usize > range.first) {
            child_usize -= 1;
            const child: u32 = @intCast(child_usize);
            if (child == lead_index or ordinal(child, range, lead_index) < rightCount(range)) continue;
            const node = &self.nodes.items[child];
            node.x = left - node.ext_right;
            node.y = y;
            left = node.x - node.ext_left;
            self.place(child, direction, unit);
        }
    }

    /// Survivors keep their springs and glide to the new layout. A new path
    /// to a function that was already on screen (after a re-center or a
    /// re-expansion) starts where that card was; anything else grows out
    /// of its parent, transparent.
    fn syncAnimations(self: *Tab, allocator: std.mem.Allocator) !void {
        var previous = std.AutoHashMapUnmanaged(u32, [3]f32).empty;
        defer previous.deinit(allocator);
        var old = self.anim.valueIterator();
        while (old.next()) |anim| try previous.put(allocator, anim.graph_node, .{ anim.x.value, anim.y.value, anim.alpha.value });
        self.generation +%= 1;
        for (self.nodes.items) |node| {
            const entry = try self.anim.getOrPut(allocator, node.key);
            if (!entry.found_existing) {
                var start: [3]f32 = .{ node.x, node.y, 0 };
                if (previous.get(node.graph_node)) |seen| {
                    start = seen;
                } else if (node.parent) |parent_index| {
                    if (self.anim.get(self.nodes.items[parent_index].key)) |parent| start = .{ parent.x.value, parent.y.value, 0 };
                }
                entry.value_ptr.* = .{
                    .x = Spring.init(start[0], .{ .frequency_hz = 6 }),
                    .y = Spring.init(start[1], .{ .frequency_hz = 6 }),
                    .alpha = Spring.init(std.math.clamp(start[2], 0, 1), .{ .frequency_hz = 5 }),
                    .graph_node = node.graph_node,
                    .seen = self.generation,
                };
            }
            entry.value_ptr.x.retarget(node.x);
            entry.value_ptr.y.retarget(node.y);
            entry.value_ptr.alpha.retarget(1);
            entry.value_ptr.seen = self.generation;
        }
        // Drop animation state for nodes that left the tree.
        var stale: std.ArrayList(u64) = .empty;
        defer stale.deinit(allocator);
        var it = self.anim.iterator();
        while (it.next()) |entry| if (entry.value_ptr.seen != self.generation) try stale.append(allocator, entry.key_ptr.*);
        for (stale.items) |key| _ = self.anim.remove(key);
    }

    pub fn update(self: *Tab, dt: f32) void {
        self.time += dt;
        self.cam_x.step(dt);
        self.cam_y.step(dt);
        self.zoom.step(dt);
        var it = self.anim.valueIterator();
        while (it.next()) |anim| {
            anim.x.step(dt);
            anim.y.step(dt);
            anim.alpha.step(dt);
        }
    }

    fn animated(self: *const Tab, node: Node) struct { x: f32, y: f32, alpha: f32 } {
        const anim = self.anim.get(node.key) orelse return .{ .x = node.x, .y = node.y, .alpha = 1 };
        return .{ .x = anim.x.value, .y = anim.y.value, .alpha = std.math.clamp(anim.alpha.value, 0, 1) };
    }

    // ---- camera ----------------------------------------------------------

    fn toScreen(self: *const Tab, rect: Rect, wx: f32, wy: f32) [2]f32 {
        const z = self.zoom.value;
        return .{ rect.x + rect.w * 0.5 + (wx - self.cam_x.value) * z, rect.y + rect.h * 0.5 + (wy - self.cam_y.value) * z };
    }

    fn toWorld(self: *const Tab, rect: Rect, sx: f32, sy: f32) [2]f32 {
        const z = self.zoom.value;
        return .{ self.cam_x.value + (sx - rect.x - rect.w * 0.5) / z, self.cam_y.value + (sy - rect.y - rect.h * 0.5) / z };
    }

    pub const min_zoom: f32 = 0.18;
    pub const max_zoom: f32 = 2.6;

    /// Direct manipulation: the canvas follows the pointer 1:1.
    pub fn panBy(self: *Tab, dx: f32, dy: f32) void {
        const z = self.zoom.value;
        self.cam_x.snap(self.cam_x.value - dx / z);
        self.cam_y.snap(self.cam_y.value - dy / z);
    }

    /// Zooms about a screen point so the world under it stays put.
    pub fn zoomAt(self: *Tab, rect: Rect, factor: f32, px: f32, py: f32) void {
        if (!(factor > 0)) return;
        const anchor = self.toWorld(rect, px, py);
        const next = std.math.clamp(self.zoom.value * factor, min_zoom, max_zoom);
        self.zoom.snap(next);
        self.cam_x.snap(anchor[0] - (px - rect.x - rect.w * 0.5) / next);
        self.cam_y.snap(anchor[1] - (py - rect.y - rect.h * 0.5) / next);
    }

    pub fn zoomBy(self: *Tab, factor: f32) void {
        self.zoom.retarget(std.math.clamp(self.zoom.target * factor, min_zoom, max_zoom));
    }

    /// Frames every node; falls back to centering D when the whole tree
    /// would need an unreadable zoom.
    pub fn fit(self: *Tab, rect: Rect, animate: bool) void {
        if (self.nodes.items.len == 0 or rect.w <= 0 or rect.h <= 0) return;
        var min_x: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        var min_y: f32 = std.math.inf(f32);
        var max_y: f32 = -std.math.inf(f32);
        for (self.nodes.items) |node| {
            min_x = @min(min_x, node.x - node.w * 0.5);
            max_x = @max(max_x, node.x + node.w * 0.5);
            min_y = @min(min_y, node.y - node.h * 0.5);
            max_y = @max(max_y, node.y + node.h * 0.5);
        }
        const margin: f32 = 80;
        const fit_zoom = @min((rect.w - margin) / @max(1, max_x - min_x), (rect.h - margin * 1.5) / @max(1, max_y - min_y));
        var zoom = std.math.clamp(fit_zoom, 0.5, 1.6);
        var cx = (min_x + max_x) * 0.5;
        var cy = (min_y + max_y) * 0.5;
        if (fit_zoom < 0.5) {
            // Too big to frame readably: keep D in view, nudged so more of
            // the past (below) than of the future shows.
            zoom = 0.72;
            cx = 0;
            cy = rect.h * 0.12 / zoom;
        }
        if (animate) {
            self.cam_x.retarget(cx);
            self.cam_y.retarget(cy);
            self.zoom.retarget(zoom);
        } else {
            self.cam_x.snap(cx);
            self.cam_y.snap(cy);
            self.zoom.snap(zoom);
        }
        self.framed = true;
    }

    /// Keeps the selected card on screen with some breathing room.
    fn follow(self: *Tab, rect: Rect) void {
        const node = self.selectedNode() orelse return;
        const z = self.zoom.target;
        const half_w = rect.w * 0.5 / z;
        const half_h = rect.h * 0.5 / z;
        const pad_x = @min(half_w * 0.8, node.w * 0.5 + 60 / z);
        const pad_y = @min(half_h * 0.8, node.h * 0.5 + 70 / z);
        var cx = self.cam_x.target;
        var cy = self.cam_y.target;
        if (node.x - pad_x < cx - half_w) cx = node.x - pad_x + half_w;
        if (node.x + pad_x > cx + half_w) cx = node.x + pad_x - half_w;
        if (node.y - pad_y < cy - half_h) cy = node.y - pad_y + half_h;
        if (node.y + pad_y > cy + half_h) cy = node.y + pad_y - half_h;
        self.cam_x.retarget(cx);
        self.cam_y.retarget(cy);
    }

    // ---- interaction -----------------------------------------------------

    fn cardRect(self: *const Tab, rect: Rect, node: Node) Rect {
        const pos = self.animated(node);
        const center = self.toScreen(rect, pos.x, pos.y);
        const z = self.zoom.value;
        return .{ .x = center[0] - node.w * z * 0.5, .y = center[1] - node.h * z * 0.5, .w = node.w * z, .h = node.h * z };
    }

    pub fn nodeAt(self: *const Tab, rect: Rect, px: f32, py: f32) ?u32 {
        var index = self.nodes.items.len;
        while (index > 0) {
            index -= 1;
            const card = self.cardRect(rect, self.nodes.items[index]);
            if (px >= card.x and px <= card.x + card.w and py >= card.y and py <= card.y + card.h) return @intCast(index);
        }
        return null;
    }

    /// The `+N` badge sits on a node's outer edge (below callers, above
    /// callees), toward the right corner so it never covers the spine edge.
    fn badgeRect(self: *const Tab, rect: Rect, index: u32, direction: Direction) ?Rect {
        const range = self.childRange(index, direction);
        if (range.hidden == 0) return null;
        const card = self.cardRect(rect, self.nodes.items[index]);
        const z = self.zoom.value;
        const h = @max(14, self.layout_unit * 1.35 * z);
        const w = @max(30, self.layout_unit * 3.6 * z);
        const y = if (direction == .caller) card.y + card.h - h * 0.35 else card.y - h * 0.65;
        return .{ .x = card.x + card.w - w * 0.85, .y = y, .w = w, .h = h };
    }

    pub const Badge = struct { index: u32, direction: Direction };

    pub fn badgeAt(self: *const Tab, rect: Rect, px: f32, py: f32) ?Badge {
        for (self.nodes.items, 0..) |node, i| {
            const index: u32 = @intCast(i);
            for ([_]Direction{ .caller, .callee }) |direction| {
                if (node.direction != .center and node.direction != direction) continue;
                const badge = self.badgeRect(rect, index, direction) orelse continue;
                if (px >= badge.x and px <= badge.x + badge.w and py >= badge.y and py <= badge.y + badge.h)
                    return .{ .index = index, .direction = direction };
            }
        }
        return null;
    }

    pub fn select(self: *Tab, index: u32) void {
        if (index >= self.nodes.items.len) return;
        if (self.selected == index) return;
        self.selected = index;
        self.selected_key = self.nodes.items[index].key;
        self.selection_changed = true;
    }

    /// Spatial navigation: nearest card in the pressed direction, favouring
    /// cards straight ahead. Up is the future, down the past.
    pub fn navigate(self: *Tab, rect: Rect, move: Move) void {
        const from = self.selectedNode() orelse return;
        var best: ?u32 = null;
        var best_score: f32 = std.math.inf(f32);
        for (self.nodes.items, 0..) |node, i| {
            if (i == self.selected) continue;
            const dx = node.x - from.x;
            const dy = node.y - from.y;
            const ahead = switch (move) {
                .up => -dy,
                .down => dy,
                .left => -dx,
                .right => dx,
            };
            const side = switch (move) {
                .up, .down => @abs(dx),
                .left, .right => @abs(dy),
            };
            if (ahead <= 1) continue;
            const score = ahead + side * 2.2;
            if (score < best_score) {
                best_score = score;
                best = @intCast(i);
            }
        }
        if (best) |index| {
            self.select(index);
            self.follow(rect);
        }
    }

    /// Space / badge click: reveal another page of hidden neighbours, or
    /// fold a node whose neighbours are all shown.
    pub fn toggle(self: *Tab, allocator: std.mem.Allocator, index: u32, direction: Direction) !void {
        const node = self.nodes.items[index];
        const side = if (node.direction == .center) direction else node.direction;
        const range = self.childRange(index, side);
        if (range.hidden != 0) {
            const page: u32 = if (range.hidden <= 12) range.hidden else 8;
            try self.setShown(allocator, index, side, range.count + page);
        } else if (range.count != 0 and index != 0) {
            try self.setShown(allocator, index, side, 0);
        }
    }

    fn setShown(self: *Tab, allocator: std.mem.Allocator, index: u32, direction: Direction, shown: u32) !void {
        const node = self.nodes.items[index];
        // The center has two sides; give each its own override key.
        const key = if (node.direction == .center) childKey(node.key, 0, direction) else node.key;
        try self.expanded.put(allocator, key, shown);
        self.dirty = true;
    }

    /// Makes another card the center. Positions are translated so nothing
    /// jumps: the camera and surviving cards slide from where they were.
    pub fn recenter(self: *Tab, index: u32) void {
        if (index == 0 or index >= self.nodes.items.len) return;
        const node = self.nodes.items[index];
        const pos = self.animated(node);
        var it = self.anim.valueIterator();
        while (it.next()) |anim| {
            anim.x.snap(anim.x.value - pos.x);
            anim.y.snap(anim.y.value - pos.y);
        }
        self.cam_x.snap(self.cam_x.value - pos.x);
        self.cam_y.snap(self.cam_y.value - pos.y);
        self.cam_x.retarget(0);
        self.cam_y.retarget(0);
        self.center = node.graph_node;
        self.expanded.clearRetainingCapacity();
        self.selected_key = childKey(0, node.graph_node, .center);
        self.selection_changed = true;
        self.dirty = true;
    }

    /// Expansion overrides for the center use derived keys; lookups in
    /// `grow` go through here for index 0.
    fn overrideFor(self: *const Tab, index: u32, direction: Direction) ?u32 {
        const node = self.nodes.items[index];
        const key = if (node.direction == .center) childKey(node.key, 0, direction) else node.key;
        return self.expanded.get(key);
    }

    /// Bottom-to-top story the canvas lights up: one entry path into D (or
    /// into the selected caller), on through the selection, and onward into
    /// the future along each node's first call (in program order).
    pub fn litChain(self: *const Tab, out: []u32) []u32 {
        if (self.nodes.items.len == 0) return out[0..0];
        const selected = self.selectedNode() orelse return out[0..0];
        const base: u32 = if (selected.direction == .caller) self.selected else 0;
        var below: [48]u32 = undefined;
        var below_len: usize = 0;
        var cursor: ?u32 = base;
        while (cursor) |index| {
            if (below_len == below.len) break;
            below[below_len] = index;
            below_len += 1;
            const range = self.childRange(index, .caller);
            cursor = self.firstLive(range);
        }
        var len: usize = 0;
        var i = below_len;
        while (i > 0 and len < out.len) {
            i -= 1;
            out[len] = below[i];
            len += 1;
        }
        if (selected.direction == .caller) {
            var up = selected.parent;
            while (up) |index| {
                if (len == out.len) break;
                out[len] = index;
                len += 1;
                up = self.nodes.items[index].parent;
            }
        } else if (selected.direction == .callee) {
            var path: [16]u32 = undefined;
            var path_len: usize = 0;
            var up: ?u32 = self.selected;
            while (up) |index| {
                if (index == 0 or path_len == path.len) break;
                path[path_len] = index;
                path_len += 1;
                up = self.nodes.items[index].parent;
            }
            while (path_len > 0 and len < out.len) {
                path_len -= 1;
                out[len] = path[path_len];
                len += 1;
            }
        }
        // Into the future: first callee after first callee, stopping at a
        // cycle (it would only repeat the story).
        var top: u32 = if (selected.direction == .callee) self.selected else 0;
        while (len < out.len) {
            top = self.firstLive(self.childRange(top, .callee)) orelse break;
            out[len] = top;
            len += 1;
        }
        return out[0..len];
    }

    /// First shown child that is not a cycle back onto its own path.
    fn firstLive(self: *const Tab, range: Range) ?u32 {
        for (range.first..range.first + range.count) |child| {
            if (!self.nodes.items[child].cycle) return @intCast(child);
        }
        return null;
    }

    /// Call instruction a preview of the selected node should highlight:
    /// the call that leads one step up the lit chain.
    pub fn previewSite(self: *const Tab) ?u64 {
        const selected = self.selectedNode() orelse return null;
        switch (selected.direction) {
            .caller => return selected.site,
            .center, .callee => {
                const next = self.firstLive(self.childRange(self.selected, .callee)) orelse return null;
                return self.nodes.items[next].site;
            },
        }
    }

    /// How the data crosses the edge between a card and its parent (value
    /// traces only): callee-side cards receive it, caller-side cards feed it.
    pub fn nodeEdge(self: *const Tab, graph: *const Graph, index: u32) ?dataflow.EdgeInfo {
        if (graph.flow == null or index == 0 or index >= self.nodes.items.len) return null;
        const node = self.nodes.items[index];
        const parent = self.nodes.items[node.parent orelse return null].graph_node;
        return if (node.direction == .callee) graph.edgeInfo(parent, node.graph_node, false) else graph.edgeInfo(node.graph_node, parent, true);
    }

    // ---- drawing ---------------------------------------------------------

    pub fn draw(self: *Tab, painter: *Painter, rect: Rect, graph: *Graph, project: *const model.Project, focused: bool) void {
        const b = painter.batcher;
        b.quad(rect, canvas_color);
        b.pushScissor(rect);
        defer b.popScissor();
        if (!self.framed) self.fit(rect, false);
        const z = self.zoom.value;
        const unit = self.layout_unit;
        // The batch holds a fixed number of quads and the panes drawn after
        // the canvas need theirs: cards get their share first, edges adapt
        // their smoothness to what is left, the grid only decorates.
        const ceiling = batcher_mod.Batcher.max_quads -| 6000;
        var visible_cards: usize = 0;
        var visible_edges: usize = 0;
        for (self.nodes.items) |node| {
            const card = self.cardRect(rect, node);
            if (card.x > rect.x + rect.w or card.x + card.w < rect.x or card.y > rect.y + rect.h + 200 or card.y + card.h < rect.y - 200) continue;
            visible_cards += 1;
            if (node.parent != null) visible_edges += 1;
        }
        const card_cost: usize = if (painter.font_px_f * z >= 6.5) 52 else 16;
        const available = ceiling -| b.quadCount();
        const edge_budget = available -| (visible_cards * card_cost + 600);
        if (edge_budget > 4000) self.drawGrid(painter, rect, @min(800, edge_budget / 6));
        const per_edge = (ceiling -| b.quadCount() -| (visible_cards * card_cost + 600)) / @max(1, visible_edges * 2);
        const max_steps: usize = std.math.clamp(per_edge, 2, 22);
        // The present: a soft band through D's row.
        const center_screen = self.toScreen(rect, 0, 0);
        const band_h = nodeHeight(unit) * z * 1.6;
        b.quad(.{ .x = rect.x, .y = center_screen[1] - band_h * 0.5, .w = rect.w, .h = band_h }, .{ 0x7a, 0xb8, 0xf0, 0x06 });

        var lit_buffer: [128]u32 = undefined;
        const chain = self.litChain(&lit_buffer);
        var lit_set = std.AutoHashMapUnmanaged(u32, void).empty;
        defer lit_set.deinit(painter.arena);
        for (chain) |index| lit_set.put(painter.arena, index, {}) catch {};

        // Edges: dim first, then the lit story on top.
        for ([_]bool{ false, true }) |lit_pass| {
            for (self.nodes.items[1..], 1..) |node, i| {
                if (b.quadCount() + visible_cards * card_cost > ceiling) break;
                const index: u32 = @intCast(i);
                const lit = lit_set.contains(index) and lit_set.contains(node.parent.?);
                if (lit != lit_pass) continue;
                self.drawEdge(painter, rect, graph, index, node, lit, max_steps);
            }
        }
        const budget = ceiling;
        // Cards.
        for (self.nodes.items, 0..) |node, i| {
            if (b.quadCount() > budget) break;
            const index: u32 = @intCast(i);
            self.drawCard(painter, rect, graph, project, index, node, lit_set.contains(index), focused);
        }
        // Calls in flight along the lit story, moving into the future.
        for (chain, 0..) |index, k| {
            if (k == 0 or b.quadCount() > budget) continue;
            const lower = self.nodes.items[chain[k - 1]];
            const upper = self.nodes.items[index];
            const color = if (upper.direction == .caller or lower.direction == .caller) past_color else future_color;
            for (0..2) |pulse| {
                const t = @mod(self.time * 0.42 + @as(f32, @floatFromInt(pulse)) * 0.5 + @as(f32, @floatFromInt(k)) * 0.13, 1.0);
                const p = self.edgePoint(rect, lower, upper, t);
                const r = @max(2.2, 3.4 * @min(z, 1.4));
                const fade: f32 = @sin(std.math.pi * t);
                painter.disc(.{ .x = p[0] - r, .y = p[1] - r, .w = r * 2, .h = r * 2 }, withAlpha(mix(color, .{ 255, 255, 255, 255 }, 0.45), fade));
            }
        }
        self.drawBreadcrumb(painter, rect, graph, project, chain);
        self.drawAxis(painter, rect, graph);
        if (self.hovered) |index| self.drawTooltip(painter, rect, graph, project, index);
    }

    fn drawGrid(self: *const Tab, painter: *Painter, rect: Rect, limit: usize) void {
        const z = self.zoom.value;
        var spacing: f32 = 48;
        while (spacing * z < 22) spacing *= 2;
        const top_left = self.toWorld(rect, rect.x, rect.y);
        const bottom_right = self.toWorld(rect, rect.x + rect.w, rect.y + rect.h);
        var wy = @floor(top_left[1] / spacing) * spacing;
        var drawn: usize = 0;
        while (wy <= bottom_right[1] and drawn < limit) : (wy += spacing) {
            var wx = @floor(top_left[0] / spacing) * spacing;
            while (wx <= bottom_right[0] and drawn < limit) : (wx += spacing) {
                const s = self.toScreen(rect, wx, wy);
                painter.batcher.quad(.{ .x = @round(s[0]), .y = @round(s[1]), .w = 1.5, .h = 1.5 }, grid_color);
                drawn += 1;
            }
        }
    }

    const EdgePath = struct {
        points: [12][2]f32 = undefined,
        len: usize = 0,

        fn push(self: *EdgePath, x: f32, y: f32) void {
            self.points[self.len] = .{ x, y };
            self.len += 1;
        }

        fn slice(self: *const EdgePath) []const [2]f32 {
            return self.points[0..self.len];
        }

        /// Point at fraction `t` of the path's length.
        fn at(self: *const EdgePath, t: f32) [2]f32 {
            var total: f32 = 0;
            for (1..self.len) |i| total += distance(self.points[i - 1], self.points[i]);
            var remaining = std.math.clamp(t, 0, 1) * total;
            for (1..self.len) |i| {
                const step = distance(self.points[i - 1], self.points[i]);
                if (remaining <= step and step > 0) {
                    const k = remaining / step;
                    return .{
                        self.points[i - 1][0] + (self.points[i][0] - self.points[i - 1][0]) * k,
                        self.points[i - 1][1] + (self.points[i][1] - self.points[i - 1][1]) * k,
                    };
                }
                remaining -= step;
            }
            return self.points[self.len - 1];
        }
    };

    /// Org-chart routing from the lower card's top to the upper card's
    /// bottom: rise, run along the bus halfway between the levels, rise
    /// again, with rounded corners. Callers sit below, so every edge climbs
    /// from caller to callee; siblings share their parent's bus, and no edge
    /// cuts through a row of cards.
    fn edgePath(self: *const Tab, rect: Rect, lower: Node, upper: Node, rounded_corners: bool) EdgePath {
        const z = self.zoom.value;
        const a = self.animated(lower);
        const c = self.animated(upper);
        const p0 = self.toScreen(rect, a.x, a.y - lower.h * 0.5);
        const p3 = self.toScreen(rect, c.x, c.y + upper.h * 0.5);
        var path = EdgePath{};
        path.push(p0[0], p0[1]);
        const dx = p3[0] - p0[0];
        const bus = (p0[1] + p3[1]) * 0.5;
        if (@abs(dx) < 0.75) {
            path.push(p3[0], p3[1]);
            return path;
        }
        const sx: f32 = if (dx > 0) 1 else -1;
        const r = if (rounded_corners) @min(@min(10 * z + 2, @abs(dx) * 0.5), @abs(p0[1] - p3[1]) * 0.25) else 0;
        path.push(p0[0], bus + r);
        // Quarter arcs around centers inside each corner.
        for (1..4) |k| {
            const theta = @as(f32, @floatFromInt(k)) / 4 * std.math.pi * 0.5;
            path.push(p0[0] + sx * r * (1 - @cos(theta)), bus + r * (1 - @sin(theta)));
        }
        path.push(p0[0] + sx * r, bus);
        path.push(p3[0] - sx * r, bus);
        for (1..4) |k| {
            const theta = @as(f32, @floatFromInt(k)) / 4 * std.math.pi * 0.5;
            path.push(p3[0] - sx * r + sx * r * @sin(theta), bus - r + r * @cos(theta));
        }
        path.push(p3[0], bus - r);
        path.push(p3[0], p3[1]);
        return path;
    }

    fn edgePoint(self: *const Tab, rect: Rect, lower: Node, upper: Node, t: f32) [2]f32 {
        return self.edgePath(rect, lower, upper, true).at(t);
    }

    fn drawEdge(self: *const Tab, painter: *Painter, rect: Rect, graph: *const Graph, index: u32, node: Node, lit: bool, max_steps: usize) void {
        const parent = self.nodes.items[node.parent.?];
        const lower, const upper = if (node.direction == .caller) .{ node, parent } else .{ parent, node };
        // Data that only moves through a pointer deref is dashed.
        const weak = if (self.nodeEdge(graph, index)) |info| info.weak else false;
        // Short of budget, corners go square: 3 segments instead of 11.
        const path = self.edgePath(rect, lower, upper, max_steps >= 11 and !weak);
        const points = path.slice();
        const first = points[0];
        const last = points[points.len - 1];
        // Cull edges entirely outside the canvas.
        if (@max(first[0], last[0]) < rect.x - 40 or @min(first[0], last[0]) > rect.x + rect.w + 40 or first[1] < rect.y - 40 or last[1] > rect.y + rect.h + 40) return;
        const alpha = @min(self.animated(node).alpha, self.animated(parent).alpha);
        const z = self.zoom.value;
        const hue = if (node.direction == .caller) past_color else future_color;
        // Opaque, pre-blended over the canvas: siblings share bus segments
        // and translucent overlaps would brighten them unevenly.
        const dim = mix(canvas_color, mix(edge_color, hue, 0.2), alpha * @as(f32, if (node.cycle) 0.55 else 1.0));
        const color = if (lit) mix(canvas_color, hue, alpha) else dim;
        const width: f32 = if (lit) @max(1.8, 2.6 * @min(z, 1.3)) else @max(1.0, 1.4 * @min(z, 1.2));
        for (1..points.len) |i| {
            const a = points[i - 1];
            const b = points[i];
            if (lit) painter.batcher.segment(a[0], a[1], b[0], b[1], width + 4, withAlpha(hue, 0.18 * alpha));
            const d = distance(a, b);
            if (d <= 0) continue;
            const ux = (b[0] - a[0]) / d;
            const uy = (b[1] - a[1]) / d;
            if (weak) {
                const dash = @max(3.0, 6 * z);
                var t: f32 = 0;
                var pieces: usize = 0;
                while (t < d and pieces < 16) : ({
                    t += dash * 1.8;
                    pieces += 1;
                }) {
                    const e = @min(d, t + dash);
                    painter.batcher.segment(a[0] + ux * t, a[1] + uy * t, a[0] + ux * e, a[1] + uy * e, width, color);
                }
                continue;
            }
            // Overlap each piece slightly so joints have no hairline gaps.
            const ex = ux * width * 0.5;
            const ey = uy * width * 0.5;
            painter.batcher.segment(a[0] - ex, a[1] - ey, b[0] + ex, b[1] + ey, width, color);
        }
        // Arrival tick into the callee: a small cap marks direction.
        if (lit) {
            const r = width * 1.6;
            painter.disc(.{ .x = last[0] - r, .y = last[1] - r, .w = r * 2, .h = r * 2 }, color);
        }
    }

    fn drawCard(
        self: *const Tab,
        painter: *Painter,
        rect: Rect,
        graph: *Graph,
        project: *const model.Project,
        index: u32,
        node: Node,
        lit: bool,
        focused: bool,
    ) void {
        const card = self.cardRect(rect, node);
        if (card.x > rect.x + rect.w or card.x + card.w < rect.x or card.y > rect.y + rect.h or card.y + card.h < rect.y) return;
        const pos = self.animated(node);
        const alpha = pos.alpha;
        const z = self.zoom.value;
        const external = graph.data.isExternal(node.graph_node);
        const is_center = index == 0;
        const selected = index == self.selected;
        const hovered = self.hovered == index;
        const radius = @min(card.h * 0.32, 10 * z + 2);
        const fill: [4]u8 = if (is_center)
            center_fill
        else if (external)
            external_fill
        else if (node.direction == .caller)
            mix(card_fill, past_color, 0.07)
        else
            mix(card_fill, future_color, 0.06);
        const fill_hover = if (hovered) mix(fill, .{ 255, 255, 255, 255 }, 0.06) else fill;
        const border: [4]u8 = if (is_center)
            accent
        else if (selected)
            .{ 0xe8, 0xee, 0xf8, 255 }
        else if (lit)
            (if (node.direction == .caller) past_color else future_color)
        else
            card_border;

        // Breathing halo around D, a steady one around the selection.
        if (is_center or selected) {
            const breathe: f32 = if (is_center) 0.75 + 0.25 * @sin(self.time * 2.1) else 1.0;
            const halo = if (is_center) accent else @as([4]u8, .{ 0xe8, 0xee, 0xf8, 255 });
            const layers = [_]f32{ 14, 8, 3.5 };
            const strengths = [_]f32{ 0.05, 0.08, 0.14 };
            for (layers, strengths) |spread, strength| {
                const g = spread * @min(z, 1.4);
                painter.softRounded(.{ .x = card.x - g, .y = card.y - g, .w = card.w + 2 * g, .h = card.h + 2 * g }, radius + g, withAlpha(halo, strength * breathe * alpha * @as(f32, if (focused or is_center) 1.0 else 0.6)));
            }
        }
        // Shadow, border, body: opaque blends over the canvas so a card
        // fading in never shows the corners of its own pieces.
        const shadow_offset = 3 * @min(z, 1.5);
        painter.rounded(.{ .x = card.x, .y = card.y + shadow_offset, .w = card.w, .h = card.h }, radius, mix(canvas_color, shadow_color, alpha));
        painter.rounded(card, radius, mix(canvas_color, border, alpha));
        const inset: f32 = if (selected or is_center) 2.0 else 1.25;
        const body = Rect{ .x = card.x + inset, .y = card.y + inset, .w = card.w - 2 * inset, .h = card.h - 2 * inset };
        painter.rounded(body, @max(0, radius - inset), mix(canvas_color, fill_hover, alpha));
        // Direction stripe on the card's outer edge.
        if (!is_center) {
            const stripe_color = withAlpha(if (external) library_tint else if (node.direction == .caller) past_color else future_color, @as(f32, if (lit) 0.9 else 0.45) * alpha);
            const stripe_y = if (node.direction == .caller) body.y + body.h - 2.5 else body.y;
            painter.batcher.quad(.{ .x = body.x + radius, .y = stripe_y, .w = @max(0, body.w - 2 * radius), .h = 2.5 }, stripe_color);
        }

        // Text: two rows when the zoom leaves room, the name alone below it.
        const label_px = painter.font_px_f * z * 0.95;
        if (label_px >= 6.5) {
            const name = graph.label(project, node.graph_node);
            var name_buf: [256]u8 = undefined;
            const shown = truncate(&name_buf, name, max_label_cells);
            const text_x = card.x + 1.3 * self.layout_unit * z;
            const two_rows = label_px >= 9.5;
            const name_baseline = if (two_rows) card.y + card.h * 0.45 else card.y + card.h * 0.5 + label_px * 0.34;
            const name_color: [4]u8 = if (is_center) .{ 0xff, 0xff, 0xff, 255 } else if (external) library_tint else if (node.cycle) muted else text_color;
            var x = text_x;
            // U+F021 (Nerd Font "refresh"): the bundled face has no U+21BB.
            if (node.cycle) x += painter.text("\u{f021} ", x, name_baseline, label_px, withAlpha(muted, alpha));
            _ = painter.text(shown, x, name_baseline, label_px, withAlpha(name_color, alpha));
            if (two_rows) {
                const detail_px = label_px * 0.78;
                const detail_baseline = card.y + card.h * 0.78;
                var detail_buf: [128]u8 = undefined;
                var detail: []const u8 = "";
                if (graph.flow) |*flow| {
                    var edge_buf: [96]u8 = undefined;
                    const how: []const u8 = if (is_center) "seed" else if (self.nodeEdge(graph, index)) |info| flow.edgeLabel(&edge_buf, info) else "";
                    detail = if (graph.target(project, node.graph_node)) |target|
                        std.fmt.bufPrint(&detail_buf, "{s}  0x{x}", .{ how, target.address }) catch how
                    else if (external and !graph.isSeed(node.graph_node))
                        std.fmt.bufPrint(&detail_buf, "{s}  {s}", .{ how, graph.libraryName(project, node.graph_node) orelse "import" }) catch how
                    else
                        how;
                    drawAccess(painter, card, flow.access[node.graph_node], detail_baseline, detail_px, alpha);
                } else if (external) {
                    detail = graph.libraryName(project, node.graph_node) orelse "import";
                } else if (graph.target(project, node.graph_node)) |target| {
                    const callers_count = graph.data.callers(node.graph_node).len;
                    const callees_count = graph.data.callees(node.graph_node).len;
                    detail = std.fmt.bufPrint(&detail_buf, "0x{x}  ↓{d} ↑{d}", .{ target.address, callers_count, callees_count }) catch "";
                }
                _ = painter.text(detail, text_x, detail_baseline, detail_px, withAlpha(if (is_center) @as([4]u8, .{ 0xc8, 0xdc, 0xf4, 255 }) else muted, alpha));
            }
        }
        // `+N` badges on the outer edge(s).
        for ([_]Direction{ .caller, .callee }) |direction| {
            if (node.direction != .center and node.direction != direction) continue;
            const badge = self.badgeRect(rect, index, direction) orelse continue;
            const range = self.childRange(index, direction);
            const hue = if (direction == .caller) past_color else future_color;
            painter.rounded(badge, badge.h * 0.5, mix(canvas_color, mix(card_fill, hue, 0.35), alpha));
            const px = @max(9, label_px * 0.72);
            var badge_buf: [24]u8 = undefined;
            const label = std.fmt.bufPrint(&badge_buf, "+{d}", .{range.hidden}) catch "+";
            const w = painter.measure(label, px);
            _ = painter.text(label, badge.x + (badge.w - w) * 0.5, badge.y + badge.h * 0.5 + px * 0.34, px, withAlpha(.{ 0xf0, 0xf4, 0xfa, 255 }, alpha));
        }
    }

    fn drawBreadcrumb(self: *const Tab, painter: *Painter, rect: Rect, graph: *Graph, project: *const model.Project, chain: []const u32) void {
        if (chain.len == 0) return;
        const px = painter.font_px_f * 0.9;
        const h = px * 2.1;
        painter.batcher.quad(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = h }, .{ 0x0b, 0x0e, 0x13, 0xe0 });
        painter.batcher.quad(.{ .x = rect.x, .y = rect.y + h, .w = rect.w, .h = 1 }, card_border);
        const baseline = rect.y + h * 0.5 + px * 0.34;
        const separator = "  ›  ";
        const sep_w = painter.measure(separator, px);
        // Drop leading hops until the story fits, keeping D and the selection.
        var first: usize = 0;
        while (first + 1 < chain.len) {
            var total: f32 = 0;
            for (chain[first..]) |index| total += painter.measure(truncateView(graph.label(project, self.nodes.items[index].graph_node)), px) + sep_w;
            if (total < rect.w - 40) break;
            first += 1;
        }
        var x = rect.x + 14;
        if (first > 0) x += painter.text("…" ++ separator, x, baseline, px, muted);
        for (chain[first..], first..) |index, k| {
            const node = self.nodes.items[index];
            const name = truncateView(graph.label(project, node.graph_node));
            const color: [4]u8 = if (index == 0) accent else if (index == self.selected) text_color else if (node.direction == .caller) mix(muted, past_color, 0.5) else mix(muted, future_color, 0.5);
            const w = painter.text(name, x, baseline, px, color);
            if (index == self.selected) painter.batcher.quad(.{ .x = x, .y = baseline + px * 0.28, .w = w, .h = 1.5 }, color);
            x += w;
            if (k + 1 < chain.len) x += painter.text(separator, x, baseline, px, muted);
            if (x > rect.x + rect.w) break;
        }
    }

    fn drawAxis(self: *const Tab, painter: *Painter, rect: Rect, graph: *const Graph) void {
        _ = self;
        const px = painter.font_px_f * 0.78;
        const x = rect.x + 12;
        const top = rect.y + px * 4.2;
        const bottom = rect.y + rect.h - px * 1.6;
        if (bottom - top < px * 8) return;
        const flow = graph.flow != null;
        _ = painter.text(if (flow) "flows to ↑" else "future ↑", x, top, px, withAlpha(future_color, 0.7));
        _ = painter.text(if (flow) "comes from ↓" else "past ↓", x, bottom, px, withAlpha(past_color, 0.7));
        const line_x = x + px * 0.3;
        painter.batcher.quad(.{ .x = line_x, .y = top + px * 0.6, .w = 1, .h = @max(0, bottom - top - px * 2) }, withAlpha(muted, 0.18));
    }

    fn drawTooltip(self: *const Tab, painter: *Painter, rect: Rect, graph: *Graph, project: *const model.Project, index: u32) void {
        if (index >= self.nodes.items.len) return;
        const node = self.nodes.items[index];
        const card = self.cardRect(rect, node);
        const px = painter.font_px_f * 0.85;
        const name = graph.label(project, node.graph_node);
        var line_buf: [160]u8 = undefined;
        var line: []const u8 = "";
        if (graph.flow) |*flow| {
            const access = flow.access[node.graph_node];
            const what: []const u8 = if (graph.isSeed(node.graph_node)) "the traced data" else switch (access & (dataflow.access_read | dataflow.access_write)) {
                dataflow.access_read | dataflow.access_write => "reads and writes it",
                dataflow.access_read => "reads it",
                dataflow.access_write => "writes it",
                else => "passes it on",
            };
            const stop: []const u8 = if (access & dataflow.access_indirect != 0)
                " · reaches an indirect call"
            else if (access & dataflow.access_escape != 0)
                " · stores it to unnamed memory"
            else
                "";
            line = std.fmt.bufPrint(&line_buf, "{s}{s}", .{ what, stop }) catch "";
        } else if (graph.target(project, node.graph_node)) |target| {
            const library = if (target.library_index) |library_index| project.libraries[library_index].name else "binary";
            line = std.fmt.bufPrint(&line_buf, "0x{x} · {s} · {d} callers · {d} calls", .{ target.address, library, graph.data.callers(node.graph_node).len, graph.data.callees(node.graph_node).len }) catch "";
        } else {
            line = std.fmt.bufPrint(&line_buf, "import · not exported by an indexed library · {d} callers", .{graph.data.callers(node.graph_node).len}) catch "";
        }
        var site_buf: [128]u8 = undefined;
        var site: []const u8 = if (node.site != 0) std.fmt.bufPrint(&site_buf, "call site 0x{x}", .{node.site}) catch "" else "";
        if (graph.flow) |*flow| if (self.nodeEdge(graph, index)) |info| {
            var edge_buf: [96]u8 = undefined;
            const how = flow.edgeLabel(&edge_buf, info);
            const through: []const u8 = if (info.weak) " (through a pointer)" else "";
            site = if (node.site != 0)
                std.fmt.bufPrint(&site_buf, "{s}{s} at 0x{x}", .{ how, through, node.site }) catch ""
            else
                std.fmt.bufPrint(&site_buf, "{s}{s}", .{ how, through }) catch "";
        };
        const w = @max(painter.measure(name, px), @max(painter.measure(line, px * 0.9), painter.measure(site, px * 0.9))) + 24;
        const h = px * (if (site.len != 0) @as(f32, 4.6) else 3.4);
        const x = std.math.clamp(card.x + card.w * 0.5 - w * 0.5, rect.x + 6, @max(rect.x + 6, rect.x + rect.w - w - 6));
        var y = card.y - h - 10;
        if (y < rect.y + px * 2.4) y = card.y + card.h + 10;
        painter.rounded(.{ .x = x - 1, .y = y - 1, .w = w + 2, .h = h + 2 }, 7, card_border);
        painter.rounded(.{ .x = x, .y = y, .w = w, .h = h }, 6, .{ 0x12, 0x17, 0x20, 255 });
        _ = painter.text(name, x + 12, y + px * 1.25, px, text_color);
        _ = painter.text(line, x + 12, y + px * 2.45, px * 0.9, muted);
        if (site.len != 0) _ = painter.text(site, x + 12, y + px * 3.6, px * 0.9, address_tint);
    }

    // ---- agents ----------------------------------------------------------

    /// The same tree the canvas shows, as greppable text.
    pub fn writeText(self: *const Tab, w: *std.Io.Writer, graph: *Graph, project: *const model.Project) !void {
        if (self.nodes.items.len == 0) return;
        try w.writeAll("center ");
        try writeNodeLine(w, graph, project, self.nodes.items[0]);
        try w.writeByte('\n');
        var buffer: [128]u32 = undefined;
        const chain = self.litChain(&buffer);
        try w.writeAll(if (graph.flow != null) "chain (origin → destination): " else "chain (entry → future): ");
        for (chain, 0..) |index, k| {
            if (k != 0) try w.writeAll(" › ");
            const label = graph.label(project, self.nodes.items[index].graph_node);
            if (index == 0) try w.print("[{s}]", .{label}) else try w.writeAll(label);
        }
        try w.writeByte('\n');
        if (self.selected != 0) {
            try w.writeAll("selected ");
            try writeNodeLine(w, graph, project, self.nodes.items[self.selected]);
            try w.writeByte('\n');
        }
        if (graph.flow != null) {
            try w.writeAll("comes from (each line is fed by the lines indented under it):\n");
            try self.writeSide(w, graph, project, 0, .caller, 1);
            try w.writeAll("flows to (each line passes it to the lines indented under it):\n");
            try self.writeSide(w, graph, project, 0, .callee, 1);
            return;
        }
        try w.writeAll("callers (past; each line is called by the lines indented under it):\n");
        try self.writeSide(w, graph, project, 0, .caller, 1);
        try w.writeAll("callees (future; each line calls the lines indented under it):\n");
        try self.writeSide(w, graph, project, 0, .callee, 1);
    }

    fn writeSide(self: *const Tab, w: *std.Io.Writer, graph: *Graph, project: *const model.Project, index: u32, direction: Direction, depth: usize) !void {
        const range = self.childRange(index, direction);
        for (range.first..range.first + range.count) |child| {
            const node = self.nodes.items[child];
            try w.splatByteAll(' ', depth * 2);
            try writeNodeLine(w, graph, project, node);
            if (node.site != 0) try w.print("  site=0x{x}", .{node.site});
            if (graph.flow) |*flow| if (self.nodeEdge(graph, @intCast(child))) |info| {
                var edge_buf: [96]u8 = undefined;
                try w.print("  edge={s}{s}", .{ flow.edgeLabel(&edge_buf, info), if (info.weak) " (pointer)" else "" });
            };
            if (node.cycle) try w.writeAll("  cycle");
            if (child == self.selected) try w.writeAll("  <selected>");
            try w.writeByte('\n');
            try self.writeSide(w, graph, project, @intCast(child), direction, depth + 1);
        }
        if (range.hidden != 0) {
            try w.splatByteAll(' ', depth * 2);
            try w.print("… +{d} more\n", .{range.hidden});
        }
    }

    pub fn writeJson(self: *const Tab, s: *std.json.Stringify, graph: *Graph, project: *const model.Project) !void {
        try s.beginObject();
        try s.objectField("center");
        try writeNodeJson(s, graph, project, self.nodes.items[0]);
        try s.objectField("selected");
        try writeNodeJson(s, graph, project, self.nodes.items[self.selected]);
        try s.objectField("chain");
        try s.beginArray();
        var buffer: [128]u32 = undefined;
        for (self.litChain(&buffer)) |index| try s.write(graph.label(project, self.nodes.items[index].graph_node));
        try s.endArray();
        const flow = graph.flow != null;
        try s.objectField(if (flow) "comes_from" else "callers");
        try self.writeSideJson(s, graph, project, 0, .caller);
        try s.objectField(if (flow) "flows_to" else "callees");
        try self.writeSideJson(s, graph, project, 0, .callee);
        try s.objectField(if (flow) "more_from" else "more_callers");
        try s.write(self.callers_range.hidden);
        try s.objectField(if (flow) "more_to" else "more_callees");
        try s.write(self.callees_range.hidden);
        if (graph.flow) |*value| {
            try s.objectField("analyzed");
            try s.write(value.analyzed);
            try s.objectField("truncated");
            try s.write(value.truncated);
        }
        try s.endObject();
    }

    fn writeSideJson(self: *const Tab, s: *std.json.Stringify, graph: *Graph, project: *const model.Project, index: u32, direction: Direction) !void {
        const range = self.childRange(index, direction);
        try s.beginArray();
        for (range.first..range.first + range.count) |child| {
            const node = self.nodes.items[child];
            try s.beginObject();
            try writeNodeFields(s, graph, project, node);
            try s.objectField("site");
            try s.write(node.site);
            if (graph.flow) |*flow| if (self.nodeEdge(graph, @intCast(child))) |info| {
                var edge_buf: [96]u8 = undefined;
                try s.objectField("edge");
                try s.write(flow.edgeLabel(&edge_buf, info));
                try s.objectField("weak");
                try s.write(info.weak);
            };
            if (node.cycle) {
                try s.objectField("cycle");
                try s.write(true);
            }
            const nested = self.childRange(@intCast(child), direction);
            try s.objectField("more");
            try s.write(nested.hidden);
            const nested_key: []const u8 = if (graph.flow != null)
                (if (direction == .caller) "comes_from" else "flows_to")
            else if (direction == .caller) "callers" else "callees";
            try s.objectField(nested_key);
            try self.writeSideJson(s, graph, project, @intCast(child), direction);
            try s.endObject();
        }
        try s.endArray();
    }
};

fn writeNodeLine(w: *std.Io.Writer, graph: *Graph, project: *const model.Project, node: Node) !void {
    try w.writeAll(graph.label(project, node.graph_node));
    if (graph.target(project, node.graph_node)) |target| {
        try w.print("  0x{x}", .{target.address});
        if (target.library_index) |library| try w.print("  [{s}]", .{project.libraries[library].name});
    } else if (graph.isSeed(node.graph_node)) {
        try w.writeAll("  [traced data]");
    } else if (graph.data.isExternal(node.graph_node)) {
        try w.writeAll("  [import]");
    }
    if (graph.flow) |*flow| {
        const access = flow.access[node.graph_node];
        if (access & (dataflow.access_read | dataflow.access_write) != 0)
            try w.print("  [{s}{s}]", .{ if (access & dataflow.access_read != 0) "R" else "", if (access & dataflow.access_write != 0) "W" else "" });
        if (access & dataflow.access_indirect != 0) try w.writeAll("  stops:indirect-call");
        if (access & dataflow.access_escape != 0) try w.writeAll("  stops:unnamed-memory");
    }
}

fn writeNodeFields(s: *std.json.Stringify, graph: *Graph, project: *const model.Project, node: Node) !void {
    try s.objectField("name");
    try s.write(graph.label(project, node.graph_node));
    const target = graph.target(project, node.graph_node);
    try s.objectField("address");
    try s.write(if (target) |value| value.address else null);
    try s.objectField("library");
    const library: ?[]const u8 = if (target) |value|
        project.libraryIdentity(value.library_index)
    else if (graph.isSeed(node.graph_node))
        "seed"
    else if (graph.data.isExternal(node.graph_node))
        "import"
    else
        null;
    try s.write(library);
    if (graph.flow) |*flow| {
        const access = flow.access[node.graph_node];
        try s.objectField("access");
        try s.write(accessText(access));
        if (access & (dataflow.access_indirect | dataflow.access_escape) != 0) {
            try s.objectField("stops");
            try s.write(if (access & dataflow.access_indirect != 0) "indirect-call" else "unnamed-memory");
        }
    }
}

fn accessText(access: u8) []const u8 {
    return switch (access & (dataflow.access_read | dataflow.access_write)) {
        dataflow.access_read | dataflow.access_write => "rw",
        dataflow.access_read => "r",
        dataflow.access_write => "w",
        else => "",
    };
}

fn writeNodeJson(s: *std.json.Stringify, graph: *Graph, project: *const model.Project, node: Node) !void {
    try s.beginObject();
    try writeNodeFields(s, graph, project, node);
    try s.endObject();
}

/// UTF-8-safe truncation with an ellipsis.
pub fn truncate(buf: []u8, text: []const u8, cells: usize) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return text[0..i];
        if (count + 1 == cells and i + len < text.len) {
            if (i + 3 > buf.len) return text[0..i];
            @memcpy(buf[0..i], text[0..i]);
            @memcpy(buf[i .. i + 3], "…");
            return buf[0 .. i + 3];
        }
        count += 1;
        i += len;
    }
    return text;
}

fn truncateView(text: []const u8) []const u8 {
    // Breadcrumb names stay whole up to a sane bound; very long C++ names cut.
    var cells: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return text[0..i];
        if (cells == 40) return text[0..i];
        cells += 1;
        i += len;
    }
    return text;
}

fn distance(a: [2]f32, b: [2]f32) f32 {
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    return @sqrt(dx * dx + dy * dy);
}

// ---- painting -----------------------------------------------------------

const canvas_color: [4]u8 = .{ 0x0d, 0x10, 0x16, 255 };
const grid_color: [4]u8 = .{ 0x1e, 0x25, 0x30, 255 };
const card_fill: [4]u8 = .{ 0x19, 0x20, 0x2b, 255 };
const card_border: [4]u8 = .{ 0x2c, 0x36, 0x46, 255 };
const center_fill: [4]u8 = .{ 0x1d, 0x3b, 0x60, 255 };
const external_fill: [4]u8 = .{ 0x22, 0x1e, 0x18, 255 };
const shadow_color: [4]u8 = .{ 0x05, 0x06, 0x09, 255 };
const edge_color: [4]u8 = .{ 0x34, 0x3e, 0x4e, 255 };
const accent: [4]u8 = .{ 0x7a, 0xb8, 0xf0, 255 };
const past_color: [4]u8 = .{ 0x5c, 0xc9, 0xb2, 255 };
const future_color: [4]u8 = .{ 0xe8, 0xb2, 0x6c, 255 };
const library_tint: [4]u8 = .{ 0xd8, 0xb0, 0x78, 255 };
const address_tint: [4]u8 = .{ 0x8f, 0xad, 0x7a, 255 };
const text_color: [4]u8 = .{ 0xd8, 0xde, 0xe8, 255 };
const muted: [4]u8 = .{ 0x7d, 0x88, 0x96, 255 };
const read_color: [4]u8 = .{ 0x6c, 0xc4, 0xe8, 255 };
const write_color: [4]u8 = .{ 0xf0, 0x86, 0x6a, 255 };

/// R / W chips (and `!` where the trace stops) at the right of a card's
/// detail row.
fn drawAccess(painter: *Painter, card: Rect, access: u8, baseline: f32, px: f32, alpha: f32) void {
    const Chip = struct { bits: u8, text: []const u8, color: [4]u8 };
    const chips = [_]Chip{
        .{ .bits = dataflow.access_indirect | dataflow.access_escape, .text = "!", .color = future_color },
        .{ .bits = dataflow.access_write, .text = "W", .color = write_color },
        .{ .bits = dataflow.access_read, .text = "R", .color = read_color },
    };
    const h = px * 1.3;
    var right = card.x + card.w - px * 0.9;
    for (chips) |chip| {
        if (access & chip.bits == 0) continue;
        const w = painter.measure(chip.text, px) + px * 0.8;
        const box = Rect{ .x = right - w, .y = baseline - px * 0.98, .w = w, .h = h };
        painter.rounded(box, h * 0.3, withAlpha(chip.color, 0.22 * alpha));
        _ = painter.text(chip.text, box.x + px * 0.4, baseline, px, withAlpha(chip.color, alpha));
        right = box.x - px * 0.35;
    }
}

fn mix(a: [4]u8, b: [4]u8, t: f32) [4]u8 {
    const k = std.math.clamp(t, 0, 1);
    var out: [4]u8 = undefined;
    for (0..3) |i| {
        const value = @as(f32, @floatFromInt(a[i])) * (1 - k) + @as(f32, @floatFromInt(b[i])) * k;
        out[i] = @intFromFloat(std.math.clamp(@round(value), 0, 255));
    }
    out[3] = a[3];
    return out;
}

fn withAlpha(color: [4]u8, alpha: f32) [4]u8 {
    return .{ color[0], color[1], color[2], @intFromFloat(std.math.clamp(@round(alpha * @as(f32, @floatFromInt(color[3]))), 0, 255)) };
}

/// Frame-scoped drawing context: batcher, font and the analytic disc glyph
/// that gives cards and pulses antialiased round edges.
pub const Painter = struct {
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    font_px_f: f32,
    disc_glyph: ?outline_mod.Glyph = null,

    pub fn init(arena: std.mem.Allocator, batcher: *batcher_mod.Batcher, font: *outline_mod.Font, font_px: u32) Painter {
        var painter = Painter{ .arena = arena, .batcher = batcher, .font = font, .font_px_f = @floatFromInt(font_px) };
        if (font.glyph(0x25CF)) |glyph| {
            if (glyph.curve_count != 0) painter.disc_glyph = glyph;
        } else |_| {}
        return painter;
    }

    pub fn disc(self: *Painter, r: Rect, color: [4]u8) void {
        if (r.w <= 0 or r.h <= 0 or color[3] == 0) return;
        if (self.disc_glyph) |glyph| {
            if (r.w >= 2.5) return self.batcher.glyph(r, glyph.curve_first, glyph.curve_count, color);
        }
        self.batcher.quad(r, color);
    }

    /// Opaque rounded rectangle: four analytic discs and two bands. Pieces
    /// overlap, so callers pass opaque colors (fade by mixing with the
    /// background instead of alpha).
    pub fn rounded(self: *Painter, r: Rect, radius_in: f32, color: [4]u8) void {
        if (r.w <= 0 or r.h <= 0) return;
        const radius = @min(radius_in, @min(r.w, r.h) * 0.5);
        if (radius < 1.2) return self.batcher.quad(r, color);
        const d = radius * 2;
        self.disc(.{ .x = r.x, .y = r.y, .w = d, .h = d }, color);
        self.disc(.{ .x = r.x + r.w - d, .y = r.y, .w = d, .h = d }, color);
        self.disc(.{ .x = r.x, .y = r.y + r.h - d, .w = d, .h = d }, color);
        self.disc(.{ .x = r.x + r.w - d, .y = r.y + r.h - d, .w = d, .h = d }, color);
        self.batcher.quad(.{ .x = r.x + radius, .y = r.y, .w = r.w - d, .h = r.h }, color);
        self.batcher.quad(.{ .x = r.x, .y = r.y + radius, .w = radius, .h = r.h - d }, color);
        self.batcher.quad(.{ .x = r.x + r.w - radius, .y = r.y + radius, .w = radius, .h = r.h - d }, color);
    }

    /// Translucent rounded rectangle from disjoint strips (no overlap, so
    /// alpha never doubles) — used for halos.
    pub fn softRounded(self: *Painter, r: Rect, radius_in: f32, color: [4]u8) void {
        if (r.w <= 0 or r.h <= 0 or color[3] == 0) return;
        const radius = @min(radius_in, @min(r.w, r.h) * 0.5);
        const rows: usize = 5;
        const step = radius / @as(f32, @floatFromInt(rows));
        for (0..rows) |i| {
            const y = @as(f32, @floatFromInt(i)) * step;
            const dy = radius - y - step * 0.5;
            const inset = radius - @sqrt(@max(0, radius * radius - dy * dy));
            self.batcher.quad(.{ .x = r.x + inset, .y = r.y + y, .w = r.w - 2 * inset, .h = step }, color);
            self.batcher.quad(.{ .x = r.x + inset, .y = r.y + r.h - y - step, .w = r.w - 2 * inset, .h = step }, color);
        }
        self.batcher.quad(.{ .x = r.x, .y = r.y + radius, .w = r.w, .h = r.h - 2 * radius }, color);
    }

    /// Text at an arbitrary pixel size (exact outlines scale freely);
    /// restores the surface size afterwards. Returns the advance width.
    pub fn text(self: *Painter, value: []const u8, x: f32, baseline: f32, px: f32, color: [4]u8) f32 {
        if (value.len == 0 or color[3] == 0) return 0;
        self.font.setPixelHeight(px);
        defer self.font.setPixelHeight(self.font_px_f);
        const cps = shape.decode(self.arena, value) catch return 0;
        const placed = shape.layoutLine(self.arena, self.font, cps, x, baseline) catch return 0;
        for (placed) |p| {
            if (p.glyph.curve_count == 0 or p.glyph.width <= 0 or p.glyph.height <= 0) continue;
            self.batcher.glyph(.{ .x = p.x, .y = p.y, .w = p.glyph.width, .h = p.glyph.height }, p.glyph.curve_first, p.glyph.curve_count, color);
        }
        return shape.runWidth(self.font, cps, &.{}) catch 0;
    }

    pub fn measure(self: *Painter, value: []const u8, px: f32) f32 {
        self.font.setPixelHeight(px);
        defer self.font.setPixelHeight(self.font_px_f);
        const cps = shape.decode(self.arena, value) catch return 0;
        return shape.runWidth(self.font, cps, &.{}) catch 0;
    }
};

// ---- tests --------------------------------------------------------------

const testing = std.testing;

fn testProject(allocator: std.mem.Allocator, names: []const []const u8) !model.Project {
    var project = try model.Project.init(allocator, "/tmp/callview-test");
    errdefer project.deinit();
    const symbols = try allocator.alloc(model.Symbol, names.len);
    for (names, symbols, 0..) |name, *symbol, i| symbol.* = .{
        .raw_name = try allocator.dupe(u8, name),
        .display_name = try allocator.dupe(u8, name),
        .address = 0x1000 + i * 0x100,
        .size = 0x100,
    };
    project.adopt(symbols, &.{});
    return project;
}

/// Chain entry → main → loop → D, D fans out to many callees, `hub` has
/// many callers, and `rec` recurses into D.
fn testGraph(allocator: std.mem.Allocator, function_count: usize) !callgraph.CallGraph {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(allocator);
    const call = struct {
        fn line(list: *std.ArrayList(u8), a: std.mem.Allocator, from: usize, slot: usize, to: usize) !void {
            try list.print(a, "    {x}: call   {x} <f{d}>\n", .{ 0x1000 + from * 0x100 + slot * 8, 0x1000 + to * 0x100, to });
        }
    }.line;
    try call(&lines, allocator, 0, 0, 1); // entry → main
    try call(&lines, allocator, 1, 0, 2); // main → loop
    try call(&lines, allocator, 2, 0, 3); // loop → D
    for (4..16) |to| try call(&lines, allocator, 3, to, to); // D → 12 callees
    try call(&lines, allocator, 4, 0, 3); // callee 4 calls D back (cycle)
    const spans = try allocator.alloc(callgraph.Span, function_count);
    defer allocator.free(spans);
    for (spans, 0..) |*span, i| span.* = .{ .address = 0x1000 + i * 0x100, .size = 0x100 };
    return callgraph.build(allocator, lines.items, spans);
}

test "call view unrolls single-caller chains, caps fan-out and marks cycles" {
    const allocator = testing.allocator;
    var names: [16][]const u8 = undefined;
    var name_bufs: [16][8]u8 = undefined;
    for (&names, &name_bufs, 0..) |*name, *buf, i| name.* = try std.fmt.bufPrint(buf, "f{d}", .{i});
    var project = try testProject(allocator, &names);
    defer project.deinit();
    var graph = try Graph.init(allocator, try testGraph(allocator, names.len));
    defer graph.deinit(allocator);
    var tab = Tab.init(3);
    defer tab.deinit(allocator);
    try tab.ensureBuilt(allocator, &graph, &project, 16);

    // Callers: loop → main → entry unrolls fully (one caller each) plus
    // callee f4's back edge makes f4 a caller of D too.
    try testing.expectEqual(@as(u32, 2), tab.callers_range.count);
    // Callees: center fan-out 8 of 12, four hidden behind a badge.
    try testing.expectEqual(@as(u32, 8), tab.callees_range.count);
    try testing.expectEqual(@as(u32, 4), tab.callees_range.hidden);
    // f4 as a callee calls D back: D shows above it marked as a cycle and is
    // never expanded again.
    var found_cycle = false;
    for (tab.nodes.items) |node| {
        if (node.direction != .callee or node.graph_node != 3) continue;
        try testing.expect(node.cycle);
        try testing.expectEqual(@as(u32, 0), node.count);
        try testing.expectEqual(@as(u32, 4), tab.nodes.items[node.parent.?].graph_node);
        found_cycle = true;
    }
    try testing.expect(found_cycle);
    // The lit chain reads bottom-up from the entry, through D, into the
    // future along first calls, stopping before the cycle back into D.
    var buffer: [32]u32 = undefined;
    const chain = tab.litChain(&buffer);
    try testing.expectEqual(@as(usize, 5), chain.len);
    try testing.expectEqual(@as(u32, 0), tab.nodes.items[chain[0]].graph_node);
    try testing.expectEqual(@as(u32, 3), tab.nodes.items[chain[3]].graph_node);
    try testing.expectEqual(@as(u32, 4), tab.nodes.items[chain[4]].graph_node);
    // Callers are laid out below D, callees above.
    for (tab.nodes.items) |node| switch (node.direction) {
        .caller => try testing.expect(node.y > 0),
        .callee => try testing.expect(node.y < 0),
        .center => {},
    };

    // Expanding the center's callees reveals the rest.
    try tab.toggle(allocator, 0, .callee);
    try tab.ensureBuilt(allocator, &graph, &project, 16);
    try testing.expectEqual(@as(u32, 12), tab.callees_range.count);
    try testing.expectEqual(@as(u32, 0), tab.callees_range.hidden);
}

test "call view text names the chain and both sides for agents" {
    const allocator = testing.allocator;
    var names: [16][]const u8 = undefined;
    var name_bufs: [16][8]u8 = undefined;
    for (&names, &name_bufs, 0..) |*name, *buf, i| name.* = try std.fmt.bufPrint(buf, "f{d}", .{i});
    var project = try testProject(allocator, &names);
    defer project.deinit();
    var graph = try Graph.init(allocator, try testGraph(allocator, names.len));
    defer graph.deinit(allocator);
    var tab = Tab.init(3);
    defer tab.deinit(allocator);
    try tab.ensureBuilt(allocator, &graph, &project, 16);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try tab.writeText(&out.writer, &graph, &project);
    const written = out.written();
    try testing.expect(std.mem.indexOf(u8, written, "center f3  0x1300") != null);
    try testing.expect(std.mem.indexOf(u8, written, "chain (entry → future): f0 › f1 › f2 › [f3] › f4") != null);
    try testing.expect(std.mem.indexOf(u8, written, "… +4 more") != null);
}

test "truncation keeps whole UTF-8 sequences" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("abc", truncate(&buf, "abc", 5));
    try testing.expectEqualStrings("ab…", truncate(&buf, "abcdef", 3));
    try testing.expectEqualStrings("é…", truncate(&buf, "ééé", 2));
}
