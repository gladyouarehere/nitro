//! editor/graph — the 3D codebase-graph view: nitro's own source tree as
//! depth-tested geometry, with 2D labels composed on top by the ordinary text
//! path. It exists to prove the renderer has headroom past 2D text (roadmap
//! Phase 5) and to keep decision #4 honest: a depth-tested pass had to be an
//! ADDED pipeline, not a rewrite. It reads: one new `Renderer.drawScene`
//! entry point, one extra rendering scope, and this file.
//!
//! Everything up to the window is headless and deterministic — the scan sorts
//! its files, the layout is a fixed-iteration force solve seeded from a
//! Fibonacci sphere (no RNG at all), and the mesh is a pure function of the
//! laid-out graph. `nitro graph --frames N` therefore renders the same shape
//! every run, which is what makes it a smoke test rather than a demo reel.
const std = @import("std");

const math = @import("../core/math.zig");
const mesh_mod = @import("../ui/mesh.zig");
const batcher_mod = @import("../ui/batcher.zig");
const platform_mod = @import("../platform/sdl.zig");
const harness_mod = @import("../core/harness.zig");
const renderer_mod = @import("../gpu/root.zig");
const outline_mod = @import("../text/outline.zig");
const shape = @import("../text/shape.zig");

const Vec3 = math.Vec3;

pub const Options = struct {
    /// Directory to scan (the repository root by default).
    dir: []const u8 = ".",
    max_frames: ?u64 = null,
    font_path: []const u8 = if (@import("builtin").os.tag == .windows)
        "C:/Windows/Fonts/segoeui.ttf"
    else
        "/usr/share/fonts/TTF/DejaVuSans.ttf",
    font_px: u32 = 16,
    /// Force-solve iterations. Fixed, not converged-until-stable: a
    /// deterministic count is what makes two runs identical.
    iterations: u32 = 400,
    /// Draw file-name labels over the geometry.
    labels: bool = true,
    /// Radians per second of camera orbit.
    orbit_rate: f32 = 0.35,
};

pub const Stats = struct {
    nodes: usize = 0,
    edges: usize = 0,
    mesh_vertices: usize = 0,
    mesh_indices: usize = 0,
    frames: u64 = 0,
    frame_p50_ns: u64 = 0,
    frame_p99_ns: u64 = 0,
    frame_max_ns: u64 = 0,
    /// Labels that projected in front of the eye on the final frame.
    labels_visible: usize = 0,
    labels_culled: usize = 0,
    depth_format: u32 = 0,
    device_lost_recoveries: u64 = 0,
    gpu_graphics_ns: u64 = 0,
    gpu_samples: u64 = 0,
    /// Occlusion evidence: samples that actually passed the depth test.
    /// Zero over a rendered run means the 3D pass produced nothing.
    depth_samples_passed: u64 = 0,
    depth_query_frames: u64 = 0,
    depth_samples_precise: bool = false,
};

// ---------------------------------------------------------------------------
// Graph model (headless)
// ---------------------------------------------------------------------------

pub const Node = struct {
    /// Repo-relative path, owned by the graph.
    path: []const u8,
    bytes: u64,
    /// Top-level directory bucket, used to pick a colour.
    group: u32,
    pos: Vec3 = .zero,
    disp: Vec3 = .zero,

    pub fn label(self: Node) []const u8 {
        return std.fs.path.basename(self.path);
    }
};

pub const Edge = struct { from: u32, to: u32 };

pub const Graph = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    /// Top-level directory names, in first-seen order; the index is a node's
    /// `group`.
    groups: std.ArrayList([]const u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) Graph {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Graph) void {
        for (self.nodes.items) |node| self.allocator.free(node.path);
        for (self.groups.items) |group| self.allocator.free(group);
        self.nodes.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.groups.deinit(self.allocator);
    }

    /// Takes ownership of `path`.
    pub fn addNode(self: *Graph, path: []const u8, bytes: u64) !void {
        const group = try self.groupOf(path);
        try self.nodes.append(self.allocator, .{ .path = path, .bytes = bytes, .group = group });
    }

    pub fn indexOf(self: *const Graph, path: []const u8) ?u32 {
        for (self.nodes.items, 0..) |node, i| {
            if (std.mem.eql(u8, node.path, path)) return @intCast(i);
        }
        return null;
    }

    fn groupOf(self: *Graph, path: []const u8) !u32 {
        const slash = std.mem.indexOfScalar(u8, path, '/');
        const name = if (slash) |i| path[0..i] else ".";
        for (self.groups.items, 0..) |group, i| {
            if (std.mem.eql(u8, group, name)) return @intCast(i);
        }
        try self.groups.append(self.allocator, try self.allocator.dupe(u8, name));
        return @intCast(self.groups.items.len - 1);
    }
};

