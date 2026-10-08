//! editor/palette — the named-command table behind M-x.
//!
//! Every command a user can reach by name lives here, in one list, with the
//! key binding that also reaches it. This file owns both the command data and
//! the Action→InputEvent seam so M-x, Lua commands, and keybindings cannot grow
//! separate dispatch lists. The table stays testable (unique names, every
//! action reachable) and modal `:command` can reuse it verbatim.
const std = @import("std");
const InputEvent = @import("../core/harness.zig").InputEvent;

/// What executing a command does. The runner owns the implementations.
pub const Action = enum {
    save,
    format_buffer,
    quit,
    open_file,
    open_buffers,
    buffer_close,
    font_increase,
    font_decrease,
    font_reset,
    undo,
    redo,
    goto_definition,
    find_references,
    lsp_status,
    lsp_restart,
    lsp_mode,
    tags_mode,
    tags_generate,
    tags_reload,
    tags_status,
    tags_find,
    completion_request,
    ai_edit,
    agent_inline_request,
    chat_request,
    file_tree_toggle,
    terminal_toggle,
    terminal_new_tab,
    scheme_eval_form,
    scheme_eval_buffer,
    scheme_expand_form,
    scheme_describe,
    scheme_repl,
    clojure_eval_form,
    clojure_eval_buffer,
    clojure_expand_form,
    clojure_describe,
    clojure_repl,
    notebook_run_cell,
    notebook_run_advance,
    notebook_run_all,
    notebook_run_through,
    notebook_pin_baseline,
    notebook_clear_baseline,
    notebook_inspect_data,
    notebook_restore_baseline,
    notebook_interrupt,
    notebook_restart,
    notebook_clear_outputs,
    notebook_export_python,
    notebook_export_ipynb,
    notebook_next_cell,
    notebook_previous_cell,
    notebook_insert_code,
    notebook_insert_markdown,
    pane_fullscreen,
    pane_split_vertical,
    pane_split_horizontal,
    pane_close,
    pane_focus_left,
    pane_focus_down,
    pane_focus_up,
    pane_focus_right,
    pane_swap_left,
    pane_swap_down,
    pane_swap_up,
    pane_swap_right,
    toggle_modal,
    tree_create_file,
    tree_create_directory,
    workspace_picker,
    run_shell_command,
    run_last_shell_command,
};

pub const Command = struct {
    /// Typed and matched in the palette.
    name: []const u8,
    action: Action,
    /// The key that does the same thing, shown right-aligned.
    binding: []const u8 = "",
};

