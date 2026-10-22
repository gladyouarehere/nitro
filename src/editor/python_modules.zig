//! Session-local root-module candidates from the selected Python interpreter.
//! Discovery, parsing and allocation happen once on a worker. The release/acquire
//! status edge publishes an immutable cache, retained until the worker is joined.
const std = @import("std");

pub const Status = enum(u8) { idle, checking, ready, failed };

const max_modules = 8192;
const max_name_bytes = 255;
const stdout_bytes = 1024 * 1024;
const stderr_bytes = 16 * 1024;
const max_paths = 128;
const max_observations = 65536;
const max_namespace_entries = 128;
const namespace_depth = 2;

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: ?*const std.process.Environ.Map,
    interpreter: []const u8,
    project_root: []const u8,
    status_value: std.atomic.Value(u8) = .init(@backingInt(Status.idle)),
    worker: ?std.Thread = null,
    index: ?Index = null,

    /// Configuration is borrowed for the session. Keep the Runtime at a stable
    /// address after ensure(); ensure/deinit are owned by the editor thread.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        environ_map: ?*const std.process.Environ.Map,
        interpreter: []const u8,
        project_root: []const u8,
    ) Runtime {
        return .{
            .allocator = allocator,
            .io = io,
            .environ_map = environ_map,
            .interpreter = interpreter,
            .project_root = project_root,
        };
    }

    pub fn deinit(self: *Runtime) void {
        if (self.worker) |thread| thread.join();
        if (self.index) |*index| index.deinit();
        self.* = undefined;
    }

    pub fn status(self: *const Runtime) Status {
        return @fromBackingInt(@intCast(self.status_value.load(.acquire)));
    }

    pub fn names(self: *const Runtime) []const []const u8 {
        if (self.status() != .ready) return &.{};
        return self.index.?.names;
    }

    /// A failed pass is terminal too: typing never retries or launches another
    /// interpreter. Ordinary server results remain available to the caller.
    pub fn ensure(self: *Runtime) void {
        if (self.status_value.cmpxchgStrong(
            @backingInt(Status.idle),
            @backingInt(Status.checking),
            .acq_rel,
            .acquire,
        ) != null) return;
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch {
            self.status_value.store(@backingInt(Status.failed), .release);
            return;
        };
    }

    fn workerMain(self: *Runtime) void {
        const index = self.discover() catch {
            self.status_value.store(@backingInt(Status.failed), .release);
            return;
        };
        self.index = index;
        self.status_value.store(@backingInt(Status.ready), .release);
    }

    fn discover(self: *Runtime) !Index {
        const process = try std.process.run(self.allocator, self.io, .{
            .argv = &.{
                self.interpreter,
                "-B",
                "-c",
                discovery_script,
                self.project_root,
                std.fmt.comptimePrint("{d}", .{max_modules}),
                std.fmt.comptimePrint("{d}", .{max_name_bytes}),
                std.fmt.comptimePrint("{d}", .{stdout_bytes}),
                std.fmt.comptimePrint("{d}", .{max_paths}),
                std.fmt.comptimePrint("{d}", .{max_observations}),
                std.fmt.comptimePrint("{d}", .{max_namespace_entries}),
                std.fmt.comptimePrint("{d}", .{namespace_depth}),
            },
            .cwd = .{ .path = self.project_root },
            .environ_map = self.environ_map,
            .stdout_limit = .limited(stdout_bytes),
            .stderr_limit = .limited(stderr_bytes),
        });
        defer self.allocator.free(process.stdout);
        defer self.allocator.free(process.stderr);
        if (process.term != .exited or process.term.exited != 0) return error.DiscoveryFailed;
        return parse(self.allocator, process.stdout);
    }
};

const Index = struct {
    allocator: std.mem.Allocator,
    storage: []u8,
    names: []const []const u8 = &.{},

    fn deinit(self: *Index) void {
        self.allocator.free(self.names);
        self.allocator.free(self.storage);
        self.* = undefined;
    }
};

