//! reverse/projects — the project menu's durable list and control socket path.
//!
//! One small JSON file per analysed binary under
//! `${XDG_CONFIG_HOME:-~/.config}/nitro/re/projects`. The file is the rename
//! overlay and the menu entry; symbol data is always re-derived from the
//! binary so a changed executable is never shown through a stale parse.
const std = @import("std");

pub const version: u32 = 1;
pub const max_meta_bytes: usize = 1024 * 1024;

pub const Rename = struct { raw: []const u8, name: []const u8 };

pub const Meta = struct {
    version: u32 = version,
    name: []const u8,
    binary: []const u8,
    renames: []const Rename = &.{},
};

/// Owned menu row. Parsed JSON strings are duplicated so the parsed arena can
/// be released immediately.
pub const Entry = struct {
    name: []u8,
    binary: []u8,
    json_path: []u8,
    renames: []OwnedRename,

    pub const OwnedRename = struct { raw: []u8, name: []u8 };

    pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.binary);
        allocator.free(self.json_path);
        for (self.renames) |rename| {
            allocator.free(rename.raw);
            allocator.free(rename.name);
        }
        allocator.free(self.renames);
    }

    pub fn meta(self: *const Entry, renames: []Rename) Meta {
        return .{ .name = self.name, .binary = self.binary, .renames = renames };
    }
};

pub fn configRoot(allocator: std.mem.Allocator) ![]u8 {
    const windows = @import("builtin").os.tag == .windows;
    const configured = std.c.getenv(if (windows) "APPDATA" else "XDG_CONFIG_HOME");
    if (configured) |root| if (root[0] != 0)
        return std.fs.path.join(allocator, &.{ std.mem.span(root), "nitro", "re" });
    const home = std.c.getenv(if (windows) "USERPROFILE" else "HOME") orelse
        return error.ConfigHomeUnavailable;
    return std.fs.path.join(allocator, &.{ std.mem.span(home), if (windows) "AppData/Roaming/nitro/re" else ".config/nitro/re" });
}

pub fn projectsDir(allocator: std.mem.Allocator) ![]u8 {
    const root = try configRoot(allocator);
    defer allocator.free(root);
    return std.fs.path.join(allocator, &.{ root, "projects" });
}

/// Stable per-binary metadata path: SHA-256 of the absolute path.
pub fn jsonPathFor(allocator: std.mem.Allocator, binary: []const u8) ![]u8 {
    const dir = try projectsDir(allocator);
    defer allocator.free(dir);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(binary, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    return std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ dir, hex });
}

pub fn defaultSocketPath(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("NITRO_RE_SOCKET")) |path| {
        if (path[0] != 0) return allocator.dupe(u8, std.mem.span(path));
    }
    if (std.c.getenv("XDG_RUNTIME_DIR")) |root| {
        if (root[0] != 0) return std.fs.path.join(allocator, &.{ std.mem.span(root), "nitro-re.sock" });
    }
    const uid: u32 = if (@import("builtin").os.tag == .linux) std.os.linux.getuid() else 0;
    return std.fmt.allocPrint(allocator, "/tmp/nitro-re-{d}.sock", .{uid});
}