/// The table. Names are lowercase words separated by spaces: they are matched
pub const commands = [_]Command{
    .{ .name = "save file", .action = .save, .binding = "Ctrl+S" },
    .{ .name = "format buffer", .action = .format_buffer },
    .{ .name = "open file", .action = .open_file, .binding = "Meta+Q" },
    .{ .name = "open buffers", .action = .open_buffers, .binding = "Meta+W" },
    .{ .name = "close buffer", .action = .buffer_close, .binding = "Meta+Shift+K" },
    .{ .name = "quit", .action = .quit, .binding = "" },
    .{ .name = "increase font size", .action = .font_increase, .binding = "Ctrl+=" },
    .{ .name = "decrease font size", .action = .font_decrease, .binding = "Ctrl+-" },
    .{ .name = "reset font size", .action = .font_reset, .binding = "Ctrl+0" },
    .{ .name = "undo", .action = .undo, .binding = "Ctrl+Z" },
    .{ .name = "redo", .action = .redo, .binding = "Ctrl+Shift+Z" },
    .{ .name = "request completion", .action = .completion_request, .binding = "Ctrl+Space" },
    .{ .name = "lsp goto definition", .action = .goto_definition, .binding = "F12" },
    .{ .name = "lsp find references", .action = .find_references, .binding = "Shift+F12" },
    .{ .name = "lsp status", .action = .lsp_status },
    .{ .name = "lsp restart", .action = .lsp_restart },
    .{ .name = "lsp mode", .action = .lsp_mode },
    .{ .name = "tags mode", .action = .tags_mode },
    .{ .name = "tags generate", .action = .tags_generate },
    .{ .name = "tags reload", .action = .tags_reload },
    .{ .name = "tags status", .action = .tags_status },
    .{ .name = "tags find", .action = .tags_find },
    .{ .name = "ai edit line", .action = .ai_edit, .binding = "Ctrl+E" },
    .{ .name = "inline ai request", .action = .agent_inline_request, .binding = "Ctrl+K" },
    .{ .name = "open chat", .action = .chat_request, .binding = "Ctrl+L" },
    .{ .name = "toggle file tree", .action = .file_tree_toggle, .binding = "Meta+E" },
    .{ .name = "toggle terminal", .action = .terminal_toggle, .binding = "Meta+M" },
    .{ .name = "new terminal tab", .action = .terminal_new_tab, .binding = "Ctrl+T" },
    .{ .name = "clojure eval form", .action = .clojure_eval_form },
    .{ .name = "clojure eval buffer", .action = .clojure_eval_buffer, .binding = "Meta+B" },
    .{ .name = "clojure expand form", .action = .clojure_expand_form, .binding = "Ctrl+." },
    .{ .name = "clojure describe symbol", .action = .clojure_describe, .binding = "Meta+D" },
    .{ .name = "clojure repl", .action = .clojure_repl, .binding = "Meta+R" },
    .{ .name = "scheme eval form", .action = .scheme_eval_form },
    .{ .name = "scheme eval buffer", .action = .scheme_eval_buffer, .binding = "Meta+B" },
    .{ .name = "scheme expand form", .action = .scheme_expand_form, .binding = "Ctrl+." },
    .{ .name = "scheme describe symbol", .action = .scheme_describe, .binding = "Meta+D" },
    .{ .name = "scheme repl", .action = .scheme_repl, .binding = "Meta+R" },
    .{ .name = "notebook run cell", .action = .notebook_run_cell, .binding = "Ctrl+Enter" },
    .{ .name = "notebook run cell and advance", .action = .notebook_run_advance, .binding = "Shift+Enter" },
    .{ .name = "notebook run all", .action = .notebook_run_all },
    .{ .name = "notebook run through cell", .action = .notebook_run_through },
    .{ .name = "notebook pin baseline", .action = .notebook_pin_baseline },
    .{ .name = "notebook clear baseline", .action = .notebook_clear_baseline },
    .{ .name = "notebook inspect data", .action = .notebook_inspect_data },
    .{ .name = "notebook restore baseline source", .action = .notebook_restore_baseline },
    .{ .name = "notebook interrupt", .action = .notebook_interrupt },
    .{ .name = "notebook restart kernel", .action = .notebook_restart },
    .{ .name = "notebook clear outputs", .action = .notebook_clear_outputs },
    .{ .name = "notebook export python", .action = .notebook_export_python },
    .{ .name = "notebook export ipynb", .action = .notebook_export_ipynb },
    .{ .name = "notebook next cell", .action = .notebook_next_cell },
    .{ .name = "notebook previous cell", .action = .notebook_previous_cell },
    .{ .name = "notebook insert code cell", .action = .notebook_insert_code },
    .{ .name = "notebook insert markdown cell", .action = .notebook_insert_markdown },
    .{ .name = "toggle pane fullscreen", .action = .pane_fullscreen, .binding = "Meta+F" },
    .{ .name = "split pane vertically", .action = .pane_split_vertical, .binding = "Meta+\\" },
    .{ .name = "split pane horizontally", .action = .pane_split_horizontal, .binding = "Meta+-" },
    .{ .name = "close pane", .action = .pane_close, .binding = "" },
    .{ .name = "focus pane left", .action = .pane_focus_left, .binding = "Meta+H" },
    .{ .name = "focus pane down", .action = .pane_focus_down, .binding = "Meta+J" },
    .{ .name = "focus pane up", .action = .pane_focus_up, .binding = "Meta+K" },
    .{ .name = "focus pane right", .action = .pane_focus_right, .binding = "Meta+L" },
    .{ .name = "swap pane left", .action = .pane_swap_left, .binding = "Meta+Shift+H" },
    .{ .name = "swap pane down", .action = .pane_swap_down, .binding = "Meta+Shift+J" },
    // Meta+Shift+K now kills the current buffer; this stays reachable here.
    .{ .name = "swap pane up", .action = .pane_swap_up, .binding = "" },
    .{ .name = "create file", .action = .tree_create_file, .binding = "" },
    .{ .name = "create directory", .action = .tree_create_directory, .binding = "" },
    .{ .name = "swap pane right", .action = .pane_swap_right, .binding = "Meta+Shift+L" },
    .{ .name = "toggle modal editing", .action = .toggle_modal, .binding = "" },
    .{ .name = "toggle vim mode", .action = .toggle_modal, .binding = "" },
    .{ .name = "switch workspace", .action = .workspace_picker, .binding = "Meta+1…9" },
    .{ .name = "run-shell-cmd", .action = .run_shell_command, .binding = "Meta+Shift+U" },
    .{ .name = "run-last-shell-cmd", .action = .run_last_shell_command, .binding = "Meta+U" },
};