/// The wire format is one ASCII Python root identifier per line. Non-ASCII
/// filesystem names are deliberately omitted rather than approximating Python's
/// Unicode identifier tables. No candidate can introduce a dotted import/edit.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    for ([_][]const u8{
        "False",   "None",     "True",     "and",    "as",   "assert", "async",  "await",
        "break",   "class",    "continue", "def",    "del",  "elif",   "else",   "except",
        "finally", "for",      "from",     "global", "if",   "import", "in",     "is",
        "lambda",  "nonlocal", "not",      "or",     "pass", "raise",  "return", "try",
        "while",   "with",     "yield",
    }) |keyword| {
        if (std.mem.eql(u8, name, keyword)) return false;
    }
    return true;
}

fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Index {
    if (bytes.len > stdout_bytes) return error.OutputTooLarge;
    var index: Index = .{ .allocator = allocator, .storage = try allocator.dupe(u8, bytes) };
    errdefer index.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    var lines = std.mem.splitScalar(u8, index.storage, '\n');
    while (lines.next()) |name| {
        if (!validName(name)) continue;
        const entry = try seen.getOrPut(name);
        if (entry.found_existing) continue;
        if (names.items.len == max_modules) return error.TooManyModules;
        try names.append(allocator, name);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    index.names = try names.toOwnedSlice(allocator);
    return index;
}

// Bootstrap the stdlib before restoring the project search path, so a local
// keyword.py/pkgutil.py is observed as a name, not executed by discovery. -B
// avoids bytecode writes. The selected environment and normal site setup remain
// intact; there is no isolated interpreter, installation or candidate import.
const discovery_script =
    \\import sys
    \\original_paths = sys.path[:]
    \\sys.path = [p for p in sys.path if p and p != '.' and p != sys.argv[1]]
    \\import os, keyword, pkgutil
    \\from importlib.machinery import EXTENSION_SUFFIXES
    \\MAX_MODULES, MAX_NAME, MAX_OUTPUT, MAX_PATHS, MAX_OBSERVATIONS, MAX_CHILDREN, MAX_DEPTH = map(int, sys.argv[2:])
    \\sys.path = original_paths
    \\root = os.getcwd()
    \\sys.path.insert(0, root)
    \\names = set()
    \\observations = 0
    \\def valid(name):
    \\    return name.isascii() and len(name) <= MAX_NAME and name.isidentifier() and not keyword.iskeyword(name)
    \\def add(name):
    \\    if valid(name):
    \\        names.add(name)
    \\        if len(names) > MAX_MODULES:
    \\            raise RuntimeError('module count limit')
    \\def observe():
    \\    global observations
    \\    observations += 1
    \\    if observations > MAX_OBSERVATIONS:
    \\        raise RuntimeError('filesystem observation limit')
    \\def entries(path, limit):
    \\    result = []
    \\    try:
    \\        with os.scandir(path) as scan:
    \\            for entry in scan:
    \\                observe()
    \\                if len(result) == limit:
    \\                    return None
    \\                result.append(entry)
    \\    except OSError:
    \\        return []
    \\    return sorted(result, key=lambda entry: entry.name)
    \\def file_module(name):
    \\    for suffix in ('.py', '.pyi', *EXTENSION_SUFFIXES):
    \\        if name.endswith(suffix):
    \\            stem = name[:-len(suffix)]
    \\            return stem if valid(stem) else None
    \\    return None
    \\def namespace(path, depth):
    \\    children = entries(path, MAX_CHILDREN)
    \\    if children is None:
    \\        return False
    \\    for child in children:
    \\        try:
    \\            if child.is_file(follow_symlinks=False) and file_module(child.name):
    \\                return True
    \\            if depth and valid(child.name) and child.is_dir(follow_symlinks=False) and namespace(child.path, depth - 1):
    \\                return True
    \\        except OSError:
    \\            continue
    \\    return False
    \\for name in sys.builtin_module_names:
    \\    add(name)
    \\paths = []
    \\seen_paths = set()
    \\for path in sys.path:
    \\    if not isinstance(path, str):
    \\        continue
    \\    path = os.path.abspath(path or root)
    \\    if path in seen_paths:
    \\        continue
    \\    seen_paths.add(path)
    \\    paths.append(path)
    \\    if len(paths) > MAX_PATHS:
    \\        raise RuntimeError('search path limit')
    \\for path in paths:
    \\    try:
    \\        for module in pkgutil.iter_modules([path]):
    \\            observe()
    \\            add(module.name)
    \\    except OSError:
    \\        continue
    \\    children = entries(path, MAX_OBSERVATIONS)
    \\    if children is None:
    \\        raise RuntimeError('directory entry limit')
    \\    for child in children:
    \\        try:
    \\            if child.is_file(follow_symlinks=False):
    \\                name = file_module(child.name)
    \\                if name:
    \\                    add(name)
    \\            elif valid(child.name) and child.name not in names and child.is_dir(follow_symlinks=False) and namespace(child.path, MAX_DEPTH):
    \\                add(child.name)
    \\        except OSError:
    \\            continue
    \\output = ''.join(name + '\n' for name in sorted(names)).encode('ascii')
    \\if len(output) > MAX_OUTPUT:
    \\    raise RuntimeError('output byte limit')
    \\sys.stdout.buffer.write(output)
;

fn expectNames(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |a, b| try std.testing.expectEqualStrings(a, b);
}

test "module parser sorts deduplicates and rejects non-root identifiers and keywords" {
    var index = try parse(std.testing.allocator, "zed\ntorch\nasync\nawait\nFalse\nNone\nTrue\n_thing2\n2bad\na.b\nfoo-bar\n foo\nfoo \n\xc3\xa9\nmatch\ncase\ntype\nzed\nalpha\ntorch\n");
    defer index.deinit();
    try expectNames(&.{ "_thing2", "alpha", "case", "match", "torch", "type", "zed" }, index.names);
    var reordered = try parse(std.testing.allocator, "type\nzed\nmatch\nalpha\ncase\n_thing2\ntorch");
    defer reordered.deinit();
    try expectNames(index.names, reordered.names);
}

test "module parser owns immutable output independently of subprocess bytes" {
    var bytes = [_]u8{ 'z', '\n', 'a', '\n', 'z', '\n' };
    var index = try parse(std.testing.allocator, &bytes);
    defer index.deinit();
    @memset(&bytes, 'x');
    try expectNames(&.{ "a", "z" }, index.names);
}

fn parserAllocationFailures(allocator: std.mem.Allocator) !void {
    var index = try parse(allocator, "torch\nalpha\ntorch\nclass\nz2\n");
    defer index.deinit();
    try expectNames(&.{ "alpha", "torch", "z2" }, index.names);
}

test "module parser releases all partial allocations on failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parserAllocationFailures, .{});
}

