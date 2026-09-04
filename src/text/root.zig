//! text — glyph atlas (stb_truetype), shaping, layout; MSDF/Slug later.

const std = @import("std");

pub const atlas = @import("atlas.zig");
pub const shape = @import("shape.zig");

test {
    _ = atlas;
    _ = shape;
    std.testing.refAllDecls(atlas);
    std.testing.refAllDecls(shape);
}
