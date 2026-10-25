//! Directory-keyed presentation metadata; never stores document or terminal bytes.
//! Call only during startup and normal teardown, outside the frame loop.
const std = @import("std");
const builtin = @import("builtin");
const panes = @import("panes.zig");

pub const SavedWorkspace = struct {
    layout: panes.SavedLayout,
    pane_font_px: [4]f32,
    chrome_font_px: f32,
    tree_visible: bool = true,
    tree_focused: bool = false,
    tree_width_px: f32 = 320,
    tree_width_manual: bool = false,
    terminal_visible: bool = false,
    terminal_focused: bool = false,
    chat_visible: bool = false,
    terminal_height_px: f32 = 184,
    chat_width_px: f32 = 320,
};

pub const SavedBuffer = struct {
    path: ?[]const u8 = null,
    tab_slot: usize,
    cursor: usize = 0,
};

pub const Session = struct {
    version: u32 = 1,
    directory: []const u8,
    active_workspace: usize = 0,
    workspaces: [9]?SavedWorkspace = @splat(null),
    buffers: []const SavedBuffer = &.{},
    active_tab_slot: usize = std.math.maxInt(usize),
};

pub const max_session_bytes = 4 * 1024 * 1024;
pub const max_buffers = 4096;
const max_path_bytes = 32768;

/// Pure platform selection, also usable by headless tests on any host.
pub const ConfigEnvironment = struct {
    xdg_config_home: ?[]const u8 = null,
    home: ?[]const u8 = null,
    appdata: ?[]const u8 = null,
    userprofile: ?[]const u8 = null,
};

fn absoluteRoot(os: std.Target.Os.Tag, value: ?[]const u8) ?[]const u8 {
    const path = value orelse return null;
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return null;
    return if (if (os == .windows) std.fs.path.isAbsoluteWindows(path) else std.fs.path.isAbsolutePosix(path)) path else null;
}

fn joinNative(allocator: std.mem.Allocator, os: std.Target.Os.Tag, parts: []const []const u8) ![]u8 {
    // Explicit platform joining: tests must not accidentally use the host's separators.
    var result: std.Io.Writer.Allocating = .init(allocator);
    defer result.deinit();
    const separator: u8 = if (os == .windows) '\\' else '/';
    for (parts, 0..) |part, index| {
        if (index != 0 and result.written().len != 0) {
            const last = result.written()[result.written().len - 1];
            if (last != separator and !(os == .windows and last == '/')) try result.writer.writeByte(separator);
        }
        for (part) |byte| try result.writer.writeByte(if (os == .windows and byte == '/') '\\' else byte);
    }
    return result.toOwnedSlice();
}

/// Returns an owned path, or null when no absolute user configuration root exists.
/// The directory is the caller's canonical initial directory, not a navigated tree root.
pub fn sessionPathFor(allocator: std.mem.Allocator, os: std.Target.Os.Tag, environment: ConfigEnvironment, directory: []const u8) !?[]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(directory, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const filename = hex ++ ".json";
    switch (os) {
        .windows => {
            if (absoluteRoot(os, environment.appdata)) |root| return try joinNative(allocator, os, &.{ root, "nitro", "sessions", filename });
            if (absoluteRoot(os, environment.userprofile)) |root| return try joinNative(allocator, os, &.{ root, "AppData", "Roaming", "nitro", "sessions", filename });
        },
        .macos => {
            if (absoluteRoot(os, environment.home)) |root| return try joinNative(allocator, os, &.{ root, "Library", "Application Support", "nitro", "sessions", filename });
        },
        else => {
            if (absoluteRoot(os, environment.xdg_config_home)) |root| return try joinNative(allocator, os, &.{ root, "nitro", "sessions", filename });
            if (absoluteRoot(os, environment.home)) |root| return try joinNative(allocator, os, &.{ root, ".config", "nitro", "sessions", filename });
        },
    }
    return null;
}

pub fn sessionPath(allocator: std.mem.Allocator, io: std.Io, directory: []const u8) !?[]u8 {
    _ = io;
    if (builtin.os.tag == .windows) {
        // Read the native WTF-16 environment, not the ANSI CRT getenv snapshot.
        var environment = try std.process.Environ.createMap(.{ .block = .global }, allocator);
        defer environment.deinit();
        return sessionPathFor(allocator, .windows, .{
            .appdata = environment.get("APPDATA"),
            .userprofile = environment.get("USERPROFILE"),
        }, directory);
    }
    return sessionPathFor(allocator, builtin.os.tag, .{
        .xdg_config_home = posixEnvironment("XDG_CONFIG_HOME"),
        .home = posixEnvironment("HOME"),
    }, directory);
}