test "module parser bounds output identifiers and unique module count" {
    const t = std.testing;
    const oversized = try t.allocator.alloc(u8, stdout_bytes + 1);
    defer t.allocator.free(oversized);
    @memset(oversized, 'a');
    try t.expectError(error.OutputTooLarge, parse(t.allocator, oversized));
    var long_name: [max_name_bytes + 2]u8 = undefined;
    @memset(&long_name, 'a');
    long_name[max_name_bytes] = '\n';
    var index = try parse(t.allocator, &long_name);
    defer index.deinit();
    try t.expectEqual(@as(usize, 2), index.names.len);
    try t.expectEqual(@as(usize, max_name_bytes), index.names[1].len);
    @memset(&long_name, 'a');
    var rejected = try parse(t.allocator, &long_name);
    defer rejected.deinit();
    try t.expectEqual(@as(usize, 0), rejected.names.len);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(t.allocator);
    for (0..max_modules) |i| {
        var buf: [32]u8 = undefined;
        try output.appendSlice(t.allocator, try std.fmt.bufPrint(&buf, "module_{d}\n", .{i}));
    }
    // Duplicates do not consume the unique-name limit.
    try output.appendSlice(t.allocator, "module_0\nmodule_1\n");
    var bounded = try parse(t.allocator, output.items);
    defer bounded.deinit();
    try t.expectEqual(@as(usize, max_modules), bounded.names.len);
    try output.appendSlice(t.allocator, "one_more_module\n");
    try t.expectError(error.TooManyModules, parse(t.allocator, output.items));
}

