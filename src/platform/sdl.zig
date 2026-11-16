//! platform/sdl — thin SDL3 shell: window, input, text events and IME
//! plumbing (decision #14 keeps the platform out of the core). SDL calls are
//! one-line wrappers; every decision lives in the pure helpers below
//! (`mapKey`, `insertTextEvent`, `updateComposition`) so the event
//! translation matrix is unit-testable without SDL_Init or windows.

const std = @import("std");
const harness = @import("../core/harness.zig");

pub const c = @import("c_sdl");

/// Live IME composition state: an owned copy of the last
/// SDL_EVENT_TEXT_EDITING text. Empty `text` means no composition is active;
/// while one is active the IME owns Return, so no `.newline` is emitted.
/// `cursor` mirrors `event.edit.start` (the commit cursor).
pub const Composition = struct {
    text: []const u8 = "",
    cursor: usize = 0,
};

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
                // M-e toggles the project file tree. Scheme evaluation remains
                // available through the command palette.
                if (shift or repeat or composition_len > 0) return null;
                return .file_tree_toggle;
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
                // M-r: open a raw Chez REPL terminal tab.
                if (shift or repeat or composition_len > 0) return null;
                return .scheme_repl;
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
pub fn insertTextEvent(gpa: std.mem.Allocator, text_buf: *std.ArrayList(u8), text: []const u8) !harness.InputEvent {
    const offset = text_buf.items.len;
    try text_buf.appendSlice(gpa, text);
    return .{ .insert_text = text_buf.items[offset..] };
}

/// Pure composition update used by pump's SDL_EVENT_TEXT_EDITING path:
/// replaces the owned composition text with a fresh dup and sets the commit
/// cursor. An empty `text` clears the composition. Composition updates emit
/// no input events — the commit itself arrives as SDL_EVENT_TEXT_INPUT.
pub fn updateComposition(gpa: std.mem.Allocator, comp: *Composition, text: []const u8, cursor: usize) std.mem.Allocator.Error!void {
    const dup = try gpa.dupe(u8, text);
    if (comp.text.len > 0) gpa.free(comp.text);
    comp.text = dup;
    comp.cursor = cursor;
}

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

