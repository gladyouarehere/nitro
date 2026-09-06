//! text — text stack (Phase 5).
//!
//! Exposes outline font parsing & analytic curves (Slug) and layout shaping.

pub const outline = @import("outline.zig");
pub const shape = @import("shape.zig");

test {
    const std = @import("std");
    _ = outline;
    _ = shape;
    std.testing.refAllDecls(outline);
    std.testing.refAllDecls(shape);
}
