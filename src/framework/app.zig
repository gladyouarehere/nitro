//! framework/app — one window + GPU renderer + UI batcher + font.
//!
//! This is the ready-made composition for a graphical program: create an
//! `App`, loop `begin` → draw into `app.batcher` → `present`, and read input
//! from `Frame.events`. The editor does not use this loop (its frame is 17k
//! lines of editor policy), but it consumes the same window, renderer,
//! batcher, font and pacing modules, so all three programs share one stack.
//!
//! A mode tab (`modes.zig`) borrows the first mode's window and renderer:
//! `initHosted` builds the per-program font/batcher and leaves the surface
//! owned by that first mode.

const std = @import("std");
const gpu = @import("../gpu/root.zig");
const ui = @import("../ui/root.zig");
const outline = @import("../text/outline.zig");
const platform = @import("../platform/sdl.zig");
const pacing = @import("pacing.zig");
const modes = @import("modes.zig");

pub const Options = struct {
    title: []const u8 = "nitro app",
    window_size: ?[2]u32 = null,
    /// TTF bytes. The font copies what it needs; the caller keeps ownership.
    font_bytes: []const u8,
    font_px: u32 = 16,
    renderer: gpu.Options = .{},
    clear_color: [4]f32 = .{ 0.07, 0.07, 0.09, 1.0 },
};

pub const Frame = struct {
    /// Input for this frame. `.text` slices borrow `app.text_buf` until the
    /// next `begin`.
    events: []const platform.Event,
    /// Drawable size in pixels.
    width: f32,
    height: f32,
    dt_s: f32,
    quit: bool = false,
    resized: bool = false,
};

