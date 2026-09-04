//! platform — thin SDL3 shell: window, input, text-events/IME (drives the
//! headless core; decision #14 keeps this out of core).

const std = @import("std");

pub const sdl = @import("sdl.zig");

test {
    _ = sdl;
    std.testing.refAllDecls(sdl);
}
