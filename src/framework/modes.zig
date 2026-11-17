//! modes — several live "big modes" in one window.
//!
//! The editor and the reverse-engineering surface are whole programs with
//! their own frame loop. The host runs each one on a fiber and parks it at
//! the end of every frame, so an inactive mode keeps all of its state while
//! the active mode controls input and GPU submission on the host's surface. The top-right
//! menu bar (Programs / Running) is drawn by the active mode (it owns the
//! batcher/font) and its clicks, hover and Shift+Alt shortcuts are handled
//! before the mode sees them.
//!
//! Linux-only: the scheduler is POSIX ucontext. Elsewhere `available` is
//! false; the host run entry point reports ModeTabsUnsupported.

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
    /// Folder shown in the Running menu to tell instances apart.
    label: []u8,
    fiber: ?*fiber.Fiber = null,
    outlines: []const outline.Curve = &.{},
    done: bool = false,
    failure: ?anyerror = null,
    quit_pending: bool = false,
    resume_failure: ?anyerror = null,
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

const Menu = enum { none, programs, running };
const Hit = union(enum) { top: Menu, row: usize };

const max_tabs = 16;
const menu_margin: f32 = 10;
/// Programs lists every program (open or not); Running lists the live tabs.
const program_rows = 2;

const tab_active: [4]u8 = .{ 0x2b, 0x33, 0x40, 255 };
const tab_idle: [4]u8 = .{ 0x1b, 0x20, 0x28, 235 };
const tab_hover: [4]u8 = .{ 0x24, 0x2b, 0x36, 245 };
const tab_text: [4]u8 = .{ 0xe8, 0xe8, 0xec, 255 };
const tab_muted: [4]u8 = .{ 0x8a, 0x93, 0xa3, 255 };
const tab_accent: [4]u8 = .{ 0x7a, 0xb8, 0xf0, 255 };
const tab_border: [4]u8 = .{ 0x3c, 0x46, 0x58, 255 };