fn posixEnvironment(name: [:0]const u8) ?[]const u8 {
    return if (std.c.getenv(name.ptr)) |value| std.mem.span(value) else null;
}

fn validPath(path: []const u8) bool {
    return path.len > 0 and path.len <= max_path_bytes and std.mem.indexOfScalar(u8, path, 0) == null;
}

fn validFont(value: f32) bool {
    // Zero is the existing workspace convention for inheriting the base font.
    return std.math.isFinite(value) and value >= 0 and value <= 65536;
}

fn validateLayout(layout: panes.SavedLayout) !void {
    if (layout.nodes.len == 0 or layout.nodes.len > panes.max_panes * 2 - 1) return error.InvalidSessionMetadata;
    var pending: usize = 1;
    var leaves: usize = 0;
    for (layout.nodes) |node| {
        if (pending == 0) return error.InvalidSessionMetadata;
        pending -= 1;
        if (node.kind != null and node.orientation == null) {
            leaves += 1;
        } else if (node.kind == null and node.orientation != null) {
            pending += 2;
        } else return error.InvalidSessionMetadata;
    }
    if (pending != 0 or leaves > panes.max_panes or layout.active_ordinal >= leaves) return error.InvalidSessionMetadata;
}

fn validate(session: Session, directory: []const u8) !void {
    if (session.version != 1) return error.UnsupportedSessionVersion;
    if (!std.mem.eql(u8, session.directory, directory)) return error.SessionDirectoryMismatch;
    if (!validPath(session.directory) or session.active_workspace >= session.workspaces.len or session.buffers.len > max_buffers) return error.InvalidSessionMetadata;
    if (session.workspaces[session.active_workspace] == null) return error.InvalidSessionMetadata;
    for (session.workspaces) |maybe_workspace| {
        const workspace = maybe_workspace orelse continue;
        try validateLayout(workspace.layout);
        for (workspace.pane_font_px) |font| if (!validFont(font)) return error.InvalidSessionMetadata;
        if (!validFont(workspace.chrome_font_px) or !std.math.isFinite(workspace.tree_width_px) or workspace.tree_width_px < 0 or workspace.tree_width_px > 65536) return error.InvalidSessionMetadata;
        if (!validFont(workspace.terminal_height_px) or !validFont(workspace.chat_width_px)) return error.InvalidSessionMetadata;
        if ((workspace.tree_focused and !workspace.tree_visible) or (workspace.terminal_focused and !workspace.terminal_visible) or (workspace.tree_focused and workspace.terminal_focused)) return error.InvalidSessionMetadata;
    }
    var active_found = false;
    var scratch_found = false;
    for (session.buffers, 0..) |buffer, index| {
        if (buffer.path) |path| {
            if (!validPath(path) or buffer.tab_slot >= std.math.maxInt(usize) - 1) return error.InvalidSessionMetadata;
        } else {
            if (scratch_found or buffer.cursor != 0 or buffer.tab_slot != std.math.maxInt(usize)) return error.InvalidSessionMetadata;
            scratch_found = true;
        }
        if (buffer.tab_slot == session.active_tab_slot) active_found = true;
        for (session.buffers[0..index]) |prior| {
            if (prior.tab_slot == buffer.tab_slot) return error.InvalidSessionMetadata;
            if (prior.path != null and buffer.path != null and std.mem.eql(u8, prior.path.?, buffer.path.?)) return error.InvalidSessionMetadata;
        }
    }
    if (!active_found) return error.InvalidSessionMetadata;
}

