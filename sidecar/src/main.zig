//! nitro sidecar — AI daemon: HTTPS/SSE providers, JSON-lines over stdio (Phase 4).
//! Phase 0: identity probe only.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    _ = init;
    std.debug.print("nitro-sidecar 0.0.0 (zig 0.16.0)\n", .{});
}
