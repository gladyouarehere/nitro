//! core/math — 3D vector, matrix and camera math for the depth-tested
//! pipeline (decision #4: camera/projection math lives in core, so it is
//! unit-tested headless and shared by the CPU label projection and the GPU).
//!
//! Conventions, fixed once here and matched by shaders/mesh.vert:
//!   * Matrices are COLUMN-major (`c[column][row]`), which is exactly GLSL's
//!     `mat4` memory order — a `Mat4` can be pushed straight into a push
//!     constant block with no transpose.
//!   * View space is right-handed with +y up; the camera looks down -z.
//!   * Clip space is Vulkan's: y points DOWN, z is in [0, 1].
//!   * Depth is REVERSE-Z with an infinite far plane: the near plane maps to
//!     z=1 and infinity to z=0. Float depth has its exponent bits clustered
//!     near zero, so putting the far distance there is what makes a D32
//!     buffer precise across a wide scene. The pipeline therefore clears
//!     depth to 0 and tests with GREATER.
const std = @import("std");

pub const Vec3 = extern struct {
    x: f32,
    y: f32,
    z: f32,

    pub const zero: Vec3 = .{ .x = 0, .y = 0, .z = 0 };

    pub fn init(x: f32, y: f32, z: f32) Vec3 {
        return .{ .x = x, .y = y, .z = z };
    }

    pub fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }

    pub fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }

    pub fn scale(v: Vec3, s: f32) Vec3 {
        return .{ .x = v.x * s, .y = v.y * s, .z = v.z * s };
    }

    pub fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }

    pub fn cross(a: Vec3, b: Vec3) Vec3 {
        return .{
            .x = a.y * b.z - a.z * b.y,
            .y = a.z * b.x - a.x * b.z,
            .z = a.x * b.y - a.y * b.x,
        };
    }

    pub fn length(v: Vec3) f32 {
        return @sqrt(v.dot(v));
    }

    /// Normalizes, or returns `fallback` when the vector is too short to have
    /// a meaningful direction. Degenerate input is a data question (two graph
    /// nodes at the same position), never a NaN allowed to reach the GPU.
    pub fn normalizeOr(v: Vec3, fallback: Vec3) Vec3 {
        const len = v.length();
        if (!(len > 1e-12)) return fallback;
        return v.scale(1.0 / len);
    }
};

/// Column-major 4x4, laid out exactly like a GLSL `mat4`.
pub const Mat4 = extern struct {
    c: [4][4]f32,

    pub const identity: Mat4 = .{ .c = .{
        .{ 1, 0, 0, 0 },
        .{ 0, 1, 0, 0 },
        .{ 0, 0, 1, 0 },
        .{ 0, 0, 0, 1 },
    } };

    pub const zero: Mat4 = .{ .c = .{
        .{ 0, 0, 0, 0 },
        .{ 0, 0, 0, 0 },
        .{ 0, 0, 0, 0 },
        .{ 0, 0, 0, 0 },
    } };

    /// Row `row`, column `col` — the mathematical element, whatever the
    /// storage order is.
    pub fn at(m: Mat4, row: usize, col: usize) f32 {
        return m.c[col][row];
    }

    /// `a * b`: applies b first, then a.
    pub fn mul(a: Mat4, b: Mat4) Mat4 {
        var out: Mat4 = .zero;
        for (0..4) |col| {
            for (0..4) |row| {
                var sum: f32 = 0;
                for (0..4) |k| sum += a.c[k][row] * b.c[col][k];
                out.c[col][row] = sum;
            }
        }
        return out;
    }

    /// Transforms a point (w = 1) and keeps the clip-space w, which the
    /// caller needs both to divide by and to reject points behind the eye.
    pub fn mulPoint(m: Mat4, p: Vec3) [4]f32 {
        var out: [4]f32 = .{ 0, 0, 0, 0 };
        for (0..4) |row| {
            out[row] = m.c[0][row] * p.x + m.c[1][row] * p.y +
                m.c[2][row] * p.z + m.c[3][row];
        }
        return out;
    }
};

