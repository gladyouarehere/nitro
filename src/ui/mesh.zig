//! ui/mesh — indexed triangle geometry for the depth-tested 3D pass.
//!
//! The 3D counterpart of `batcher.zig`, and deliberately its mirror image: a
//! frozen 20-byte vertex, arena-built arrays, `finish()` hands over owned
//! slices. What is different is how the vertices reach the GPU — there is no
//! vertex input state at all. The mesh buffer's device address travels in the
//! mesh pass's push constants and shaders/mesh.vert pulls `vertices[
//! gl_VertexIndex]` from it, so adding an attribute is a struct field, not a
//! pipeline rebuild (see the bindless resource model in gpu/vulkan.zig).
//!
//! Faces are wound counter-clockwise seen from OUTSIDE, in the right-handed
//! y-up world of core/math. Vulkan decides winding from the signed area in
//! y-DOWN framebuffer coordinates, which inverts the sign, so those faces
//! reach the rasterizer as CLOCKWISE and the pipeline declares
//! `VK_FRONT_FACE_CLOCKWISE`. The test at the bottom of this file pins that
//! relationship by running real geometry through the real projection, rather
//! than leaving a convention this easy to get backwards to a comment.
const std = @import("std");
const math = @import("../core/math.zig");

const Vec3 = math.Vec3;

/// Frozen 20-byte mesh vertex, matching `MeshVertex` in shaders/mesh.vert.
/// Scalar members only: a `vec3` inside a std430 struct would be padded to a
/// 16-byte boundary and the strides would silently disagree.
pub const Vertex = extern struct {
    pos: [3]f32,
    /// Face normal, packed snorm8 in bytes 0..2 (`unpackSnorm4x8` in GLSL).
    normal: u32,
    /// sRGB-ENCODED RGBA, packed unorm8 (`unpackUnorm4x8`). Authored in the
    /// same terms as every UI colour; the shader applies the EOTF once.
    color: u32,
};

/// Owned output of `finish` (toOwned semantics, like `batcher.Batch`).
pub const Mesh = struct {
    vertices: []const Vertex,
    indices: []const u32,
};

pub fn packNormal(n: Vec3) u32 {
    return component(n.x) | (component(n.y) << 8) | (component(n.z) << 16);
}

fn component(value: f32) u32 {
    const clamped = std.math.clamp(value, -1.0, 1.0);
    const byte: i8 = @intFromFloat(@round(clamped * 127.0));
    return @as(u8, @bitCast(byte));
}

pub fn packColor(rgba: [4]u8) u32 {
    return @as(u32, rgba[0]) | (@as(u32, rgba[1]) << 8) |
        (@as(u32, rgba[2]) << 16) | (@as(u32, rgba[3]) << 24);
}