/// Joins a source file's directory with a relative reference and normalizes
/// `.`/`..`, staying inside the scanned tree. Returns null when the reference
/// escapes the root — an edge that leaves the codebase is not a codebase edge.
pub fn resolveRelative(
    allocator: std.mem.Allocator,
    from_file: []const u8,
    target: []const u8,
) !?[]u8 {
    if (target.len == 0 or target[0] == '/') return null;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    const base = std.fs.path.dirname(from_file) orelse "";
    var it = std.mem.splitScalar(u8, base, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        try parts.append(allocator, part);
    }
    var target_it = std.mem.splitScalar(u8, target, '/');
    while (target_it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len == 0) return null; // escaped the root
            _ = parts.pop();
            continue;
        }
        try parts.append(allocator, part);
    }
    if (parts.items.len == 0) return null;
    return try std.mem.join(allocator, "/", parts.items);
}

/// Every `@import("…")` and `#include "…"` target in `source`, appended to
/// `out` as slices INTO `source` (no allocation for the targets themselves).
pub fn collectReferences(
    allocator: std.mem.Allocator,
    source: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    try collectQuoted(allocator, source, "@import(\"", out);
    try collectQuoted(allocator, source, "#include \"", out);
}

fn collectQuoted(
    allocator: std.mem.Allocator,
    source: []const u8,
    prefix: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, prefix)) |start| {
        const open = start + prefix.len;
        const end = std.mem.indexOfScalarPos(u8, source, open, '"') orelse break;
        // A newline inside the "string" means this was not a reference.
        if (std.mem.indexOfScalar(u8, source[open..end], '\n') == null and end > open)
            try out.append(allocator, source[open..end]);
        cursor = end + 1;
    }
}

const source_extensions = [_][]const u8{ ".zig", ".c", ".h" };
/// Build output and third-party trees. Dot-directories (.git, .zig-cache,
/// .tasks) are skipped by the leading-dot rule below, so they are not listed
/// here; `sidecar/` deliberately IS scanned — it is our second binary, and it
/// shows up as its own cluster because nothing imports across the two.
const skipped_dirs = [_][]const u8{ "zig-out", "vendor" };
const source_read_limit: std.Io.Limit = .limited(4 * 1024 * 1024);

fn isSource(name: []const u8) bool {
    for (source_extensions) |ext| {
        if (std.mem.endsWith(u8, name, ext)) return true;
    }
    return false;
}

fn isSkippedDir(name: []const u8) bool {
    if (name.len != 0 and name[0] == '.') return true;
    for (skipped_dirs) |dir| {
        if (std.mem.eql(u8, dir, name)) return true;
    }
    return false;
}

