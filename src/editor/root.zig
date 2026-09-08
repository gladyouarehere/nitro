//! editor — view model, commands, staging, highlighting, persistence, and
//! the 3D codebase-graph view.

const std = @import("std");

pub const buffers = @import("buffers.zig");
pub const commands = @import("commands.zig");
pub const extensions = @import("extensions.zig");
pub const state = @import("state.zig");
pub const run = @import("run.zig");
pub const fuzzy = @import("fuzzy.zig");
pub const ghost = @import("ghost.zig");
pub const diff = @import("diff.zig");
pub const graph = @import("graph.zig");
pub const highlight = @import("highlight.zig");
pub const modal = @import("modal.zig");
pub const palette = @import("palette.zig");
pub const persistence = @import("persistence.zig");
pub const picker = @import("picker.zig");
pub const staging = @import("staging.zig");
pub const stream = @import("stream.zig");
pub const streaming = @import("streaming.zig");

test {
    _ = buffers;
    _ = commands;
    _ = extensions;
    _ = state;
    _ = run;
    _ = fuzzy;
    _ = ghost;
    _ = diff;
    _ = graph;
    _ = highlight;
    _ = modal;
    _ = palette;
    _ = persistence;
    _ = picker;
    _ = stream;
    _ = streaming;
}
