//! modes — several live "big modes" in one window.
//!
//! The editor and the reverse-engineering surface are whole programs with
//! their own frame loop. The host runs each one on a fiber and parks it at
//! the end of every frame, so an inactive mode keeps all of its state while
//! the active mode owns the window, input, and GPU submission. The tab strip
//! is drawn by the active mode (it owns the batcher/font) and its clicks are
//! handled before the mode sees them.
//!
//! Linux-only: the scheduler is POSIX ucontext. Elsewhere `available` is
//! false and every entry point is a no-op, so callers stay platform-neutral.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform/sdl.zig");
const gpu = @import("../gpu/root.zig");
const outline = @import("../text/outline.zig");
const shape = @import("../text/shape.zig");
const ui_batcher = @import("../ui/batcher.zig");
const InputEvent = @import("../core/harness.zig").InputEvent;

pub const available = builtin.os.tag == .linux;

const fiber = if (available) @import("fiber.zig") else struct {
    pub const Fiber = struct {};
    pub const Root = struct {};
};

pub const Kind = enum { editor, reverse };

pub const Mode = struct {
    kind: Kind,
    cwd: []u8,
    /// Binary/project the mode was spawned from (RE), if any.
    open: ?[]u8 = null,
    label: []u8,
    fiber: ?*fiber.Fiber = null,
    outlines: []const outline.Curve = &.{},
    done: bool = false,
    failure: ?anyerror = null,
};

pub const Surface = struct {
    window: *platform.Window,
    renderer: *gpu.Renderer,
};

/// Installed by `main`: the mode's entry point plus the process context it
/// needs (allocator, io, environment, launch options).
pub const Runner = *const fn (ctx: *anyopaque, mode: *const Mode) anyerror!void;
pub const Runners = struct {
    ctx: *anyopaque,
    editor: Runner,
    reverse: Runner,
};

pub const Pointer = enum { ignored, hover_changed, consumed };

const max_tabs = 16;
const tab_margin: f32 = 10;

const tab_active: [4]u8 = .{ 0x2b, 0x33, 0x40, 255 };
const tab_idle: [4]u8 = .{ 0x1b, 0x20, 0x28, 235 };
const tab_hover: [4]u8 = .{ 0x24, 0x2b, 0x36, 245 };
const tab_text: [4]u8 = .{ 0xe8, 0xe8, 0xec, 255 };
const tab_muted: [4]u8 = .{ 0x8a, 0x93, 0xa3, 255 };
const tab_accent: [4]u8 = .{ 0x7a, 0xb8, 0xf0, 255 };

