//! editor — view model, commands, staging, highlighting, persistence, the
//! editor keymap/input adapter (`keymap.zig`, `input.zig`), and the 3D
//! codebase-graph view.

const std = @import("std");

pub const buffers = @import("buffers.zig");
pub const commands = @import("commands.zig");
pub const extensions = @import("extensions.zig");
pub const state = @import("state.zig");
pub const run = @import("run.zig");
pub const fuzzy = @import("fuzzy.zig");
pub const lsp_completion = @import("lsp_completion.zig");
pub const ghost = @import("ghost.zig");
pub const diff = @import("diff.zig");
pub const graph = @import("graph.zig");
pub const highlight = @import("highlight.zig");
pub const modal = @import("modal.zig");
pub const palette = @import("palette.zig");
pub const tags = @import("tags.zig");
pub const persistence = @import("persistence.zig");
pub const session = @import("session.zig");
pub const picker = @import("picker.zig");
pub const staging = @import("staging.zig");
pub const sexp = @import("sexp.zig");
pub const stream = @import("stream.zig");
pub const streaming = @import("streaming.zig");
pub const notebook = @import("notebook.zig");
pub const notebook_kernel = @import("notebook_kernel.zig");
pub const notebook_session = @import("notebook_session.zig");
pub const notebook_lens = @import("notebook_lens.zig");
pub const notebook_canvas = @import("notebook_canvas.zig");
pub const notebook_view = @import("notebook_view.zig");
pub const notebook_cli = @import("notebook_cli.zig");
pub const notebook_lsp = @import("notebook_lsp.zig");

pub const panes = @import("panes.zig");
pub const ui_preferences = @import("ui_preferences.zig");
pub const file_tree = @import("file_tree.zig");
pub const terminal = @import("terminal.zig");
pub const terminal_runtime_windows = @import("terminal_runtime_windows.zig");
pub const project_context = @import("project_context.zig");
pub const python_env = @import("python_env.zig");
pub const remote_workspace = @import("remote_workspace.zig");
pub const agent_chat = @import("agent_chat.zig");
pub const agent_workspace = @import("agent_workspace.zig");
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
    _ = tags;
    _ = persistence;
    _ = session;
    _ = picker;
    _ = sexp;
    _ = stream;
    _ = streaming;
    _ = notebook;
    _ = notebook_kernel;
    _ = notebook_session;
    _ = notebook_view;
    _ = notebook_canvas;
    _ = notebook_lens;
    _ = notebook_cli;
    _ = notebook_lsp;
    _ = panes;
    _ = ui_preferences;
    _ = file_tree;
    _ = terminal;
    _ = terminal_runtime_windows;
    _ = project_context;
    _ = python_env;
    _ = remote_workspace;
    _ = agent_chat;
    _ = agent_workspace;
}
