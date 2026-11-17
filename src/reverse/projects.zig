//! reverse/projects — the project menu's durable list and control socket path.
//!
//! One small JSON file per analysed binary under
//! `${XDG_CONFIG_HOME:-~/.config}/nitro/re/projects`. The file is the rename
//! overlay and the menu entry; symbol data is always re-derived from the
//! binary so a changed executable is never shown through a stale parse.
const std = @import("std");

pub const version: u32 = 2;
pub const max_meta_bytes: usize = 1024 * 1024;

pub const Rename = struct { raw: []const u8, name: []const u8 };
pub const AddressRename = struct { address: u64, name: []const u8, library: ?[]const u8 = null };
pub const VariableRename = struct { address: u64, name: []const u8, new_name: []const u8, library: ?[]const u8 = null };
pub const TypeRename = struct { name: []const u8, new_name: []const u8 };

pub const Meta = struct {
    version: u32 = version,
    name: []const u8,
    /// Empty in the project-local file, which travels with the binary.
    binary: []const u8 = "",
    renames: []const Rename = &.{},
    /// Decompiler-only symbol names keyed by address.
    /// Image-relative names; absent library identity migrates to the main binary.
    addresses: []const AddressRename = &.{},
    variables: []const VariableRename = &.{},
    /// Decompiler type spellings keyed by the original emitted name.
    types: []const TypeRename = &.{},
};

/// Owned menu row. Parsed JSON strings are duplicated so the parsed arena can
/// be released immediately.
pub const Entry = struct {
    name: []u8,
    binary: []u8,
    json_path: []u8,
    renames: []OwnedRename,
    addresses: []OwnedAddressRename,
    variables: []OwnedVariableRename,
    types: []OwnedTypeRename,

    pub const OwnedRename = struct { raw: []u8, name: []u8 };
    pub const OwnedAddressRename = struct { address: u64, name: []u8, library: ?[]u8 = null };
    pub const OwnedVariableRename = struct { address: u64, name: []u8, new_name: []u8, library: ?[]u8 = null };
    pub const OwnedTypeRename = struct { name: []u8, new_name: []u8 };

    pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.binary);
        allocator.free(self.json_path);
        for (self.renames) |rename| {
            allocator.free(rename.raw);
            allocator.free(rename.name);
        }
        allocator.free(self.renames);
        for (self.addresses) |rename| {
            allocator.free(rename.name);
            if (rename.library) |library| allocator.free(library);
        }
        allocator.free(self.addresses);
        for (self.variables) |rename| {
            allocator.free(rename.name);
            allocator.free(rename.new_name);
            if (rename.library) |library| allocator.free(library);
        }
        allocator.free(self.variables);
        for (self.types) |rename| {
            allocator.free(rename.name);
            allocator.free(rename.new_name);
        }
        allocator.free(self.types);
    }
};

pub fn configRoot(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("NITRO_RE_CONFIG")) |configured| {
        if (configured[0] != 0) return allocator.dupe(u8, std.mem.span(configured));
    }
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
    return jsonPathIn(allocator, dir, binary);
}

pub fn jsonPathIn(allocator: std.mem.Allocator, dir: []const u8, binary: []const u8) ![]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(binary, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    return std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ dir, hex });
}

/// Hidden per-binary overlay beside the binary, so a project can be committed
/// or handed to someone else and keep its names. (The config registry still
/// lists projects for the menu; this file wins when it exists.)
pub fn localPath(allocator: std.mem.Allocator, binary: []const u8) ![]u8 {
    const dir = std.fs.path.dirname(binary) orelse ".";
    const base = std.fs.path.basename(binary);
    const name = try std.fmt.allocPrint(allocator, ".{s}.nitro-re.json", .{base});
    defer allocator.free(name);
    return std.fs.path.join(allocator, &.{ dir, name });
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
    return decodeMeta(allocator, bytes, true);
}

/// Project-local files travel with the binary, so they carry no absolute
/// path; everything else follows the registry's validation.
pub fn decodeLocal(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Meta) {
    return decodeMeta(allocator, bytes, false);
}