pub const Platform = struct {
    bindings: []const Binding = &.{},
    binding_mode: []const u8 = "insert",
    binding_language: []const u8 = "plain_text",
    bindings_enabled: bool = true,
    /// A matched unmodified printable binding arrives once as KEY_DOWN and
    /// once as TEXT_INPUT. The command owns it, so discard that text event.
    suppress_text_input: bool = false,
    /// How long `pump` may block waiting for something to happen, in
    /// milliseconds. Zero means never block, which is what scripted and
    /// benchmark runs want; an interactive session sets it whenever the last
    /// frame produced the same pixels as the one before it.
    idle_wait_ms: i32 = 0,
    allocator: std.mem.Allocator,
    window_ptr: *c.SDL_Window,
    composition: Composition = .{},
    mouse_left_down: bool = false,
    /// Context menus need hover updates even while no button is held.
    pointer_hover: bool = false,

    pub const PumpResult = struct { quit: bool, resized: bool, display_changed: bool = false };

    /// SDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS), a "nitro" RESIZABLE |
    /// HIGH_PIXEL_DENSITY window (logical `window_size`, default 1280x800; a
    /// tiling compositor may resize either), and text input started. The
    /// renderer attaches a Vulkan surface on Linux or reads the HWND from the
    /// SDL window properties on Windows, where the VULKAN flag must stay off.
    pub fn init(allocator: std.mem.Allocator, window_size: ?[2]u32) !Platform {
        if (@import("builtin").os.tag == .linux) {
            // SDL's automatic Wayland preference requires fifo-v1; without
            // it (e.g. on Sway), XWayland wins and the compositor upscales
            // our entire framebuffer on HiDPI displays. We own Vulkan
            // presentation/pacing, so prefer native Wayland with X11 fallback.
            // Default priority preserves SDL_VIDEO_DRIVER/SDL_VIDEODRIVER
            // overrides and any hint explicitly set by the caller.
            _ = c.SDL_SetHintWithPriority(c.SDL_HINT_VIDEO_DRIVER, "wayland,x11", c.SDL_HINT_DEFAULT);
        }
        if (!c.SDL_Init(c.SDL_INIT_VIDEO | c.SDL_INIT_EVENTS)) {
            std.log.err("SDL_Init failed: {s}", .{std.mem.span(c.SDL_GetError())});
            return error.SdlInit;
        }
        errdefer c.SDL_Quit();
        std.log.info("SDL video driver: {s}", .{videoDriver()});
        const logical = window_size orelse .{ 1280, 800 };
        var flags: c.SDL_WindowFlags = c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY;
        if (@import("builtin").os.tag != .windows) flags |= c.SDL_WINDOW_VULKAN;
        const win = c.SDL_CreateWindow("nitro", @intCast(logical[0]), @intCast(logical[1]), flags) orelse {
            std.log.err("SDL_CreateWindow failed: {s}", .{std.mem.span(c.SDL_GetError())});
            return error.SdlWindow;
        };
        if (!c.SDL_StartTextInput(win)) {
            std.log.err("SDL_StartTextInput failed: {s}", .{std.mem.span(c.SDL_GetError())});
            c.SDL_DestroyWindow(win);
            return error.SdlTextInput;
        }
        return .{ .allocator = allocator, .window_ptr = win };
    }

    /// Active SDL window backend. Linux prefers Wayland with X11 fallback;
    /// `SDL_VIDEO_DRIVER` (or legacy `SDL_VIDEODRIVER`) forces either path.
    pub fn videoDriver() []const u8 {
        const driver = c.SDL_GetCurrentVideoDriver() orelse return "unknown";
        return std.mem.span(driver);
    }

    pub fn deinit(self: *Platform) void {
        c.SDL_DestroyWindow(self.window_ptr);
        if (self.composition.text.len > 0) self.allocator.free(self.composition.text);
        self.composition = .{};
        c.SDL_Quit();
    }

    /// The SDL window, for surface creation in the renderer (Vulkan surface
    /// on Linux; HWND from the window's Win32 properties on Windows).
    pub fn window(self: *const Platform) *anyopaque {
        return @ptrCast(self.window_ptr);
    }

    /// Drawable size in pixels (may differ from the window size on
    /// high-pixel-density displays).
    pub fn pixelSize(self: *const Platform) [2]u32 {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSizeInPixels(self.window_ptr, &w, &h);
        return .{ @intCast(@max(w, 0)), @intCast(@max(h, 0)) };
    }

    /// Logical window size in the same coordinate space as SDL input events.
    pub fn logicalSize(self: *const Platform) [2]u32 {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSize(self.window_ptr, &w, &h);
        return .{ @intCast(@max(w, 0)), @intCast(@max(h, 0)) };
    }

    /// Publishes copied text through SDL's system clipboard on explicit input.
    pub fn setClipboardText(self: *Platform, text: []const u8) bool {
        const owned = self.allocator.dupeSentinel(u8, text, 0) catch return false;
        defer self.allocator.free(owned);
        return c.SDL_SetClipboardText(owned.ptr);
    }

    /// The caller releases SDL's buffer with SDL_free after consuming it.
    pub fn getClipboardText(_: *Platform) ![:0]u8 {
        const text = c.SDL_GetClipboardText() orelse return error.ClipboardUnavailable;
        const bytes = std.mem.span(text);
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            c.SDL_free(text);
            return error.InvalidUtf8;
        }
        return bytes;
    }

    /// Drains the SDL event queue, appending translated editor events to
    /// `events`. Text bytes are copied into `text_buf` and the insert events
    /// borrow slices of it; the only allocation per event is that copy (plus
    /// the owned composition dup).
    /// One SDL event translated into editor events. Shared by the blocking
    /// wait and the drain loop so both take exactly the same path.
    fn handleEvent(
        self: *Platform,
        ev: c.SDL_Event,
        events: *std.ArrayList(harness.InputEvent),
        text_buf: *std.ArrayList(u8),
        result: *PumpResult,
    ) void {
        switch (ev.type) {
            c.SDL_EVENT_QUIT, c.SDL_EVENT_WINDOW_CLOSE_REQUESTED => result.quit = true,
            c.SDL_EVENT_WINDOW_RESIZED, c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED => result.resized = true,
            c.SDL_EVENT_WINDOW_SHOWN,
            c.SDL_EVENT_WINDOW_DISPLAY_CHANGED,
            c.SDL_EVENT_DISPLAY_CURRENT_MODE_CHANGED,
            c.SDL_EVENT_DISPLAY_DESKTOP_MODE_CHANGED,
            => result.display_changed = true,
            c.SDL_EVENT_KEY_DOWN => {
                if (self.bindings_enabled and self.composition.text.len == 0) {
                    if (matchBinding(
                        self.bindings,
                        .{ .key = ev.key.key, .modifiers = ev.key.mod },
                        .{ .vim_mode = self.binding_mode, .language = self.binding_language },
                    )) |event| {
                        if (ev.key.mod & (c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT) == 0) {
                            self.suppress_text_input = true;
                        }
                        events.append(self.allocator, event) catch {};
                        return;
                    }
                }
                if (mapKey(ev.key.key, ev.key.mod, ev.key.repeat, self.composition.text.len)) |event| {
                    events.append(self.allocator, event) catch |err| {
                        std.log.err("dropping key event on allocation failure: {s}", .{@errorName(err)});
                    };
                }
            },
            c.SDL_EVENT_KEY_UP => self.suppress_text_input = false,
            c.SDL_EVENT_TEXT_INPUT => {
                if (self.suppress_text_input) {
                    self.suppress_text_input = false;
                    return;
                }
                if (ev.text.text) |text| {
                    const event = insertTextEvent(self.allocator, text_buf, std.mem.span(text)) catch |err| {
                        std.log.err("dropping text input on allocation failure: {s}", .{@errorName(err)});
                        return;
                    };
                    events.append(self.allocator, event) catch |err| {
                        std.log.err("dropping text input on allocation failure: {s}", .{@errorName(err)});
                    };
                }
            },
            c.SDL_EVENT_TEXT_EDITING => {
                if (ev.edit.text) |text| {
                    const start: usize = if (ev.edit.start < 0) 0 else @intCast(ev.edit.start);
                    updateComposition(self.allocator, &self.composition, std.mem.span(text), start) catch |err| {
                        std.log.err("dropping composition update on allocation failure: {s}", .{@errorName(err)});
                    };
                }
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP => {
                if (ev.button.button == c.SDL_BUTTON_RIGHT) {
                    const mouse: harness.MouseButton = .{ .x = ev.button.x, .y = ev.button.y, .button = ev.button.button, .clicks = ev.button.clicks };
                    events.append(self.allocator, if (ev.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN) .{ .mouse_button_down = mouse } else .{ .mouse_button_up = mouse }) catch {};
                    return;
                }
                if (ev.button.button == c.SDL_BUTTON_LEFT) {
                    const mouse = harness.MouseButton{
                        .x = ev.button.x,
                        .y = ev.button.y,
                        .button = ev.button.button,
                        .clicks = ev.button.clicks,
                    };
                    if (ev.type == c.SDL_EVENT_MOUSE_BUTTON_UP) {
                        self.releaseMouse(mouse, true, events);
                    } else {
                        self.mouse_left_down = true;
                        events.append(self.allocator, .{ .mouse_button_down = mouse }) catch |err| {
                            std.log.err("dropping mouse button event on allocation failure: {s}", .{@errorName(err)});
                        };
                    }
                }
            },
            c.SDL_EVENT_MOUSE_MOTION => {
                // Hover is not editor input. Keeping only button-held
                // motion makes a drag cheap and avoids a queue entry for
                // every idle pointer move.
                if (self.pointer_hover or (self.mouse_left_down and (ev.motion.state & c.SDL_BUTTON_LMASK) != 0)) {
                    events.append(self.allocator, .{ .mouse_motion = .{
                        .x = ev.motion.x,
                        .y = ev.motion.y,
                    } }) catch |err| {
                        std.log.err("dropping mouse motion on allocation failure: {s}", .{@errorName(err)});
                    };
                }
                if (self.mouse_left_down and (ev.motion.state & c.SDL_BUTTON_LMASK) == 0) {
                    // Recover a missed release before later queued keys or
                    // clicks can operate on a stale selection gesture.
                    self.pollMouse(false, ev.motion.x, ev.motion.y, events);
                }
            },
            c.SDL_EVENT_MOUSE_WHEEL => {
                const direction: f32 = if (ev.wheel.direction == c.SDL_MOUSEWHEEL_FLIPPED) -1 else 1;
                const x = ev.wheel.x * direction;
                const y = ev.wheel.y * direction;
                if (y != 0 or x != 0) {
                    events.append(self.allocator, .{ .mouse_wheel = .{
                        .x = x,
                        .y = y,
                        .mouse_x = ev.wheel.mouse_x,
                        .mouse_y = ev.wheel.mouse_y,
                    } }) catch |err| {
                        std.log.err("dropping mouse wheel event on allocation failure: {s}", .{@errorName(err)});
                    };
                }
            },
            c.SDL_EVENT_WINDOW_FOCUS_LOST => {
                // A release delivered to another window must not leave a
                // selection gesture armed when this window receives focus.
                if (self.mouse_left_down) {
                    // This cancels capture, not a drag to a fabricated (0, 0).
                    self.releaseMouse(.{ .x = 0, .y = 0, .button = c.SDL_BUTTON_LEFT }, false, events);
                }
            },
            else => {},
        }
    }

    pub fn pump(self: *Platform, events: *std.ArrayList(harness.InputEvent), text_buf: *std.ArrayList(u8)) PumpResult {
        var result: PumpResult = .{ .quit = false, .resized = false };
        var ev: c.SDL_Event = undefined;
        // Hold here until the caller's deadline, or until something the editor
        // actually reacts to arrives. A single SDL_WaitEventTimeout is not
        // enough: the compositor posts an event after every present, so the
        // wait would return at once and the loop would render hundreds of
        // frames per displayed one. Waiting to the deadline costs no input
        // latency, because real input breaks out of it immediately.
        if (self.idle_wait_ms > 0) {
            const deadline = c.SDL_GetTicks() + @as(u64, @intCast(self.idle_wait_ms));
            while (true) {
                const now = c.SDL_GetTicks();
                if (now >= deadline) break;
                if (!c.SDL_WaitEventTimeout(&ev, @intCast(deadline - now))) break;
                const before = events.items.len;
                self.handleEvent(ev, events, text_buf, &result);
                if (events.items.len != before or result.quit or result.resized or result.display_changed) break;
            }
        }
        while (c.SDL_PollEvent(&ev)) {
            self.handleEvent(ev, events, text_buf, &result);
        }

        // Polling may recover a missed release, but only a real button-down
        // event can start a gesture. Backend button state on focus entry can
        // otherwise turn independent touchpad taps into an unintended drag.
        var mouse_x: f32 = 0;
        var mouse_y: f32 = 0;
        const mouse_buttons = c.SDL_GetMouseState(&mouse_x, &mouse_y);
        const polled_left = (mouse_buttons & c.SDL_BUTTON_LMASK) != 0;
        self.pollMouse(polled_left, mouse_x, mouse_y, events);
        return result;
    }

    fn releaseMouse(self: *Platform, mouse: harness.MouseButton, final_motion: bool, events: *std.ArrayList(harness.InputEvent)) void {
        const was_down = self.mouse_left_down;
        self.mouse_left_down = false;
        // Only an actual release carries its final drag position. A polled
        // pointer may have moved after release; cancellation must not select it.
        if (was_down and final_motion) {
            events.append(self.allocator, .{ .mouse_motion = .{ .x = mouse.x, .y = mouse.y } }) catch |err| {
                std.log.err("dropping final drag motion on allocation failure: {s}", .{@errorName(err)});
            };
        }
        events.append(self.allocator, .{ .mouse_button_up = mouse }) catch |err| {
            std.log.err("dropping mouse release on allocation failure: {s}", .{@errorName(err)});
        };
    }

    fn pollMouse(self: *Platform, polled_left: bool, mouse_x: f32, mouse_y: f32, events: *std.ArrayList(harness.InputEvent)) void {
        if (!self.mouse_left_down) return;
        if (!polled_left) {
            self.releaseMouse(.{
                .x = mouse_x,
                .y = mouse_y,
                .button = c.SDL_BUTTON_LEFT,
            }, false, events);
        } else {
            events.append(self.allocator, .{ .mouse_motion = .{
                .x = mouse_x,
                .y = mouse_y,
            } }) catch |err| {
                std.log.err("dropping polled mouse motion on allocation failure: {s}", .{@errorName(err)});
            };
        }
    }

    /// Keeps the IME candidate window anchored at the caret: the text input
    /// area is a zero-width strip at (x, y) with height `h`, in window
    /// coordinates, with the cursor at the strip origin.
    pub fn setCaretArea(self: *Platform, x: i32, y: i32, h: i32) void {
        const rect = c.SDL_Rect{ .x = x, .y = y, .w = 0, .h = h };
        _ = c.SDL_SetTextInputArea(self.window_ptr, &rect, 0);
    }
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

test "updateComposition replaces and clears owned text" {
    var comp: Composition = .{};
    // The deferred free stays correct across every replace/clear below.
    defer {
        if (comp.text.len > 0) testing.allocator.free(comp.text);
    }
    try testing.expectEqual(@as(usize, 0), comp.text.len);

    try updateComposition(testing.allocator, &comp, "にほん", 2);
    try testing.expectEqualStrings("にほん", comp.text);
    try testing.expectEqual(@as(usize, 2), comp.cursor);

    // Replace: the previous buffer is freed, the new bytes are owned.
    try updateComposition(testing.allocator, &comp, "abc", 0);
    try testing.expectEqualStrings("abc", comp.text);
    try testing.expectEqual(@as(usize, 0), comp.cursor);

    // Empty text clears the composition (Return is no longer consumed).
    try updateComposition(testing.allocator, &comp, "", 0);
    try testing.expectEqual(@as(usize, 0), comp.text.len);
    try testing.expectEqual(@as(usize, 0), comp.cursor);

    // And an active composition can still be established afterwards.
    try updateComposition(testing.allocator, &comp, "x", 1);
    try testing.expectEqualStrings("x", comp.text);
    try testing.expectEqual(@as(usize, 1), comp.cursor);
}

test "insertTextEvent copies text bytes exactly" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);

    const e1 = try insertTextEvent(testing.allocator, &buf, "é");
    try testing.expectEqualStrings("é", e1.insert_text);
    const e2 = try insertTextEvent(testing.allocator, &buf, "🚀 nitro");
    try testing.expectEqualStrings("🚀 nitro", e2.insert_text);

    // Both events stay valid, disjoint, and byte-exact inside the shared
    // buffer.
    try testing.expectEqualStrings("é", buf.items[0..e1.insert_text.len]);
    try testing.expectEqual(e1.insert_text.len + e2.insert_text.len, buf.items.len);
    try testing.expect(e1.insert_text.ptr != e2.insert_text.ptr);
}

