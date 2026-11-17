//! reverse — reverse-engineering prototype: project menu, symbol browser,
//! assembly pane, jump history, and a live JSON-lines control socket.
const std = @import("std");

pub const model = @import("model.zig");
pub const callgraph = @import("callgraph.zig");
pub const dataflow = @import("dataflow.zig");
pub const analysis = @import("analysis.zig");
pub const projects = @import("projects.zig");
pub const preferences = @import("preferences.zig");
pub const control = @import("control.zig");
pub const ui = @import("ui.zig");
pub const cli = @import("cli.zig");
pub const fixture_tests = @import("fixture_tests.zig");

test {
    _ = callgraph;
    _ = dataflow;
    _ = @import("callview.zig");
    _ = @import("mirror.zig");
    _ = model;
    _ = analysis;
    _ = projects;
    _ = preferences;
    _ = control;
    _ = ui;
    _ = cli;
    _ = fixture_tests;
}