pub const Builder = struct {
    allocator: std.mem.Allocator,
    vertices: std.ArrayList(Vertex) = .empty,
    indices: std.ArrayList(u32) = .empty,

    pub fn init(allocator: std.mem.Allocator) Builder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Builder) void {
        self.vertices.deinit(self.allocator);
        self.indices.deinit(self.allocator);
    }

    pub fn reset(self: *Builder) void {
        self.vertices.clearRetainingCapacity();
        self.indices.clearRetainingCapacity();
    }

    /// Axis-aligned box, 24 vertices (4 per face, so each face keeps its own
    /// flat normal) and 36 indices.
    pub fn box(self: *Builder, center: Vec3, half: Vec3, color: [4]u8) !void {
        const axes = [3]Vec3{ .init(1, 0, 0), .init(0, 1, 0), .init(0, 0, 1) };
        for (0..3) |axis| {
            for ([_]f32{ 1, -1 }) |sign| {
                const normal = axes[axis].scale(sign);
                // Tangents chosen so (u, v, normal) stays right-handed: the
                // face then comes out counter-clockwise from outside.
                const u = axes[(axis + 1) % 3].scale(sign);
                const v = axes[(axis + 2) % 3];
                try self.quad(
                    center.add(normal.scale(componentOf(half, axis))),
                    u.scale(componentOf(half, (axis + 1) % 3)),
                    v.scale(componentOf(half, (axis + 2) % 3)),
                    normal,
                    color,
                );
            }
        }
    }

    /// Square prism from `a` to `b` — a graph edge with real volume, so it
    /// depth-sorts against the nodes instead of z-fighting a line against
    /// them.
    pub fn beam(self: *Builder, a: Vec3, b: Vec3, radius: f32, color: [4]u8) !void {
        const along = b.sub(a);
        const dir = along.normalizeOr(.init(0, 1, 0));
        // Any axis not parallel to dir yields a usable perpendicular.
        const seed: Vec3 = if (@abs(dir.y) < 0.9) .init(0, 1, 0) else .init(1, 0, 0);
        const u = dir.cross(seed).normalizeOr(.init(1, 0, 0)).scale(radius);
        const v = dir.cross(u).normalizeOr(.init(0, 0, 1)).scale(radius);
        const half = along.scale(0.5);
        const center = a.add(half);
        // Four side faces; the ends are hidden inside the nodes they join.
        try self.quad(center.add(u), half, v, u.normalizeOr(.init(1, 0, 0)), color);
        try self.quad(center.sub(u), v, half, u.normalizeOr(.init(1, 0, 0)).scale(-1), color);
        try self.quad(center.add(v), u.scale(-1), half, v.normalizeOr(.init(0, 0, 1)), color);
        try self.quad(center.sub(v), half, u.scale(-1), v.normalizeOr(.init(0, 0, 1)).scale(-1), color);
    }

    /// One flat quad: `center ± u ± v`, wound counter-clockwise as seen from
    /// the `normal` side.
    pub fn quad(self: *Builder, center: Vec3, u: Vec3, v: Vec3, normal: Vec3, color: [4]u8) !void {
        const base: u32 = @intCast(self.vertices.items.len);
        const packed_normal = packNormal(normal);
        const packed_color = packColor(color);
        const corners = [4]Vec3{
            center.sub(u).sub(v),
            center.add(u).sub(v),
            center.add(u).add(v),
            center.sub(u).add(v),
        };
        for (corners) |corner| {
            try self.vertices.append(self.allocator, .{
                .pos = .{ corner.x, corner.y, corner.z },
                .normal = packed_normal,
                .color = packed_color,
            });
        }
        try self.indices.appendSlice(self.allocator, &.{
            base, base + 1, base + 2,
            base, base + 2, base + 3,
        });
    }

    /// Freezes the mesh; the returned slices are allocator-owned.
    pub fn finish(self: *Builder) !Mesh {
        return .{
            .vertices = try self.vertices.toOwnedSlice(self.allocator),
            .indices = try self.indices.toOwnedSlice(self.allocator),
        };
    }
};

fn componentOf(v: Vec3, axis: usize) f32 {
    return switch (axis) {
        0 => v.x,
        1 => v.y,
        else => v.z,
    };
}

const testing = std.testing;