/// Absence is null. Invalid or unsupported files are errors; callers retain defaults.
/// All parsed strings/nodes belong to the returned Parsed arena until deinit().
pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8, directory: []const u8) !?std.json.Parsed(Session) {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_session_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(Session, allocator, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    try validate(parsed.value, directory);
    return parsed;
}

fn filePermissions() std.Io.File.Permissions {
    if (builtin.os.tag == .windows or std.posix.mode_t == u0) return .default_file;
    return .fromMode(0o600);
}

fn directoryPermissions() std.Io.File.Permissions {
    if (builtin.os.tag == .windows or std.posix.mode_t == u0) return .default_dir;
    return .fromMode(0o700);
}

/// Exclusive random temporary creation, synced write, close, then same-directory
/// atomic rename. Concurrent instances can only publish a complete last-writer snapshot.
pub fn save(allocator: std.mem.Allocator, io: std.Io, path: []const u8, session: Session) !void {
    try validate(session, session.directory);
    const bytes = try std.json.Stringify.valueAlloc(allocator, session, .{});
    defer allocator.free(bytes);
    if (bytes.len > max_session_bytes) return error.StreamTooLong;
    const cwd = std.Io.Dir.cwd();
    const parent = std.fs.path.dirname(path) orelse ".";
    _ = try cwd.createDirPathStatus(io, parent, directoryPermissions());
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const hex = std.fmt.bytesToHex(nonce, .lower);
    const temporary = try std.fmt.allocPrint(allocator, "{s}.tmp-{s}", .{ path, hex });
    defer allocator.free(temporary);
    var file = try cwd.createFile(io, temporary, .{ .exclusive = true, .permissions = filePermissions() });
    var file_open = true;
    defer if (file_open) file.close(io);
    defer cwd.deleteFile(io, temporary) catch {};
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    file.close(io);
    file_open = false;
    try cwd.rename(temporary, cwd, path, io);
    // std.Io does not expose directory sync yet; follow document persistence on Linux.
    if (builtin.os.tag == .linux) {
        var dir = try cwd.openDir(io, parent, .{ .iterate = true });
        defer dir.close(io);
        while (true) switch (std.os.linux.errno(std.os.linux.fsync(dir.handle))) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.DirectorySyncFailed,
        };
    }
}

const testing = std.testing;

fn testPath(tmp: *testing.TmpDir, name: []const u8) ![]u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    return std.fs.path.join(testing.allocator, &.{ buffer[0..length], name });
}

fn testWorkspace() SavedWorkspace {
    return .{
        .layout = .{ .nodes = &.{ .{ .orientation = .vertical }, .{ .kind = .editor }, .{ .kind = .terminal } }, .active_ordinal = 1, .fullscreen = true },
        .pane_font_px = .{ 14, 22, 16, 19 },
        .chrome_font_px = 18,
        .tree_width_px = 412,
        .tree_width_manual = true,
        .terminal_visible = true,
        .terminal_focused = true,
        .chat_visible = true,
        .terminal_height_px = 376,
        .chat_width_px = 484,
    };
}

fn testSession(directory: []const u8) Session {
    var session: Session = .{
        .directory = directory,
        .buffers = &.{.{ .tab_slot = std.math.maxInt(usize) }},
    };
    session.workspaces[0] = testWorkspace();
    return session;
}

fn writeMetadata(path: []const u8, session: Session) !void {
    const bytes = try std.json.Stringify.valueAlloc(testing.allocator, session, .{});
    defer testing.allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes });
}

test "directory keys isolate sessions and native platform paths resolve" {
    const a = testing.allocator;
    const first = (try sessionPathFor(a, .linux, .{ .xdg_config_home = "/config", .home = "/home/u" }, "/project/a")).?;
    defer a.free(first);
    const second = (try sessionPathFor(a, .linux, .{ .xdg_config_home = "/config" }, "/project/b")).?;
    defer a.free(second);
    try testing.expect(!std.mem.eql(u8, first, second));
    try testing.expect(std.mem.startsWith(u8, first, "/config/nitro/sessions/"));
    try testing.expectEqual(@as(usize, 69), std.fs.path.basename(first).len);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("/project/a", &digest, .{});
    const expected = std.fmt.bytesToHex(digest, .lower);
    try testing.expectEqualStrings(&expected, std.fs.path.basename(first)[0..64]);
    const cases = [_]struct { os: std.Target.Os.Tag, environment: ConfigEnvironment, prefix: []const u8 }{
        .{ .os = .linux, .environment = .{ .xdg_config_home = "relative", .home = "/home/u" }, .prefix = "/home/u/.config/nitro/sessions/" },
        .{ .os = .macos, .environment = .{ .xdg_config_home = "/ignored", .home = "/Users/é" }, .prefix = "/Users/é/Library/Application Support/nitro/sessions/" },
        .{ .os = .windows, .environment = .{ .appdata = "C:/Users/é/AppData/Roaming", .userprofile = "C:\\ignored" }, .prefix = "C:\\Users\\é\\AppData\\Roaming\\nitro\\sessions\\" },
        .{ .os = .windows, .environment = .{ .appdata = "relative", .userprofile = "D:\\Users\\u" }, .prefix = "D:\\Users\\u\\AppData\\Roaming\\nitro\\sessions\\" },
        .{ .os = .windows, .environment = .{ .appdata = "\\\\server\\share\\config" }, .prefix = "\\\\server\\share\\config\\nitro\\sessions\\" },
    };
    for (cases) |case| {
        const path = (try sessionPathFor(a, case.os, case.environment, "/project/a")).?;
        defer a.free(path);
        try testing.expect(std.mem.startsWith(u8, path, case.prefix));
    }
    try testing.expectEqual(@as(?[]u8, null), try sessionPathFor(a, .linux, .{ .home = "relative" }, "/a"));
    try testing.expectEqual(@as(?[]u8, null), try sessionPathFor(a, .windows, .{}, "C:\\a"));
}