/// Walks `root` for source files and links them by their own import graph.
/// Files are sorted by path before anything else happens, so node indices —
/// and therefore the layout and the mesh — do not depend on readdir order.
pub fn scan(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !Graph {
    var graph = Graph.init(allocator);
    errdefer graph.deinit();

    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(allocator);
    errdefer for (paths.items) |path| allocator.free(path);

    var walker = try dir.walkSelectively(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => if (!isSkippedDir(entry.basename)) try walker.enter(io, entry),
            .file => if (isSource(entry.basename))
                try paths.append(allocator, try allocator.dupe(u8, entry.path)),
            else => {},
        }
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    for (paths.items) |path| {
        const stat = dir.statFile(io, path, .{}) catch {
            allocator.free(path);
            continue;
        };
        try graph.addNode(path, stat.size); // takes ownership
    }
    paths.clearRetainingCapacity();

    // Second pass: edges. Both endpoints must be nodes, so a reference to
    // std or a system header simply produces no edge.
    var references: std.ArrayList([]const u8) = .empty;
    defer references.deinit(allocator);
    for (graph.nodes.items, 0..) |node, from| {
        const source = dir.readFileAlloc(io, node.path, allocator, source_read_limit) catch continue;
        defer allocator.free(source);
        references.clearRetainingCapacity();
        try collectReferences(allocator, source, &references);
        for (references.items) |target| {
            const resolved = try resolveRelative(allocator, node.path, target) orelse continue;
            defer allocator.free(resolved);
            const to = graph.indexOf(resolved) orelse continue;
            if (to == from) continue;
            try graph.edges.append(allocator, .{ .from = @intCast(from), .to = to });
        }
    }
    return graph;
}

// ---------------------------------------------------------------------------
// Layout (headless, deterministic)
// ---------------------------------------------------------------------------

/// Fixed-iteration Fruchterman-Reingold in 3D, seeded from a Fibonacci sphere
/// so there is no random number generator anywhere: the same tree always
/// produces the same picture, which is what lets a smoke run assert on it.
pub fn layout(graph: *Graph, iterations: u32) void {
    const n = graph.nodes.items.len;
    if (n == 0) return;
    const count: f32 = @floatFromInt(n);
    const golden_angle = std.math.pi * (3.0 - @sqrt(5.0));
    for (graph.nodes.items, 0..) |*node, i| {
        const index: f32 = @floatFromInt(i);
        const y = 1.0 - 2.0 * (index + 0.5) / count;
        const ring = @sqrt(@max(0.0, 1.0 - y * y));
        const theta = golden_angle * index;
        node.pos = .{
            .x = ring * @cos(theta) * 3.0,
            .y = y * 3.0,
            .z = ring * @sin(theta) * 3.0,
        };
        node.disp = .zero;
    }
    if (n == 1) return;

    // Ideal edge length for a graph of this size in a unit-ish volume.
    const k = 2.4 / std.math.pow(f32, count, 1.0 / 3.0) * 3.0;
    var temperature: f32 = 2.0;
    var step: u32 = 0;
    while (step < iterations) : (step += 1) {
        for (graph.nodes.items) |*node| node.disp = .zero;
        for (graph.nodes.items, 0..) |*a, i| {
            for (graph.nodes.items[i + 1 ..]) |*b| {
                var delta = a.pos.sub(b.pos);
                var distance = delta.length();
                if (distance < 1e-4) {
                    // Coincident nodes get a deterministic nudge apart.
                    delta = .init(1e-3, 0, 0);
                    distance = 1e-3;
                }
                const force = (k * k) / distance;
                const push = delta.scale(force / distance);
                a.disp = a.disp.add(push);
                b.disp = b.disp.sub(push);
            }
        }
        for (graph.edges.items) |edge| {
            const a = &graph.nodes.items[edge.from];
            const b = &graph.nodes.items[edge.to];
            const delta = a.pos.sub(b.pos);
            const distance = @max(delta.length(), 1e-4);
            const pull = delta.scale((distance * distance / k) / distance);
            a.disp = a.disp.sub(pull);
            b.disp = b.disp.add(pull);
        }
        for (graph.nodes.items) |*node| {
            const magnitude = node.disp.length();
            if (magnitude > 1e-6) {
                node.pos = node.pos.add(node.disp.scale(@min(magnitude, temperature) / magnitude));
            }
        }
        // Linear cooling to a floor: the last iterations refine rather than
        // jitter.
        temperature = @max(0.02, temperature * 0.985);
    }
    center(graph);
    normalize(graph);
}

/// Target extent of a laid-out graph, in world units. The force solve settles
/// wherever repulsion and attraction balance, which depends on node COUNT —
/// left alone, a big tree drifts far enough away that its boxes render a few
/// pixels wide. Rescaling to a fixed radius makes the framing (and the node
/// sizes relative to it) independent of how large the codebase is; the shape
/// the solver found is preserved exactly, since this is a uniform scale.
pub const layout_radius: f32 = 5.0;

fn normalize(graph: *Graph) void {
    var extent: f32 = 0;
    for (graph.nodes.items) |node| extent = @max(extent, node.pos.length());
    if (!(extent > 1e-4)) return;
    const scale = layout_radius / extent;
    for (graph.nodes.items) |*node| node.pos = node.pos.scale(scale);
}

/// Recenters on the centroid so the camera orbits the graph, not the origin.
fn center(graph: *Graph) void {
    var sum: Vec3 = .zero;
    for (graph.nodes.items) |node| sum = sum.add(node.pos);
    const centroid = sum.scale(1.0 / @as(f32, @floatFromInt(graph.nodes.items.len)));
    for (graph.nodes.items) |*node| node.pos = node.pos.sub(centroid);
}

/// Distance from the origin to the farthest node, plus its box — what the
/// camera has to back off to frame everything.
pub fn radius(graph: *const Graph) f32 {
    var max: f32 = 0;
    for (graph.nodes.items) |node| max = @max(max, node.pos.length() + nodeHalfExtent(node));
    return @max(max, 1.0);
}

/// Node size from file size: logarithmic, so a 60 KB file is bigger than a
/// 600-byte one without being a hundred times bigger.
pub fn nodeHalfExtent(node: Node) f32 {
    const kib = @as(f32, @floatFromInt(node.bytes)) / 1024.0;
    return 0.12 + 0.10 * @log2(1.0 + @max(kib, 0.0));
}

/// The camera the view opens with: far enough back to frame the laid-out
/// radius plus the node boxes, tilted a little above the equator so the graph
/// reads as a volume rather than a disc. Shared with the framing test, so the
/// thing under test is the thing that ships.
pub fn defaultCamera(graph: *const Graph) math.Camera {
    return .{
        .distance = radius(graph) * 2.6,
        .pitch = 0.42,
        .fov_y = std.math.pi / 3.5,
        .near = 0.05,
    };
}

/// Group colours, sRGB-encoded like every other UI colour.
const group_palette = [_][4]u8{
    .{ 0x6C, 0xB6, 0xFF, 255 },
    .{ 0x8D, 0xDB, 0x8C, 255 },
    .{ 0xF6, 0xC1, 0x77, 255 },
    .{ 0xE8, 0x8E, 0x9A, 255 },
    .{ 0xB7, 0x9A, 0xF0, 255 },
    .{ 0x7A, 0xD8, 0xD0, 255 },
    .{ 0xD8, 0xC0, 0x7A, 255 },
    .{ 0x9A, 0xA6, 0xB8, 255 },
};

pub fn groupColor(group: u32) [4]u8 {
    return group_palette[group % group_palette.len];
}

/// Graph → triangles: a box per file, a beam per import.
pub fn buildMesh(graph: *const Graph, builder: *mesh_mod.Builder) !void {
    for (graph.edges.items) |edge| {
        const a = graph.nodes.items[edge.from];
        const b = graph.nodes.items[edge.to];
        try builder.beam(a.pos, b.pos, 0.022, .{ 0x4A, 0x55, 0x66, 255 });
    }
    for (graph.nodes.items) |node| {
        const half = nodeHalfExtent(node);
        try builder.box(node.pos, .init(half, half, half), groupColor(node.group));
    }
}

// ---------------------------------------------------------------------------
// The view
// ---------------------------------------------------------------------------

const background: [4]f32 = .{ 0.055, 0.063, 0.078, 1.0 };
const label_color: [4]u8 = .{ 0xE6, 0xEB, 0xF2, 255 };
const hud_color: [4]u8 = .{ 0x9A, 0xA6, 0xB8, 255 };

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: Options) !Stats {
    var graph = try scan(allocator, io, options.dir);
    defer graph.deinit();
    if (graph.nodes.items.len == 0) return error.NoSourceFiles;
    layout(&graph, options.iterations);

    var builder = mesh_mod.Builder.init(allocator);
    defer builder.deinit();
    try buildMesh(&graph, &builder);
    const mesh = try builder.finish();
    defer allocator.free(mesh.vertices);
    defer allocator.free(mesh.indices);

    var platform = try platform_mod.Platform.init(allocator, null);
    defer platform.deinit();
    var renderer = try renderer_mod.Renderer.init(allocator, platform.window(), .{ .depth = true });
    defer renderer.deinit();

    const font_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        options.font_path,
        allocator,
        .limited(64 * 1024 * 1024),
    );
    defer allocator.free(font_bytes);
    var font = try outline_mod.Font.init(allocator, font_bytes, options.font_px);
    defer font.deinit();
    try renderer.uploadOutlines(font.curves);
    try renderer.uploadMesh(mesh.vertices, mesh.indices);

    var frame_arena = std.heap.ArenaAllocator.init(allocator);
    defer frame_arena.deinit();
    var batcher = batcher_mod.Batcher.init(frame_arena.allocator());
    defer batcher.deinit();

    var events: std.ArrayList(harness_mod.InputEvent) = .empty;
    defer events.deinit(allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(allocator);

    var camera = defaultCamera(&graph);
    var stats: Stats = .{
        .nodes = graph.nodes.items.len,
        .edges = graph.edges.items.len,
        .mesh_vertices = mesh.vertices.len,
        .mesh_indices = mesh.indices.len,
        .depth_format = renderer.depthFormat(),
    };
    var samples: [2048]u64 = undefined;
    var sample_count: usize = 0;
    var previous_ns = renderer_mod.monotonicNowNs();

    while (options.max_frames == null or stats.frames < options.max_frames.?) {
        const frame_start = renderer_mod.monotonicNowNs();
        const delta_s = @as(f32, @floatFromInt(frame_start - previous_ns)) / 1e9;
        previous_ns = frame_start;

        events.clearRetainingCapacity();
        text_buf.clearRetainingCapacity();
        const pumped = platform.pump(&events, &text_buf);
        if (pumped.quit) break;
        // Escape (mapped to completion_dismiss) closes the view; there are no
        // completions here, so the event has no other meaning in this loop.
        for (events.items) |event| {
            if (event == .completion_dismiss)
                return finish(&stats, samples[0..sample_count], &renderer);
        }
        if (pumped.resized) {
            renderer.recreate() catch |err| switch (err) {
                error.DeviceLost => try recover(&renderer, &font, mesh),
                else => return err,
            };
        }

        camera.yaw += options.orbit_rate * @min(delta_s, 0.1);
        const pixels = platform.pixelSize();
        const width: f32 = @floatFromInt(@max(pixels[0], 1));
        const height: f32 = @floatFromInt(@max(pixels[1], 1));
        const view_projection = camera.viewProjection(width / height);

        _ = frame_arena.reset(.retain_capacity);
        const arena = frame_arena.allocator();
        batcher.reset();

        // Labels ride on the same matrix as the geometry, so a name can never
        // drift off its box.
        stats.labels_visible = 0;
        stats.labels_culled = 0;
        if (options.labels) {
            for (graph.nodes.items) |node| {
                const anchor = node.pos.add(.init(0, nodeHalfExtent(node) + 0.06, 0));
                const screen = math.projectToScreen(view_projection, anchor, width, height) orelse {
                    stats.labels_culled += 1;
                    continue;
                };
                if (screen[0] < -200 or screen[0] > width + 200 or
                    screen[1] < -50 or screen[1] > height + 50)
                {
                    stats.labels_culled += 1;
                    continue;
                }
                const codepoints = try shape.decode(arena, node.label());
                const run_width = try shape.runWidth(&font, codepoints, &.{});
                const placed = try shape.layoutRun(
                    arena,
                    &font,
                    codepoints,
                    &.{},
                    screen[0] - run_width * 0.5,
                    screen[1],
                );
                for (placed) |p| {
                    batcher.glyph(
                        .{ .x = p.x, .y = p.y, .w = p.glyph.width, .h = p.glyph.height },
                        p.glyph.curve_first,
                        p.glyph.curve_count,
                        label_color,
                    );
                }
                stats.labels_visible += 1;
            }
        }
        try drawHud(arena, &batcher, &font, &graph, options.font_px);

        const batch = try batcher.finish();
        const scene: renderer_mod.Scene = .{ .view_projection = view_projection };
        renderer.drawScene(scene, batch, background) catch |err| switch (err) {
            error.DeviceLost => {
                try recover(&renderer, &font, mesh);
                continue;
            },
            else => return err,
        };

        if (sample_count < samples.len) {
            samples[sample_count] = renderer_mod.monotonicNowNs() - frame_start;
            sample_count += 1;
        }
        stats.frames += 1;
    }
    return finish(&stats, samples[0..sample_count], &renderer);
}