/// The one execution path for named built-ins. M-x, `editor.bind`, and
/// `editor.run` all resolve through this function so their command surfaces
/// cannot drift apart.
pub fn inputEvent(action: Action) InputEvent {
    return switch (action) {
        .save => .save,
        .format_buffer => .format_buffer,
        .quit => .quit,
        .open_file => .picker_files,
        .open_buffers => .picker_buffers,
        .buffer_close => .buffer_close,
        .font_increase => .font_increase,
        .font_decrease => .font_decrease,
        .font_reset => .font_reset,
        .undo => .undo,
        .redo => .redo,
        .goto_definition => .goto_definition,
        .find_references => .find_references,
        .lsp_status => .lsp_status,
        .lsp_restart => .lsp_restart,
        .lsp_mode => .lsp_mode,
        .tags_mode => .tags_mode,
        .tags_generate => .tags_generate,
        .tags_reload => .tags_reload,
        .tags_status => .tags_status,
        .tags_find => .tags_find,
        .completion_request => .completion_request,
        .ai_edit => .edit_request,
        .agent_inline_request => .agent_inline_request,
        .chat_request => .chat_request,
        .file_tree_toggle => .file_tree_toggle,
        .terminal_toggle => .terminal_toggle,
        .terminal_new_tab => .terminal_new_tab,
        .scheme_eval_form, .clojure_eval_form => .scheme_eval_form,
        .scheme_eval_buffer, .clojure_eval_buffer => .scheme_eval_buffer,
        .scheme_expand_form, .clojure_expand_form => .scheme_expand_form,
        .scheme_describe, .clojure_describe => .scheme_describe,
        .scheme_repl, .clojure_repl => .scheme_repl,
        .notebook_run_cell => .notebook_run_cell,
        .notebook_run_advance => .notebook_run_advance,
        .notebook_run_all => .notebook_run_all,
        .notebook_run_through => .notebook_run_through,
        .notebook_pin_baseline => .notebook_pin_baseline,
        .notebook_clear_baseline => .notebook_clear_baseline,
        .notebook_inspect_data => .notebook_inspect_data,
        .notebook_restore_baseline => .notebook_restore_baseline,
        .notebook_interrupt => .notebook_interrupt,
        .notebook_restart => .notebook_restart,
        .notebook_clear_outputs => .notebook_clear_outputs,
        .notebook_export_python => .notebook_export_python,
        .notebook_export_ipynb => .notebook_export_ipynb,
        .notebook_next_cell => .notebook_next_cell,
        .notebook_previous_cell => .notebook_previous_cell,
        .notebook_insert_code => .notebook_insert_code,
        .notebook_insert_markdown => .notebook_insert_markdown,
        .pane_fullscreen => .pane_fullscreen,
        .pane_split_vertical => .pane_split_vertical,
        .pane_split_horizontal => .pane_split_horizontal,
        .pane_close => .pane_close,
        .pane_focus_left => .pane_focus_left,
        .pane_focus_down => .pane_focus_down,
        .pane_focus_up => .pane_focus_up,
        .pane_focus_right => .pane_focus_right,
        .pane_swap_left => .pane_swap_left,
        .pane_swap_down => .pane_swap_down,
        .pane_swap_up => .pane_swap_up,
        .pane_swap_right => .pane_swap_right,
        .toggle_modal => .toggle_modal,
        .tree_create_file => .tree_create_file,
        .tree_create_directory => .tree_create_directory,
        .workspace_picker => .workspace_picker,
        .run_shell_command => .run_shell_command,
        .run_last_shell_command => .run_last_shell_command,
    };
}

/// Exact lookup, for a `:command` line or a scripted invocation.
pub fn find(name: []const u8) ?Command {
    for (commands) |command| {
        if (std.mem.eql(u8, command.name, name)) return command;
    }
    return null;
}

const testing = std.testing;

test "command names are unique and non-empty" {
    for (commands, 0..) |command, i| {
        try testing.expect(command.name.len > 0);
        for (commands[i + 1 ..]) |other| {
            try testing.expect(!std.mem.eql(u8, command.name, other.name));
        }
    }
}

test "every action is reachable by name" {
    inline for (@typeInfo(Action).@"enum".fields) |field| {
        const action: Action = @enumFromInt(field.value);
        var found = false;
        for (commands) |command| {
            if (command.action == action) found = true;
        }
        if (!found) {
            std.debug.print("action '{s}' has no command\n", .{field.name});
            return error.UnreachableAction;
        }
    }
}

test "find is exact; fuzzy matching is the picker's job" {
    try testing.expectEqual(Action.save, find("save file").?.action);
    try testing.expectEqual(Action.toggle_modal, find("toggle vim mode").?.action);
    try testing.expectEqual(@as(?Command, null), find("save"));
    try testing.expectEqual(@as(?Command, null), find(""));
}

test "every named command has an input event" {
    for (commands) |command| {
        _ = inputEvent(command.action);
    }
}