const Host = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    runners: Runners,
    modes: std.ArrayList(*Mode) = .empty,
    active: usize = 0,
    running: ?*Mode = null,
    root: fiber.Root = .{},
    surface: ?Surface = null,
    active_outlines: ?[]const outline.Curve = null,
    cwd: ?[]u8 = null,
    tabs: [max_tabs]ui_batcher.Rect = undefined,
    buttons: [2]ui_batcher.Rect = undefined,
    tab_count: usize = 0,
    hover: ?usize = null,
    /// Bumped whenever the tab set or the active tab changes; the editor
    /// mixes it into its build fingerprint so a switch cannot leave a stale
    /// strip on screen.
    tab_epoch: u64 = 0,

    fn spawn(self: *Host, kind: Kind, open_path: ?[]const u8) bool {
        self.spawnFallible(kind, open_path) catch |err| {
            std.debug.print("nitro: cannot start {s} tab: {s}\n", .{ kindName(kind), @errorName(err) });
            return false;
        };
        return true;
    }

    fn spawnFallible(self: *Host, kind: Kind, open_path: ?[]const u8) !void {
        if (self.modes.items.len >= max_tabs) return error.TabLimit;
        const owned_cwd = if (open_path == null)
            try std.process.currentPathAlloc(self.io, self.allocator)
        else
            null;
        defer if (owned_cwd) |path| self.allocator.free(path);
        const cwd_src = if (open_path) |path| std.fs.path.dirname(path) orelse path else owned_cwd.?;
        const cwd = try self.allocator.dupe(u8, cwd_src);
        errdefer self.allocator.free(cwd);
        const open = if (open_path) |path| try self.allocator.dupe(u8, path) else null;
        errdefer if (open) |path| self.allocator.free(path);
        const base = if (open) |path| std.fs.path.basename(path) else std.fs.path.basename(cwd);
        const label = try std.fmt.allocPrint(self.allocator, "{s}  {s}", .{
            if (kind == .editor) "EDITOR" else "RE",
            if (base.len == 0) cwd else base,
        });
        errdefer self.allocator.free(label);
        const mode = try self.allocator.create(Mode);
        errdefer self.allocator.destroy(mode);
        mode.* = .{ .kind = kind, .cwd = cwd, .open = open, .label = label };
        const mode_fiber = try fiber.create(self.allocator, &self.root, modeEntry, mode);
        errdefer fiber.destroy(self.allocator, mode_fiber);
        mode.fiber = mode_fiber;
        try self.modes.append(self.allocator, mode);
        self.active = self.modes.items.len - 1;
        self.tab_epoch +%= 1;
    }

    fn remove(self: *Host, index: usize) void {
        const mode = self.modes.orderedRemove(index);
        if (mode.fiber) |f| fiber.destroy(self.allocator, f);
        self.allocator.free(mode.cwd);
        if (mode.open) |path| self.allocator.free(path);
        self.allocator.free(mode.label);
        self.allocator.destroy(mode);
        if (self.active > index) self.active -= 1;
        if (self.active >= self.modes.items.len) self.active = self.modes.items.len - 1;
        self.tab_epoch +%= 1;
    }

    fn enterCwd(self: *Host, mode: *const Mode) void {
        if (self.cwd) |current| {
            if (std.mem.eql(u8, current, mode.cwd)) return;
        }
        std.process.setCurrentPath(self.io, mode.cwd) catch |err| {
            std.debug.print("nitro: cannot enter {s}: {s}\n", .{ mode.cwd, @errorName(err) });
            return;
        };
        if (self.cwd) |old| self.allocator.free(old);
        self.cwd = self.allocator.dupe(u8, mode.cwd) catch null;
    }

    fn useOutlines(self: *Host, mode: *const Mode) void {
        if (mode.outlines.len == 0) return;
        const gpu_surface = self.surface orelse return;
        if (self.active_outlines) |current| {
            if (current.ptr == mode.outlines.ptr and current.len == mode.outlines.len) return;
        }
        gpu_surface.renderer.setOutlines(mode.outlines) catch |err| {
            std.debug.print("nitro: font table switch failed: {s}\n", .{@errorName(err)});
            return;
        };
        self.active_outlines = mode.outlines;
    }

    fn deinit(self: *Host) void {
        for (self.modes.items) |mode| {
            if (mode.fiber) |f| fiber.destroy(self.allocator, f);
            self.allocator.free(mode.cwd);
            if (mode.open) |path| self.allocator.free(path);
            self.allocator.free(mode.label);
            self.allocator.destroy(mode);
        }
        self.modes.deinit(self.allocator);
        if (self.cwd) |cwd| self.allocator.free(cwd);
    }

    fn hitAt(self: *const Host, x: f32, y: f32) ?usize {
        if (hitTest(self.tabs[0..self.tab_count], self.tab_count, x, y)) |index| return index;
        return hitTest(self.buttons[0..2], self.tab_count, x, y);
    }
};

var host_instance: ?*Host = null;

pub fn hosted() bool {
    return host_instance != null;
}

pub fn surface() ?Surface {
    if (comptime available) {
        if (host_instance) |host| return host.surface;
    }
    return null;
}

/// Called by the first mode after it created the window and renderer. Later
/// modes borrow this surface instead of opening a second one.
pub fn publishSurface(window: *platform.Window, renderer: *gpu.Renderer) void {
    if (comptime available) {
        if (host_instance) |host| {
            if (host.surface == null) host.surface = .{ .window = window, .renderer = renderer };
        }
    }
}

/// The mode's exact curve table, uploaded on switch. A hosted mode never
/// uploads through the renderer itself.
pub fn publishOutlines(curves: []const outline.Curve) !void {
    if (comptime available) {
        const host = host_instance orelse return;
        const mode = host.running orelse return;
        mode.outlines = curves;
        const surface_now = host.surface orelse return;
        try surface_now.renderer.setOutlines(curves);
        host.active_outlines = curves;
    }
}

/// Records the table without touching the GPU (used right after a mode's own
/// first upload).
pub fn registerOutlines(curves: []const outline.Curve) void {
    if (comptime available) {
        const host = host_instance orelse return;
        const mode = host.running orelse return;
        mode.outlines = curves;
        host.active_outlines = curves;
    }
}

/// Sets the folder a newly spawned tab starts in. The running mode's cwd and
/// the process cwd move together, so its terminals and pickers agree.
pub fn setCwd(dir: []const u8) void {
    if (comptime available) {
        const host = host_instance orelse return;
        const mode = host.running orelse return;
        const copy = host.allocator.dupe(u8, dir) catch return;
        host.allocator.free(mode.cwd);
        mode.cwd = copy;
        if (host.modes.items[host.active] == mode) host.enterCwd(mode);
    }
}

pub fn spawn(kind: Kind, open_path: ?[]const u8) bool {
    if (comptime available) {
        const host = host_instance orelse return false;
        return host.spawn(kind, open_path);
    }
    return false;
}