const Host = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    runners: Runners,
    modes: std.ArrayList(*Mode) = .empty,
    active: usize = 0,
    running: ?*Mode = null,
    root: fiber.Root = .{},
    surface: ?Surface = null,
    owned_window: platform.Window = undefined,
    owned_renderer: gpu.Renderer = undefined,
    closing: bool = false,
    active_outlines: ?[]const outline.Curve = null,
    cwd: ?[]u8 = null,
    programs_button: ui_batcher.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    running_button: ui_batcher.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    menu_rows: [max_tabs + program_rows]ui_batcher.Rect = undefined,
    drawn_menu: Menu = .none,
    menu: Menu = .none,
    menu_pointer_down: bool = false,
    hover_menu: Menu = .none,
    tab_count: usize = 0,
    hover_row: ?usize = null,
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
        const label = try self.allocator.dupe(u8, if (base.len == 0) cwd else base);
        errdefer self.allocator.free(label);
        const mode = try self.allocator.create(Mode);
        errdefer self.allocator.destroy(mode);
        mode.* = .{ .kind = kind, .cwd = cwd, .open = open, .label = label, .quit_pending = self.closing };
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

    /// A program row or its shortcut. The program already in front gets a new
    /// instance; any other program is brought forward, spawning it when none
    /// is open.
    fn activateProgram(self: *Host, kind: Kind) void {
        self.menu = .none;
        self.hover_row = null;
        if (self.active < self.modes.items.len and self.modes.items[self.active].kind == kind) {
            _ = self.spawn(kind, null);
            return;
        }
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
        if (self.active >= self.modes.items.len) self.active = self.modes.items.len -| 1;
        self.tab_epoch +%= 1;
        self.active_outlines = null;
    }

    fn enterCwd(self: *Host, mode: *const Mode) !void {
        if (self.cwd) |current| {
            if (std.mem.eql(u8, current, mode.cwd)) return;
        }
        try std.process.setCurrentPath(self.io, mode.cwd);
        if (self.cwd) |old| self.allocator.free(old);
        self.cwd = self.allocator.dupe(u8, mode.cwd) catch null;
    }

    fn useOutlines(self: *Host, mode: *const Mode) !void {
        if (mode.outlines.len == 0) return;
        const gpu_surface = self.surface orelse return;
        if (self.active_outlines) |current| {
            if (current.ptr == mode.outlines.ptr and current.len == mode.outlines.len) return;
        }
        gpu_surface.renderer.setOutlines(mode.outlines) catch |err| switch (err) {
            error.DeviceLost => try gpu_surface.renderer.setOutlines(mode.outlines),
            else => return err,
        };
        self.active_outlines = mode.outlines;
    }

    fn deinit(self: *Host) void {
        if (self.surface) |owned| {
            owned.renderer.deinit();
            owned.window.deinit();
        }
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
        if (insideRect(self.programs_button, x, y)) return .{ .top = .programs };
        if (insideRect(self.running_button, x, y)) return .{ .top = .running };
        if (self.drawn_menu != self.menu) return null;
        const count = switch (self.menu) {
            .none => 0,
            .programs => program_rows,
            .running => self.tab_count,
        };
        for (self.menu_rows[0..count], 0..) |rect, index| {
            if (insideRect(rect, x, y)) return .{ .row = index };
        }
        return null;
    }

    fn clickMenuRow(self: *Host, index: usize) void {
        switch (self.menu) {
            .programs => self.activateProgram(if (index == 0) .editor else .reverse),
            .running => {
                self.menu = .none;
                self.hover_row = null;
                if (index < self.modes.items.len) self.activateIndex(index);
            },
            .none => {},
        }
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

/// Transfers the first mode's window and renderer to the host. The caller
/// must use surface() afterward and must not destroy its original copies.
pub fn publishSurface(window: *platform.Window, renderer: *gpu.Renderer) void {
    if (comptime available) {
        if (host_instance) |host| {
            if (host.surface == null) {
                host.owned_window = window.*;
                host.owned_renderer = renderer.*;
                host.surface = .{ .window = &host.owned_window, .renderer = &host.owned_renderer };
            }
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
        try host.useOutlines(mode);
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
        if (host.modes.items[host.active] == mode) host.enterCwd(mode) catch |err| {
            std.debug.print("nitro: cannot enter {s}: {s}\n", .{ mode.cwd, @errorName(err) });
        };
    }
}

pub fn spawn(kind: Kind, open_path: ?[]const u8) bool {
    if (comptime available) {
        const host = host_instance orelse return false;
        return host.spawn(kind, open_path);
    }
    return false;
}

/// Broadcast a native window-close request through each mode's normal close
/// handling, including unsaved-buffer prompts.
pub fn requestQuit() void {
    if (comptime available) {
        const host = host_instance orelse return;
        if (host.closing) return;
        host.closing = true;
        for (host.modes.items) |mode| mode.quit_pending = true;
    }
}

/// Delivers the close request once to the running mode.
pub fn takeQuitRequest() bool {
    if (comptime available) {
        const host = host_instance orelse return false;
        const mode = host.running orelse return false;
        const pending = mode.quit_pending;
        mode.quit_pending = false;
        return pending;
    }
    return false;
}

/// An unsaved-work prompt canceled shutdown.
pub fn cancelQuit() void {
    if (comptime available) {
        const host = host_instance orelse return;
        host.closing = false;
        for (host.modes.items) |mode| mode.quit_pending = false;
    }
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
pub fn park() !void {
    if (comptime available) {
        const host = host_instance orelse return;
        const mode = host.running orelse return;
        fiber.park();
        if (mode.resume_failure) |err| return err;
    }
}

fn kindName(kind: Kind) []const u8 {
    return if (kind == .editor) "editor" else "reverse";
}

fn modeEntry(arg: ?*anyopaque) callconv(.c) void {
    const mode: *Mode = @ptrCast(@alignCast(arg.?));
    const host = host_instance orelse return;
    if (mode.resume_failure) |err| {
        mode.failure = err;
        mode.done = true;
        return;
    }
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
    const initial_cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(initial_cwd);
    defer std.process.setCurrentPath(io, initial_cwd) catch |err| {
        std.debug.print("nitro: cannot restore working directory: {s}\n", .{@errorName(err)});
    };
    var host: Host = .{ .allocator = allocator, .io = io, .runners = runners };
    host_instance = &host;
    defer {
        host_instance = null;
        host.deinit();
    }
    if (!host.spawn(initial, null)) return error.ModeSpawnFailed;
    var failure: ?anyerror = null;
    while (host.modes.items.len != 0) {
        if (host.closing) {
            for (host.modes.items, 0..) |candidate, pending_index| {
                if (candidate.quit_pending) {
                    host.activateIndex(pending_index);
                    break;
                }
            }
        }
        const index = host.active;
        const mode = host.modes.items[index];
        host.enterCwd(mode) catch |err| {
            mode.resume_failure = err;
        };
        if (mode.resume_failure == null) host.useOutlines(mode) catch |err| {
            mode.resume_failure = err;
        };
        host.running = mode;
        fiber.switchTo(&host.root, mode.fiber.?);
        host.running = null;
        if (mode.done) {
            if (failure == null) failure = mode.failure;
            host.remove(index);
        }
    }
    if (failure) |err| return err;
}

/// Runs the initial program and all spawned tabs until every runner returns.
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

fn kindTitle(kind: Kind) []const u8 {
    return if (kind == .editor) "Editor" else "Reverse";
}

fn menuRow(panel: ui_batcher.Rect, row_h: f32, index: usize) ui_batcher.Rect {
    return .{
        .x = panel.x + 4,
        .y = panel.y + 4 + row_h * @as(f32, @floatFromInt(index)),
        .w = panel.w - 8,
        .h = row_h,
    };
}

/// A menu-bar button: its border and chevron say a menu opens here.
fn drawMenuButton(
    arena: std.mem.Allocator,
    batcher: *ui_batcher.Batcher,
    font: *outline.Font,
    rect: ui_batcher.Rect,
    label: []const u8,
    open: bool,
    hovered: bool,
) void {
    batcher.quad(rect, if (open) tab_active else if (hovered) tab_hover else tab_idle);
    batcher.quad(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = 1 }, tab_border);
    batcher.quad(.{ .x = rect.x, .y = rect.y + rect.h - 1, .w = rect.w, .h = 1 }, tab_border);
    batcher.quad(.{ .x = rect.x, .y = rect.y, .w = 1, .h = rect.h }, tab_border);
    batcher.quad(.{ .x = rect.x + rect.w - 1, .y = rect.y, .w = 1, .h = rect.h }, tab_border);
    drawLabel(arena, batcher, font, label, rect.x + 10, rect.y + rect.h * 0.68, tab_text);
}

/// The top-right menu bar. "Programs" always lists both programs and their
/// shortcuts; "Running" lists every live tab. Each button opens its own
/// dropdown, and clicking the open button closes it.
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
        const button_gap: f32 = 6;
        const programs_label = "Programs ▾";
        const running_label = "Running ▾";
        const programs_w = textWidth(arena, font, programs_label) + 20;
        const running_w = textWidth(arena, font, running_label) + 20;
        const running_button: ui_batcher.Rect = .{
            .x = width - running_w - menu_margin,
            .y = menu_margin,
            .w = running_w,
            .h = row_h,
        };
        const programs_button: ui_batcher.Rect = .{
            .x = running_button.x - button_gap - programs_w,
            .y = menu_margin,
            .w = programs_w,
            .h = row_h,
        };
        host.programs_button = programs_button;
        host.running_button = running_button;
        drawMenuButton(arena, batcher, font, programs_button, programs_label, host.menu == .programs, host.hover_menu == .programs);
        host.drawn_menu = host.menu;
        drawMenuButton(arena, batcher, font, running_button, running_label, host.menu == .running, host.hover_menu == .running);
        const panel_y = menu_margin + row_h + 4;
        const active_kind: ?Kind = if (host.active < host.modes.items.len) host.modes.items[host.active].kind else null;
        switch (host.menu) {
            .none => return,
            .programs => {
                var panel_w: f32 = 190;
                for ([_]Kind{ .editor, .reverse }) |kind| {
                    panel_w = @max(panel_w, textWidth(arena, font, kindTitle(kind)) + textWidth(arena, font, keybind(kind)) + 46);
                }
                panel_w = @min(panel_w, @max(@as(f32, 160), width - 2 * menu_margin));
                const panel: ui_batcher.Rect = .{
                    .x = width - panel_w - menu_margin,
                    .y = panel_y,
                    .w = panel_w,
                    .h = row_h * program_rows + 8,
                };
                batcher.quad(panel, tab_idle);
                batcher.pushScissor(panel);
                for ([_]Kind{ .editor, .reverse }, 0..) |kind, index| {
                    const rect = menuRow(panel, row_h, index);
                    host.menu_rows[index] = rect;
                    const active = active_kind == kind;
                    if (active) {
                        batcher.quad(rect, tab_active);
                        batcher.quad(.{ .x = rect.x, .y = rect.y, .w = 3, .h = rect.h }, tab_accent);
                    } else if (host.hover_row == index) {
                        batcher.quad(rect, tab_hover);
                    }
                    const baseline = rect.y + row_h * 0.68;
                    drawLabel(arena, batcher, font, kindTitle(kind), rect.x + 10, baseline, if (active) tab_text else tab_muted);
                    const shortcut = keybind(kind);
                    const shortcut_w = textWidth(arena, font, shortcut);
                    drawLabel(arena, batcher, font, shortcut, rect.x + rect.w - 10 - shortcut_w, baseline, tab_muted);
                }
                batcher.popScissor();
            },
            .running => {
                var panel_w: f32 = 190;
                for (host.modes.items[0..host.tab_count]) |mode| {
                    var buf: [192]u8 = undefined;
                    const text = std.fmt.bufPrint(&buf, "{s}  {s}", .{ kindTitle(mode.kind), mode.label }) catch mode.label;
                    panel_w = @max(panel_w, textWidth(arena, font, text) + 30);
                }
                panel_w = @min(panel_w, @max(@as(f32, 160), width - 2 * menu_margin));
                const panel: ui_batcher.Rect = .{
                    .x = width - panel_w - menu_margin,
                    .y = panel_y,
                    .w = panel_w,
                    .h = row_h * @as(f32, @floatFromInt(host.tab_count)) + 8,
                };
                batcher.quad(panel, tab_idle);
                batcher.pushScissor(panel);
                for (host.modes.items[0..host.tab_count], 0..) |mode, index| {
                    const rect = menuRow(panel, row_h, index);
                    host.menu_rows[index] = rect;
                    const active = index == host.active;
                    if (active) {
                        batcher.quad(rect, tab_active);
                        batcher.quad(.{ .x = rect.x, .y = rect.y, .w = 3, .h = rect.h }, tab_accent);
                    } else if (host.hover_row == index) {
                        batcher.quad(rect, tab_hover);
                    }
                    var buf: [192]u8 = undefined;
                    const text = std.fmt.bufPrint(&buf, "{s}  {s}", .{ kindTitle(mode.kind), mode.label }) catch mode.label;
                    drawLabel(arena, batcher, font, text, rect.x + 10, rect.y + row_h * 0.68, if (active) tab_text else tab_muted);
                }
                batcher.popScissor();
            },
        }
    }
}