pub const App = struct {
    allocator: std.mem.Allocator,
    window: platform.Window,
    renderer: gpu.Renderer,
    font: outline.Font,
    batcher: ui.batcher.Batcher,
    /// Heap-owned so the batcher's allocator pointer survives `App` moves.
    arena: *std.heap.ArenaAllocator,
    /// Set for a hosted mode: this program uses the first mode's surface and
    /// must not destroy it.
    borrowed_window: ?*platform.Window = null,
    borrowed_renderer: ?*gpu.Renderer = null,
    events: std.ArrayList(platform.Event) = .empty,
    text_buf: std.ArrayList(u8) = .empty,
    clear_color: [4]f32,
    previous_ns: u64 = 0,
    next_frame_target_ns: u64 = 0,
    vsync_hz: f32 = 60,

    pub fn init(allocator: std.mem.Allocator, options: Options) !App {
        var window = try platform.Window.init(allocator, .{ .title = options.title, .size = options.window_size });
        errdefer window.deinit();
        var renderer = try gpu.Renderer.init(allocator, window.window(), options.renderer);
        errdefer renderer.deinit();
        var font = try outline.Font.init(allocator, options.font_bytes, options.font_px);
        errdefer font.deinit();
        // A hosted mode publishes its table through the mode host instead.
        if (!modes.hosted()) try renderer.uploadOutlines(font.curves);
        const arena = try makeArena(allocator);
        return .{
            .allocator = allocator,
            .window = window,
            .renderer = renderer,
            .font = font,
            .batcher = ui.batcher.Batcher.init(arena.allocator()),
            .arena = arena,
            .clear_color = options.clear_color,
        };
    }

    /// A second program in an existing window. The window/renderer belong to
    /// the mode that opened them; this App owns only its font and batch.
    pub fn initHosted(
        allocator: std.mem.Allocator,
        options: Options,
        window: *platform.Window,
        renderer: *gpu.Renderer,
    ) !App {
        var font = try outline.Font.init(allocator, options.font_bytes, options.font_px);
        errdefer font.deinit();
        const arena = try makeArena(allocator);
        return .{
            .allocator = allocator,
            .window = undefined,
            .renderer = undefined,
            .borrowed_window = window,
            .borrowed_renderer = renderer,
            .font = font,
            .batcher = ui.batcher.Batcher.init(arena.allocator()),
            .arena = arena,
            .clear_color = options.clear_color,
        };
    }

    fn makeArena(allocator: std.mem.Allocator) !*std.heap.ArenaAllocator {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        return arena;
    }

    pub fn winPtr(self: *App) *platform.Window {
        return self.borrowed_window orelse &self.window;
    }

    pub fn rendererPtr(self: *App) *gpu.Renderer {
        return self.borrowed_renderer orelse &self.renderer;
    }

    pub fn deinit(self: *App) void {
        self.batcher.deinit();
        self.events.deinit(self.allocator);
        self.text_buf.deinit(self.allocator);
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.font.deinit();
        if (self.borrowed_renderer == null) self.renderer.deinit();
        if (self.borrowed_window == null) self.window.deinit();
    }

    /// Pumps input, handles resize/device loss, and resets the per-frame arena
    /// and batcher. Draw into `self.batcher` after this returns.
    pub fn begin(self: *App) !Frame {
        const now = gpu.monotonicNowNs();
        const dt_s: f32 = if (self.previous_ns == 0)
            0
        else
            @as(f32, @floatFromInt(now - self.previous_ns)) / 1e9;
        self.previous_ns = now;

        self.events.clearRetainingCapacity();
        self.text_buf.clearRetainingCapacity();
        const win = self.winPtr();
        const pumped = win.pump(&self.events, &self.text_buf);
        if (pumped.display_changed) {
            if (displayRefreshHz(win)) |hz| {
                self.vsync_hz = hz;
                self.next_frame_target_ns = 0;
            }
        }
        const renderer = self.rendererPtr();
        if (pumped.resized) {
            renderer.recreate() catch |err| switch (err) {
                error.DeviceLost => try renderer.uploadOutlines(self.font.curves),
                else => return err,
            };
        }
        _ = self.arena.reset(.retain_capacity);
        self.batcher.reset();
        const pixels = win.pixelSize();
        return .{
            .events = self.events.items,
            .width = @floatFromInt(@max(pixels[0], 1)),
            .height = @floatFromInt(@max(pixels[1], 1)),
            .dt_s = dt_s,
            .quit = pumped.quit,
            .resized = pumped.resized,
        };
    }

    /// Finishes the batch and presents. Device loss re-uploads the font
    /// outline table before returning the error. `scene` selects the
    /// depth-tested 3D pass.
    pub fn present(self: *App, scene: ?gpu.Scene) !void {
        const batch = try self.batcher.finish();
        const renderer = self.rendererPtr();
        if (scene) |value| {
            renderer.drawScene(value, batch, self.clear_color) catch |err| {
                try self.recover(err);
                return err;
            };
        } else {
            renderer.draw(batch, self.clear_color) catch |err| {
                try self.recover(err);
                return err;
            };
        }
    }

    fn recover(self: *App, err: anyerror) !void {
        if (err != error.DeviceLost) return;
        // The renderer recovered internally; device-scoped uploads died with
        // the old device, so restore the immutable outline table.
        try self.rendererPtr().uploadOutlines(self.font.curves);
    }

    /// How long the loop may block before the next refresh. Assign it to
    /// `app.winPtr().idle_wait_ms` (the demo shows the two-line loop).
    pub fn pace(self: *App) i32 {
        return pacing.paceFrame(&self.next_frame_target_ns, gpu.monotonicNowNs(), pacing.refreshPeriodNs(self.vsync_hz));
    }
};

fn displayRefreshHz(window: *const platform.Window) ?f32 {
    const c = platform.c;
    const display_id = c.SDL_GetDisplayForWindow(window.window_ptr);
    const mode = c.SDL_GetCurrentDisplayMode(display_id) orelse return null;
    if (mode.*.refresh_rate > 0) return mode.*.refresh_rate;
    return null;
}