test "atomic replacement roundtrips workspace layout fonts and ordered buffer slots" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(&tmp, "nested/session.json");
    defer testing.allocator.free(path);
    try testing.expect((try load(testing.allocator, testing.io, path, "/a")) == null);
    var session = testSession("/a");
    session.workspaces[2] = testWorkspace();
    session.workspaces[2].?.pane_font_px = .{ 6.4, 2048, 0, 96 };
    session.active_workspace = 2;
    session.buffers = &.{ .{ .path = "/a/second.zig", .tab_slot = 7, .cursor = 120 }, .{ .path = "/a/first.zig", .tab_slot = 3, .cursor = 8 }, .{ .tab_slot = std.math.maxInt(usize) } };
    session.active_tab_slot = 3;
    try save(testing.allocator, testing.io, path, session);
    var first = (try load(testing.allocator, testing.io, path, "/a")).?;
    defer first.deinit();
    try testing.expectEqualDeep(session, first.value);
    session.workspaces[2].?.pane_font_px[0] = 28;
    session.active_tab_slot = 7;
    try save(testing.allocator, testing.io, path, session);
    var replacement = (try load(testing.allocator, testing.io, path, "/a")).?;
    defer replacement.deinit();
    try testing.expectEqualDeep(session, replacement.value);
    if (builtin.os.tag != .windows and std.posix.mode_t != u0) {
        const stat = try std.Io.Dir.cwd().statFile(testing.io, path, .{});
        try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
}

test "saved directory sessions remain independently readable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(testing.io, &root_buffer);
    const environment: ConfigEnvironment = if (builtin.os.tag == .windows)
        .{ .appdata = root_buffer[0..root_length] }
    else
        .{ .xdg_config_home = root_buffer[0..root_length], .home = root_buffer[0..root_length] };
    const first_path = (try sessionPathFor(testing.allocator, builtin.os.tag, environment, "/a")).?;
    defer testing.allocator.free(first_path);
    const second_path = (try sessionPathFor(testing.allocator, builtin.os.tag, environment, "/b")).?;
    defer testing.allocator.free(second_path);
    const first = testSession("/a");
    const second = testSession("/b");
    try save(testing.allocator, testing.io, first_path, first);
    try save(testing.allocator, testing.io, second_path, second);
    var first_loaded = (try load(testing.allocator, testing.io, first_path, "/a")).?;
    defer first_loaded.deinit();
    var second_loaded = (try load(testing.allocator, testing.io, second_path, "/b")).?;
    defer second_loaded.deinit();
    try testing.expectEqualDeep(first, first_loaded.value);
    try testing.expectEqualDeep(second, second_loaded.value);
}

test "unsupported mismatched malformed and oversized session files are rejected" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(&tmp, "session.json");
    defer testing.allocator.free(path);
    var session: Session = .{ .directory = "/a", .version = 99 };
    try writeMetadata(path, session);
    try testing.expectError(error.UnsupportedSessionVersion, load(testing.allocator, testing.io, path, "/a"));
    session.version = 1;
    try writeMetadata(path, session);
    try testing.expectError(error.SessionDirectoryMismatch, load(testing.allocator, testing.io, path, "/b"));
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "{broken" });
    if (load(testing.allocator, testing.io, path, "/a")) |unexpected| {
        if (unexpected) |value| {
            var owned = value;
            owned.deinit();
        }
        return error.TestUnexpectedResult;
    } else |_| {}
    var file = try std.Io.Dir.cwd().createFile(testing.io, path, .{});
    try file.setLength(testing.io, max_session_bytes + 1);
    file.close(testing.io);
    try testing.expectError(error.StreamTooLong, load(testing.allocator, testing.io, path, "/a"));
}

