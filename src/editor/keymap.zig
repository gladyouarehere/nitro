//! editor/keymap — editor input mapping: SDL keys and script tokens to
//! `harness.InputEvent`s, plus user binding resolution.
//!
//! Kept out of `platform/sdl.zig` so the platform window stays a generic,
//! reusable SDL shell: other programs consume `platform.Window` and its
//! generic `Event`s, while the editor owns this table.

const std = @import("std");
const harness = @import("../core/harness.zig");
const c = @import("../platform/sdl.zig").c;

/// Pure key mapping for SDL_EVENT_KEY_DOWN: keycode + modifiers + repeat
/// state (plus the composition length, since an active IME consumes Return)
/// -> the editor input event to queue, or null when the key is unmapped,
/// repeats where repeats are ignored, or swallowed by the IME.
pub fn mapKey(key: c.SDL_Keycode, mod: c.SDL_Keymod, repeat: bool, composition_len: usize) ?harness.InputEvent {
    const ctrl = (mod & c.SDL_KMOD_CTRL) != 0;
    const shift = (mod & c.SDL_KMOD_SHIFT) != 0;
    const alt = (mod & c.SDL_KMOD_ALT) != 0;
    switch (key) {
        // Typematic keys: repeats drive deletion and caret movement. Review
        // controls are non-repeating and inactive during IME composition.
        c.SDLK_BACKSPACE => {
            if (ctrl and alt) return if (!repeat and composition_len == 0) .cursor_remove else null;
            if (alt) return if (!repeat and composition_len == 0) .hunk_reject else null;
            if (ctrl) {
                // Ctrl+Backspace is the terminal/readline backward-word
                // erase, the same control byte produced by Ctrl+W.
                return if (!repeat and composition_len == 0) .{ .terminal_control = 23 } else null;
            }
            return .backspace;
        },
        c.SDLK_DELETE => return .delete_forward,
        c.SDLK_LEFT => return if (shift) .cursor_left_select else .cursor_left,
        c.SDLK_RIGHT => return if (shift) .cursor_right_select else .cursor_right,
        c.SDLK_UP => {
            if (ctrl and alt) return if (!repeat and composition_len == 0) .cursor_add_up else null;
            if (alt) return if (!repeat and composition_len == 0) .hunk_previous else null;
            return if (shift) .cursor_up_select else .cursor_up;
        },
        c.SDLK_DOWN => {
            if (ctrl and alt) return if (!repeat and composition_len == 0) .cursor_add_down else null;
            if (alt) return if (!repeat and composition_len == 0) .hunk_next else null;
            return if (shift) .cursor_down_select else .cursor_down;
        },
        c.SDLK_F12 => return if (!repeat and composition_len == 0)
            (if (shift) .find_references else .goto_definition)
        else
            null,
        c.SDLK_HOME => return if (!repeat) (if (shift) .cursor_home_select else .cursor_home) else null,
        c.SDLK_END => return if (!repeat) (if (shift) .cursor_end_select else .cursor_end) else null,
        c.SDLK_SPACE => {
            if (!ctrl or repeat or composition_len > 0) return null;
            return .completion_request;
        },
        c.SDLK_TAB => {
            if (repeat or composition_len > 0) return null;
            return .completion_accept;
        },
        c.SDLK_ESCAPE => {
            if (repeat or composition_len > 0) return null;
            return .completion_dismiss;
        },
        c.SDLK_RETURN, c.SDLK_KP_ENTER => {
            if (repeat or composition_len > 0) return null;
            if (alt) return .hunk_accept;
            if (ctrl) return .notebook_run_cell;
            if (shift) return .notebook_run_advance;
            return .newline;
        },
        c.SDLK_E => {
            if (alt and !ctrl) {
                // M-e toggles the project file tree; Shift+Alt+E switches to
                // the editor program in the mode host. Scheme evaluation
                // remains available through the command palette.
                if (repeat or composition_len > 0) return null;
                return if (shift) .program_editor else .file_tree_toggle;
            }
            // Ctrl+E: request a streamed AI edit of the cursor's line.
            // Distinct from the ghost controls (Ctrl+Space/Tab/Escape) and
            // from undo/redo; ignored inside an active IME composition.
            if (!ctrl or repeat or composition_len > 0) return null;
            return .edit_request;
        },
        c.SDLK_K => {
            if (alt and !ctrl) {
                if (repeat or composition_len > 0) return null;
                // Meta+Shift+K kills the current buffer; unsaved work raises
                // the Save Changes ? prompt. Meta+K moves pane focus.
                return if (shift) .buffer_close else .pane_focus_up;
            }
            // Ctrl+K: request an inline AI edit. Unlike text input, this is
            // a non-repeating controller event and is swallowed by IME.
            if (!ctrl or shift or repeat or composition_len > 0) return null;
            return .agent_inline_request;
        },
        c.SDLK_L => {
            if (alt and !ctrl) {
                if (repeat or composition_len > 0) return null;
                return if (shift) .pane_swap_right else .pane_focus_right;
            }
            // Ctrl+L: open the conversational chat surface.
            if (!ctrl or shift or repeat or composition_len > 0) return null;
            return .chat_request;
        },
        c.SDLK_LEFTBRACKET => {
            // M-[ jumps to the previous occurrence of the word under the
            // cursor. While an AI timeline is visible the runner scrubs it
            // with the same chord. Brackets remain ordinary text input
            // without this exact chord.
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .word_previous;
        },
        c.SDLK_RIGHTBRACKET => {
            // M-] jumps to the next occurrence of the word under the cursor.
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .word_next;
        },
        c.SDLK_C => {
            if (ctrl and !alt and !repeat and composition_len == 0)
                return if (shift) .clipboard_copy else .{ .terminal_control = 3 };
            // M-c: project-wide text search in the picker window.
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .search_open;
        },
        c.SDLK_S => {
            // M-s: picker over the open document's LSP symbols.
            if (alt and !ctrl) return if (!shift and !repeat and composition_len == 0) .lsp_symbols else null;
            // Ctrl+S: explicit save of a file-backed session. Non-repeating
            // and swallowed by an active IME composition, like Ctrl+E.
            if (!ctrl or repeat or composition_len > 0) return null;
            return .save;
        },
        c.SDLK_V => {
            if (!ctrl or repeat or composition_len > 0) return null;
            if (alt) return if (!shift) .modal_visual_block else null;
            return .clipboard_paste;
        },
        c.SDLK_T => {
            // Ctrl+T: create and select a new terminal tab.
            if (!ctrl or shift or repeat or composition_len > 0) return null;
            return .terminal_new_tab;
        },
        // Ctrl+= and Ctrl+- resize the view. Both the main row and the
        // keypad are accepted, and SDLK_PLUS is what a US layout reports for
        // Ctrl+Shift+=, which is what most people actually press.
        c.SDLK_EQUALS, c.SDLK_PLUS, c.SDLK_KP_PLUS => {
            if (!ctrl or composition_len > 0) return null;
            return if (shift) .font_increase_all else .font_increase;
        },
        c.SDLK_MINUS, c.SDLK_KP_MINUS => {
            if (alt and !ctrl) {
                // M--: split the active pane horizontally. This chord is
                // intentionally distinct from Ctrl+- font scaling.
                if (shift or repeat or composition_len > 0) return null;
                return .pane_split_horizontal;
            }
            if (!ctrl or composition_len > 0) return null;
            return if (shift) .font_decrease_all else .font_decrease;
        },
        c.SDLK_0, c.SDLK_KP_0 => {
            if (!ctrl or repeat or composition_len > 0) return null;
            return if (shift) .font_reset_all else .font_reset;
        },
        c.SDLK_M => {
            // M-m toggles terminal visibility.
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .terminal_toggle;
        },
        c.SDLK_H => {
            if (!alt or ctrl or repeat or composition_len > 0) return null;
            return if (shift) .pane_swap_left else .pane_focus_left;
        },
        c.SDLK_J => {
            if (!alt or ctrl or repeat or composition_len > 0) return null;
            return if (shift) .pane_swap_down else .pane_focus_down;
        },
        c.SDLK_BACKSLASH => {
            // M-\ (also commonly typed M-|) splits the active pane vertically.
            if (!alt or ctrl or repeat or composition_len > 0) return null;
            return .pane_split_vertical;
        },
        c.SDLK_Q => {
            if (ctrl and !alt) {
                if (shift or repeat or composition_len > 0) return null;
                return .{ .terminal_control = 17 };
            }
            if (!alt or shift or repeat or composition_len > 0) return null;
            // M-q is the file picker. It replaces the old pane-close chord;
            // closing remains available by name from M-x.
            return .picker_files;
        },
        c.SDLK_W => {
            if (ctrl and !alt) {
                if (shift or repeat or composition_len > 0) return null;
                return .{ .terminal_control = 23 };
            }
            if (!alt or shift or repeat or composition_len > 0) return null;
            // M-w opens the buffer picker. Closing remains available from
            // M-x, while Ctrl+W stays the shell's backward-word erase.
            return .picker_buffers;
        },
        // M-1..9 switch workspaces. Terminal tabs remain reachable through
        // their top tab strip and Ctrl+T creates another terminal tab.
        c.SDLK_1 => {
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .{ .workspace_switch = 0 };
        },
        c.SDLK_2 => {
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .{ .workspace_switch = 1 };
        },
        c.SDLK_3 => {
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .{ .workspace_switch = 2 };
        },
        c.SDLK_4 => {
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .{ .workspace_switch = 3 };
        },
        c.SDLK_5 => {
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .{ .workspace_switch = 4 };
        },
        c.SDLK_6 => {
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .{ .workspace_switch = 5 };
        },
        c.SDLK_7 => {
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .{ .workspace_switch = 6 };
        },
        c.SDLK_8 => {
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .{ .workspace_switch = 7 };
        },
        c.SDLK_9 => {
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .{ .workspace_switch = 8 };
        },
        c.SDLK_P => {
            // Ctrl+P is readline's previous-history command when the
            // terminal owns focus. The file picker is M-q below.
            if (!ctrl or alt or repeat or composition_len > 0) return null;
            return .{ .terminal_control = 16 };
        },
        c.SDLK_X => {
            // M-x, the command palette. Alt rather than Ctrl: Ctrl+X is cut
            // everywhere else and will be, here, too.
            if (!alt or repeat or composition_len > 0) return null;
            return .palette;
        },
        c.SDLK_F => {
            if (alt and !ctrl) {
                // M-f toggles pane fullscreen; Ctrl+F retains the find bar.
                if (shift or repeat or composition_len > 0) return null;
                return .pane_fullscreen;
            }
            // Ctrl+F opens the non-modal find bar; Enter/Up navigate while
            // it is open. The runner decides which, like the picker.
            if (!ctrl or composition_len > 0) return null;
            return .find_open;
        },
        c.SDLK_N => {
            if (!ctrl or composition_len > 0) return null;
            return .picker_next;
        },
        c.SDLK_Z => {
            if (!ctrl or repeat) return null;
            return if (shift) .redo else .undo;
        },
        c.SDLK_Y => {
            if (!ctrl or repeat) return null;
            return .redo;
        },
        c.SDLK_R => {
            if (alt and !ctrl) {
                // M-r opens a raw Chez REPL terminal tab; Shift+Alt+R switches
                // to the reverse-engineering program in the mode host.
                if (repeat or composition_len > 0) return null;
                return if (shift) .program_reverse else .scheme_repl;
            }
            if (!ctrl or repeat or composition_len > 0) return null;
            return .redo;
        },
        c.SDLK_A => {
            if (!ctrl or alt or repeat or composition_len > 0) return null;
            return .{ .terminal_control = 1 };
        },
        c.SDLK_G => {
            if (!ctrl or alt or repeat or composition_len > 0) return null;
            return .{ .terminal_control = 7 };
        },
        c.SDLK_O => {
            if (alt and !ctrl) {
                if (shift or repeat or composition_len > 0) return null;
                return .buffer_history_previous;
            }
            if (!ctrl or alt or repeat or composition_len > 0) return null;
            return .{ .terminal_control = 15 };
        },
        c.SDLK_I => {
            if (!alt or ctrl or shift or repeat or composition_len > 0) return null;
            return .buffer_history_next;
        },
        c.SDLK_U => {
            if (alt and !ctrl) {
                if (repeat or composition_len > 0) return null;
                return if (shift) .run_shell_command else .run_last_shell_command;
            }
            if (!ctrl or alt or repeat or composition_len > 0) return null;
            return .{ .terminal_control = 21 };
        },
        c.SDLK_B => {
            if (alt and !ctrl) {
                // M-b evaluates the whole buffer outside a terminal; the
                // terminal route forwards Meta-b to readline.
                if (shift or repeat or composition_len > 0) return null;
                return .scheme_eval_buffer;
            }
            if (!ctrl or composition_len > 0 or (!shift and repeat)) return null;
            // Ctrl+Shift+B keeps the existing buffer picker. Ctrl+B is
            // readline's backward-character command in a focused terminal.
            if (shift) return .picker_buffers;
            return .{ .terminal_control = 2 };
        },
        c.SDLK_D => {
            // Ctrl+D is sent to a focused terminal; Meta+D remains the
            // symbol-description command outside the terminal.
            if (ctrl and !alt) {
                if (shift or repeat or composition_len > 0) return null;
                return .{ .terminal_control = 4 };
            }
            if (!alt or shift or repeat or composition_len > 0) return null;
            return .scheme_describe;
        },
        c.SDLK_PERIOD => {
            // M-.: half a screen down (Vim's Ctrl+D), repeatable while held.
            if (alt and !ctrl and !shift) return if (composition_len == 0) .scroll_half_page_down else null;
            // Ctrl+.: expand the form at the cursor (macroexpansion view).
            if (!ctrl or alt or shift or repeat or composition_len > 0) return null;
            return .scheme_expand_form;
        },
        c.SDLK_COMMA => {
            // M-,: half a screen up (Vim's Ctrl+U), repeatable while held.
            if (!alt or ctrl or shift or composition_len > 0) return null;
            return .scroll_half_page_up;
        },
        else => return null,
    }
}

