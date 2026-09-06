//! platform/sdl — thin SDL3 shell: window, input, text events and IME
//! plumbing (decision #14 keeps the platform out of the core). SDL calls are
//! one-line wrappers; every decision lives in the pure helpers below
//! (`mapKey`, `insertTextEvent`, `updateComposition`) so the event
//! translation matrix is unit-testable without SDL_Init or windows.

const std = @import("std");
const harness = @import("../core/harness.zig");

pub const c = @cImport({
    @cInclude("SDL3/SDL.h");
});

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
            if (alt) return if (!repeat and composition_len == 0) .hunk_reject else null;
            return .backspace;
        },
        c.SDLK_DELETE => return .delete_forward,
        c.SDLK_LEFT => return .cursor_left,
        c.SDLK_RIGHT => return .cursor_right,
        c.SDLK_UP => {
            if (alt) return if (!repeat and composition_len == 0) .hunk_previous else null;
            return .cursor_up;
        },
        c.SDLK_DOWN => {
            if (alt) return if (!repeat and composition_len == 0) .hunk_next else null;
            return .cursor_down;
        },
        // Everything below ignores repeats.
        c.SDLK_HOME => return if (!repeat) .cursor_home else null,
        c.SDLK_END => return if (!repeat) .cursor_end else null,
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
            return .newline;
        },
        c.SDLK_E => {
            // Ctrl+E: request a streamed AI edit of the cursor's line.
            // Distinct from the ghost controls (Ctrl+Space/Tab/Escape) and
            // from undo/redo; ignored inside an active IME composition.
            if (!ctrl or repeat or composition_len > 0) return null;
            return .edit_request;
        },
        c.SDLK_S => {
            // Ctrl+S: explicit save of a file-backed session. Non-repeating
            // and swallowed by an active IME composition, like Ctrl+E.
            if (!ctrl or repeat or composition_len > 0) return null;
            return .save;
        },
        // Ctrl+= and Ctrl+- resize the view. Both the main row and the
        // keypad are accepted, and SDLK_PLUS is what a US layout reports for
        // Ctrl+Shift+=, which is what most people actually press.
        c.SDLK_EQUALS, c.SDLK_PLUS, c.SDLK_KP_PLUS => {
            if (!ctrl or composition_len > 0) return null;
            return .font_increase;
        },
        c.SDLK_MINUS, c.SDLK_KP_MINUS => {
            if (!ctrl or composition_len > 0) return null;
            return .font_decrease;
        },
        c.SDLK_0, c.SDLK_KP_0 => {
            if (!ctrl or repeat or composition_len > 0) return null;
            return .font_reset;
        },
        c.SDLK_X => {
            // M-x, the command palette. Alt rather than Ctrl: Ctrl+X is cut
            // everywhere else and will be, here, too.
            if (!alt or repeat or composition_len > 0) return null;
            return .palette;
        },
        c.SDLK_P => {
            // Ctrl+P opens the file picker, and moves the selection UP while
            // one is open. The runner decides which, because only it knows.
            if (!ctrl or composition_len > 0) return null;
            return .picker_files;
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
        else => return null,
    }
}