fn decodeMeta(allocator: std.mem.Allocator, bytes: []const u8, require_absolute_binary: bool) !std.json.Parsed(Meta) {
    if (bytes.len > max_meta_bytes) return error.MetaTooLarge;
    var parsed = try std.json.parseFromSlice(Meta, allocator, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    errdefer parsed.deinit();
    if (parsed.value.version != 1 and parsed.value.version != version) return error.UnsupportedMetaVersion;
    if (require_absolute_binary and (parsed.value.binary.len == 0 or parsed.value.binary[0] != '/'))
        return error.InvalidBinaryPath;
    if (parsed.value.name.len == 0 or parsed.value.name.len > 512) return error.InvalidProjectName;
    for (parsed.value.renames) |rename| {
        if (rename.raw.len == 0 or rename.name.len == 0 or rename.name.len > 512)
            return error.InvalidRename;
    }
    for (parsed.value.addresses) |rename| {
        try validateLibraryIdentity(rename.library);
        if (rename.name.len == 0 or rename.name.len > 512) return error.InvalidRename;
    }
    for (parsed.value.variables) |rename| {
        try validateLibraryIdentity(rename.library);
        if (rename.name.len == 0 or rename.name.len > 512 or rename.new_name.len == 0 or rename.new_name.len > 512)
            return error.InvalidRename;
    }
    for (parsed.value.types) |rename| {
        if (rename.name.len == 0 or rename.name.len > 512 or rename.new_name.len == 0 or rename.new_name.len > 512)
            return error.InvalidRename;
    }
    return parsed;
}

fn validateLibraryIdentity(library: ?[]const u8) !void {
    const name = library orelse return;
    if (name.len == 0 or name.len > 512 or std.mem.indexOfAny(u8, name, "/\\\x00") != null or
        std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidLibraryIdentity;
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

pub fn list(allocator: std.mem.Allocator, io: std.Io) ![]Entry {
    const dir_path = try projectsDir(allocator);
    defer allocator.free(dir_path);
    return listIn(allocator, io, dir_path);
}

pub fn listIn(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![]Entry {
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
            const raw = try allocator.dupe(u8, rename.raw);
            errdefer allocator.free(raw);
            renames[index] = .{
                .raw = raw,
                .name = try allocator.dupe(u8, rename.name),
            };
            copied = index + 1;
        }
        var addresses = try allocator.alloc(Entry.OwnedAddressRename, parsed.value.addresses.len);
        errdefer allocator.free(addresses);
        var addresses_copied: usize = 0;
        errdefer for (addresses[0..addresses_copied]) |rename| {
            allocator.free(rename.name);
            if (rename.library) |library| allocator.free(library);
        };
        for (parsed.value.addresses, 0..) |rename, index| {
            const name = try allocator.dupe(u8, rename.name);
            errdefer allocator.free(name);
            addresses[index] = .{
                .address = rename.address,
                .name = name,
                .library = if (rename.library) |library| try allocator.dupe(u8, library) else null,
            };
            addresses_copied = index + 1;
        }
        var variables = try allocator.alloc(Entry.OwnedVariableRename, parsed.value.variables.len);
        errdefer allocator.free(variables);
        var variables_copied: usize = 0;
        errdefer for (variables[0..variables_copied]) |rename| {
            allocator.free(rename.name);
            allocator.free(rename.new_name);
            if (rename.library) |library| allocator.free(library);
        };
        for (parsed.value.variables, 0..) |rename, index| {
            const name = try allocator.dupe(u8, rename.name);
            errdefer allocator.free(name);
            const new_name = try allocator.dupe(u8, rename.new_name);
            errdefer allocator.free(new_name);
            variables[index] = .{
                .address = rename.address,
                .name = name,
                .new_name = new_name,
                .library = if (rename.library) |library| try allocator.dupe(u8, library) else null,
            };
            variables_copied = index + 1;
        }
        var types = try allocator.alloc(Entry.OwnedTypeRename, parsed.value.types.len);
        errdefer allocator.free(types);
        var types_copied: usize = 0;
        errdefer for (types[0..types_copied]) |rename| {
            allocator.free(rename.name);
            allocator.free(rename.new_name);
        };
        for (parsed.value.types, 0..) |rename, index| {
            const name = try allocator.dupe(u8, rename.name);
            errdefer allocator.free(name);
            types[index] = .{
                .name = name,
                .new_name = try allocator.dupe(u8, rename.new_name),
            };
            types_copied = index + 1;
        }
        const name = try allocator.dupe(u8, parsed.value.name);
        errdefer allocator.free(name);
        const binary = try allocator.dupe(u8, parsed.value.binary);
        errdefer allocator.free(binary);
        try entries.append(allocator, .{
            .name = name,
            .binary = binary,
            .json_path = json_path,
            .renames = renames,
            .addresses = addresses,
            .variables = variables,
            .types = types,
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

pub fn filePermissions() std.Io.File.Permissions {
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
    const types = [_]TypeRename{.{ .name = "undefined4", .new_name = "int" }};
    try save(testing.allocator, io, json_path, .{
        .name = "demo",
        .binary = binary,
        .renames = &renames,
        .types = &types,
    });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, json_path, testing.allocator, .limited(max_meta_bytes));
    defer testing.allocator.free(bytes);
    var parsed = try decode(testing.allocator, bytes);
    defer parsed.deinit();
    try testing.expectEqualStrings("demo", parsed.value.name);
    try testing.expectEqualStrings("inspect_packet", parsed.value.renames[0].name);
    try testing.expectEqualStrings("int", parsed.value.types[0].new_name);
}

test "local overlays live beside the binary and carry no absolute path" {
    const allocator = testing.allocator;
    const path = try localPath(allocator, "/home/user/project/tool");
    defer allocator.free(path);
    try testing.expectEqualStrings("/home/user/project/.tool.nitro-re.json", path);
    const json =
        \\{"version":1,"name":"tool","binary":"","types":[{"name":"undefined4","new_name":"int"}]}
    ;
    var parsed = try decodeLocal(allocator, json);
    defer parsed.deinit();
    try testing.expectEqualStrings("int", parsed.value.types[0].new_name);
    // The registry still requires a machine-usable absolute path.
    try testing.expectError(error.InvalidBinaryPath, decodeError(json));
}

test "library short names group versioned sonames" {
    const model = @import("model.zig");
    try testing.expectEqualStrings("libc", model.libraryShortName("libc.so.6"));
    try testing.expectEqualStrings("libSDL3", model.libraryShortName("libSDL3.so.0.2.16"));
    try testing.expectEqualStrings("loader", model.libraryShortName("loader"));
}

const support = @import("test_support.zig");

fn decodeError(bytes: []const u8) !void {
    var parsed = decode(testing.allocator, bytes) catch |err| return err;
    parsed.deinit();
    return error.ExpectedDecodeFailure;
}

test "metadata validation rejects bad versions, relative paths and invalid renames" {
    const valid =
        \\{"version":1,"name":"demo","binary":"/bin/demo","renames":[{"raw":"sub_1","name":"read_packet"}]}
    ;
    var parsed = try decode(testing.allocator, valid);
    defer parsed.deinit();
    try testing.expectEqualStrings("read_packet", parsed.value.renames[0].name);

    try testing.expectError(error.UnsupportedMetaVersion, decodeError(
        \\{"version":99,"name":"demo","binary":"/bin/demo"}
    ));
    try testing.expectError(error.InvalidBinaryPath, decodeError(
        \\{"version":1,"name":"demo","binary":"bin/demo"}
    ));
    try testing.expectError(error.InvalidProjectName, decodeError(
        \\{"version":1,"name":"","binary":"/bin/demo"}
    ));
    try testing.expectError(error.InvalidRename, decodeError(
        \\{"version":1,"name":"demo","binary":"/bin/demo","renames":[{"raw":"x","name":""}]}
    ));
    const oversized = try testing.allocator.alloc(u8, max_meta_bytes + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, 'x');
    try testing.expectError(error.MetaTooLarge, decodeError(oversized));
}

test "registry lists only valid project files sorted by name" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const registry = try std.fmt.allocPrint(testing.allocator, "{s}/projects", .{dir_buffer[0..len]});
    defer testing.allocator.free(registry);
    try tmp.dir.createDirPath(io, "projects");

    const zeta_path = try std.fs.path.join(testing.allocator, &.{ registry, "zeta.json" });
    defer testing.allocator.free(zeta_path);
    const alpha_path = try std.fs.path.join(testing.allocator, &.{ registry, "alpha.json" });
    defer testing.allocator.free(alpha_path);
    try save(testing.allocator, io, zeta_path, .{
        .name = "zeta",
        .binary = "/bin/zeta",
        .renames = &.{.{ .raw = "z", .name = "renamed_z" }},
        .addresses = &.{.{ .address = 0x1000, .name = "global", .library = "libdemo.so.1" }},
        .variables = &.{.{ .address = 0x1000, .name = "x", .new_name = "count", .library = "libdemo.so.1" }},
    });
    try save(testing.allocator, io, alpha_path, .{ .name = "alpha", .binary = "/bin/alpha" });
    try tmp.dir.writeFile(io, .{ .sub_path = "projects/invalid.json", .data = "{broken" });
    try tmp.dir.writeFile(io, .{ .sub_path = "projects/ignored.txt", .data = "not json" });

    const entries = try listIn(testing.allocator, io, registry);
    defer freeEntries(testing.allocator, entries);
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqualStrings("alpha", entries[0].name);
    try testing.expectEqualStrings("zeta", entries[1].name);
    try testing.expect(std.mem.endsWith(u8, entries[0].json_path, "alpha.json"));
    try testing.expectEqualStrings("renamed_z", entries[1].renames[0].name);
    try testing.expectEqualStrings("libdemo.so.1", entries[1].addresses[0].library.?);
    try testing.expectEqualStrings("libdemo.so.1", entries[1].variables[0].library.?);
}

test "project JSON paths are stable, private and content-addressed" {
    const first = try jsonPathIn(testing.allocator, "/tmp/registry", "/bin/a");
    defer testing.allocator.free(first);
    const second = try jsonPathIn(testing.allocator, "/tmp/registry", "/bin/a");
    defer testing.allocator.free(second);
    const other = try jsonPathIn(testing.allocator, "/tmp/registry", "/bin/b");
    defer testing.allocator.free(other);
    try testing.expectEqualStrings(first, second);
    try testing.expect(!std.mem.eql(u8, first, other));
    try testing.expect(std.mem.endsWith(u8, first, ".json"));
}

test "atomic metadata write creates a 0600 project and leaves no temp files" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/deep/project.json", .{dir_buffer[0..len]});
    defer testing.allocator.free(path);
    const payload = "{\"version\":1,\"name\":\"demo\",\"binary\":\"/bin/demo\"}";
    try writeBytes(testing.allocator, io, path, payload);
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, .limited(1024));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(payload, bytes);
    var dir = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(path).?, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        try testing.expect(std.mem.indexOf(u8, entry.name, ".tmp-") == null);
        count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "environment overrides isolate the project root and control socket" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const root = try std.fmt.allocPrint(testing.allocator, "{s}/re", .{dir_buffer[0..len]});
    defer testing.allocator.free(root);
    const socket_path = try std.fmt.allocPrint(testing.allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer testing.allocator.free(socket_path);
    support.setEnv("NITRO_RE_CONFIG", root);
    defer support.unsetEnv("NITRO_RE_CONFIG");
    support.setEnv("NITRO_RE_SOCKET", socket_path);
    defer support.unsetEnv("NITRO_RE_SOCKET");
    const resolved_root = try configRoot(testing.allocator);
    defer testing.allocator.free(resolved_root);
    try testing.expectEqualStrings(root, resolved_root);
    const projects_path = try projectsDir(testing.allocator);
    defer testing.allocator.free(projects_path);
    const expected_projects = try std.fmt.allocPrint(testing.allocator, "{s}/projects", .{root});
    defer testing.allocator.free(expected_projects);
    try testing.expectEqualStrings(expected_projects, projects_path);
    const resolved_socket = try defaultSocketPath(testing.allocator);
    defer testing.allocator.free(resolved_socket);
    try testing.expectEqualStrings(socket_path, resolved_socket);
}

test "overlay image identities round trip and legacy records remain main only" {
    const allocator = testing.allocator;
    const bytes = try encode(allocator, .{
        .name = "demo",
        .binary = "/tmp/demo",
        .addresses = &.{
            .{ .address = 0x1000, .name = "main_global" },
            .{ .address = 0x1000, .name = "library_global", .library = "libdemo.so.1" },
        },
        .variables = &.{.{ .address = 0x2000, .name = "x", .new_name = "count", .library = "libdemo.so.1" }},
    });
    defer allocator.free(bytes);
    var parsed = try decode(allocator, bytes);
    defer parsed.deinit();
    try testing.expect(parsed.value.addresses[0].library == null);
    try testing.expectEqual(@as(u32, 2), parsed.value.version);
    try testing.expectEqualStrings("libdemo.so.1", parsed.value.addresses[1].library.?);
    try testing.expectEqualStrings("libdemo.so.1", parsed.value.variables[0].library.?);
    var legacy = try decode(allocator,
        \\{"version":1,"name":"demo","binary":"/tmp/demo","addresses":[{"address":4096,"name":"global"}],"variables":[{"address":4096,"name":"x","new_name":"count"}]}
    );
    defer legacy.deinit();
    try testing.expectEqual(@as(u32, 1), legacy.value.version);
    try testing.expect(legacy.value.addresses[0].library == null);
    try testing.expect(legacy.value.variables[0].library == null);
    try testing.expectError(error.InvalidLibraryIdentity, decodeError(
        \\{"name":"demo","binary":"/tmp/demo","addresses":[{"address":4096,"name":"global","library":"/machine/libdemo.so"}]}
    ));
}
