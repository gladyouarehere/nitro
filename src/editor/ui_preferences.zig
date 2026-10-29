//! Bounded UI preferences. Frames publish value copies; a worker locks,
//! merges changed fields, and atomically replaces the JSON file.
const std = @import("std");
const Spsc = @import("../core/spsc.zig").Spsc;
pub const Workspace = struct {
    configured: bool = false,
    font_scale: [4]f32 = @splat(1),
    chrome_scale: f32 = 1,
    tree_visible: bool = true,
    tree_width: ?f32 = null,
    terminal_height: f32 = 184,
    chat_width: f32 = 320,
};
pub const Preferences = struct {
    version: u32 = 1,
    workspaces: [9]Workspace = @splat(.{}),
    active_workspace: usize = 0,
    modal: ?bool = null,
    modal_default: bool = true,
    line_numbers: ?bool = null,
};

pub fn decode(a: std.mem.Allocator, bytes: []const u8) !Preferences {
    if (bytes.len > 16 * 1024) return error.PreferencesTooLarge;
    const parsed = try std.json.parseFromSlice(Preferences, a, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const p = parsed.value;
    if (p.version != 1) return error.UnsupportedPreferencesVersion;
    if (p.active_workspace >= p.workspaces.len) return error.InvalidPreferences;
    for (p.workspaces) |w| {
        for (w.font_scale) |scale| if (!validScale(scale)) return error.InvalidPreferences;
        if (!validScale(w.chrome_scale)) return error.InvalidPreferences;
        if (w.tree_width) |width| if (!std.math.isFinite(width) or width < 280 or width > 480) return error.InvalidPreferences;
        if (!std.math.isFinite(w.terminal_height) or w.terminal_height < 0 or w.terminal_height > 65536 or
            !std.math.isFinite(w.chat_width) or w.chat_width < 0 or w.chat_width > 65536) return error.InvalidPreferences;
    }
    return p;
}
fn validScale(scale: f32) bool {
    return std.math.isFinite(scale) and scale >= 0.0001 and scale <= 1024;
}
pub fn defaultPath(a: std.mem.Allocator) ![]u8 {
    const windows = @import("builtin").os.tag == .windows;
    const configured = std.c.getenv(if (windows) "APPDATA" else "XDG_CONFIG_HOME");
    if (configured) |root| if (root[0] != 0) return std.fs.path.join(a, &.{ std.mem.span(root), "nitro", "ui.json" });
    const home = std.c.getenv(if (windows) "USERPROFILE" else "HOME") orelse return error.ConfigHomeUnavailable;
    return std.fs.path.join(a, &.{ std.mem.span(home), if (windows) "AppData/Roaming/nitro/ui.json" else ".config/nitro/ui.json" });
}
pub fn load(a: std.mem.Allocator, io: std.Io, path: []const u8) !Preferences {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer a.free(bytes);
    return decode(a, bytes);
}
const Update = struct {
    value: Preferences,
    workspace_mask: u16 = 0,
    modal_changed: bool = false,
    active_changed: bool = false,
    line_numbers_changed: bool = false,
};
fn changes(old: Preferences, new: Preferences) Update {
    var update = Update{ .value = new, .modal_changed = old.modal != new.modal or old.modal_default != new.modal_default, .active_changed = old.active_workspace != new.active_workspace, .line_numbers_changed = old.line_numbers != new.line_numbers };
    for (old.workspaces, new.workspaces, 0..) |before, after, i| {
        if (!std.meta.eql(before, after)) update.workspace_mask |= @as(u16, 1) << @intCast(i);
    }
    return update;
}
fn merge(p: *Preferences, update: Update) void {
    for (&p.workspaces, update.value.workspaces, 0..) |*target, value, i| {
        if (update.workspace_mask & (@as(u16, 1) << @intCast(i)) != 0) target.* = value;
    }
    if (update.modal_changed) {
        p.modal = update.value.modal;
        p.modal_default = update.value.modal_default;
    }
    if (update.active_changed) p.active_workspace = update.value.active_workspace;
    if (update.line_numbers_changed) p.line_numbers = update.value.line_numbers;
}
pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    loaded: Preferences,
    last: Preferences,
    pending: ?Preferences = null,
    requests: Spsc(Update, 8) = .{},
    failed: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    epoch: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,

    pub fn create(a: std.mem.Allocator, io: std.Io, path: []const u8) !*Store {
        const loaded = try load(a, io, path);
        const self = try a.create(Store);
        errdefer a.destroy(self);
        const owned = try a.dupe(u8, path);
        errdefer a.free(owned);
        self.* = .{ .allocator = a, .io = io, .path = owned, .loaded = loaded, .last = loaded };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    pub fn submit(self: *Store, value: Preferences) void {
        const update = changes(self.last, value);
        if (update.workspace_mask == 0 and !update.modal_changed and !update.active_changed and !update.line_numbers_changed) {
            self.pending = null;
            return;
        }
        self.requests.push(update) catch {
            self.pending = value;
            return;
        };
        self.last = value;
        self.pending = null;
        self.wake();
    }
    pub fn destroy(self: *Store) void {
        while (self.pending) |value| {
            self.submit(value);
            if (self.pending != null) std.Io.sleep(self.io, .fromMilliseconds(1), .awake) catch {};
        }
        self.stop.store(true, .release);
        self.wake();
        if (self.thread) |thread| thread.join();
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }
    fn wake(self: *Store) void {
        _ = self.epoch.fetchAdd(1, .release);
        if (@import("builtin").os.tag == .linux) _ = std.os.linux.futex_3arg(&self.epoch.raw, .{ .cmd = .WAKE, .private = true }, 1);
    }
    fn run(self: *Store) void {
        while (true) {
            const epoch = self.epoch.load(.acquire);
            var update = self.requests.pop() orelse {
                if (self.stop.load(.acquire)) break;
                if (@import("builtin").os.tag == .linux) {
                    _ = std.os.linux.futex_4arg(&self.epoch.raw, .{ .cmd = .WAIT, .private = true }, epoch, null);
                } else std.Io.sleep(self.io, .fromMilliseconds(10), .awake) catch {};
                continue;
            };
            while (self.requests.pop()) |next| {
                merge(&update.value, next);
                update.workspace_mask |= next.workspace_mask;
                update.modal_changed = update.modal_changed or next.modal_changed;
                update.active_changed = update.active_changed or next.active_changed;
            }
            self.save(update) catch |err| {
                self.failed.store(true, .release);
                std.debug.print("nitro: UI preferences not saved: {s}\n", .{@errorName(err)});
            };
        }
    }
    fn save(self: *Store, update: Update) !void {
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(self.path)) |parent| try cwd.createDirPath(self.io, parent);
        const lock_path = try std.fmt.allocPrint(self.allocator, "{s}.lock", .{self.path});
        defer self.allocator.free(lock_path);
        // The persistent lock's inode is shared by all writers. Disk/lock
        // waits stay on this worker, including cross-process merge.
        const lock = try cwd.createFile(self.io, lock_path, .{ .truncate = false, .lock = .exclusive });
        defer lock.close(self.io);
        var p = try load(self.allocator, self.io, self.path);
        merge(&p, update);
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, p, .{ .whitespace = .indent_2 });
        defer self.allocator.free(bytes);
        const tmp = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{self.path});
        defer self.allocator.free(tmp);
        defer cwd.deleteFile(self.io, tmp) catch {};
        const file = try cwd.createFile(self.io, tmp, .{});
        {
            defer file.close(self.io);
            try file.writeStreamingAll(self.io, bytes);
            try file.sync(self.io);
        }
        try cwd.rename(tmp, cwd, self.path, self.io);
    }
};

