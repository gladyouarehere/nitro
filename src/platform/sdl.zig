//! platform/sdl — generic SDL3 window and input shell.
//!
//! One reusable window: SDL init, a resizable HiDPI window, a pump that turns
//! SDL events into backend-neutral `Event`s, IME composition, clipboard,
//! pointer capture and display sizes. Nothing here knows about the editor;
//! `src/editor/keymap.zig` maps these events to editor commands, and
//! `src/framework/` composes this window with the GPU/UI layers for other
//! programs.
//!
//! Text bytes are copied into the caller's `text_buf` and the emitted `.text`
//! slices borrow it. Keep that buffer alive until the events are applied; the
//! caller clears it once per pump.

const std = @import("std");

pub const c = @import("c_sdl");

/// Live IME composition state: an owned copy of the last
/// SDL_EVENT_TEXT_EDITING text. Empty `text` means no composition is active;
/// while one is active the IME owns Return, so the editor's keymap emits no
/// `.newline`.
pub const Composition = struct {
    text: []const u8 = "",
    cursor: usize = 0,
};

pub const Point = struct { x: f32, y: f32 };

pub const MouseButton = struct {
    x: f32,
    y: f32,
    button: u8,
    clicks: u8 = 1,
};

pub const Wheel = struct {
    x: f32,
    y: f32,
    mouse_x: f32,
    mouse_y: f32,
};

pub const KeyEvent = struct {
    key: c.SDL_Keycode,
    mod: c.SDL_Keymod,
    /// True while the key is held (typematic repeat).
    repeat: bool = false,
};

/// One input or window event. Coordinates are logical window pixels, the same
/// space SDL reports them in.
pub const Event = union(enum) {
    key_down: KeyEvent,
    key_up: KeyEvent,
    /// UTF-8 text; borrowed from the caller's `text_buf` until it is cleared.
    text: []const u8,
    mouse_button_down: MouseButton,
    mouse_button_up: MouseButton,
    mouse_motion: Point,
    mouse_wheel: Wheel,
    resized,
    /// The window moved to another display or its mode changed; refresh rate
    /// and HDR state should be re-queried.
    display_changed,
    /// Focus left the window; any pointer gesture has been cancelled.
    focus_lost,
    close,
};

pub const InitOptions = struct {
    title: []const u8 = "nitro",
    /// Logical window size; null uses 1280x800. A tiling compositor may
    /// resize it either way.
    size: ?[2]u32 = null,
};

pub const PumpResult = struct {
    quit: bool = false,
    resized: bool = false,
    display_changed: bool = false,
};

