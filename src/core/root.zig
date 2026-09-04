//! core — main loop, time, frame arena, SPSC rings, math (incl. camera math for future 3D).

const std = @import("std");

pub const harness = @import("harness.zig");

test {
    _ = harness;
    std.testing.refAllDecls(harness);
}
