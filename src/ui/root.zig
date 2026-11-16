//! ui — quad batcher, 3D mesh builder, springs, animation layer (we own the
//! widgets we need).

const std = @import("std");

pub const anim = @import("anim.zig");
pub const batcher = @import("batcher.zig");
pub const mesh = @import("mesh.zig");
pub const spring = @import("spring.zig");
pub const split = @import("split.zig");

test {
    _ = anim;
    _ = batcher;
    _ = mesh;
    _ = spring;
    _ = split;
    std.testing.refAllDecls(anim);
    std.testing.refAllDecls(batcher);
    std.testing.refAllDecls(mesh);
    std.testing.refAllDecls(spring);
    std.testing.refAllDecls(split);
}