/// Right-handed view matrix: world → camera space, camera at `eye` looking
/// toward `target` with `up` as the reference vertical.
pub fn lookAt(eye: Vec3, target: Vec3, up: Vec3) Mat4 {
    const forward = target.sub(eye).normalizeOr(.init(0, 0, -1));
    const side = forward.cross(up).normalizeOr(.init(1, 0, 0));
    const true_up = side.cross(forward);
    return .{ .c = .{
        .{ side.x, true_up.x, -forward.x, 0 },
        .{ side.y, true_up.y, -forward.y, 0 },
        .{ side.z, true_up.z, -forward.z, 0 },
        .{ -side.dot(eye), -true_up.dot(eye), forward.dot(eye), 1 },
    } };
}

/// Vulkan reverse-Z perspective with an infinite far plane: the near plane
/// maps to z=1, distance to z=0, and y is flipped for Vulkan's y-down clip
/// space. There is no far parameter to tune and nothing to clip against but
/// the near plane.
pub fn perspectiveReverseZ(fov_y_radians: f32, aspect: f32, near: f32) Mat4 {
    const focal = 1.0 / @tan(fov_y_radians * 0.5);
    var m: Mat4 = .zero;
    m.c[0][0] = focal / aspect;
    m.c[1][1] = -focal;
    m.c[2][3] = -1;
    m.c[3][2] = near;
    return m;
}

/// Orbit camera: the demo view and the label projection share one definition
/// of where the eye is, so a label can never drift from its node.
pub const Camera = struct {
    target: Vec3 = .zero,
    distance: f32 = 8,
    /// Radians around +y, measured from +z toward +x.
    yaw: f32 = 0,
    /// Radians above the xz-plane, clamped away from the poles so `up` never
    /// becomes parallel to the view direction.
    pitch: f32 = 0,
    fov_y: f32 = std.math.pi / 4.0,
    near: f32 = 0.05,

    pub const max_pitch: f32 = 1.5533; // ~89 degrees

    pub fn eye(self: Camera) Vec3 {
        const pitch = std.math.clamp(self.pitch, -max_pitch, max_pitch);
        const cos_pitch = @cos(pitch);
        return self.target.add(.{
            .x = self.distance * cos_pitch * @sin(self.yaw),
            .y = self.distance * @sin(pitch),
            .z = self.distance * cos_pitch * @cos(self.yaw),
        });
    }

    pub fn view(self: Camera) Mat4 {
        return lookAt(self.eye(), self.target, .init(0, 1, 0));
    }

    pub fn viewProjection(self: Camera, aspect: f32) Mat4 {
        return perspectiveReverseZ(self.fov_y, aspect, self.near).mul(self.view());
    }
};

/// World point → framebuffer pixels (y-down), or null when the point is at or
/// behind the eye plane. Used to hang 2D text labels on 3D nodes: the label
/// and the node go through the same matrix, so they cannot disagree.
pub fn projectToScreen(vp: Mat4, point: Vec3, width: f32, height: f32) ?[2]f32 {
    const clip = vp.mulPoint(point);
    if (!(clip[3] > 1e-6)) return null;
    const inv_w = 1.0 / clip[3];
    return .{
        (clip[0] * inv_w * 0.5 + 0.5) * width,
        (clip[1] * inv_w * 0.5 + 0.5) * height,
    };
}

const testing = std.testing;

test "Mat4 identity and multiplication order" {
    const m = Mat4.identity;
    try testing.expectEqual(@as(f32, 1), m.at(2, 2));
    try testing.expectEqual(@as(f32, 0), m.at(2, 3));

    var translate: Mat4 = .identity;
    translate.c[3] = .{ 3, 0, 0, 1 };
    var scale2: Mat4 = .identity;
    scale2.c[0][0] = 2;
    // translate * scale applies the scale first: (1,0,0) -> (2,0,0) -> (5,0,0).
    const combined = translate.mul(scale2);
    const p = combined.mulPoint(.init(1, 0, 0));
    try testing.expectApproxEqAbs(@as(f32, 5), p[0], 1e-6);
    // The other order scales the translation: (1,0,0) -> (4,0,0) -> (8,0,0).
    const other = scale2.mul(translate);
    try testing.expectApproxEqAbs(@as(f32, 8), other.mulPoint(.init(1, 0, 0))[0], 1e-6);
}