test "context menu right clicks and hover never start document capture" {
    var platform = Platform{ .allocator = testing.allocator, .window_ptr = undefined, .pointer_hover = true };
    var events: std.ArrayList(harness.InputEvent) = .empty;
    defer events.deinit(testing.allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    var result = Platform.PumpResult{ .quit = false, .resized = false };
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    ev.button.button = c.SDL_BUTTON_RIGHT;
    ev.button.x = 100.5;
    ev.button.y = 210.25;
    platform.handleEvent(ev, &events, &text_buf, &result);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
    platform.handleEvent(ev, &events, &text_buf, &result);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.state = 0;
    ev.motion.x = 115;
    ev.motion.y = 245;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    try testing.expectEqual(@as(u8, c.SDL_BUTTON_RIGHT), events.items[0].mouse_button_down.button);
    try testing.expectEqual(@as(f32, 100.5), events.items[0].mouse_button_down.x);
    try testing.expect(events.items[1] == .mouse_button_up);
    try testing.expect(events.items[2] == .mouse_motion);
    try testing.expect(!platform.mouse_left_down);
    platform.pointer_hover = false;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expectEqual(@as(usize, 3), events.items.len);
}

test "mouse release delivers its final drag position before ending the drag" {
    var platform = Platform{ .allocator = testing.allocator, .window_ptr = undefined, .mouse_left_down = true };
    var events: std.ArrayList(harness.InputEvent) = .empty;
    defer events.deinit(testing.allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    var result = Platform.PumpResult{ .quit = false, .resized = false };
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
    ev.button.button = c.SDL_BUTTON_LEFT;
    ev.button.x = 120.5;
    ev.button.y = 44.25;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expectEqual(@as(usize, 2), events.items.len);
    try testing.expectEqual(harness.MousePoint{ .x = 120.5, .y = 44.25 }, events.items[0].mouse_motion);
    try testing.expectEqual(@as(f32, 120.5), events.items[1].mouse_button_up.x);
    try testing.expectEqual(@as(f32, 44.25), events.items[1].mouse_button_up.y);
    try testing.expect(!platform.mouse_left_down);
    // A delayed duplicate release must not manufacture another drag motion.
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    try testing.expect(events.items[2] == .mouse_button_up);
}

test "polled button state never starts a drag and focus loss releases capture" {
    var platform = Platform{ .allocator = testing.allocator, .window_ptr = undefined };
    var events: std.ArrayList(harness.InputEvent) = .empty;
    defer events.deinit(testing.allocator);
    platform.pollMouse(true, 120, 44, &events);
    try testing.expectEqual(@as(usize, 0), events.items.len);
    try testing.expect(!platform.mouse_left_down);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    var result = Platform.PumpResult{ .quit = false, .resized = false };
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.state = c.SDL_BUTTON_LMASK;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expectEqual(@as(usize, 0), events.items.len);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    ev.button.button = c.SDL_BUTTON_LEFT;
    ev.button.x = 120.5;
    ev.button.y = 44.25;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expect(platform.mouse_left_down);
    events.clearRetainingCapacity();
    ev = std.mem.zeroes(c.SDL_Event);
    ev.type = c.SDL_EVENT_WINDOW_FOCUS_LOST;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    try testing.expect(events.items[0] == .mouse_button_up);
    try testing.expect(!platform.mouse_left_down);
    platform.pollMouse(true, 240, 88, &events);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.state = c.SDL_BUTTON_LMASK;
    ev.motion.x = 900;
    ev.motion.y = 600;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    ev.type = c.SDL_EVENT_WINDOW_FOCUS_LOST;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expectEqual(@as(usize, 1), events.items.len);
}

test "missed release polling ends capture without selecting a later hover position" {
    var platform = Platform{ .allocator = testing.allocator, .window_ptr = undefined };
    var events: std.ArrayList(harness.InputEvent) = .empty;
    defer events.deinit(testing.allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    var result = Platform.PumpResult{ .quit = false, .resized = false };
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    ev.button.button = c.SDL_BUTTON_LEFT;
    ev.button.x = 120.5;
    ev.button.y = 44.25;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expect(platform.mouse_left_down);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    platform.pollMouse(false, 900.75, 600.5, &events);
    try testing.expectEqual(@as(usize, 2), events.items.len);
    try testing.expectEqual(@as(f32, 900.75), events.items[1].mouse_button_up.x);
    try testing.expectEqual(@as(f32, 600.5), events.items[1].mouse_button_up.y);
    try testing.expect(!platform.mouse_left_down);
    platform.pollMouse(false, 10, 10, &events);
    platform.pollMouse(true, 800, 500, &events);
    try testing.expectEqual(@as(usize, 2), events.items.len);
    try testing.expect(!platform.mouse_left_down);
}

test "button-free motion recovers a missed release before a later queued key" {
    var platform = Platform{ .allocator = testing.allocator, .window_ptr = undefined };
    var events: std.ArrayList(harness.InputEvent) = .empty;
    defer events.deinit(testing.allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    var result = Platform.PumpResult{ .quit = false, .resized = false };
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    ev.button.button = c.SDL_BUTTON_LEFT;
    ev.button.x = 120.5;
    ev.button.y = 44.25;
    platform.handleEvent(ev, &events, &text_buf, &result);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.x = 900.75;
    ev.motion.y = 600.5;
    platform.handleEvent(ev, &events, &text_buf, &result);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.key.type = c.SDL_EVENT_KEY_DOWN;
    ev.key.key = c.SDLK_RIGHT;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    try testing.expect(events.items[0] == .mouse_button_down);
    try testing.expect(events.items[1] == .mouse_button_up);
    try testing.expect(events.items[2] == .cursor_right);
    try testing.expect(!platform.mouse_left_down);

    // Stale held-button state cannot restart capture; only a fresh DOWN can.
    ev = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.state = c.SDL_BUTTON_LMASK;
    platform.handleEvent(ev, &events, &text_buf, &result);
    platform.pollMouse(true, 700, 500, &events);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    ev.button.button = c.SDL_BUTTON_LEFT;
    ev.button.x = 60.25;
    ev.button.y = 80.5;
    ev.button.clicks = 2;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expectEqual(@as(usize, 4), events.items.len);
    try testing.expectEqual(@as(u8, 2), events.items[3].mouse_button_down.clicks);
    try testing.expect(platform.mouse_left_down);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.state = c.SDL_BUTTON_LMASK;
    ev.motion.x = 62.25;
    ev.motion.y = 80.5;
    platform.handleEvent(ev, &events, &text_buf, &result);
    try testing.expectEqual(@as(usize, 5), events.items.len);
    // Logical-coordinate jitter is passed through unchanged; the editor owns
    // the three-logical-pixel drag threshold and drawable conversion.
    try testing.expectEqual(harness.MousePoint{ .x = 62.25, .y = 80.5 }, events.items[4].mouse_motion);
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
