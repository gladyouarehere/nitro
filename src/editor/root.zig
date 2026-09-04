//! editor — view model, input map, commands, staging layer for AI edits.

const std = @import("std");

pub const commands = @import("commands.zig");
pub const state = @import("state.zig");
pub const run = @import("run.zig");

test {
    _ = commands;
    _ = state;
    _ = run;
}