test "Mat4 memory order is column-major, matching GLSL mat4" {
    var m: Mat4 = .identity;
    m.c[3] = .{ 7, 8, 9, 1 }; // translation column
    const words: *const [16]f32 = @ptrCast(&m);
    // A GLSL mat4's translation occupies floats 12..15.
    try testing.expectEqual(@as(f32, 7), words[12]);
    try testing.expectEqual(@as(f32, 8), words[13]);
    try testing.expectEqual(@as(f32, 9), words[14]);
    try testing.expectEqual(@as(usize, 64), @sizeOf(Mat4));
}

test "lookAt puts the eye at the origin looking down -z" {
    const eye: Vec3 = .init(0, 0, 5);
    const v = lookAt(eye, .zero, .init(0, 1, 0));
    const at_eye = v.mulPoint(eye);
    try testing.expectApproxEqAbs(@as(f32, 0), at_eye[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), at_eye[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), at_eye[2], 1e-6);
    // The target is 5 units in front, i.e. at z = -5 in view space.
    const at_target = v.mulPoint(.zero);
    try testing.expectApproxEqAbs(@as(f32, -5), at_target[2], 1e-6);
    // A degenerate up vector must not produce NaN.
    const degenerate = lookAt(.init(0, 5, 0), .zero, .init(0, 1, 0));
    for (degenerate.c) |col| for (col) |value| try testing.expect(!std.math.isNan(value));
}

test "reverse-Z projection maps near to 1 and distance toward 0, monotonically" {
    const near: f32 = 0.1;
    const p = perspectiveReverseZ(std.math.pi / 4.0, 16.0 / 9.0, near);

    const on_near = p.mulPoint(.init(0, 0, -near));
    try testing.expectApproxEqAbs(@as(f32, 1), on_near[2] / on_near[3], 1e-6);

    var previous: f32 = 1.0;
    for ([_]f32{ 1, 10, 100, 10_000 }) |depth| {
        const clip = p.mulPoint(.init(0, 0, -depth));
        const ndc_z = clip[2] / clip[3];
        try testing.expect(ndc_z < previous); // strictly nearer to 0 with distance
        try testing.expect(ndc_z > 0);
        previous = ndc_z;
    }
    // Vulkan clip space is y-down: a point above the eye lands at negative y.
    const above = p.mulPoint(.init(0, 1, -1));
    try testing.expect(above[1] < 0);
}

test "camera eye orbits the target and clamps pitch away from the pole" {
    var cam: Camera = .{ .target = .init(1, 2, 3), .distance = 4 };
    try testing.expectApproxEqAbs(@as(f32, 4), cam.eye().sub(cam.target).length(), 1e-5);
    cam.yaw = std.math.pi / 2.0;
    const side_eye = cam.eye();
    try testing.expectApproxEqAbs(@as(f32, 5), side_eye.x, 1e-5); // target.x + distance
    cam.pitch = 100; // absurd input, e.g. an unclamped drag
    const polar = cam.eye().sub(cam.target);
    try testing.expectApproxEqAbs(@as(f32, 4), polar.length(), 1e-5);
    try testing.expect(polar.y < 4); // never exactly on the pole
    for ([_]f32{ polar.x, polar.y, polar.z }) |value| try testing.expect(!std.math.isNan(value));
}

test "projectToScreen agrees with the camera and rejects points behind the eye" {
    const cam: Camera = .{ .distance = 5 };
    const vp = cam.viewProjection(2.0);
    const center = projectToScreen(vp, .zero, 800, 600).?;
    try testing.expectApproxEqAbs(@as(f32, 400), center[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 300), center[1], 1e-3);
    // +y is up in the world, so its label sits ABOVE centre in y-down pixels.
    const above = projectToScreen(vp, .init(0, 1, 0), 800, 600).?;
    try testing.expect(above[1] < center[1]);
    // Behind the eye (the camera sits at z=+5 looking at the origin).
    try testing.expectEqual(@as(?[2]f32, null), projectToScreen(vp, .init(0, 0, 6), 800, 600));
}