/// Keycode for a scripted key name. Letters and digits are their own ASCII
/// keycodes in SDL3; the rest are named.
fn keycodeFor(name: []const u8) ?c.SDL_Keycode {
    if (name.len == 1) {
        const ch = name[0];
        if ((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9')) return ch;
    }
    const named = [_]struct { []const u8, c.SDL_Keycode }{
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
    };
    for (named) |entry| {
        if (std.mem.eql(u8, entry[0], name)) return entry[1];
    }
    return null;
}

/// A scripted key token ("enter", "C-s", "M-x", "C-S-p") resolved through the
/// SAME `mapKey` table a real keypress uses, so a scripted run exercises the
/// real binding instead of a parallel one that can drift from it.
pub fn scriptKey(token: []const u8) ?harness.InputEvent {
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
    const key = keycodeFor(rest) orelse return null;
    return mapKey(key, mod, false, 0);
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

pub const Platform = struct {
    allocator: std.mem.Allocator,
    window_ptr: *c.SDL_Window,
    composition: Composition = .{},

    pub const PumpResult = struct { quit: bool, resized: bool };

    /// SDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS), a "nitro" 1280x800
    /// RESIZABLE | HIGH_PIXEL_DENSITY | VULKAN window, and text input
    /// started. The renderer attaches a Vulkan surface to `window()`.
    pub fn init(allocator: std.mem.Allocator) !Platform {
        if (!c.SDL_Init(c.SDL_INIT_VIDEO | c.SDL_INIT_EVENTS)) {
            std.log.err("SDL_Init failed: {s}", .{std.mem.span(c.SDL_GetError())});
            return error.SdlInit;
        }
        errdefer c.SDL_Quit();
        const win = c.SDL_CreateWindow("nitro", 1280, 800, c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY | c.SDL_WINDOW_VULKAN) orelse {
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

    pub fn deinit(self: *Platform) void {
        c.SDL_DestroyWindow(self.window_ptr);
        if (self.composition.text.len > 0) self.allocator.free(self.composition.text);
        self.composition = .{};
        c.SDL_Quit();
    }

    /// The SDL window, for SDL_Vulkan_CreateSurface in the renderer.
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

    /// Drains the SDL event queue, appending translated editor events to
    /// `events`. Text bytes are copied into `text_buf` and the insert events
    /// borrow slices of it; the only allocation per event is that copy (plus
    /// the owned composition dup).
    pub fn pump(self: *Platform, events: *std.ArrayList(harness.InputEvent), text_buf: *std.ArrayList(u8)) PumpResult {
        var result: PumpResult = .{ .quit = false, .resized = false };
        var ev: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&ev)) {
            switch (ev.type) {
                c.SDL_EVENT_QUIT, c.SDL_EVENT_WINDOW_CLOSE_REQUESTED => result.quit = true,
                c.SDL_EVENT_WINDOW_RESIZED, c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED => result.resized = true,
                c.SDL_EVENT_KEY_DOWN => {
                    if (mapKey(ev.key.key, ev.key.mod, ev.key.repeat, self.composition.text.len)) |event| {
                        events.append(self.allocator, event) catch |err| {
                            std.log.err("dropping key event on allocation failure: {s}", .{@errorName(err)});
                        };
                    }
                },
                c.SDL_EVENT_TEXT_INPUT => {
                    if (ev.text.text) |text| {
                        const event = insertTextEvent(self.allocator, text_buf, std.mem.span(text)) catch |err| {
                            std.log.err("dropping text input on allocation failure: {s}", .{@errorName(err)});
                            continue;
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
                else => {},
            }
        }
        return result;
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
    try expectMap(c.SDLK_RIGHT, none, false, 0, .cursor_right);
    try expectMap(c.SDLK_RIGHT, none, true, 0, .cursor_right);

    // Home/End ignore repeats.
    try expectMap(c.SDLK_HOME, none, false, 0, .cursor_home);
    try expectMap(c.SDLK_HOME, none, true, 0, null);
    try expectMap(c.SDLK_END, none, false, 0, .cursor_end);
    try expectMap(c.SDLK_END, none, true, 0, null);

    // Return / keypad Enter produce newline; suppressed by repeat or an
    // active IME composition.
    try expectMap(c.SDLK_RETURN, none, false, 0, .newline);
    try expectMap(c.SDLK_KP_ENTER, none, false, 0, .newline);
    try expectMap(c.SDLK_RETURN, none, true, 0, null);
    try expectMap(c.SDLK_RETURN, none, false, 3, null);
    try expectMap(c.SDLK_KP_ENTER, none, false, 1, null);

    // Post-stream hunk review: Alt+Up/Down navigate, Alt+Enter accepts,
    // Alt+Backspace rejects. They never repeat or conflict with text/IME.
    try expectMap(c.SDLK_UP, alt, false, 0, .hunk_previous);
    try expectMap(c.SDLK_DOWN, alt, false, 0, .hunk_next);
    try expectMap(c.SDLK_RETURN, alt, false, 0, .hunk_accept);
    try expectMap(c.SDLK_KP_ENTER, alt, false, 0, .hunk_accept);
    try expectMap(c.SDLK_BACKSPACE, alt, false, 0, .hunk_reject);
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
    try expectMap(c.SDLK_S, ctrl, false, 1, null);
    try expectMap(c.SDLK_S, none, false, 0, null);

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