pub fn encode(allocator: std.mem.Allocator, meta: Meta) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, meta, .{ .whitespace = .indent_2 });
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Meta) {
    if (bytes.len > max_meta_bytes) return error.MetaTooLarge;
    var parsed = try std.json.parseFromSlice(Meta, allocator, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    errdefer parsed.deinit();
    if (parsed.value.version != version) return error.UnsupportedMetaVersion;
    if (parsed.value.binary.len == 0 or parsed.value.binary[0] != '/') return error.InvalidBinaryPath;
    if (parsed.value.name.len == 0 or parsed.value.name.len > 512) return error.InvalidProjectName;
    for (parsed.value.renames) |rename| {
        if (rename.raw.len == 0 or rename.name.len == 0 or rename.name.len > 512)
            return error.InvalidRename;
    }
    return parsed;
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

pub fn list(allocator: std.mem.Allocator, io: std.Io) ![]Entry {
    const dir_path = try projectsDir(allocator);
    defer allocator.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |*entry| entry.deinit(allocator);
        entries.deinit(allocator);
    }
    var it = dir.iterate();
    while (try it.next(io)) |file| {
        if (file.kind != .file or !std.mem.endsWith(u8, file.name, ".json")) continue;
        const bytes = dir.readFileAlloc(io, file.name, allocator, .limited(max_meta_bytes)) catch continue;
        defer allocator.free(bytes);
        var parsed = decode(allocator, bytes) catch continue;
        defer parsed.deinit();
        const json_path = try std.fs.path.join(allocator, &.{ dir_path, file.name });
        errdefer allocator.free(json_path);
        var renames = try allocator.alloc(Entry.OwnedRename, parsed.value.renames.len);
        errdefer allocator.free(renames);
        var copied: usize = 0;
        errdefer for (renames[0..copied]) |rename| {
            allocator.free(rename.raw);
            allocator.free(rename.name);
        };
        for (parsed.value.renames, 0..) |rename, index| {
            renames[index] = .{
                .raw = try allocator.dupe(u8, rename.raw),
                .name = try allocator.dupe(u8, rename.name),
            };
            copied = index + 1;
        }
        try entries.append(allocator, .{
            .name = try allocator.dupe(u8, parsed.value.name),
            .binary = try allocator.dupe(u8, parsed.value.binary),
            .json_path = json_path,
            .renames = renames,
        });
    }
    std.mem.sort(Entry, entries.items, {}, entryLessThan);
    return entries.toOwnedSlice(allocator);
}

pub fn freeEntries(allocator: std.mem.Allocator, entries: []Entry) void {
    for (entries) |*entry| entry.deinit(allocator);
    allocator.free(entries);
}

/// Worker-side save. Atomic replacement keeps a killed editor from leaving a
/// truncated menu entry; the control/analysis worker owns the blocking IO.
pub fn save(allocator: std.mem.Allocator, io: std.Io, path: []const u8, meta: Meta) !void {
    const bytes = try encode(allocator, meta);
    defer allocator.free(bytes);
    try writeBytes(allocator, io, path, bytes);
}

pub fn writeBytes(allocator: std.mem.Allocator, io: std.Io, path: []const u8, bytes: []const u8) !void {
    if (bytes.len > max_meta_bytes) return error.MetaTooLarge;
    const cwd = std.Io.Dir.cwd();
    const parent = std.fs.path.dirname(path) orelse ".";
    _ = try cwd.createDirPathStatus(io, parent, directoryPermissions());
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const temporary = try std.fmt.allocPrint(allocator, "{s}.tmp-{s}", .{ path, std.fmt.bytesToHex(nonce, .lower) });
    defer allocator.free(temporary);
    var file = try cwd.createFile(io, temporary, .{ .exclusive = true, .permissions = filePermissions() });
    var open = true;
    defer if (open) file.close(io);
    defer cwd.deleteFile(io, temporary) catch {};
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    file.close(io);
    open = false;
    try cwd.rename(temporary, cwd, path, io);
}

fn filePermissions() std.Io.File.Permissions {
    if (@import("builtin").os.tag == .windows or std.posix.mode_t == u0) return .default_file;
    return .fromMode(0o600);
}

fn directoryPermissions() std.Io.File.Permissions {
    if (@import("builtin").os.tag == .windows or std.posix.mode_t == u0) return .default_dir;
    return .fromMode(0o700);
}

const testing = std.testing;

test "metadata round-trips through the project registry" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buffer);
    const dir = path_buffer[0..len];
    const binary = try std.fs.path.join(testing.allocator, &.{ dir, "demo" });
    defer testing.allocator.free(binary);
    const json_path = try std.fs.path.join(testing.allocator, &.{ dir, "projects", "demo.json" });
    defer testing.allocator.free(json_path);
    const renames = [_]Rename{.{ .raw = "sub_401000", .name = "inspect_packet" }};
    try save(testing.allocator, io, json_path, .{ .name = "demo", .binary = binary, .renames = &renames });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, json_path, testing.allocator, .limited(max_meta_bytes));
    defer testing.allocator.free(bytes);
    var parsed = try decode(testing.allocator, bytes);
    defer parsed.deinit();
    try testing.expectEqualStrings("demo", parsed.value.name);
    try testing.expectEqualStrings("inspect_packet", parsed.value.renames[0].name);
}

test "library short names group versioned sonames" {
    const model = @import("model.zig");
    try testing.expectEqualStrings("libc", model.libraryShortName("libc.so.6"));
    try testing.expectEqualStrings("libSDL3", model.libraryShortName("libSDL3.so.0.2.16"));
    try testing.expectEqualStrings("loader", model.libraryShortName("loader"));
}
