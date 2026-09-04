//! ui — quad batcher, springs, animation layer (we own the widgets we need).

const std = @import("std");

pub const anim = @import("anim.zig");
pub const batcher = @import("batcher.zig");
pub const spring = @import("spring.zig");

test {
    _ = anim;
    _ = batcher;
    _ = spring;
    std.testing.refAllDecls(anim);
    std.testing.refAllDecls(batcher);
    std.testing.refAllDecls(spring);
}
