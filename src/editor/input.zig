//! editor/input — editor input adapter: generic window events into the
//! editor's `harness.InputEvent`s.
//!
//! `src/platform/sdl.zig` owns the reusable window and emits generic events;
//! this adapter applies user bindings and the editor keymap on top. Other
//! programs use the window directly and never see `harness.InputEvent`.

const std = @import("std");
const sdl = @import("../platform/sdl.zig");
const harness = @import("../core/harness.zig");
const keymap = @import("keymap.zig");

pub const c = sdl.c;

pub const mapKey = keymap.mapKey;
pub const Chord = keymap.Chord;
pub const scriptChord = keymap.scriptChord;
pub const scriptKey = keymap.scriptKey;
pub const Binding = keymap.Binding;
pub const BindingContext = keymap.BindingContext;
pub const matchBinding = keymap.matchBinding;

/// Appends the UTF-8 bytes of `text` to `text_buf` and returns the editor's
/// insert event borrowing those exact bytes.
pub fn insertTextEvent(gpa: std.mem.Allocator, text_buf: *std.ArrayList(u8), text: []const u8) !harness.InputEvent {
    return .{ .insert_text = try sdl.appendText(gpa, text_buf, text) };
}

pub const Platform = struct {
    win: sdl.Window,
    bindings: []const Binding = &.{},
    binding_mode: []const u8 = "insert",
    binding_language: []const u8 = "plain_text",
    bindings_enabled: bool = true,
    /// Context menus need hover updates even while no button is held.
    pointer_hover: bool = false,
    /// How long `pump` may block waiting for something to happen, in
    /// milliseconds. Zero means never block, which is what scripted and
    /// benchmark runs want.
    idle_wait_ms: i32 = 0,
    /// A matched unmodified printable binding arrives once as KEY_DOWN and
    /// once as TEXT_INPUT. The command owns it, so discard that text event.
    suppress_text_input: bool = false,
    /// Reused translation buffer: the frame path must not allocate per pump.
    raw_events: std.ArrayList(sdl.Event) = .empty,

    /// Set when a mode tab uses the first mode's window. The adapter then
    /// must not destroy SDL state it does not own.
    borrowed: ?*sdl.Window = null,
    pub fn init(allocator: std.mem.Allocator, window_size: ?[2]u32) !Platform {
        return .{ .win = try sdl.Window.init(allocator, .{ .title = "nitro", .size = window_size }) };
    }

    pub fn initBorrowed(allocator: std.mem.Allocator, sdl_window: *sdl.Window) !Platform {
        _ = allocator;
        return .{ .win = undefined, .borrowed = sdl_window };
    }

    fn winPtr(self: *Platform) *sdl.Window {
        return self.borrowed orelse &self.win;
    }

    fn winPtrConst(self: *const Platform) *const sdl.Window {
        return self.borrowed orelse &self.win;
    }

    /// The live window, for publishing a mode's surface and scaling pointer
    /// coordinates.
    pub fn sdlWindow(self: *Platform) *sdl.Window {
        return self.winPtr();
    }

    pub fn deinit(self: *Platform) void {
        const win = self.winPtr();
        self.raw_events.deinit(win.allocator);
        if (self.borrowed == null) win.deinit();
    }

    /// Drains the window, translating generic events into editor events.
    /// Text bytes are copied into `text_buf`; the caller clears it before each
    /// pump, so insert events stay valid until they are applied.
    pub fn pump(self: *Platform, events: *std.ArrayList(harness.InputEvent), text_buf: *std.ArrayList(u8)) sdl.PumpResult {
        const win = self.winPtr();
        win.pointer_hover = self.pointer_hover;
        win.idle_wait_ms = self.idle_wait_ms;
        self.raw_events.clearRetainingCapacity();
        const result = win.pump(&self.raw_events, text_buf);
        self.translate(self.raw_events.items, events);
        return result;
    }

    /// Translates one pump's generic events. Split from `pump` so the mapping
    /// (bindings, keymap, text suppression) is testable without SDL.
    pub fn translate(self: *Platform, raw: []const sdl.Event, events: *std.ArrayList(harness.InputEvent)) void {
        const win = self.winPtr();
        const composition_len = win.composition.text.len;
        const allocator = win.allocator;
        for (raw) |event| switch (event) {
            .key_down => |key| {
                if (self.bindings_enabled and composition_len == 0) {
                    if (matchBinding(
                        self.bindings,
                        .{ .key = key.key, .modifiers = key.mod },
                        .{ .vim_mode = self.binding_mode, .language = self.binding_language },
                    )) |mapped| {
                        if (key.mod & (c.SDL_KMOD_CTRL | c.SDL_KMOD_ALT) == 0) {
                            self.suppress_text_input = true;
                        }
                        events.append(allocator, mapped) catch {};
                        continue;
                    }
                }
                if (mapKey(key.key, key.mod, key.repeat, composition_len)) |mapped| {
                    events.append(allocator, mapped) catch |err| {
                        std.log.err("dropping key event on allocation failure: {s}", .{@errorName(err)});
                    };
                }
            },
            .key_up => self.suppress_text_input = false,
            .text => |text| {
                if (self.suppress_text_input) {
                    self.suppress_text_input = false;
                    continue;
                }
                events.append(allocator, .{ .insert_text = text }) catch |err| {
                    std.log.err("dropping text input on allocation failure: {s}", .{@errorName(err)});
                };
            },
            .mouse_button_down => |mouse| events.append(allocator, .{ .mouse_button_down = .{
                .x = mouse.x,
                .y = mouse.y,
                .button = mouse.button,
                .clicks = mouse.clicks,
            } }) catch {},
            .mouse_button_up => |mouse| events.append(allocator, .{ .mouse_button_up = .{
                .x = mouse.x,
                .y = mouse.y,
                .button = mouse.button,
                .clicks = mouse.clicks,
            } }) catch {},
            .mouse_motion => |point| events.append(allocator, .{ .mouse_motion = .{
                .x = point.x,
                .y = point.y,
            } }) catch {},
            .mouse_wheel => |wheel| events.append(allocator, .{ .mouse_wheel = .{
                .x = wheel.x,
                .y = wheel.y,
                .mouse_x = wheel.mouse_x,
                .mouse_y = wheel.mouse_y,
            } }) catch {},
            // Window state already reached the caller through PumpResult.
            .resized, .display_changed, .focus_lost, .close => {},
        };
    }

    /// Live IME composition, read by the frame loop to draw the preedit.
    pub fn composition(self: *const Platform) *const sdl.Composition {
        return &self.winPtrConst().composition;
    }

    pub fn window(self: *const Platform) *anyopaque {
        return self.winPtrConst().window();
    }

    pub fn pixelSize(self: *const Platform) [2]u32 {
        return self.winPtrConst().pixelSize();
    }

    pub fn logicalSize(self: *const Platform) [2]u32 {
        return self.winPtrConst().logicalSize();
    }

    pub fn setClipboardText(self: *Platform, text: []const u8) bool {
        return self.winPtr().setClipboardText(text);
    }

    pub fn getClipboardText(self: *Platform) ![:0]u8 {
        return self.winPtr().getClipboardText();
    }

    pub fn setCaretArea(self: *Platform, x: i32, y: i32, h: i32) void {
        self.winPtr().setCaretArea(x, y, h);
    }

    pub fn videoDriver() []const u8 {
        return sdl.Window.videoDriver();
    }
};

