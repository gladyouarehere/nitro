//! Bounded Explorer context menu and worker-owned desktop application launches.
const std = @import("std");
const builtin = @import("builtin");
const Rect = @import("../ui/batcher.zig").Rect;
const spsc = @import("../core/spsc.zig");
const max_path = @import("file_tree.zig").max_path_bytes;

pub const Action = enum {
    file_explorer,
    terminal,
    copy_relative,
    copy_absolute,
    delete,

    pub fn label(self: Action) []const u8 {
        return switch (self) {
            .file_explorer => "Open in File Explorer",
            .terminal => "Open in Terminal",
            .copy_relative => "Copy Relative Path",
            .copy_absolute => "Copy Absolute Path",
            .delete => "Delete (Trash)",
        };
    }
};

const folder_actions = [_]Action{ .file_explorer, .terminal, .copy_relative, .copy_absolute, .delete };
const file_actions = [_]Action{ .copy_relative, .copy_absolute, .delete };

pub const Menu = struct {
    opened: bool = false,
    directory: bool = false,
    deletable: bool = true,
    path_buf: [max_path]u8 = undefined,
    path_len: usize = 0,
    x: f32 = 0,
    y: f32 = 0,
    selected: ?usize = 0,
    revision: u64 = 0,

    pub fn open(self: *Menu, target: []const u8, directory: bool, x: f32, y: f32) void {
        if (target.len == 0 or target.len > max_path) return;
        @memcpy(self.path_buf[0..target.len], target);
        self.path_len = target.len;
        self.directory = directory;
        self.deletable = true;
        self.x = x;
        self.y = y;
        self.selected = 0;
        self.opened = true;
        self.revision +%= 1;
    }

    pub fn close(self: *Menu) void {
        if (self.opened) self.revision +%= 1;
        self.opened = false;
    }

    pub fn path(self: *const Menu) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn actions(self: *const Menu) []const Action {
        const items: []const Action = if (self.directory) &folder_actions else &file_actions;
        return items[0 .. items.len - @intFromBool(!self.deletable)];
    }

    pub fn rect(self: *const Menu, size: [2]u32, font_px: u32) Rect {
        const em: f32 = @floatFromInt(font_px);
        const w = @min(@as(f32, @floatFromInt(size[0])), 24 + 21 * em * 0.62);
        const h = @min(@as(f32, @floatFromInt(size[1])), 8 + @as(f32, @floatFromInt(self.actions().len)) * self.rowHeight(font_px));
        return .{ .x = @max(0, @min(self.x, @as(f32, @floatFromInt(size[0])) - w)), .y = @max(0, @min(self.y, @as(f32, @floatFromInt(size[1])) - h)), .w = w, .h = h };
    }

    pub fn rowHeight(_: *const Menu, font_px: u32) f32 {
        return @as(f32, @floatFromInt(font_px)) * 1.6;
    }

    pub fn rowAt(self: *const Menu, size: [2]u32, font_px: u32, x: f32, y: f32) ?usize {
        const r = self.rect(size, font_px);
        if (x < r.x or x >= r.x + r.w or y < r.y + 4 or y >= r.y + r.h - 4) return null;
        const row: usize = @intFromFloat((y - r.y - 4) / self.rowHeight(font_px));
        return if (row < self.actions().len) row else null;
    }

    pub fn select(self: *Menu, row: ?usize) void {
        if (self.selected != row) self.revision +%= 1;
        self.selected = row;
    }

    pub fn move(self: *Menu, down: bool) void {
        const n = self.actions().len;
        self.select(if (self.selected) |row| (row + (if (down) @as(usize, 1) else n - 1)) % n else if (down) 0 else n - 1);
    }
};

/// Returns unquoted clipboard text. No filesystem calls or shell expansion.
pub fn relativePath(a: std.mem.Allocator, root: []const u8, path: []const u8) ![]u8 {
    const result = try std.fs.path.relativeAlloc(a, root, null, root, path);
    if (result.len != 0) return result;
    a.free(result);
    return a.dupe(u8, ".");
}

const Request = struct {
    action: Action,
    path: [max_path]u8 = undefined,
    len: usize,
};

pub const Result = struct { action: Action, ok: bool };