fn recover(
    renderer: *renderer_mod.Renderer,
    font: *const outline_mod.Font,
    mesh: mesh_mod.Mesh,
) !void {
    // Device loss rebuilt every device-scoped resource: both immutable
    // uploads have to be handed back, on the same contract.
    try renderer.uploadOutlines(font.curves);
    try renderer.uploadMesh(mesh.vertices, mesh.indices);
}

fn finish(stats: *Stats, samples: []u64, renderer: *renderer_mod.Renderer) Stats {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    if (samples.len != 0) {
        stats.frame_p50_ns = samples[samples.len / 2];
        stats.frame_p99_ns = samples[(samples.len * 99) / 100];
        stats.frame_max_ns = samples[samples.len - 1];
    }
    const analytic = renderer.analyticStats();
    stats.gpu_graphics_ns = analytic.graphics_ns;
    stats.gpu_samples = analytic.samples;
    const scene = renderer.sceneStats();
    stats.depth_samples_passed = scene.samples_passed;
    stats.depth_query_frames = scene.frames;
    stats.depth_samples_precise = scene.precise;
    stats.device_lost_recoveries = renderer.device_lost_recoveries;
    return stats.*;
}

fn drawHud(
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    graph: *const Graph,
    font_px: u32,
) !void {
    var buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{d} files  {d} imports  {d} groups", .{
        graph.nodes.items.len,
        graph.edges.items.len,
        graph.groups.items.len,
    }) catch return;
    const codepoints = try shape.decode(arena, line);
    const placed = try shape.layoutRun(
        arena,
        font,
        codepoints,
        &.{},
        18,
        @as(f32, @floatFromInt(font_px)) * 1.8,
    );
    for (placed) |p| {
        batcher.glyph(
            .{ .x = p.x, .y = p.y, .w = p.glyph.width, .h = p.glyph.height },
            p.glyph.curve_first,
            p.glyph.curve_count,
            hud_color,
        );
    }
}