fn insideRect(rect: ui_batcher.Rect, x: f32, y: f32) bool {
    return x >= rect.x and x <= rect.x + rect.w and y >= rect.y and y <= rect.y + rect.h;
}

/// Window events before the mode sees them: the menu bar owns its two
/// buttons, their open rows, and the program shortcuts. `scale` converts
/// logical pointer coordinates to the drawable pixels the menu is laid out in.
pub fn handleEvent(event: InputEvent, scale: f32) Handled {
    if (comptime available) {
        const host = host_instance orelse return .ignored;
        switch (event) {
            .program_editor => {
                host.activateProgram(.editor);
                host.tab_epoch +%= 1;
                return .consumed;
            },
            .program_reverse => {
                host.activateProgram(.reverse);
                host.tab_epoch +%= 1;
                return .consumed;
            },
            .mouse_motion => |mouse| {
                const hit = host.hitAt(mouse.x * scale, mouse.y * scale);
                const top: Menu = if (hit) |value| switch (value) {
                    .top => |menu| menu,
                    .row => .none,
                } else .none;
                const row: ?usize = if (hit) |value| switch (value) {
                    .row => |index| index,
                    .top => null,
                } else null;
                if (top == host.hover_menu and row == host.hover_row) return .ignored;
                host.hover_menu = top;
                host.hover_row = row;
                return .hover_changed;
            },
            .mouse_button_down => |mouse| {
                if (mouse.button != 1) return .ignored;
                host.menu_pointer_down = false;
                if (host.hitAt(mouse.x * scale, mouse.y * scale)) |hit| {
                    switch (hit) {
                        .top => |menu| {
                            host.menu = if (host.menu == menu) .none else menu;
                            host.hover_row = null;
                        },
                        .row => |index| host.clickMenuRow(index),
                    }
                    host.menu_pointer_down = true;
                    host.tab_epoch +%= 1;
                    return .consumed;
                }
                if (host.menu != .none) {
                    // Clicking outside an open menu dismisses it without
                    // acting on whatever the mode has underneath.
                    host.menu = .none;
                    host.hover_row = null;
                    host.menu_pointer_down = true;
                    host.tab_epoch +%= 1;
                    return .consumed;
                }
            },
            .mouse_button_up => |mouse| {
                if (mouse.button != 1) return .ignored;
                const owned = host.menu_pointer_down;
                host.menu_pointer_down = false;
                if (owned) return .consumed;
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
    try park();
    try park();
}

fn testReverse(ctx_ptr: *anyopaque, _: *const Mode) anyerror!void {
    const ctx: *TestCtx = @ptrCast(@alignCast(ctx_ptr));
    ctx.reverse_runs += 1;
    try park();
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

test "menu rows are not hittable before their menu is drawn" {
    var host: Host = .{ .allocator = testing.allocator, .io = testing.io, .runners = undefined };
    host.menu = .programs;
    try testing.expect(host.hitAt(100, 100) == null);
    host.menu_rows[0] = .{ .x = 90, .y = 90, .w = 100, .h = 20 };
    host.menu_rows[1] = .{ .x = 90, .y = 110, .w = 100, .h = 20 };
    host.drawn_menu = .programs;
    try testing.expectEqual(@as(usize, 0), host.hitAt(100, 100).?.row);
    host.menu = .running;
    try testing.expect(host.hitAt(100, 100) == null);
}

test "menu releases follow the press owner rather than the release position" {
    if (!available) return error.SkipZigTest;
    var host: Host = .{ .allocator = testing.allocator, .io = testing.io, .runners = undefined };
    host_instance = &host;
    defer host_instance = null;
    host.programs_button = .{ .x = 100, .y = 10, .w = 100, .h = 30 };
    try testing.expectEqual(Handled.consumed, handleEvent(.{ .mouse_button_down = .{ .x = 120, .y = 20, .button = 1 } }, 1));
    try testing.expectEqual(@as(u64, 1), signature());
    try testing.expectEqual(Handled.consumed, handleEvent(.{ .mouse_button_up = .{ .x = 20, .y = 100, .button = 1 } }, 1));
    host.menu = .none;
    try testing.expectEqual(Handled.ignored, handleEvent(.{ .mouse_button_down = .{ .x = 20, .y = 100, .button = 1 } }, 1));
    try testing.expectEqual(Handled.ignored, handleEvent(.{ .mouse_button_up = .{ .x = 120, .y = 20, .button = 1 } }, 1));
}

const ShutdownTest = struct {
    editor_unwound: bool = false,
    reverse_unwound: bool = false,
    canceled: bool = false,

    fn editor(ctx_ptr: *anyopaque, _: *const Mode) anyerror!void {
        const ctx: *@This() = @ptrCast(@alignCast(ctx_ptr));
        defer ctx.editor_unwound = true;
        try testing.expect(spawn(.reverse, null));
        try park();
    }

    fn reverse(ctx_ptr: *anyopaque, _: *const Mode) anyerror!void {
        const ctx: *@This() = @ptrCast(@alignCast(ctx_ptr));
        defer ctx.reverse_unwound = true;
        host_instance.?.activateIndex(0);
        try park();
        try testing.expect(ctx.editor_unwound);
        requestQuit();
        try testing.expect(takeQuitRequest());
        try testing.expect(!takeQuitRequest());
        cancelQuit();
        try testing.expect(!host_instance.?.closing);
        try testing.expect(!takeQuitRequest());
        ctx.canceled = true;
        try park();
    }
};

test "first runner can unwind while another cancels shutdown and stays live" {
    if (!available) return error.SkipZigTest;
    var ctx: ShutdownTest = .{};
    try run(testing.allocator, testing.io, .{
        .ctx = @ptrCast(&ctx),
        .editor = ShutdownTest.editor,
        .reverse = ShutdownTest.reverse,
    }, .editor);
    try testing.expect(ctx.editor_unwound);
    try testing.expect(ctx.reverse_unwound);
    try testing.expect(ctx.canceled);
}

test "a failed resumed mode unwinds without abandoning another mode" {
    if (!available) return error.SkipZigTest;
    const Failing = struct {
        unwound: bool = false,
        survivor_ran: bool = false,

        fn editor(ctx_ptr: *anyopaque, _: *const Mode) anyerror!void {
            const ctx: *@This() = @ptrCast(@alignCast(ctx_ptr));
            defer ctx.unwound = true;
            try testing.expect(spawn(.reverse, null));
            try park();
        }

        fn reverse(ctx_ptr: *anyopaque, _: *const Mode) anyerror!void {
            const ctx: *@This() = @ptrCast(@alignCast(ctx_ptr));
            host_instance.?.modes.items[0].resume_failure = error.TestSwitchFailure;
            host_instance.?.activateIndex(0);
            try park();
            try testing.expect(ctx.unwound);
            ctx.survivor_ran = true;
        }
    };
    var ctx: Failing = .{};
    try testing.expectError(error.TestSwitchFailure, run(testing.allocator, testing.io, .{
        .ctx = @ptrCast(&ctx),
        .editor = Failing.editor,
        .reverse = Failing.reverse,
    }, .editor));
    try testing.expect(ctx.unwound);
    try testing.expect(ctx.survivor_ran);
}

test "host restores the caller working directory after a mode changes it" {
    if (!available) return error.SkipZigTest;
    const ChangeDirectory = struct {
        fn run(_: *anyopaque, _: *const Mode) anyerror!void {
            setCwd("/");
        }
    };
    const before = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(before);
    var ctx: u8 = 0;
    try run(testing.allocator, testing.io, .{
        .ctx = @ptrCast(&ctx),
        .editor = ChangeDirectory.run,
        .reverse = ChangeDirectory.run,
    }, .editor);
    const after = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
}
