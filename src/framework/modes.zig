//! modes — several live "big modes" in one window.
//!
//! The editor and the reverse-engineering surface are whole programs with
//! their own frame loop. The host runs each one on a fiber and parks it at
//! the end of every frame, so an inactive mode keeps all of its state while
//! the active mode owns the window, input, and GPU submission. The top-right
//! Programs menu is drawn by the active mode (it owns the batcher/font) and
//! its clicks, hover and Shift+Alt shortcuts are handled before the mode sees
//! them.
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
    /// Host clock stamp of the last activation; the Shift+Alt shortcut for a
    /// program returns to the tab with the newest stamp of that kind.
    activated_at: u64 = 0,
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

pub const Handled = enum { ignored, hover_changed, consumed };

const Hit = union(enum) { button, row: usize };

const max_tabs = 16;
const menu_margin: f32 = 10;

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
    menu_button: ui_batcher.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    menu_rows: [max_tabs]ui_batcher.Rect = undefined,
    menu_open: bool = false,
    tab_count: usize = 0,
    hover_row: ?usize = null,
    hover_button: bool = false,
    activation_clock: u64 = 0,
    /// Bumped whenever the tab set or the active tab changes; the editor
    /// mixes it into its build fingerprint so a switch cannot leave a stale
    /// menu on screen.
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
            if (kind == .editor) "Editor" else "Reverse",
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
        self.activateIndex(self.modes.items.len - 1);
    }

    fn activateIndex(self: *Host, index: usize) void {
        self.activation_clock +%= 1;
        self.modes.items[index].activated_at = self.activation_clock;
        if (self.active != index) self.tab_epoch +%= 1;
        self.active = index;
    }

    /// The tab a program's shortcut returns to: the most recently activated
    /// one of that kind, or null when the program is not open yet.
    fn lastOfKind(self: *const Host, kind: Kind) ?usize {
        var found: ?usize = null;
        for (self.modes.items, 0..) |mode, index| {
            if (mode.kind != kind) continue;
            if (found == null or mode.activated_at >= self.modes.items[found.?].activated_at)
                found = index;
        }
        return found;
    }

    fn activateProgram(self: *Host, kind: Kind) void {
        self.menu_open = false;
        if (self.lastOfKind(kind)) |index| {
            self.activateIndex(index);
            return;
        }
        _ = self.spawn(kind, null);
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

    fn hitAt(self: *const Host, x: f32, y: f32) ?Hit {
        if (insideRect(self.menu_button, x, y)) return .button;
        if (!self.menu_open) return null;
        for (self.menu_rows[0..self.tab_count], 0..) |rect, index| {
            if (insideRect(rect, x, y)) return .{ .row = index };
        }
        return null;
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

fn keybind(kind: Kind) []const u8 {
    return if (kind == .editor) "Shift+Alt+E" else "Shift+Alt+R";
}

/// The top-right Programs menu. One button names the menu; opening it lists
/// every live program, and the row its Shift+Alt shortcut returns to shows the
/// shortcut on the row's right edge.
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
        const row_h = @max(@as(f32, 24), @as(f32, @floatFromInt(font_px)) * 1.9);
        const button_w = textWidth(arena, font, "Programs") + 26;
        const button: ui_batcher.Rect = .{
            .x = width - button_w - menu_margin,
            .y = menu_margin,
            .w = button_w,
            .h = row_h,
        };
        host.menu_button = button;
        const button_hot = host.menu_open or host.hover_button;
        batcher.quad(button, if (button_hot) tab_hover else tab_idle);
        drawLabel(arena, batcher, font, "Programs", button.x + 13, button.y + row_h * 0.68, if (button_hot) tab_text else tab_muted);
        if (!host.menu_open) return;

        var panel_w: f32 = 200;
        for (host.modes.items[0..host.tab_count]) |mode| {
            const row_w = textWidth(arena, font, mode.label) + textWidth(arena, font, keybind(mode.kind)) + 46;
            panel_w = @max(panel_w, row_w);
        }
        panel_w = @min(panel_w, @max(@as(f32, 200), width - 2 * menu_margin));
        const panel_x = width - panel_w - menu_margin;
        const panel_y = button.y + row_h + 4;
        const panel_h = row_h * @as(f32, @floatFromInt(host.tab_count)) + 8;
        batcher.quad(.{ .x = panel_x, .y = panel_y, .w = panel_w, .h = panel_h }, tab_idle);
        batcher.pushScissor(.{ .x = panel_x, .y = panel_y, .w = panel_w, .h = panel_h });
        for (host.modes.items[0..host.tab_count], 0..) |mode, index| {
            const rect: ui_batcher.Rect = .{
                .x = panel_x + 4,
                .y = panel_y + 4 + row_h * @as(f32, @floatFromInt(index)),
                .w = panel_w - 8,
                .h = row_h,
            };
            host.menu_rows[index] = rect;
            const active = index == host.active;
            if (active) {
                batcher.quad(rect, tab_active);
                batcher.quad(.{ .x = rect.x, .y = rect.y, .w = 3, .h = rect.h }, tab_accent);
            } else if (host.hover_row == index) {
                batcher.quad(rect, tab_hover);
            }
            drawLabel(arena, batcher, font, mode.label, rect.x + 10, rect.y + row_h * 0.68, if (active) tab_text else tab_muted);
            if (host.lastOfKind(mode.kind) == index) {
                const shortcut = keybind(mode.kind);
                const shortcut_w = textWidth(arena, font, shortcut);
                drawLabel(arena, batcher, font, shortcut, rect.x + rect.w - 10 - shortcut_w, rect.y + row_h * 0.68, tab_muted);
            }
        }
        batcher.popScissor();
    }
}