/// Changes whenever tabs are added, removed, or switched.
pub fn signature() u64 {
    if (comptime available) {
        const host = host_instance orelse return 0;
        return host.tab_epoch;
    }
    return 0;
}

/// Called once per mode frame, after that frame was presented.
pub fn park() void {
    if (comptime available) {
        if (host_instance == null) return;
        fiber.park();
    }
}

fn kindName(kind: Kind) []const u8 {
    return if (kind == .editor) "editor" else "reverse";
}

fn modeEntry(arg: ?*anyopaque) callconv(.c) void {
    const mode: *Mode = @ptrCast(@alignCast(arg.?));
    const host = host_instance orelse return;
    const runner = switch (mode.kind) {
        .editor => host.runners.editor,
        .reverse => host.runners.reverse,
    };
    runner(host.runners.ctx, mode) catch |err| {
        mode.failure = err;
        std.debug.print("nitro: {s} tab ended: {s}\n", .{ kindName(mode.kind), @errorName(err) });
    };
    mode.done = true;
}

fn runHosted(allocator: std.mem.Allocator, io: std.Io, runners: Runners, initial: Kind) !void {
    var host: Host = .{ .allocator = allocator, .io = io, .runners = runners };
    host_instance = &host;
    defer {
        host_instance = null;
        host.deinit();
    }
    if (!host.spawn(initial, null)) return error.ModeSpawnFailed;
    while (true) {
        if (host.modes.items.len == 0) return;
        if (host.active >= host.modes.items.len) host.active = host.modes.items.len - 1;
        const index = host.active;
        const mode = host.modes.items[index];
        if (mode.done) {
            // Index 0 owns the window; its exit closes the application.
            if (index == 0) {
                if (mode.failure) |err| return err;
                return;
            }
            host.remove(index);
            continue;
        }
        host.enterCwd(mode);
        host.useOutlines(mode);
        host.running = mode;
        fiber.switchTo(&host.root, mode.fiber.?);
        host.running = null;
        if (mode.done) {
            if (index == 0) {
                if (mode.failure) |err| return err;
                return;
            }
            host.remove(index);
        }
    }
}

/// Runs `initial` plus every tab spawned from it until the owning mode exits.
pub fn run(allocator: std.mem.Allocator, io: std.Io, runners: Runners, initial: Kind) !void {
    if (comptime available) {
        return runHosted(allocator, io, runners, initial);
    } else {
        return error.ModeTabsUnsupported;
    }
}

fn textWidth(arena: std.mem.Allocator, font: *outline.Font, text: []const u8) f32 {
    const cps = shape.decode(arena, text) catch return 0;
    return shape.runWidth(font, cps, &.{}) catch 0;
}

fn drawLabel(
    arena: std.mem.Allocator,
    batcher: *ui_batcher.Batcher,
    font: *outline.Font,
    text: []const u8,
    x: f32,
    baseline: f32,
    color: [4]u8,
) void {
    const cps = shape.decode(arena, text) catch return;
    const placed = shape.layoutLine(arena, font, cps, x, baseline) catch return;
    for (placed) |p| {
        if (p.glyph.curve_count == 0 or p.glyph.width <= 0 or p.glyph.height <= 0) continue;
        batcher.glyph(
            .{ .x = p.x, .y = p.y, .w = p.glyph.width, .h = p.glyph.height },
            p.glyph.curve_first,
            p.glyph.curve_count,
            color,
        );
    }
}

/// The right-edge tab column. The caller owns the batcher and font because
/// the strip is part of that mode's frame (and its fingerprint).
pub fn draw(
    arena: std.mem.Allocator,
    batcher: *ui_batcher.Batcher,
    font: *outline.Font,
    font_px: u32,
    width: f32,
    height: f32,
) void {
    if (comptime available) {
        const host = host_instance orelse return;
        host.tab_count = @min(host.modes.items.len, max_tabs);
        if (host.tab_count == 0) return;
        _ = height;
        font.setPixelHeight(@floatFromInt(font_px));
        const tab_h = @max(@as(f32, 24), @as(f32, @floatFromInt(font_px)) * 1.9);
        var widest: f32 = 96;
        for (host.modes.items[0..host.tab_count]) |mode|
            widest = @max(widest, textWidth(arena, font, mode.label) + 22);
        const strip_w = @min(widest, @max(@as(f32, 120), width * 0.45));
        const x = width - strip_w - tab_margin;
        var y = tab_margin;
        for (host.modes.items[0..host.tab_count], 0..) |mode, index| {
            const rect: ui_batcher.Rect = .{ .x = x, .y = y, .w = strip_w, .h = tab_h };
            host.tabs[index] = rect;
            const active = index == host.active;
            batcher.quad(rect, if (active) tab_active else if (host.hover != null and host.hover.? == index) tab_hover else tab_idle);
            if (active) batcher.quad(.{ .x = rect.x, .y = rect.y, .w = 3, .h = rect.h }, tab_accent);
            batcher.pushScissor(.{ .x = rect.x + 8, .y = rect.y, .w = rect.w - 12, .h = rect.h });
            drawLabel(arena, batcher, font, mode.label, rect.x + 12, rect.y + tab_h * 0.66, if (active) tab_text else tab_muted);
            batcher.popScissor();
            y += tab_h + 4;
        }
        const spawn_labels = [_][]const u8{ "+ editor", "+ reverse" };
        for (spawn_labels, 0..) |label, index| {
            const rect: ui_batcher.Rect = .{ .x = x, .y = y + 8 + @as(f32, @floatFromInt(index)) * (tab_h * 0.8 + 4), .w = strip_w, .h = tab_h * 0.8 };
            host.buttons[index] = rect;
            const hovered = host.hover != null and host.hover.? == host.tab_count + index;
            batcher.quad(rect, if (hovered) tab_hover else tab_idle);
            drawLabel(arena, batcher, font, label, rect.x + 12, rect.y + rect.h * 0.7, tab_muted);
        }
    }
}