pub const Launcher = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    requests: spsc.Spsc(Request, 4) = .{},
    results: spsc.Spsc(Result, 8) = .{},
    stop: std.atomic.Value(bool) = .init(false),
    epoch: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,

    pub fn create(a: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map) !*Launcher {
        const self = try a.create(Launcher);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .io = io, .environ = environ };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn destroy(self: *Launcher) void {
        self.stop.store(true, .release);
        self.wake();
        if (self.thread) |thread| thread.join();
        self.allocator.destroy(self);
    }

    pub fn request(self: *Launcher, action: Action, path: []const u8) bool {
        if (path.len == 0 or path.len > max_path or (action != .file_explorer and action != .terminal and action != .delete)) return false;
        var req = Request{ .action = action, .len = path.len };
        @memcpy(req.path[0..path.len], path);
        self.requests.push(req) catch return false;
        self.wake();
        return true;
    }

    pub fn poll(self: *Launcher) ?Result {
        return self.results.pop();
    }

    fn wake(self: *Launcher) void {
        _ = self.epoch.fetchAdd(1, .release);
        if (builtin.os.tag == .linux) _ = std.os.linux.futex_3arg(&self.epoch.raw, .{ .cmd = .WAKE, .private = true }, 1);
    }

    fn run(self: *Launcher) void {
        while (!self.stop.load(.acquire)) {
            // Read the epoch before checking the queue, avoiding a lost wake.
            const epoch = self.epoch.load(.acquire);
            if (self.requests.pop()) |req| {
                const ok = self.launch(req.action, req.path[0..req.len]);
                self.results.push(.{ .action = req.action, .ok = ok }) catch {};
            } else if (!self.stop.load(.acquire)) {
                if (builtin.os.tag == .linux) {
                    _ = std.os.linux.futex_4arg(&self.epoch.raw, .{ .cmd = .WAIT, .private = true }, epoch, null);
                } else std.Io.sleep(self.io, .fromMilliseconds(16), .awake) catch {};
            }
        }
    }

    fn launch(self: *Launcher, action: Action, path: []const u8) bool {
        if (action == .delete) return self.trash(path);
        if (builtin.os.tag == .windows) {
            // Native argv bypasses cmd/PowerShell parsing entirely. Closing
            // our handles detaches ownership without stopping the application.
            const argv: []const []const u8 = if (action == .file_explorer) &.{ "explorer.exe", path } else &.{ "wt.exe", "-d", path };
            const child = std.process.spawn(self.io, .{ .argv = argv, .cwd = .{ .path = path }, .environ_map = self.environ, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return false;
            std.os.windows.CloseHandle(child.thread_handle);
            std.os.windows.CloseHandle(child.id.?);
            return true;
        }
        var child = std.process.spawn(self.io, .{
            .argv = &.{ "/bin/sh", "-c", launch_script, "nitro-open-folder", @tagName(action), path },
            .cwd = .{ .path = path },
            .environ_map = self.environ,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return false;
        const term = child.wait(self.io) catch return false;
        return term.success();
    }

    fn trash(self: *Launcher, path: []const u8) bool {
        if (builtin.os.tag == .windows) {
            const escaped = std.mem.replaceOwned(u8, self.allocator, path, "'", "''") catch return false;
            defer self.allocator.free(escaped);
            const script = std.fmt.allocPrint(self.allocator, "Add-Type -AssemblyName Microsoft.VisualBasic; $p = '{s}'; try {{ if ([System.IO.Directory]::Exists($p)) {{ [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($p, 'OnlyErrorDialogs', 'SendToRecycleBin') }} else {{ [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($p, 'OnlyErrorDialogs', 'SendToRecycleBin') }} }} catch {{ exit 1 }}", .{escaped}) catch return false;
            defer self.allocator.free(script);
            return self.runTrash(&.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script });
        }
        return self.runTrash(&.{ "gio", "trash", "--", path });
    }

    fn runTrash(self: *Launcher, argv: []const []const u8) bool {
        var child = std.process.spawn(self.io, .{ .argv = argv, .environ_map = self.environ, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return false;
        return (child.wait(self.io) catch return false).success();
    }
};

// Paths enter as positional arguments, never as shell source. setsid forks
// the application into its own session; the short launcher is always reaped.
const launch_script =
    \\if [ "$1" = file_explorer ]; then
    \\    set -- xdg-open "$2"
    \\elif command -v xdg-terminal-exec >/dev/null 2>&1; then
    \\    set -- xdg-terminal-exec "--dir=$2"
    \\else
    \\    folder=$2
    \\    set --
    \\    for terminal in foot kitty alacritty ghostty gnome-terminal konsole xterm; do
    \\        if command -v "$terminal" >/dev/null 2>&1; then
    \\            case "$terminal" in
    \\                gnome-terminal|ghostty) set -- "$terminal" "--working-directory=$folder" ;;
    \\                konsole) set -- "$terminal" --workdir "$folder" ;;
    \\                *) set -- "$terminal" ;;
    \\            esac
    \\            break
    \\        fi
    \\    done
    \\    [ "$#" -gt 0 ] || exit 127
    \\fi
    \\command -v "$1" >/dev/null 2>&1 || exit 127
    \\exec setsid -f -- "$@"
;

test "context menu preserves clicked path and clamps rows to the window" {
    const t = std.testing;
    var menu = Menu{};
    var name = [_]u8{ '/', 'a', '/', 'b' };
    menu.open(&name, true, 790, 590);
    name[3] = 'c';
    try t.expectEqualStrings("/a/b", menu.path());
    const r = menu.rect(.{ 800, 600 }, 20);
    try t.expect(r.x >= 0 and r.x + r.w <= 800 and r.y + r.h <= 600);
    try t.expectEqual(@as(?usize, null), menu.rowAt(.{ 800, 600 }, 20, r.x - 1, r.y + 10));
    menu.move(false);
    menu.close();
    menu.open("/a/file", false, 0, 0);
}

test "root protection cannot leak to the next clicked item" {
    var menu = Menu{};
    menu.open("/project", true, 0, 0);
    menu.deletable = false;
    try std.testing.expect(std.mem.indexOfScalar(Action, menu.actions(), .delete) == null);
    menu.close();
    menu.open("/project/child", true, 0, 0);
    try std.testing.expect(std.mem.indexOfScalar(Action, menu.actions(), .delete) != null);
    menu.close();
    menu.open("/project/file", false, 0, 0);
    try std.testing.expect(std.mem.indexOfScalar(Action, menu.actions(), .delete) != null);
}

test "relative clipboard paths retain literal special characters and workspace origin" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const path = try relativePath(a, "/project", "/project/a b/'$file;.txt");
    defer a.free(path);
    try std.testing.expectEqualStrings("a b/'$file;.txt", path);
    const parent = try relativePath(a, "/project", "/outside/folder");
    defer a.free(parent);
    try std.testing.expectEqualStrings("../outside/folder", parent);
    const root = try relativePath(a, "/project", "/project");
    defer a.free(root);
    try std.testing.expectEqualStrings(".", root);
}
