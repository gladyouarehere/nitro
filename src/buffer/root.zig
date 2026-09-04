//! buffer — persistent sum-tree rope, snapshots, marks/anchors.

const std = @import("std");

pub const rope = @import("rope.zig");

test {
    _ = rope;
    std.testing.refAllDecls(rope);
}