pub fn formatStatsLine(buf: []u8, stats: Stats) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "nitro graph: nodes={d} edges={d} mesh_vertices={d} mesh_indices={d} frames={d} " ++
            "frame p50={d:.2}ms p99={d:.2}ms max={d:.2}ms labels_visible={d} labels_culled={d} " ++
            "depth_format={d} gpu_graphics_avg={d:.3}ms depth_samples_passed={d}/frame({s},n={d}) " ++
            "device_lost_recoveries={d}",
        .{
            stats.nodes,
            stats.edges,
            stats.mesh_vertices,
            stats.mesh_indices,
            stats.frames,
            msOf(stats.frame_p50_ns),
            msOf(stats.frame_p99_ns),
            msOf(stats.frame_max_ns),
            stats.labels_visible,
            stats.labels_culled,
            stats.depth_format,
            if (stats.gpu_samples == 0) 0 else msOf(stats.gpu_graphics_ns / stats.gpu_samples),
            if (stats.depth_query_frames == 0)
                0
            else
                stats.depth_samples_passed / stats.depth_query_frames,
            if (stats.depth_samples_precise) "precise" else "conservative",
            stats.depth_query_frames,
            stats.device_lost_recoveries,
        },
    ) catch buf[0..0];
}

fn msOf(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

// ---------------------------------------------------------------------------

const testing = std.testing;

test "resolveRelative normalizes inside the tree and refuses to escape it" {
    const cases = [_]struct { from: []const u8, target: []const u8, want: ?[]const u8 }{
        .{ .from = "src/editor/run.zig", .target = "../gpu/vulkan.zig", .want = "src/gpu/vulkan.zig" },
        .{ .from = "src/editor/run.zig", .target = "./state.zig", .want = "src/editor/state.zig" },
        .{ .from = "src/main.zig", .target = "core/harness.zig", .want = "src/core/harness.zig" },
        .{ .from = "src/main.zig", .target = "../../etc/passwd", .want = null },
        .{ .from = "src/main.zig", .target = "/abs/path.zig", .want = null },
        .{ .from = "a.zig", .target = "std", .want = "std" },
    };
    for (cases) |case| {
        const got = try resolveRelative(testing.allocator, case.from, case.target);
        defer if (got) |g| testing.allocator.free(g);
        if (case.want) |want| {
            try testing.expectEqualStrings(want, got.?);
        } else {
            try testing.expectEqual(@as(?[]u8, null), got);
        }
    }
}

test "collectReferences finds Zig imports and C includes, ignoring the rest" {
    const source =
        \\const std = @import("std");
        \\const gpu = @import("../gpu/vulkan.zig");
        \\#include "local.h"
        \\#include <system.h>
        \\// a mention of @import( with no string
        \\const s = "@import(\"not-a-real-reference";
    ;
    var refs: std.ArrayList([]const u8) = .empty;
    defer refs.deinit(testing.allocator);
    try collectReferences(testing.allocator, source, &refs);
    try testing.expectEqual(@as(usize, 3), refs.items.len);
    try testing.expectEqualStrings("std", refs.items[0]);
    try testing.expectEqualStrings("../gpu/vulkan.zig", refs.items[1]);
    try testing.expectEqualStrings("local.h", refs.items[2]);
}

test "layout is deterministic, finite, and separates connected nodes sensibly" {
    var graph = Graph.init(testing.allocator);
    defer graph.deinit();
    for (0..12) |i| {
        var name: [16]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "src/f{d}.zig", .{i});
        try graph.addNode(try testing.allocator.dupe(u8, path), 1024 * (i + 1));
    }
    for (0..11) |i| try graph.edges.append(testing.allocator, .{
        .from = @intCast(i),
        .to = @intCast(i + 1),
    });
    layout(&graph, 200);

    var first: [12]Vec3 = undefined;
    for (graph.nodes.items, 0..) |node, i| {
        first[i] = node.pos;
        try testing.expect(!std.math.isNan(node.pos.x));
        try testing.expect(!std.math.isNan(node.pos.y));
        try testing.expect(!std.math.isNan(node.pos.z));
    }
    // No two nodes may share a position, or their boxes would z-fight.
    for (0..12) |i| {
        for (i + 1..12) |j| try testing.expect(first[i].sub(first[j]).length() > 0.05);
    }
    // Same input, same picture: the whole reason there is no RNG in here.
    layout(&graph, 200);
    for (graph.nodes.items, 0..) |node, i| {
        try testing.expectEqual(first[i], node.pos);
    }
    // Centred on the origin, so the camera orbit frames it.
    var sum: Vec3 = .zero;
    var extent: f32 = 0;
    for (graph.nodes.items) |node| {
        sum = sum.add(node.pos);
        extent = @max(extent, node.pos.length());
    }
    try testing.expect(sum.length() < 1e-2);
    // Normalized to a fixed extent, so framing does not depend on node count.
    try testing.expectApproxEqAbs(layout_radius, extent, 1e-4);
}

