//! ui — quad batcher, springs, animation layer (we own the widgets we need).

const std = @import("std");

pub const batcher = @import("batcher.zig");

test {
    _ = batcher;
    std.testing.refAllDecls(batcher);
}