fn insideRect(rect: ui_batcher.Rect, x: f32, y: f32) bool {
    return x >= rect.x and x <= rect.x + rect.w and y >= rect.y and y <= rect.y + rect.h;
}

/// Window events before the mode sees them: the Programs menu owns its button,
/// its open rows, and the two program shortcuts. `scale` converts logical
/// pointer coordinates to the drawable pixels the menu is laid out in.
pub fn handleEvent(event: InputEvent, scale: f32) Handled {
    if (comptime available) {
        const host = host_instance orelse return .ignored;
        switch (event) {
            .program_editor => {
                host.activateProgram(.editor);
                return .consumed;
            },
            .program_reverse => {
                host.activateProgram(.reverse);
                return .consumed;
            },
            .mouse_motion => |mouse| {
                const hit = host.hitAt(mouse.x * scale, mouse.y * scale);
                const row: ?usize = if (hit) |value| switch (value) {
                    .button => null,
                    .row => |index| index,
                } else null;
                const button = hit != null and std.meta.activeTag(hit.?) == .button;
                if (row == host.hover_row and button == host.hover_button) return .ignored;
                host.hover_row = row;
                host.hover_button = button;
                return .hover_changed;
            },
            .mouse_button_down => |mouse| {
                if (mouse.button != 1) return .ignored;
                if (host.hitAt(mouse.x * scale, mouse.y * scale)) |hit| {
                    switch (hit) {
                        .button => host.menu_open = !host.menu_open,
                        .row => |index| {
                            host.menu_open = false;
                            host.activateIndex(index);
                        },
                    }
                    return .consumed;
                }
                if (host.menu_open) {
                    // Clicking outside an open menu dismisses it without
                    // acting on whatever the mode has underneath.
                    host.menu_open = false;
                    return .consumed;
                }
            },
            .mouse_button_up => |mouse| {
                if (mouse.button != 1) return .ignored;
                if (host.menu_open or host.hitAt(mouse.x * scale, mouse.y * scale) != null)
                    return .consumed;
            },
            else => {},
        }
    }
    return .ignored;
}

fn hitTest(rects: []const ui_batcher.Rect, offset: usize, x: f32, y: f32) ?usize {
    for (rects, 0..) |rect, index| {
        if (insideRect(rect, x, y)) return offset + index;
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

test "a program shortcut returns to the most recently activated tab of that kind" {
    var host: Host = .{ .allocator = testing.allocator, .io = testing.io, .runners = undefined };
    defer host.modes.deinit(testing.allocator);
    var first = Mode{ .kind = .editor, .cwd = @constCast("a"), .label = @constCast("a") };
    var second = Mode{ .kind = .editor, .cwd = @constCast("b"), .label = @constCast("b") };
    var other = Mode{ .kind = .reverse, .cwd = @constCast("c"), .label = @constCast("c") };
    try host.modes.append(testing.allocator, &first);
    try host.modes.append(testing.allocator, &second);
    try host.modes.append(testing.allocator, &other);
    first.activated_at = 2;
    second.activated_at = 5;
    other.activated_at = 9;
    try testing.expectEqual(@as(?usize, 1), host.lastOfKind(.editor));
    try testing.expectEqual(@as(?usize, 2), host.lastOfKind(.reverse));
    second.activated_at = 1;
    try testing.expectEqual(@as(?usize, 0), host.lastOfKind(.editor));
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