test "frozen 20-byte mesh Vertex: pos/normal/color at 0/12/16" {
    try testing.expectEqual(@as(usize, 20), @sizeOf(Vertex));
    try testing.expectEqual(@as(usize, 0), @offsetOf(Vertex, "pos"));
    try testing.expectEqual(@as(usize, 12), @offsetOf(Vertex, "normal"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(Vertex, "color"));
    try testing.expectEqual(@as(usize, 4), @alignOf(Vertex));
}

test "normal and colour packing round-trip the way the shader unpacks them" {
    // unpackSnorm4x8 reads byte 0 as x; -1, 0 and +1 must survive.
    const packed_normal = packNormal(.init(1, -1, 0));
    try testing.expectEqual(@as(u32, 127), packed_normal & 0xff);
    try testing.expectEqual(@as(u32, 0x81), (packed_normal >> 8) & 0xff); // -127
    try testing.expectEqual(@as(u32, 0), (packed_normal >> 16) & 0xff);
    // Out-of-range input clamps instead of wrapping into a wrong direction.
    try testing.expectEqual(@as(u32, 127), packNormal(.init(9, 0, 0)) & 0xff);
    // unpackUnorm4x8 reads byte 0 as r.
    try testing.expectEqual(@as(u32, 0xff20_4010), packColor(.{ 0x10, 0x40, 0x20, 0xff }));
}

test "box emits 24 vertices, 36 in-range indices, and the requested bounds" {
    var builder = Builder.init(testing.allocator);
    defer builder.deinit();
    try builder.box(.init(1, 2, 3), .init(0.5, 0.5, 0.5), .{ 255, 0, 0, 255 });
    const mesh = try builder.finish();
    defer testing.allocator.free(mesh.vertices);
    defer testing.allocator.free(mesh.indices);

    try testing.expectEqual(@as(usize, 24), mesh.vertices.len);
    try testing.expectEqual(@as(usize, 36), mesh.indices.len);
    for (mesh.indices) |index| try testing.expect(index < mesh.vertices.len);
    for (mesh.vertices) |vertex| {
        try testing.expectApproxEqAbs(@as(f32, 1), @abs(vertex.pos[0] - 1) + 0.5, 1e-6);
        try testing.expect(@abs(vertex.pos[1] - 2) <= 0.5 + 1e-6);
        try testing.expect(@abs(vertex.pos[2] - 3) <= 0.5 + 1e-6);
    }
    // Every face normal points away from the centre.
    for (0..6) |face| {
        const v = mesh.vertices[face * 4];
        const n = Vec3.init(
            @as(f32, @floatFromInt(@as(i8, @bitCast(@as(u8, @truncate(v.normal)))))) / 127.0,
            @as(f32, @floatFromInt(@as(i8, @bitCast(@as(u8, @truncate(v.normal >> 8)))))) / 127.0,
            @as(f32, @floatFromInt(@as(i8, @bitCast(@as(u8, @truncate(v.normal >> 16)))))) / 127.0,
        );
        try testing.expectApproxEqAbs(@as(f32, 1), n.length(), 1e-2);
        const outward = Vec3.init(v.pos[0] - 1, v.pos[1] - 2, v.pos[2] - 3);
        try testing.expect(n.dot(outward) > 0);
    }
}

test "beam spans its endpoints and survives a degenerate zero-length edge" {
    var builder = Builder.init(testing.allocator);
    defer builder.deinit();
    try builder.beam(.init(-2, 0, 0), .init(2, 0, 0), 0.1, .{ 0, 255, 0, 255 });
    try builder.beam(.init(1, 1, 1), .init(1, 1, 1), 0.1, .{ 0, 255, 0, 255 }); // coincident nodes
    const mesh = try builder.finish();
    defer testing.allocator.free(mesh.vertices);
    defer testing.allocator.free(mesh.indices);

    try testing.expectEqual(@as(usize, 32), mesh.vertices.len); // 2 beams x 4 quads
    var min_x: f32 = std.math.floatMax(f32);
    var max_x: f32 = -std.math.floatMax(f32);
    for (mesh.vertices[0..16]) |v| {
        min_x = @min(min_x, v.pos[0]);
        max_x = @max(max_x, v.pos[0]);
    }
    try testing.expectApproxEqAbs(@as(f32, -2), min_x, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 2), max_x, 1e-6);
    for (mesh.vertices) |v| for (v.pos) |value| try testing.expect(!std.math.isNan(value));
}

test "outward faces reach the rasterizer clockwise (VK_FRONT_FACE_CLOCKWISE)" {
    // The whole culling convention in one check: build a box, project the
    // face nearest a camera through the real view-projection, and measure the
    // signed area in y-down framebuffer coordinates. Negating m[1][1] for
    // Vulkan flips the handedness, so counter-clockwise-from-outside geometry
    // must come out clockwise on screen.
    var builder = Builder.init(testing.allocator);
    defer builder.deinit();
    try builder.box(.zero, .init(1, 1, 1), .{ 255, 255, 255, 255 });
    const mesh = try builder.finish();
    defer testing.allocator.free(mesh.vertices);
    defer testing.allocator.free(mesh.indices);

    const cam: math.Camera = .{ .distance = 6 }; // on +z, looking at the origin
    const vp = cam.viewProjection(1.0);
    var checked: usize = 0;
    var triangle: usize = 0;
    while (triangle * 3 < mesh.indices.len) : (triangle += 1) {
        const a = mesh.vertices[mesh.indices[triangle * 3]];
        const b = mesh.vertices[mesh.indices[triangle * 3 + 1]];
        const c = mesh.vertices[mesh.indices[triangle * 3 + 2]];
        // Only the +z face is unambiguously facing this camera.
        if (a.pos[2] < 0.99 or b.pos[2] < 0.99 or c.pos[2] < 0.99) continue;
        const pa = math.projectToScreen(vp, .init(a.pos[0], a.pos[1], a.pos[2]), 800, 800).?;
        const pb = math.projectToScreen(vp, .init(b.pos[0], b.pos[1], b.pos[2]), 800, 800).?;
        const pc = math.projectToScreen(vp, .init(c.pos[0], c.pos[1], c.pos[2]), 800, 800).?;
        // Vulkan's own test: 2a = sum(x_i*y_(i+1) - x_(i+1)*y_i) over the
        // triangle in framebuffer coordinates, and a > 0 is COUNTER-clockwise.
        const area2 = (pb[0] - pa[0]) * (pc[1] - pa[1]) - (pc[0] - pa[0]) * (pb[1] - pa[1]);
        try testing.expect(area2 < 0); // negative => clockwise => front-facing
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 2), checked);
}