test "buildMesh emits a box per node, a beam per edge, and in-range indices" {
    var graph = Graph.init(testing.allocator);
    defer graph.deinit();
    try graph.addNode(try testing.allocator.dupe(u8, "src/a.zig"), 900);
    try graph.addNode(try testing.allocator.dupe(u8, "ui/b.zig"), 4096);
    try graph.edges.append(testing.allocator, .{ .from = 0, .to = 1 });
    layout(&graph, 50);

    var builder = mesh_mod.Builder.init(testing.allocator);
    defer builder.deinit();
    try buildMesh(&graph, &builder);
    const mesh = try builder.finish();
    defer testing.allocator.free(mesh.vertices);
    defer testing.allocator.free(mesh.indices);

    // 2 boxes (24 verts each) + 1 beam (16 verts).
    try testing.expectEqual(@as(usize, 64), mesh.vertices.len);
    try testing.expectEqual(@as(usize, 96), mesh.indices.len);
    for (mesh.indices) |index| try testing.expect(index < mesh.vertices.len);
    // Distinct top-level directories get distinct colours.
    try testing.expect(graph.nodes.items[0].group != graph.nodes.items[1].group);
    try testing.expect(!std.meta.eql(groupColor(0), groupColor(1)));
    // A bigger file gets a bigger box, but sub-linearly.
    const small = nodeHalfExtent(graph.nodes.items[0]);
    const large = nodeHalfExtent(graph.nodes.items[1]);
    try testing.expect(large > small);
    try testing.expect(large < small * 4);
}

