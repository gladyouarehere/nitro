//! core — main loop, time, frame arena, SPSC rings, math (incl. camera math for future 3D).

const std = @import("std");

pub const harness = @import("harness.zig");
pub const spsc = @import("spsc.zig");
pub const math = @import("math.zig");

test {
    _ = harness;
    _ = spsc;
    _ = math;
    std.testing.refAllDecls(spsc);
    std.testing.refAllDecls(harness);
    std.testing.refAllDecls(math);
}
