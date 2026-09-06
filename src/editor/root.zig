//! editor — view model, commands, staging, highlighting, persistence, and
//! the 3D codebase-graph view.

const std = @import("std");

pub const commands = @import("commands.zig");
pub const state = @import("state.zig");
pub const run = @import("run.zig");
pub const ghost = @import("ghost.zig");
pub const diff = @import("diff.zig");
pub const graph = @import("graph.zig");
pub const highlight = @import("highlight.zig");
pub const persistence = @import("persistence.zig");
pub const staging = @import("staging.zig");
pub const stream = @import("stream.zig");
pub const streaming = @import("streaming.zig");

test {
    _ = commands;
    _ = state;
    _ = run;
    _ = ghost;
    _ = diff;
    _ = graph;
    _ = highlight;
    _ = persistence;
    _ = stream;
    _ = streaming;
}
