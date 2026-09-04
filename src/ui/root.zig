//! ui — quad batcher, springs, animation layer (we own the widgets we need).

const std = @import("std");

pub const batcher = @import("batcher.zig");
pub const spring = @import("spring.zig");

test {
    _ = batcher;
    _ = spring;
    std.testing.refAllDecls(batcher);
    std.testing.refAllDecls(spring);
}
