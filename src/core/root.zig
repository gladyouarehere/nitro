//! core — headless harness (input queue → editor core → display list), SPSC
//! rings, and math (incl. camera math for the 3D pass).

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