pub const Window = struct {
    allocator: std.mem.Allocator,
    window_ptr: *c.SDL_Window,
    composition: Composition = .{},
    mouse_left_down: bool = false,
    /// Context menus need hover updates even while no button is held.
    pointer_hover: bool = false,
    /// How long `pump` may block waiting for something to happen, in
    /// milliseconds. Zero means never block, which is what scripted and
    /// benchmark runs want; an interactive loop sets it whenever the last
    /// frame produced the same pixels as the one before it.
    idle_wait_ms: i32 = 0,

    /// SDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS), a resizable
    /// HIGH_PIXEL_DENSITY window, and text input started. The renderer
    /// attaches a Vulkan surface on Linux or reads the HWND from the SDL
    /// window properties on Windows, where the VULKAN flag must stay off.
    pub fn init(allocator: std.mem.Allocator, options: InitOptions) !Window {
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
        const logical = options.size orelse .{ 1280, 800 };
        const title = allocator.allocSentinel(u8, options.title.len, 0) catch return error.OutOfMemory;
        defer allocator.free(title);
        @memcpy(title, options.title);
        var flags: c.SDL_WindowFlags = c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY;
        if (@import("builtin").os.tag != .windows) flags |= c.SDL_WINDOW_VULKAN;
        const win = c.SDL_CreateWindow(title, @intCast(logical[0]), @intCast(logical[1]), flags) orelse {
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

    pub fn deinit(self: *Window) void {
        c.SDL_DestroyWindow(self.window_ptr);
        if (self.composition.text.len > 0) self.allocator.free(self.composition.text);
        self.composition = .{};
        c.SDL_Quit();
    }

    /// The SDL window, for surface creation in the renderer (Vulkan surface
    /// on Linux; HWND from the window's Win32 properties on Windows).
    pub fn window(self: *const Window) *anyopaque {
        return @ptrCast(self.window_ptr);
    }

    /// Drawable size in pixels (may differ from the window size on
    /// high-pixel-density displays).
    pub fn pixelSize(self: *const Window) [2]u32 {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSizeInPixels(self.window_ptr, &w, &h);
        return .{ @intCast(@max(w, 0)), @intCast(@max(h, 0)) };
    }

    /// Logical window size in the same coordinate space as SDL input events.
    pub fn logicalSize(self: *const Window) [2]u32 {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSize(self.window_ptr, &w, &h);
        return .{ @intCast(@max(w, 0)), @intCast(@max(h, 0)) };
    }

    /// Publishes copied text through SDL's system clipboard on explicit input.
    pub fn setClipboardText(self: *Window, text: []const u8) bool {
        const owned = self.allocator.dupeSentinel(u8, text, 0) catch return false;
        defer self.allocator.free(owned);
        return c.SDL_SetClipboardText(owned.ptr);
    }

    /// The caller releases SDL's buffer with SDL_free after consuming it.
    pub fn getClipboardText(_: *Window) ![:0]u8 {
        const text = c.SDL_GetClipboardText() orelse return error.ClipboardUnavailable;
        const bytes = std.mem.span(text);
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            c.SDL_free(text);
            return error.InvalidUtf8;
        }
        return bytes;
    }

    /// Keeps the IME candidate window anchored at the caret: the text input
    /// area is a zero-width strip at (x, y) with height `h`, in window
    /// coordinates, with the cursor at the strip origin.
    pub fn setCaretArea(self: *Window, x: i32, y: i32, h: i32) void {
        const rect = c.SDL_Rect{ .x = x, .y = y, .w = 0, .h = h };
        _ = c.SDL_SetTextInputArea(self.window_ptr, &rect, 0);
    }

    fn releaseMouse(self: *Window, mouse: MouseButton, final_motion: bool, events: *std.ArrayList(Event)) void {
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

    fn pollMouse(self: *Window, polled_left: bool, mouse_x: f32, mouse_y: f32, events: *std.ArrayList(Event)) void {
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

    /// One SDL event translated into generic events. Shared by the blocking
    /// wait and the drain loop so both take exactly the same path.
    fn handleEvent(
        self: *Window,
        ev: c.SDL_Event,
        events: *std.ArrayList(Event),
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
            c.SDL_EVENT_KEY_DOWN => events.append(self.allocator, .{ .key_down = .{
                .key = ev.key.key,
                .mod = ev.key.mod,
                .repeat = ev.key.repeat,
            } }) catch |err| {
                std.log.err("dropping key event on allocation failure: {s}", .{@errorName(err)});
            },
            c.SDL_EVENT_KEY_UP => events.append(self.allocator, .{ .key_up = .{
                .key = ev.key.key,
                .mod = ev.key.mod,
            } }) catch |err| {
                std.log.err("dropping key release on allocation failure: {s}", .{@errorName(err)});
            },
            c.SDL_EVENT_TEXT_INPUT => {
                if (ev.text.text) |text| {
                    const old_base = @intFromPtr(text_buf.items.ptr);
                    const offset = text_buf.items.len;
                    text_buf.appendSlice(self.allocator, std.mem.span(text)) catch |err| {
                        std.log.err("dropping text input on allocation failure: {s}", .{@errorName(err)});
                        return;
                    };
                    if (old_base != @intFromPtr(text_buf.items.ptr)) {
                        for (events.items) |*event| {
                            if (event.* != .text) continue;
                            const address = @intFromPtr(event.text.ptr);
                            if (address < old_base or address - old_base > offset) continue;
                            const start = address - old_base;
                            event.text = text_buf.items[start..][0..event.text.len];
                        }
                    }
                    const bytes = text_buf.items[offset..];
                    events.append(self.allocator, .{ .text = bytes }) catch |err| {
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
                const mouse = MouseButton{
                    .x = ev.button.x,
                    .y = ev.button.y,
                    .button = ev.button.button,
                    .clicks = ev.button.clicks,
                };
                if (ev.button.button == c.SDL_BUTTON_LEFT) {
                    if (ev.type == c.SDL_EVENT_MOUSE_BUTTON_UP) {
                        self.releaseMouse(mouse, true, events);
                    } else {
                        self.mouse_left_down = true;
                        events.append(self.allocator, .{ .mouse_button_down = mouse }) catch |err| {
                            std.log.err("dropping mouse button event on allocation failure: {s}", .{@errorName(err)});
                        };
                    }
                    return;
                }
                // Other buttons (context menus) pass through without capture.
                events.append(self.allocator, if (ev.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN)
                    .{ .mouse_button_down = mouse }
                else
                    .{ .mouse_button_up = mouse }) catch {};
            },
            c.SDL_EVENT_MOUSE_MOTION => {
                // Hover is not editor input. Keeping only button-held motion
                // makes a drag cheap and avoids a queue entry for every idle
                // pointer move.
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
                events.append(self.allocator, .focus_lost) catch {};
            },
            else => {},
        }
    }

    /// Drains the SDL event queue, appending translated events. Text bytes are
    /// copied into `text_buf` and the `.text` events borrow slices of it; the
    /// only allocation per event is that copy (plus the owned composition
    /// dup). The caller clears `text_buf` before each pump.
    pub fn pump(self: *Window, events: *std.ArrayList(Event), text_buf: *std.ArrayList(u8)) PumpResult {
        var result: PumpResult = .{};
        var ev: c.SDL_Event = undefined;
        // Hold here until the caller's deadline, or until something the
        // program actually reacts to arrives. A single SDL_WaitEventTimeout is
        // not enough: the compositor posts an event after every present, so
        // the wait would return at once and the loop would render hundreds of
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
};

/// Replaces the owned composition text with a fresh dup and sets the commit
/// cursor. An empty `text` clears the composition. Composition updates emit no
/// events — the commit itself arrives as SDL_EVENT_TEXT_INPUT.
pub fn updateComposition(gpa: std.mem.Allocator, comp: *Composition, text: []const u8, cursor: usize) std.mem.Allocator.Error!void {
    const dup = try gpa.dupe(u8, text);
    if (comp.text.len > 0) gpa.free(comp.text);
    comp.text = dup;
    comp.cursor = cursor;
}

const testing = std.testing;

fn pumpEvent(window: *Window, ev: c.SDL_Event, events: *std.ArrayList(Event), text_buf: *std.ArrayList(u8)) PumpResult {
    var result: PumpResult = .{};
    window.handleEvent(ev, events, text_buf, &result);
    return result;
}

test "right clicks pass through and hover never starts capture" {
    var window = Window{ .allocator = testing.allocator, .window_ptr = undefined, .pointer_hover = true };
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    ev.button.button = c.SDL_BUTTON_RIGHT;
    ev.button.x = 100.5;
    ev.button.y = 210.25;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.state = 0;
    ev.motion.x = 115;
    ev.motion.y = 245;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    try testing.expectEqual(@as(u8, c.SDL_BUTTON_RIGHT), events.items[0].mouse_button_down.button);
    try testing.expectEqual(@as(f32, 100.5), events.items[0].mouse_button_down.x);
    try testing.expect(events.items[1] == .mouse_button_up);
    try testing.expect(events.items[2] == .mouse_motion);
    try testing.expect(!window.mouse_left_down);
    window.pointer_hover = false;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqual(@as(usize, 3), events.items.len);
}

test "left release delivers its final drag position before ending the drag" {
    var window = Window{ .allocator = testing.allocator, .window_ptr = undefined, .mouse_left_down = true };
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_UP;
    ev.button.button = c.SDL_BUTTON_LEFT;
    ev.button.x = 120.5;
    ev.button.y = 44.25;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqual(@as(usize, 2), events.items.len);
    try testing.expectEqual(Point{ .x = 120.5, .y = 44.25 }, events.items[0].mouse_motion);
    try testing.expectEqual(@as(f32, 120.5), events.items[1].mouse_button_up.x);
    try testing.expectEqual(@as(f32, 44.25), events.items[1].mouse_button_up.y);
    try testing.expect(!window.mouse_left_down);
    // A delayed duplicate release must not manufacture another drag motion.
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    try testing.expect(events.items[2] == .mouse_button_up);
}

test "polled button state never starts a drag and focus loss releases capture" {
    var window = Window{ .allocator = testing.allocator, .window_ptr = undefined };
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    window.pollMouse(true, 120, 44, &events);
    try testing.expectEqual(@as(usize, 0), events.items.len);
    try testing.expect(!window.mouse_left_down);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.state = c.SDL_BUTTON_LMASK;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqual(@as(usize, 0), events.items.len);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    ev.button.button = c.SDL_BUTTON_LEFT;
    ev.button.x = 120.5;
    ev.button.y = 44.25;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expect(window.mouse_left_down);
    events.clearRetainingCapacity();
    ev = std.mem.zeroes(c.SDL_Event);
    ev.type = c.SDL_EVENT_WINDOW_FOCUS_LOST;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqual(@as(usize, 2), events.items.len);
    try testing.expect(events.items[0] == .mouse_button_up);
    try testing.expect(events.items[1] == .focus_lost);
    try testing.expect(!window.mouse_left_down);
    window.pollMouse(true, 240, 88, &events);
    try testing.expectEqual(@as(usize, 2), events.items.len);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.state = c.SDL_BUTTON_LMASK;
    ev.motion.x = 900;
    ev.motion.y = 600;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqual(@as(usize, 2), events.items.len);
}

test "missed release polling ends capture without selecting a later hover position" {
    var window = Window{ .allocator = testing.allocator, .window_ptr = undefined };
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    ev.button.button = c.SDL_BUTTON_LEFT;
    ev.button.x = 120.5;
    ev.button.y = 44.25;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expect(window.mouse_left_down);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    window.pollMouse(false, 900.75, 600.5, &events);
    try testing.expectEqual(@as(usize, 2), events.items.len);
    try testing.expectEqual(@as(f32, 900.75), events.items[1].mouse_button_up.x);
    try testing.expectEqual(@as(f32, 600.5), events.items[1].mouse_button_up.y);
    try testing.expect(!window.mouse_left_down);
    window.pollMouse(false, 10, 10, &events);
    window.pollMouse(true, 800, 500, &events);
    try testing.expectEqual(@as(usize, 2), events.items.len);
    try testing.expect(!window.mouse_left_down);
}

test "button-free motion recovers a missed release before a later queued key" {
    var window = Window{ .allocator = testing.allocator, .window_ptr = undefined };
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    ev.button.button = c.SDL_BUTTON_LEFT;
    ev.button.x = 120.5;
    ev.button.y = 44.25;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.x = 900.75;
    ev.motion.y = 600.5;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.key.type = c.SDL_EVENT_KEY_DOWN;
    ev.key.key = c.SDLK_RIGHT;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    try testing.expect(events.items[0] == .mouse_button_down);
    try testing.expect(events.items[1] == .mouse_button_up);
    try testing.expectEqual(c.SDLK_RIGHT, events.items[2].key_down.key);
    try testing.expect(!window.mouse_left_down);

    // Stale held-button state cannot restart capture; only a fresh DOWN can.
    ev = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.state = c.SDL_BUTTON_LMASK;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    window.pollMouse(true, 700, 500, &events);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.button.type = c.SDL_EVENT_MOUSE_BUTTON_DOWN;
    ev.button.button = c.SDL_BUTTON_LEFT;
    ev.button.x = 60.25;
    ev.button.y = 80.5;
    ev.button.clicks = 2;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqual(@as(usize, 4), events.items.len);
    try testing.expectEqual(@as(u8, 2), events.items[3].mouse_button_down.clicks);
    try testing.expect(window.mouse_left_down);
    ev = std.mem.zeroes(c.SDL_Event);
    ev.motion.type = c.SDL_EVENT_MOUSE_MOTION;
    ev.motion.state = c.SDL_BUTTON_LMASK;
    ev.motion.x = 62.25;
    ev.motion.y = 80.5;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqual(@as(usize, 5), events.items.len);
    // Logical-coordinate jitter is passed through unchanged; the program owns
    // the drag threshold and drawable conversion.
    try testing.expectEqual(Point{ .x = 62.25, .y = 80.5 }, events.items[4].mouse_motion);
}

test "text input borrows the caller's buffer in order" {
    var window = Window{ .allocator = testing.allocator, .window_ptr = undefined };
    var events: std.ArrayList(Event) = .empty;
    defer events.deinit(testing.allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(testing.allocator);
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.text.type = c.SDL_EVENT_TEXT_INPUT;
    ev.text.text = "é";
    _ = pumpEvent(&window, ev, &events, &text_buf);
    ev.text.text = "🚀 nitro";
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqual(@as(usize, 2), events.items.len);
    try testing.expectEqualStrings("é", events.items[0].text);
    try testing.expectEqualStrings("🚀 nitro", events.items[1].text);
    try testing.expectEqualStrings("é🚀 nitro", text_buf.items);
    try testing.expect(events.items[0].text.ptr != events.items[1].text.ptr);
    try events.append(testing.allocator, .{ .text = "injected" });
    var burst: [4097]u8 = @splat('x');
    burst[4096] = 0;
    ev.text.text = &burst;
    _ = pumpEvent(&window, ev, &events, &text_buf);
    try testing.expectEqualStrings("é", events.items[0].text);
    try testing.expectEqualStrings("🚀 nitro", events.items[1].text);
    try testing.expectEqualStrings("injected", events.items[2].text);
    try testing.expectEqualStrings(burst[0..4096], events.items[3].text);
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
