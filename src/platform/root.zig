//! platform — generic SDL3 window: input events, IME, clipboard, pointer
//! capture and display sizes. No editor types; `src/framework/` and
//! `src/editor/input.zig` build on it.

const std = @import("std");

pub const sdl = @import("sdl.zig");

test {
    _ = sdl;
    std.testing.refAllDecls(sdl);
}