const testing = std.testing;

test "adapter maps keys, bindings, text and suppression" {
    var platform = Platform{ .win = .{ .allocator = testing.allocator, .window_ptr = undefined } };
    var events: std.ArrayList(harness.InputEvent) = .empty;
    defer events.deinit(testing.allocator);

    const raw = [_]sdl.Event{
        .{ .key_down = .{ .key = sdl.c.SDLK_BACKSPACE, .mod = sdl.c.SDL_KMOD_NONE } },
        .{ .text = "a" },
        .{ .key_up = .{ .key = sdl.c.SDLK_BACKSPACE, .mod = sdl.c.SDL_KMOD_NONE } },
        .{ .key_down = .{ .key = sdl.c.SDLK_S, .mod = sdl.c.SDL_KMOD_CTRL } },
    };
    platform.translate(&raw, &events);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    try testing.expectEqual(harness.InputEvent.backspace, events.items[0]);
    try testing.expectEqualStrings("a", events.items[1].insert_text);
    try testing.expectEqual(harness.InputEvent.save, events.items[2]);

    // A user binding claims the key and suppresses the matching text event.
    platform.bindings = &.{.{ .key = sdl.c.SDLK_G, .modifiers = sdl.c.SDL_KMOD_NONE, .event = .save, .vim_mode = "any", .language = "any" }};
    events.clearRetainingCapacity();
    const bound = [_]sdl.Event{
        .{ .key_down = .{ .key = sdl.c.SDLK_G, .mod = sdl.c.SDL_KMOD_NONE } },
        .{ .text = "g" },
        .{ .key_up = .{ .key = sdl.c.SDLK_G, .mod = sdl.c.SDL_KMOD_NONE } },
    };
    platform.translate(&bound, &events);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    try testing.expectEqual(harness.InputEvent.save, events.items[0]);

    // An active IME composition swallows mapped keys; text still arrives.
    platform.win.composition.text = "x";
    platform.win.composition.cursor = 1;
    events.clearRetainingCapacity();
    const composing = [_]sdl.Event{
        .{ .key_down = .{ .key = sdl.c.SDLK_BACKSPACE, .mod = sdl.c.SDL_KMOD_NONE } },
        .{ .text = "x" },
    };
    platform.translate(&composing, &events);
    try testing.expectEqual(@as(usize, 2), events.items.len);
    try testing.expectEqual(harness.InputEvent.backspace, events.items[0]);
    try testing.expectEqualStrings("x", events.items[1].insert_text);
}