/// Pointer events in window coordinates. `scale` converts them to drawable
/// pixels (the strip is laid out in drawable pixels).
pub fn handlePointer(event: InputEvent, scale: f32) Pointer {
    if (comptime available) {
        const host = host_instance orelse return .ignored;
        if (host.tab_count == 0) return .ignored;
        switch (event) {
            .mouse_motion => |mouse| {
                const next = host.hitAt(mouse.x * scale, mouse.y * scale);
                if (next == host.hover) return .ignored;
                host.hover = next;
                return .hover_changed;
            },
            .mouse_button_down => |mouse| {
                if (mouse.button != 1) return .ignored;
                const hit = host.hitAt(mouse.x * scale, mouse.y * scale) orelse return .ignored;
                if (hit < host.tab_count) {
                    if (host.active != hit) host.tab_epoch +%= 1;
                    host.active = hit;
                } else if (hit == host.tab_count) {
                    _ = host.spawn(.editor, null);
                } else {
                    _ = host.spawn(.reverse, null);
                }
                return .consumed;
            },
            .mouse_button_up => |mouse| {
                if (mouse.button != 1) return .ignored;
                if (host.hitAt(mouse.x * scale, mouse.y * scale) != null) return .consumed;
            },
            else => {},
        }
    }
    return .ignored;
}

fn hitTest(rects: []const ui_batcher.Rect, offset: usize, x: f32, y: f32) ?usize {
    for (rects, 0..) |rect, index| {
        if (x >= rect.x and x <= rect.x + rect.w and y >= rect.y and y <= rect.y + rect.h)
            return offset + index;
    }
    return null;
}

const testing = std.testing;

const TestCtx = struct {
    editor_runs: usize = 0,
    reverse_runs: usize = 0,
    spawned: bool = false,
};

fn testEditor(ctx_ptr: *anyopaque, _: *const Mode) anyerror!void {
    const ctx: *TestCtx = @ptrCast(@alignCast(ctx_ptr));
    ctx.editor_runs += 1;
    if (!ctx.spawned) {
        ctx.spawned = true;
        try testing.expect(spawn(.reverse, null));
    }
    park();
    park();
}

fn testReverse(ctx_ptr: *anyopaque, _: *const Mode) anyerror!void {
    const ctx: *TestCtx = @ptrCast(@alignCast(ctx_ptr));
    ctx.reverse_runs += 1;
    park();
}

test "host switches to a spawned mode and back after it finishes" {
    if (!available) return error.SkipZigTest;
    var ctx: TestCtx = .{};
    try run(testing.allocator, testing.io, .{
        .ctx = @ptrCast(&ctx),
        .editor = testEditor,
        .reverse = testReverse,
    }, .editor);
    try testing.expectEqual(@as(usize, 1), ctx.editor_runs);
    try testing.expectEqual(@as(usize, 1), ctx.reverse_runs);
}

test "tab hit testing follows the drawn rectangles" {
    const rects = [_]ui_batcher.Rect{
        .{ .x = 100, .y = 10, .w = 120, .h = 30 },
        .{ .x = 100, .y = 44, .w = 120, .h = 30 },
    };
    try testing.expectEqual(@as(?usize, 0), hitTest(&rects, 0, 120, 20));
    try testing.expectEqual(@as(?usize, 1), hitTest(&rects, 0, 220, 50));
    try testing.expectEqual(@as(?usize, 2), hitTest(&rects, 1, 150, 45));
    try testing.expectEqual(@as(?usize, null), hitTest(&rects, 0, 99, 20));
}