test "the default camera frames every node, at a size a viewer can actually see" {
    // The bug this pins: the force solve settles at a radius that grows with
    // node count, so without normalization the boxes shrink to specks while
    // every frame-time and occlusion number still looks healthy.
    var graph = Graph.init(testing.allocator);
    defer graph.deinit();
    for (0..30) |i| {
        var name: [24]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "src/mod{d}.zig", .{i});
        try graph.addNode(try testing.allocator.dupe(u8, path), 512 + i * 900);
    }
    for (0..29) |i| try graph.edges.append(testing.allocator, .{
        .from = @intCast(i),
        .to = @intCast(i + 1),
    });
    layout(&graph, 300);

    const width: f32 = 1920;
    const height: f32 = 1080;
    var camera = defaultCamera(&graph);
    var smallest_node_px: f32 = std.math.floatMax(f32);
    var best_coverage: f32 = 0;
    // Sampled around the orbit: which way the solver happened to orient the
    // shape is not something to assert on, but at no angle may it leave the
    // frame, and at some angle it must fill a real share of it.
    for (0..8) |step| {
        camera.yaw = @as(f32, @floatFromInt(step)) * std.math.tau / 8.0;
        const vp = camera.viewProjection(width / height);
        var min_x: f32 = width;
        var max_x: f32 = 0;
        var min_y: f32 = height;
        var max_y: f32 = 0;
        for (graph.nodes.items) |node| {
            const center_px = math.projectToScreen(vp, node.pos, width, height) orelse
                return error.NodeBehindCamera;
            try testing.expect(center_px[0] >= 0 and center_px[0] <= width);
            try testing.expect(center_px[1] >= 0 and center_px[1] <= height);
            min_x = @min(min_x, center_px[0]);
            max_x = @max(max_x, center_px[0]);
            min_y = @min(min_y, center_px[1]);
            max_y = @max(max_y, center_px[1]);
            // Vertical extent of this node's box, in pixels.
            const half = nodeHalfExtent(node);
            const top = math.projectToScreen(vp, node.pos.add(.init(0, half, 0)), width, height).?;
            const bottom = math.projectToScreen(vp, node.pos.sub(.init(0, half, 0)), width, height).?;
            smallest_node_px = @min(smallest_node_px, @abs(top[1] - bottom[1]));
        }
        best_coverage = @max(best_coverage, @max((max_x - min_x) / width, (max_y - min_y) / height));
    }
    try testing.expect(best_coverage > 0.35);
    // And no node is ever a speck, at any angle.
    try testing.expect(smallest_node_px > 8);
}