/// Keycode for a scripted key name. Letters and digits are their own ASCII
/// keycodes in SDL3; the rest are named.
fn keycodeFor(name: []const u8) ?c.SDL_Keycode {
    if (name.len == 1) {
        const ch = name[0];
        if ((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9')) return ch;
        if (ch >= 'A' and ch <= 'Z') return ch + ('a' - 'A');
        if (ch == '-' or ch == '\\' or ch == '|' or ch == '[' or ch == ']' or ch == '.' or ch == ',') {
            return switch (ch) {
                '-' => c.SDLK_MINUS,
                '\\', '|' => c.SDLK_BACKSLASH,
                '[' => c.SDLK_LEFTBRACKET,
                ']' => c.SDLK_RIGHTBRACKET,
                '.' => c.SDLK_PERIOD,
                ',' => c.SDLK_COMMA,
                else => unreachable,
            };
        }
    }
    const named = [_]struct { []const u8, c.SDL_Keycode }{
        .{ "f12", c.SDLK_F12 },
        .{ "enter", c.SDLK_RETURN },
        .{ "escape", c.SDLK_ESCAPE },
        .{ "tab", c.SDLK_TAB },
        .{ "backspace", c.SDLK_BACKSPACE },
        .{ "delete", c.SDLK_DELETE },
        .{ "space", c.SDLK_SPACE },
        .{ "up", c.SDLK_UP },
        .{ "down", c.SDLK_DOWN },
        .{ "left", c.SDLK_LEFT },
        .{ "right", c.SDLK_RIGHT },
        .{ "home", c.SDLK_HOME },
        .{ "end", c.SDLK_END },
        .{ "plus", c.SDLK_EQUALS },
        .{ "minus", c.SDLK_MINUS },
        .{ "hyphen", c.SDLK_MINUS },
        .{ "backslash", c.SDLK_BACKSLASH },
        .{ "pipe", c.SDLK_BACKSLASH },
    };
    for (named) |entry| {
        if (std.mem.eql(u8, entry[0], name)) return entry[1];
    }
    return null;
}
/// A scripted key token ("enter", "C-s", "M-x", "C-S-p") resolved through the
/// SAME `mapKey` table a real keypress uses, so a scripted run exercises the
/// real binding instead of a parallel one that can drift from it.
/// A key plus its modifier mask, as written in a `--script` token.
pub const Chord = struct { key: c.SDL_Keycode, modifiers: c.SDL_Keymod };
pub fn scriptChord(token: []const u8) ?Chord {
    var rest = token;
    var mod: c.SDL_Keymod = 0;
    while (rest.len >= 2 and rest[1] == '-') {
        switch (rest[0]) {
            'C' => mod |= c.SDL_KMOD_LCTRL,
            'M', 'A' => mod |= c.SDL_KMOD_LALT,
            'S' => mod |= c.SDL_KMOD_LSHIFT,
            else => return null,
        }
        rest = rest[2..];
    }
    // Script users commonly spell shifted letter chords as M-H rather than
    // M-S-h. Preserve that ergonomic spelling while keeping keycodes in the
    // same lowercase form SDL reports for both physical key variants.
    if (rest.len == 1 and rest[0] >= 'A' and rest[0] <= 'Z') {
        mod |= c.SDL_KMOD_LSHIFT;
    } else if (std.mem.eql(u8, rest, "pipe")) {
        mod |= c.SDL_KMOD_LSHIFT;
    } else if (rest.len == 1 and rest[0] == '|') {
        mod |= c.SDL_KMOD_LSHIFT;
    }
    return .{ .key = keycodeFor(rest) orelse return null, .modifiers = mod };
}

pub fn scriptKey(token: []const u8) ?harness.InputEvent {
    const chord = scriptChord(token) orelse return null;
    return mapKey(chord.key, chord.modifiers, false, 0);
}

/// Pure text-copy helper used by pump's SDL_EVENT_TEXT_INPUT path: appends
/// the UTF-8 bytes of `text` to `text_buf` and returns an insert event
/// borrowing those exact bytes (no allocation beyond the copy).
pub const BindingContext = struct {
    vim_mode: []const u8,
    language: []const u8,
};

fn bindingScopeMatches(wanted: []const u8, actual: []const u8) bool {
    return std.mem.eql(u8, wanted, "any") or std.mem.eql(u8, wanted, actual);
}

/// The event a user binding produces for `chord` in the active language and
/// Vim state, or null when none claims it and the built-in map should decide.
/// More-specific scopes win over general ones; later declarations win ties.
pub fn matchBinding(bindings: []const Binding, chord: Chord, context: BindingContext) ?harness.InputEvent {
    var index = bindings.len;
    var best: ?harness.InputEvent = null;
    var best_specificity: u2 = 0;
    while (index > 0) {
        index -= 1;
        const binding = bindings[index];
        if (binding.key != chord.key or
            ((chord.modifiers & c.SDL_KMOD_CTRL) != 0) != ((binding.modifiers & c.SDL_KMOD_CTRL) != 0) or
            ((chord.modifiers & c.SDL_KMOD_ALT) != 0) != ((binding.modifiers & c.SDL_KMOD_ALT) != 0) or
            ((chord.modifiers & c.SDL_KMOD_SHIFT) != 0) != ((binding.modifiers & c.SDL_KMOD_SHIFT) != 0)) continue;
        if (!bindingScopeMatches(binding.vim_mode, context.vim_mode) or
            !bindingScopeMatches(binding.language, context.language)) continue;
        const specificity: u2 = @as(u2, @intFromBool(!std.mem.eql(u8, binding.vim_mode, "any"))) +
            @as(u2, @intFromBool(!std.mem.eql(u8, binding.language, "any")));
        if (best == null or specificity > best_specificity) {
            best = binding.event;
            best_specificity = specificity;
        }
    }
    return best;
}

/// One key chord a config asked to mean something. Each scope is either an
/// exact registered name or "any".
pub const Binding = struct {
    key: c.SDL_Keycode,
    modifiers: c.SDL_Keymod,
    event: harness.InputEvent,
    vim_mode: []const u8,
    language: []const u8,
};

const testing = std.testing;

/// Asserts mapKey(key, mod, repeat, composition_len) yields exactly the
/// event with tag `expected` (null = no event).
fn expectMap(key: c.SDL_Keycode, mod: c.SDL_Keymod, repeat: bool, composition_len: usize, expected: ?std.meta.Tag(harness.InputEvent)) !void {
    const got = mapKey(key, mod, repeat, composition_len);
    if (expected) |tag| {
        try testing.expect(got != null);
        try testing.expectEqual(tag, std.meta.activeTag(got.?));
    } else {
        try testing.expect(got == null);
    }
}

test "key mapping matrix" {
    const none = c.SDL_KMOD_NONE;
    const ctrl = c.SDL_KMOD_CTRL;
    const shift = c.SDL_KMOD_SHIFT;
    const alt = c.SDL_KMOD_ALT;

    // Typematic keys: repeats honored.
    try expectMap(c.SDLK_BACKSPACE, none, false, 0, .backspace);
    try expectMap(c.SDLK_BACKSPACE, none, true, 0, .backspace);
    try expectMap(c.SDLK_DELETE, none, false, 0, .delete_forward);
    try expectMap(c.SDLK_DELETE, none, true, 0, .delete_forward);
    try expectMap(c.SDLK_LEFT, none, false, 0, .cursor_left);
    try expectMap(c.SDLK_LEFT, none, true, 0, .cursor_left);
    try expectMap(c.SDLK_LEFT, shift, false, 0, .cursor_left_select);
    try expectMap(c.SDLK_RIGHT, none, false, 0, .cursor_right);
    try expectMap(c.SDLK_RIGHT, none, true, 0, .cursor_right);
    try expectMap(c.SDLK_RIGHT, shift, false, 0, .cursor_right_select);
    try expectMap(c.SDLK_UP, shift, false, 0, .cursor_up_select);
    try expectMap(c.SDLK_DOWN, shift, false, 0, .cursor_down_select);

    // Home/End ignore repeats.
    try expectMap(c.SDLK_HOME, none, false, 0, .cursor_home);
    try expectMap(c.SDLK_HOME, none, true, 0, null);
    try expectMap(c.SDLK_END, none, false, 0, .cursor_end);
    try expectMap(c.SDLK_END, none, true, 0, null);
    try expectMap(c.SDLK_HOME, shift, false, 0, .cursor_home_select);
    try expectMap(c.SDLK_END, shift, false, 0, .cursor_end_select);

    // Return / keypad Enter produce newline; suppressed by repeat or an
    // active IME composition.
    try expectMap(c.SDLK_RETURN, none, false, 0, .newline);
    try expectMap(c.SDLK_KP_ENTER, none, false, 0, .newline);
    try expectMap(c.SDLK_RETURN, none, true, 0, null);
    try expectMap(c.SDLK_RETURN, none, false, 3, null);
    try expectMap(c.SDLK_KP_ENTER, none, false, 1, null);
    try expectMap(c.SDLK_RETURN, ctrl, false, 0, .notebook_run_cell);
    try expectMap(c.SDLK_RETURN, shift, false, 0, .notebook_run_advance);
    try expectMap(c.SDLK_KP_ENTER, shift, false, 0, .notebook_run_advance);
    try expectMap(c.SDLK_RETURN, ctrl, false, 1, null);
    try expectMap(c.SDLK_F12, none, false, 0, .goto_definition);
    try expectMap(c.SDLK_F12, shift, false, 0, .find_references);
    try expectMap(c.SDLK_S, c.SDL_KMOD_ALT, false, 0, .lsp_symbols);
    try expectMap(c.SDLK_S, c.SDL_KMOD_CTRL, false, 0, .save);
    try expectMap(c.SDLK_F12, none, true, 0, null);
    try expectMap(c.SDLK_F12, shift, false, 1, null);

    // Post-stream hunk review: Alt+Up/Down navigate, Alt+Enter accepts,
    // Alt+Backspace rejects. They never repeat or conflict with text/IME.
    try expectMap(c.SDLK_UP, alt, false, 0, .hunk_previous);
    try expectMap(c.SDLK_DOWN, alt, false, 0, .hunk_next);
    try expectMap(c.SDLK_RETURN, alt, false, 0, .hunk_accept);
    try expectMap(c.SDLK_KP_ENTER, alt, false, 0, .hunk_accept);
    try expectMap(c.SDLK_BACKSPACE, alt, false, 0, .hunk_reject);
    try expectMap(c.SDLK_BACKSPACE, ctrl, false, 0, .terminal_control);
    try testing.expectEqual(@as(u8, 23), mapKey(c.SDLK_BACKSPACE, ctrl, false, 0).?.terminal_control);
    try expectMap(c.SDLK_W, ctrl, false, 0, .terminal_control);
    try testing.expectEqual(@as(u8, 23), mapKey(c.SDLK_W, ctrl, false, 0).?.terminal_control);
    try expectMap(c.SDLK_UP, alt, true, 0, null);
    try expectMap(c.SDLK_RETURN, alt, false, 1, null);
    try expectMap(c.SDLK_BACKSPACE, alt, false, 1, null);

    // Ghost completion controls are non-repeating and stay out of an active
    // IME composition: Ctrl+Space requests, Tab accepts, Escape dismisses.
    try expectMap(c.SDLK_SPACE, ctrl, false, 0, .completion_request);
    try expectMap(c.SDLK_SPACE, none, false, 0, null);
    try expectMap(c.SDLK_SPACE, ctrl, true, 0, null);
    try expectMap(c.SDLK_SPACE, ctrl, false, 1, null);
    // Ctrl+E requests a streamed AI edit of the cursor's line: distinct from
    // the ghost controls, non-repeating, and swallowed by an active IME.
    try expectMap(c.SDLK_E, ctrl, false, 0, .edit_request);
    try expectMap(c.SDLK_E, ctrl, true, 0, null);
    try expectMap(c.SDLK_E, ctrl, false, 1, null);
    try expectMap(c.SDLK_E, none, false, 0, null);
    // Ctrl+S saves a file-backed session explicitly: non-repeating and
    // swallowed by an active IME composition.
    try expectMap(c.SDLK_S, ctrl, false, 0, .save);
    try expectMap(c.SDLK_S, ctrl, true, 0, null);
    try expectMap(c.SDLK_V, ctrl, false, 0, .clipboard_paste);
    try expectMap(c.SDLK_V, ctrl | shift, false, 0, .clipboard_paste);
    try expectMap(c.SDLK_V, ctrl, true, 0, null);
    try expectMap(c.SDLK_V, ctrl, false, 1, null);
    try expectMap(c.SDLK_V, ctrl | alt, false, 0, .modal_visual_block);
    try expectMap(c.SDLK_V, none, false, 0, null);
    try expectMap(c.SDLK_C, ctrl, false, 0, .terminal_control);
    try testing.expectEqual(@as(u8, 3), mapKey(c.SDLK_C, ctrl, false, 0).?.terminal_control);
    try expectMap(c.SDLK_C, ctrl | shift, false, 0, .clipboard_copy);
    try expectMap(c.SDLK_C, ctrl, true, 0, null);
    try expectMap(c.SDLK_C, ctrl | shift, false, 1, null);
    try expectMap(c.SDLK_S, ctrl, false, 1, null);
    try expectMap(c.SDLK_S, none, false, 0, null);
    // Ctrl+P is terminal history navigation; M-q opens the file picker and
    // M-w opens the buffer picker. M-o/M-i walk the editor buffer history.
    try expectMap(c.SDLK_P, ctrl, false, 0, .terminal_control);
    try testing.expectEqual(@as(u8, 16), mapKey(c.SDLK_P, ctrl, false, 0).?.terminal_control);
    try testing.expectEqual(harness.InputEvent.run_shell_command, mapKey(c.SDLK_U, c.SDL_KMOD_LALT | c.SDL_KMOD_LSHIFT, false, 0).?);
    try testing.expectEqual(harness.InputEvent.run_last_shell_command, mapKey(c.SDLK_U, c.SDL_KMOD_LALT, false, 0).?);
    try expectMap(c.SDLK_P, ctrl | shift, false, 0, .terminal_control);
    try expectMap(c.SDLK_P, ctrl, true, 0, null);
    try expectMap(c.SDLK_P, ctrl, false, 1, null);
    try expectMap(c.SDLK_P, none, false, 0, null);
    try expectMap(c.SDLK_Q, alt, false, 0, .picker_files);
    try expectMap(c.SDLK_W, alt, false, 0, .picker_buffers);
    // Meta+K moves pane focus; Meta+Shift+K kills the current buffer.
    try expectMap(c.SDLK_K, alt, false, 0, .pane_focus_up);
    try expectMap(c.SDLK_K, alt | shift, false, 0, .buffer_close);
    try expectMap(c.SDLK_K, alt, false, 1, null);
    try testing.expectEqual(
        std.meta.activeTag(mapKey(c.SDLK_K, alt | shift, false, 0).?),
        std.meta.activeTag(scriptKey("M-S-k").?),
    );
    try expectMap(c.SDLK_O, alt, false, 0, .buffer_history_previous);
    try expectMap(c.SDLK_I, alt, false, 0, .buffer_history_next);

    // Escape dismisses: repeats and IME composition are ignored.
    try expectMap(c.SDLK_ESCAPE, none, false, 0, .completion_dismiss);
    try expectMap(c.SDLK_ESCAPE, none, true, 0, null);
    try expectMap(c.SDLK_ESCAPE, none, false, 1, null);

    // Ctrl+Z undo, Ctrl+Shift+Z redo, Ctrl+Y redo; everything else ignored.
    try expectMap(c.SDLK_Z, ctrl, false, 0, .undo);
    try expectMap(c.SDLK_Z, ctrl | shift, false, 0, .redo);
    try expectMap(c.SDLK_Z, shift, false, 0, null);
    try expectMap(c.SDLK_Z, none, false, 0, null);
    try expectMap(c.SDLK_Z, ctrl, true, 0, null);
    try expectMap(c.SDLK_Z, ctrl | shift, true, 0, null);
    try expectMap(c.SDLK_Y, ctrl, false, 0, .redo);
    try expectMap(c.SDLK_Y, none, false, 0, null);
    try expectMap(c.SDLK_Y, shift, false, 0, null);
    try expectMap(c.SDLK_Y, ctrl, true, 0, null);
    // Unrelated modifiers don't change the mapping.
    try expectMap(c.SDLK_Y, ctrl | alt, false, 0, .redo);
    try expectMap(c.SDLK_Z, ctrl | alt, false, 0, .undo);

    // Unmapped keys produce nothing (letters arrive as TEXT_INPUT).
    try expectMap(c.SDLK_A, none, false, 0, null);
}
test "scheme command mappings and script chords" {
    const none = c.SDL_KMOD_NONE;
    const alt = c.SDL_KMOD_ALT;
    const ctrl = c.SDL_KMOD_CTRL;
    const shift = c.SDL_KMOD_SHIFT;

    try expectMap(c.SDLK_E, alt, false, 0, .file_tree_toggle);
    try expectMap(c.SDLK_B, alt, false, 0, .scheme_eval_buffer);
    try expectMap(c.SDLK_PERIOD, ctrl, false, 0, .scheme_expand_form);
    try expectMap(c.SDLK_D, alt, false, 0, .scheme_describe);
    try expectMap(c.SDLK_F, alt, false, 0, .pane_fullscreen);
    try expectMap(c.SDLK_R, alt, false, 0, .scheme_repl);

    try expectMap(c.SDLK_E, alt, true, 0, null);
    try expectMap(c.SDLK_E, alt, false, 1, null);
    try expectMap(c.SDLK_E, alt | ctrl, false, 0, .edit_request);
    try expectMap(c.SDLK_D, none, false, 0, null);
    // Shift+Alt+E / Shift+Alt+R switch programs in the mode host.
    try expectMap(c.SDLK_E, alt | shift, false, 0, .program_editor);
    try expectMap(c.SDLK_E, alt | shift, true, 0, null);
    try expectMap(c.SDLK_R, alt | shift, false, 0, .program_reverse);
    try expectMap(c.SDLK_R, alt | shift, true, 0, null);
    try testing.expectEqual(std.meta.activeTag(mapKey(c.SDLK_E, alt | shift, false, 0).?), std.meta.activeTag(scriptKey("S-A-e").?));
    try testing.expectEqual(std.meta.activeTag(mapKey(c.SDLK_R, alt | shift, false, 0).?), std.meta.activeTag(scriptKey("S-A-r").?));

    try testing.expectEqual(std.meta.activeTag(mapKey(c.SDLK_E, alt, false, 0).?), std.meta.activeTag(scriptKey("M-e").?));
    try testing.expectEqual(std.meta.activeTag(mapKey(c.SDLK_B, alt, false, 0).?), std.meta.activeTag(scriptKey("M-b").?));
    try testing.expectEqual(std.meta.activeTag(mapKey(c.SDLK_PERIOD, ctrl, false, 0).?), std.meta.activeTag(scriptKey("C-.").?));
    try testing.expectEqual(std.meta.activeTag(mapKey(c.SDLK_D, alt, false, 0).?), std.meta.activeTag(scriptKey("M-d").?));
    try testing.expectEqual(std.meta.activeTag(mapKey(c.SDLK_R, alt, false, 0).?), std.meta.activeTag(scriptKey("M-r").?));
}

test "terminal editing chords retain their shell events" {
    const ctrl = c.SDL_KMOD_CTRL;
    const alt = c.SDL_KMOD_ALT;

    // These editor-level mappings are translated back to their control byte
    // or Meta sequence only when the terminal owns focus. Outside a terminal
    // they continue to perform their normal Nitro actions.
    try testing.expectEqual(@as(u8, 1), mapKey(c.SDLK_A, ctrl, false, 0).?.terminal_control);
    try testing.expectEqual(@as(u8, 2), mapKey(c.SDLK_B, ctrl, false, 0).?.terminal_control);
    try testing.expectEqual(@as(u8, 4), mapKey(c.SDLK_D, ctrl, false, 0).?.terminal_control);
    try expectMap(c.SDLK_F, ctrl, false, 0, .find_open);
    try expectMap(c.SDLK_E, ctrl, false, 0, .edit_request);
    try expectMap(c.SDLK_B, alt, false, 0, .scheme_eval_buffer);
    try expectMap(c.SDLK_D, alt, false, 0, .scheme_describe);
    try expectMap(c.SDLK_F, alt, false, 0, .pane_fullscreen);
    try expectMap(c.SDLK_BACKSPACE, alt, false, 0, .hunk_reject);
}

test "meta comma and period scroll half pages, including on key repeat" {
    const alt = c.SDL_KMOD_ALT;
    try expectMap(c.SDLK_PERIOD, alt, false, 0, .scroll_half_page_down);
    try expectMap(c.SDLK_COMMA, alt, false, 0, .scroll_half_page_up);
    try expectMap(c.SDLK_PERIOD, alt, true, 0, .scroll_half_page_down);
    try expectMap(c.SDLK_PERIOD, c.SDL_KMOD_CTRL, false, 0, .scheme_expand_form);
    try testing.expectEqual(std.meta.activeTag(scriptKey("M-,").?), .scroll_half_page_up);
    try testing.expectEqual(std.meta.activeTag(scriptKey("M-.").?), .scroll_half_page_down);
}

test "word jump bracket mappings and script chords" {
    const none = c.SDL_KMOD_NONE;
    const alt = c.SDL_KMOD_ALT;
    const ctrl = c.SDL_KMOD_CTRL;
    const shift = c.SDL_KMOD_SHIFT;

    // Meta brackets are non-repeating word-jump events, swallowed by an
    // active IME; bare brackets remain ordinary text input.
    try expectMap(c.SDLK_LEFTBRACKET, alt, false, 0, .word_previous);
    try expectMap(c.SDLK_RIGHTBRACKET, alt, false, 0, .word_next);
    try expectMap(c.SDLK_LEFTBRACKET, alt, true, 0, null);
    try expectMap(c.SDLK_RIGHTBRACKET, alt, true, 0, null);
    try expectMap(c.SDLK_LEFTBRACKET, alt, false, 1, null);
    try expectMap(c.SDLK_RIGHTBRACKET, alt, false, 1, null);
    try expectMap(c.SDLK_LEFTBRACKET, alt | ctrl, false, 0, null);
    try expectMap(c.SDLK_RIGHTBRACKET, alt | ctrl, false, 0, null);
    try expectMap(c.SDLK_LEFTBRACKET, alt | shift, false, 0, null);
    try expectMap(c.SDLK_RIGHTBRACKET, alt | shift, false, 0, null);
    try expectMap(c.SDLK_LEFTBRACKET, none, false, 0, null);
    try expectMap(c.SDLK_RIGHTBRACKET, none, false, 0, null);

    // Scripted chords resolve through the same key map as live SDL input.
    try testing.expectEqual(
        std.meta.activeTag(mapKey(c.SDLK_LEFTBRACKET, alt, false, 0).?),
        std.meta.activeTag(scriptKey("M-[").?),
    );
    try testing.expectEqual(
        std.meta.activeTag(mapKey(c.SDLK_RIGHTBRACKET, alt, false, 0).?),
        std.meta.activeTag(scriptKey("M-]").?),
    );
    try expectMap(c.SDLK_C, alt, false, 0, .search_open);
    try expectMap(c.SDLK_C, alt, true, 0, null);
    try expectMap(c.SDLK_C, none, false, 0, null);
    try testing.expectEqual(
        std.meta.activeTag(mapKey(c.SDLK_C, alt, false, 0).?),
        std.meta.activeTag(scriptKey("M-c").?),
    );
}

test "multi-cursor key mappings and script tokens" {
    const ctrl_alt = c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT;
    const alt = c.SDL_KMOD_ALT;

    try expectMap(c.SDLK_UP, ctrl_alt, false, 0, .cursor_add_up);
    try expectMap(c.SDLK_DOWN, ctrl_alt, false, 0, .cursor_add_down);
    try expectMap(c.SDLK_BACKSPACE, ctrl_alt, false, 0, .cursor_remove);
    try expectMap(c.SDLK_UP, ctrl_alt, true, 0, null);
    try expectMap(c.SDLK_DOWN, ctrl_alt, true, 0, null);
    try expectMap(c.SDLK_BACKSPACE, ctrl_alt, true, 0, null);
    try expectMap(c.SDLK_UP, ctrl_alt, false, 1, null);
    try expectMap(c.SDLK_DOWN, ctrl_alt, false, 1, null);
    try expectMap(c.SDLK_BACKSPACE, ctrl_alt, false, 1, null);

    // Ctrl+Alt bindings win over the existing Alt review bindings, while
    // ordinary Alt controls remain unchanged.
    try expectMap(c.SDLK_UP, alt, false, 0, .hunk_previous);
    try expectMap(c.SDLK_DOWN, alt, false, 0, .hunk_next);
    try expectMap(c.SDLK_BACKSPACE, alt, false, 0, .hunk_reject);
    try testing.expectEqual(std.meta.activeTag(mapKey(c.SDLK_UP, ctrl_alt, false, 0).?), std.meta.activeTag(scriptKey("C-M-up").?));
    try testing.expectEqual(std.meta.activeTag(mapKey(c.SDLK_DOWN, ctrl_alt, false, 0).?), std.meta.activeTag(scriptKey("C-A-down").?));
    try testing.expectEqual(std.meta.activeTag(mapKey(c.SDLK_BACKSPACE, ctrl_alt, false, 0).?), std.meta.activeTag(scriptKey("C-M-backspace").?));
    // Scripted C-v resolves through the same built-in map.
    try testing.expectEqual(
        std.meta.activeTag(mapKey(c.SDLK_V, c.SDL_KMOD_CTRL, false, 0).?),
        std.meta.activeTag(scriptKey("C-v").?),
    );
}

test "user bindings win by mode and by later declaration" {
    const bindings = [_]Binding{
        .{ .key = c.SDLK_W, .modifiers = c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT, .event = .{ .extension_command = 1 }, .vim_mode = "any", .language = "any" },
        .{ .key = c.SDLK_W, .modifiers = c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT, .event = .{ .extension_command = 2 }, .vim_mode = "normal", .language = "any" },
        .{ .key = c.SDLK_G, .modifiers = c.SDL_KMOD_CTRL, .event = .save, .vim_mode = "any", .language = "any" },
    };
    const chord = scriptChord("C-M-w").?;
    // The mode-specific binding is declared later, so it claims normal mode;
    // insert mode falls through to the "any" one.
    try testing.expectEqual(@as(usize, 2), matchBinding(&bindings, chord, .{ .vim_mode = "normal", .language = "go" }).?.extension_command);
    try testing.expectEqual(@as(usize, 1), matchBinding(&bindings, chord, .{ .vim_mode = "insert", .language = "go" }).?.extension_command);
    // Modifiers must match exactly: a bare "w" is text input, not this bind.
    try testing.expectEqual(@as(?harness.InputEvent, null), matchBinding(&bindings, scriptChord("w").?, .{ .vim_mode = "normal", .language = "go" }));
    try testing.expectEqual(@as(?harness.InputEvent, null), matchBinding(&bindings, scriptChord("C-w").?, .{ .vim_mode = "normal", .language = "go" }));
    try testing.expectEqual(harness.InputEvent.save, matchBinding(&bindings, scriptChord("C-g").?, .{ .vim_mode = "normal", .language = "go" }).?);
    // A chord nothing bound leaves the built-in map to answer.
    try testing.expectEqual(@as(?harness.InputEvent, null), matchBinding(&.{}, chord, .{ .vim_mode = "normal", .language = "go" }));
}

test "binding specificity composes language and Vim scopes" {
    const chord = scriptChord("g").?;
    const bindings = [_]Binding{
        .{ .key = chord.key, .modifiers = chord.modifiers, .event = .save, .vim_mode = "any", .language = "any" },
        .{ .key = chord.key, .modifiers = chord.modifiers, .event = .undo, .vim_mode = "normal", .language = "any" },
        .{ .key = chord.key, .modifiers = chord.modifiers, .event = .redo, .vim_mode = "any", .language = "go" },
        .{ .key = chord.key, .modifiers = chord.modifiers, .event = .goto_definition, .vim_mode = "normal", .language = "go" },
    };
    try testing.expectEqual(harness.InputEvent.goto_definition, matchBinding(&bindings, chord, .{ .vim_mode = "normal", .language = "go" }).?);
    try testing.expectEqual(harness.InputEvent.redo, matchBinding(&bindings, chord, .{ .vim_mode = "insert", .language = "go" }).?);
    try testing.expectEqual(harness.InputEvent.undo, matchBinding(&bindings, chord, .{ .vim_mode = "normal", .language = "python" }).?);
    try testing.expectEqual(harness.InputEvent.save, matchBinding(&bindings, chord, .{ .vim_mode = "insert", .language = "python" }).?);
}
