//! editor — view model, commands, staging, highlighting, and persistence.

const std = @import("std");

pub const commands = @import("commands.zig");
pub const state = @import("state.zig");
pub const run = @import("run.zig");
pub const ghost = @import("ghost.zig");
pub const highlight = @import("highlight.zig");
pub const persistence = @import("persistence.zig");
pub const staging = @import("staging.zig");
pub const stream = @import("stream.zig");

test {
    _ = commands;
    _ = state;
    _ = run;
    _ = ghost;
    _ = highlight;
    _ = persistence;
    _ = staging;
    _ = stream;
}