test "the stats line reports the scene, the frame times and the depth format" {
    var buf: [512]u8 = undefined;
    const line = formatStatsLine(&buf, .{
        .nodes = 42,
        .edges = 61,
        .mesh_vertices = 2000,
        .mesh_indices = 3000,
        .frames = 300,
        .frame_p50_ns = 500_000,
        .frame_p99_ns = 1_200_000,
        .frame_max_ns = 2_000_000,
        .labels_visible = 30,
        .labels_culled = 12,
        .depth_format = 126,
        .gpu_graphics_ns = 900_000,
        .gpu_samples = 3,
        .depth_samples_passed = 6_000_000,
        .depth_query_frames = 3,
        .depth_samples_precise = true,
    });
    try testing.expect(std.mem.indexOf(u8, line, "nodes=42 edges=61") != null);
    try testing.expect(std.mem.indexOf(u8, line, "frame p50=0.50ms p99=1.20ms max=2.00ms") != null);
    try testing.expect(std.mem.indexOf(u8, line, "labels_visible=30 labels_culled=12") != null);
    // The occlusion count is per frame, so a longer run does not inflate it.
    try testing.expect(std.mem.indexOf(u8, line, "depth_samples_passed=2000000/frame(precise,n=3)") != null);
    try testing.expect(std.mem.endsWith(u8, line, "device_lost_recoveries=0"));
}