test "module runtime discovers real interpreter roots stubs and namespaces without importing them" {
    const t = std.testing;
    // This is only an availability probe of the real executable, never a mock
    // forwarding executable or a replacement for the discovery subprocess.
    const probe = std.process.run(t.allocator, t.io, .{
        .argv = &.{ "python3", "-B", "-c", "import sys; sys.exit(0)" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch |err| {
        if (err == error.FileNotFound) return error.SkipZigTest;
        return err;
    };
    defer t.allocator.free(probe.stdout);
    defer t.allocator.free(probe.stderr);
    try t.expect(probe.term == .exited and probe.term.exited == 0);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    try tmp.dir.createDir(t.io, "nitro_namespace_fixture", .default_dir);
    try tmp.dir.createDir(t.io, "nitro_namespace_fixture/nested", .default_dir);
    try tmp.dir.createDir(t.io, "nitro_stub_package_fixture", .default_dir);
    try tmp.dir.createDir(t.io, "nitro_package_fixture", .default_dir);
    for ([_][]const u8{
        "nitro_module_fixture.py",
        "nitro_stub_fixture.pyi",
        "nitro_namespace_fixture/nested/child.pyi",
        "nitro_stub_package_fixture/__init__.pyi",
        "nitro_package_fixture/__init__.py",
        "keyword.py",
        "pkgutil.py",
        "class.py",
    }) |path| {
        var file = try tmp.dir.createFile(t.io, path, .{});
        defer file.close(t.io);
        try file.writeStreamingAll(t.io, "raise RuntimeError('candidate must never be imported')\n");
    }
    var runtime = Runtime.init(t.allocator, t.io, null, "python3", root);
    defer runtime.deinit();
    try t.expectEqual(Status.idle, runtime.status());
    try t.expectEqual(@as(usize, 0), runtime.names().len);
    runtime.ensure();
    const worker = runtime.worker;
    runtime.ensure();
    try t.expectEqual(worker, runtime.worker);
    for (0..10000) |_| {
        if (runtime.status() != .checking) break;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expectEqual(Status.ready, runtime.status());
    const names = runtime.names();
    for ([_][]const u8{
        "sys",
        "keyword",
        "pkgutil",
        "nitro_module_fixture",
        "nitro_stub_fixture",
        "nitro_namespace_fixture",
        "nitro_stub_package_fixture",
        "nitro_package_fixture",
    }) |expected| {
        var found = false;
        for (names) |name| {
            if (std.mem.eql(u8, name, expected)) found = true;
        }
        try t.expect(found);
    }
    for (names, 0..) |name, i| {
        try t.expect(validName(name));
        if (i != 0) try t.expect(std.mem.lessThan(u8, names[i - 1], name));
    }
    runtime.ensure();
    try t.expectEqual(worker, runtime.worker);
    try t.expectEqual(names.ptr, runtime.names().ptr);
}

test "module runtime fails once without exposing partial results or changing interpreter" {
    const t = std.testing;
    var runtime = Runtime.init(t.allocator, t.io, null, "/nitro-missing-selected-python", ".");
    defer runtime.deinit();
    runtime.ensure();
    for (0..5000) |_| {
        if (runtime.status() != .checking) break;
        try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
    }
    try t.expectEqual(Status.failed, runtime.status());
    try t.expectEqual(@as(usize, 0), runtime.names().len);
    const worker = runtime.worker;
    runtime.ensure();
    try t.expectEqual(worker, runtime.worker);
}