test "invalid indices fonts buffer identities and preorder streams cannot load" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(&tmp, "session.json");
    defer testing.allocator.free(path);
    var session = testSession("/a");
    session.active_workspace = 9;
    try writeMetadata(path, session);
    try testing.expectError(error.InvalidSessionMetadata, load(testing.allocator, testing.io, path, "/a"));
    session.active_workspace = 0;
    session.workspaces[0] = null;
    try writeMetadata(path, session);
    try testing.expectError(error.InvalidSessionMetadata, load(testing.allocator, testing.io, path, "/a"));
    session.workspaces[0] = testWorkspace();
    session.workspaces[0].?.pane_font_px[1] = 65537;
    try writeMetadata(path, session);
    try testing.expectError(error.InvalidSessionMetadata, load(testing.allocator, testing.io, path, "/a"));
    session.workspaces[0] = testWorkspace();
    session.workspaces[0].?.tree_width_px = -1;
    try testing.expectError(error.InvalidSessionMetadata, save(testing.allocator, testing.io, path, session));
    session.workspaces[0] = testWorkspace();
    session.workspaces[0].?.chrome_font_px = std.math.nan(f32);
    try testing.expectError(error.InvalidSessionMetadata, save(testing.allocator, testing.io, path, session));
    session.workspaces[0] = testWorkspace();
    session.workspaces[0].?.terminal_height_px = -1;
    try testing.expectError(error.InvalidSessionMetadata, save(testing.allocator, testing.io, path, session));
    session.workspaces[0] = testWorkspace();
    session.workspaces[0].?.chat_width_px = std.math.inf(f32);
    try testing.expectError(error.InvalidSessionMetadata, save(testing.allocator, testing.io, path, session));
    session.workspaces[0] = testWorkspace();
    session.workspaces[0].?.layout.active_ordinal = 2;
    try writeMetadata(path, session);
    try testing.expectError(error.InvalidSessionMetadata, load(testing.allocator, testing.io, path, "/a"));
    const invalid_layouts = [_][]const panes.SavedNode{
        &.{},
        &.{.{ .orientation = .vertical }},
        &.{ .{ .kind = .editor }, .{ .kind = .chat } },
        &.{.{ .kind = .editor, .orientation = .horizontal }},
        &.{.{}},
    };
    for (invalid_layouts) |nodes| {
        session.workspaces[0] = testWorkspace();
        session.workspaces[0].?.layout = .{ .nodes = nodes };
        try writeMetadata(path, session);
        try testing.expectError(error.InvalidSessionMetadata, load(testing.allocator, testing.io, path, "/a"));
    }
    session.workspaces[0] = testWorkspace();
    session.buffers = &.{ .{ .path = "/a/a", .tab_slot = 1 }, .{ .path = "/a/b", .tab_slot = 1 } };
    try writeMetadata(path, session);
    try testing.expectError(error.InvalidSessionMetadata, load(testing.allocator, testing.io, path, "/a"));
    session.buffers = &.{.{ .tab_slot = 1 }};
    session.active_tab_slot = 1;
    try writeMetadata(path, session);
    try testing.expectError(error.InvalidSessionMetadata, load(testing.allocator, testing.io, path, "/a"));
    session.buffers = &.{.{ .path = "/a/a", .tab_slot = std.math.maxInt(usize) - 1 }};
    session.active_tab_slot = std.math.maxInt(usize) - 1;
    try writeMetadata(path, session);
    try testing.expectError(error.InvalidSessionMetadata, load(testing.allocator, testing.io, path, "/a"));
    session.buffers = &.{.{ .path = "/a/a", .tab_slot = 1 }};
    session.active_tab_slot = 2;
    try writeMetadata(path, session);
    try testing.expectError(error.InvalidSessionMetadata, load(testing.allocator, testing.io, path, "/a"));
}