test "preferences reject invalid sizes and future formats" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedPreferencesVersion, decode(a, "{\"version\":2}"));
    try std.testing.expectError(error.InvalidPreferences, decode(a, "{\"active_workspace\":9}"));
    for ([_][]const u8{
        "{\"workspaces\":[{\"terminal_height\":-1},{},{},{},{},{},{},{},{}]}",
        "{\"workspaces\":[{\"chat_width\":65537},{},{},{},{},{},{},{},{}]}",
    }) |invalid| try std.testing.expectError(error.InvalidPreferences, decode(a, invalid));
    var p: Preferences = .{};
    p.workspaces[3].font_scale[0] = -1;
    const bytes = try std.json.Stringify.valueAlloc(a, p, .{});
    defer a.free(bytes);
    try std.testing.expectError(error.InvalidPreferences, decode(a, bytes));
}
test "worker flushes latest zoom on exit and merges independent session changes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &root);
    const path = try std.fs.path.join(a, &.{ root[0..len], "ui.json" });
    defer a.free(path);
    const first = try Store.create(a, io, path);
    const second = try Store.create(a, io, path);
    var p = first.loaded;
    for (0..32) |i| {
        p.workspaces[0].configured = true;
        p.workspaces[0].font_scale[0] = 1 + @as(f32, @floatFromInt(i)) / 32;
        p.workspaces[0].terminal_height = 200 + @as(f32, @floatFromInt(i));
        p.workspaces[0].chat_width = 350 + @as(f32, @floatFromInt(i));
        first.submit(p);
    }
    first.destroy();
    var other = second.loaded;
    other.workspaces[4].configured = true;
    other.workspaces[4].chrome_scale = 1.5;
    other.active_workspace = 4;
    second.submit(other);
    second.destroy();
    const restored = try load(a, io, path);
    try std.testing.expectEqual(@as(f32, 1.96875), restored.workspaces[0].font_scale[0]);
    try std.testing.expectEqual(@as(f32, 231), restored.workspaces[0].terminal_height);
    try std.testing.expectEqual(@as(f32, 381), restored.workspaces[0].chat_width);
    try std.testing.expectEqual(@as(f32, 1.5), restored.workspaces[4].chrome_scale);
    try std.testing.expectEqual(@as(usize, 4), restored.active_workspace);
}
