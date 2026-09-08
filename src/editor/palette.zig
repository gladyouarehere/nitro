//! editor/palette — the named-command table behind M-x.
//!
//! Every command a user can reach by name lives here, in one list, with the
//! key binding that also reaches it. The runner maps `Action` to behaviour;
//! this file is deliberately pure data so the table can be tested (unique
//! names, every action reachable) and so a future `:command` line in modal
//! editing can reuse it verbatim instead of growing a second list.
const std = @import("std");

/// What executing a command does. The runner owns the implementations.
pub const Action = enum {
    save,
    quit,
    open_file,
    open_buffers,
    font_increase,
    font_decrease,
    font_reset,
    undo,
    redo,
    completion_request,
    ai_edit,
    toggle_modal,
};

pub const Command = struct {
    /// Typed and matched in the palette.
    name: []const u8,
    action: Action,
    /// The key that does the same thing, shown right-aligned.
    binding: []const u8 = "",
};

/// The table. Names are lowercase words separated by spaces: they are matched
/// fuzzily, so "sav" and "wf" both reach "write file".
pub const commands = [_]Command{
    .{ .name = "save file", .action = .save, .binding = "Ctrl+S" },
    .{ .name = "open file", .action = .open_file, .binding = "Ctrl+P" },
    .{ .name = "open buffers", .action = .open_buffers, .binding = "Ctrl+Shift+B" },
    .{ .name = "quit", .action = .quit, .binding = "" },
    .{ .name = "increase font size", .action = .font_increase, .binding = "Ctrl+=" },
    .{ .name = "decrease font size", .action = .font_decrease, .binding = "Ctrl+-" },
    .{ .name = "reset font size", .action = .font_reset, .binding = "Ctrl+0" },
    .{ .name = "undo", .action = .undo, .binding = "Ctrl+Z" },
    .{ .name = "redo", .action = .redo, .binding = "Ctrl+Shift+Z" },
    .{ .name = "request completion", .action = .completion_request, .binding = "Ctrl+Space" },
    .{ .name = "ai edit line", .action = .ai_edit, .binding = "Ctrl+E" },
    .{ .name = "toggle modal editing", .action = .toggle_modal, .binding = "" },
};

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
    try testing.expectEqual(@as(?Command, null), find("save"));
    try testing.expectEqual(@as(?Command, null), find(""));
}
