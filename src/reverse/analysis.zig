//! reverse/analysis — binutils on a worker, never on the frame thread.
//!
//! Analysis is two cheap commands (`nm`, `objdump` headers, `ldd`) plus one
//! `nm -D` per linked library. Disassembly is a targeted objdump address
//! range, so a 100 MB binary is never fully materialised as instruction text.
//! The worker owns every tool invocation; the frame thread polls results and
//! owns their memory.
const std = @import("std");
const model = @import("model.zig");
const projects = @import("projects.zig");
const spsc = @import("../core/spsc.zig");

pub const max_nm_bytes: usize = 64 * 1024 * 1024;
pub const max_objdump_bytes: usize = 256 * 1024 * 1024;
pub const max_tool_metadata_bytes: usize = 1024 * 1024;
pub const max_library_symbols: usize = 4000;
pub const max_libraries: usize = 64;

pub const AnalysisResult = struct {
    generation: u64,
    app_symbols: []model.Symbol = &.{},
    libraries: []model.Library = &.{},
    err: ?[]u8 = null,

    pub fn deinit(self: *AnalysisResult, allocator: std.mem.Allocator) void {
        for (self.app_symbols) |*symbol| symbol.deinit(allocator);
        allocator.free(self.app_symbols);
        for (self.libraries) |*library| library.deinit(allocator);
        allocator.free(self.libraries);
        if (self.err) |message| allocator.free(message);
    }
};

pub const DisassemblyResult = struct {
    token: u64,
    label: []u8,
    library_index: ?usize,
    address: u64,
    size: u64,
    lines: []model.AsmLine = &.{},
    err: ?[]u8 = null,

    pub fn deinit(self: *DisassemblyResult, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
        for (self.lines) |line| allocator.free(line.text);
        allocator.free(self.lines);
        if (self.err) |message| allocator.free(message);
    }
};

pub const Event = union(enum) {
    analysis: AnalysisResult,
    disassembly: DisassemblyResult,
};

const Request = union(enum) {
    analyze: struct { generation: u64, path: []u8 },
    disassemble: struct {
        token: u64,
        path: []u8,
        label: []u8,
        address: u64,
        size: u64,
        library_index: ?usize,
    },
    save: struct { path: []u8, bytes: []u8 },
};

fn freeRequest(allocator: std.mem.Allocator, request: Request) void {
    switch (request) {
        .analyze => |job| allocator.free(job.path),
        .disassemble => |job| {
            allocator.free(job.path);
            allocator.free(job.label);
        },
        .save => |job| {
            allocator.free(job.path);
            allocator.free(job.bytes);
        },
    }
}

pub const Worker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    requests: spsc.Spsc(Request, 8) = .{},
    results: spsc.Spsc(Event, 8) = .{},
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn create(allocator: std.mem.Allocator, io: std.Io) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io };
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        return self;
    }

    pub fn destroy(self: *Worker) void {
        self.stop.store(true, .release);
        if (self.thread) |thread| thread.join();
        while (self.requests.pop()) |request| freeRequest(self.allocator, request);
        while (self.results.pop()) |event| self.freeEvent(event);
        self.allocator.destroy(self);
    }

    pub fn poll(self: *Worker) ?Event {
        return self.results.pop();
    }

    pub fn analyze(self: *Worker, generation: u64, path: []const u8) !void {
        const request: Request = .{ .analyze = .{
            .generation = generation,
            .path = try self.allocator.dupe(u8, path),
        } };
        errdefer freeRequest(self.allocator, request);
        try self.requests.push(request);
    }

    pub fn disassemble(
        self: *Worker,
        token: u64,
        path: []const u8,
        label: []const u8,
        address: u64,
        size: u64,
        library_index: ?usize,
    ) !void {
        const request: Request = .{ .disassemble = .{
            .token = token,
            .path = try self.allocator.dupe(u8, path),
            .label = try self.allocator.dupe(u8, label),
            .address = address,
            .size = size,
            .library_index = library_index,
        } };
        errdefer freeRequest(self.allocator, request);
        try self.requests.push(request);
    }

    pub fn save(self: *Worker, path: []const u8, bytes: []const u8) !void {
        const request: Request = .{ .save = .{
            .path = try self.allocator.dupe(u8, path),
            .bytes = try self.allocator.dupe(u8, bytes),
        } };
        errdefer freeRequest(self.allocator, request);
        try self.requests.push(request);
    }

    fn freeEvent(self: *Worker, event: Event) void {
        switch (event) {
            .analysis => |value| {
                var owned = value;
                owned.deinit(self.allocator);
            },
            .disassembly => |value| {
                var owned = value;
                owned.deinit(self.allocator);
            },
        }
    }

    fn publish(self: *Worker, event: Event) void {
        const value = event;
        while (!self.stop.load(.acquire)) {
            self.results.push(value) catch {
                std.Io.sleep(self.io, .fromNanoseconds(2 * std.time.ns_per_ms), .awake) catch {};
                continue;
            };
            return;
        }
        self.freeEvent(value);
    }

    fn workerMain(self: *Worker) void {
        while (!self.stop.load(.acquire)) {
            const request = self.requests.pop() orelse {
                std.Io.sleep(self.io, .fromNanoseconds(2 * std.time.ns_per_ms), .awake) catch {};
                continue;
            };
            switch (request) {
                .analyze => |job| {
                    var result = analyzePath(self.allocator, self.io, job.path) catch |err| AnalysisResult{
                        .generation = job.generation,
                        .err = std.fmt.allocPrint(self.allocator, "analysis failed: {s}", .{@errorName(err)}) catch null,
                    };
                    result.generation = job.generation;
                    self.allocator.free(job.path);
                    self.publish(.{ .analysis = result });
                },
                .disassemble => |job| {
                    var result = DisassemblyResult{
                        .token = job.token,
                        .label = job.label,
                        .library_index = job.library_index,
                        .address = job.address,
                        .size = job.size,
                    };
                    result.lines = disassemblePath(
                        self.allocator,
                        self.io,
                        job.path,
                        job.address,
                        job.size,
                    ) catch |err| blk: {
                        result.err = std.fmt.allocPrint(self.allocator, "disassembly failed: {s}", .{@errorName(err)}) catch null;
                        break :blk &.{};
                    };
                    self.allocator.free(job.path);
                    self.publish(.{ .disassembly = result });
                },
                .save => |job| {
                    projects.writeBytes(self.allocator, self.io, job.path, job.bytes) catch {};
                    self.allocator.free(job.path);
                    self.allocator.free(job.bytes);
                },
            }
        }
    }
};

const Tool = struct {
    stdout: []u8,
    stderr: []u8,
    success: bool,

    fn deinit(self: Tool, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

fn runTool(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    limit: usize,
) !Tool {
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromNanoseconds(30 * std.time.ns_per_s), .clock = .awake } },
    });
    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .success = result.term.success(),
    };
}

fn analyzePath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !AnalysisResult {
    var app_symbols: []model.Symbol = &.{};
    var libraries: []model.Library = &.{};
    errdefer {
        for (app_symbols) |*symbol| symbol.deinit(allocator);
        allocator.free(app_symbols);
        for (libraries) |*library| library.deinit(allocator);
        allocator.free(libraries);
    }

    const nm_argv = [_][]const u8{ "nm", "-S", "-n", "-C", "--defined-only", path };
    const nm = runTool(allocator, io, &nm_argv, max_nm_bytes) catch |err| switch (err) {
        error.FileNotFound => return error.MissingNm,
        else => return err,
    };
    defer nm.deinit(allocator);
    var nm_symbols: []model.Symbol = &.{};
    if (nm.success and nm.stdout.len != 0) nm_symbols = try model.parseNm(allocator, nm.stdout);
    defer allocator.free(nm_symbols);

    // A normal binary's nm table is authoritative and much cheaper than
    // asking objdump for every instruction header. Only fall back to objdump
    // labels when nm returns nothing (stripped executable/object).
    var headers: []model.FunctionHeader = &.{};
    if (nm_symbols.len == 0) {
        const objdump_argv = [_][]const u8{ "objdump", "-d", "-C", "--no-show-raw-insn", path };
        if (runTool(allocator, io, &objdump_argv, max_objdump_bytes)) |objdump| {
            defer objdump.deinit(allocator);
            if (objdump.success) headers = try model.parseObjdumpHeaders(allocator, objdump.stdout);
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.StreamTooLong => {},
            else => return err,
        }
    }
    defer {
        for (headers) |header| allocator.free(header.name);
        allocator.free(headers);
    }
    app_symbols = try model.joinSymbols(allocator, nm_symbols, headers);

    // NEEDED sonames plus the ldconfig cache, not `ldd`: analysing a
    // potentially hostile binary must never execute its loader.
    const readelf_argv = [_][]const u8{ "readelf", "-d", path };
    var needed: []model.LibraryPath = &.{};
    if (runTool(allocator, io, &readelf_argv, max_tool_metadata_bytes)) |readelf| {
        defer readelf.deinit(allocator);
        if (readelf.success) needed = try model.parseReadelfNeeded(allocator, readelf.stdout);
    } else |_| {}
    defer {
        for (needed) |lib| {
            allocator.free(lib.name);
            allocator.free(lib.path);
        }
        allocator.free(needed);
    }
    const ldconfig_argv = [_][]const u8{ "ldconfig", "-p" };
    var cache: []model.LibraryPath = &.{};
    if (runTool(allocator, io, &ldconfig_argv, max_tool_metadata_bytes)) |ldconfig| {
        defer ldconfig.deinit(allocator);
        if (ldconfig.success) cache = try model.parseLdconfig(allocator, ldconfig.stdout);
    } else |_| {}
    defer {
        for (cache) |lib| {
            allocator.free(lib.name);
            allocator.free(lib.path);
        }
        allocator.free(cache);
    }

    var list: std.ArrayList(model.Library) = .empty;
    errdefer {
        for (list.items) |*library| library.deinit(allocator);
        list.deinit(allocator);
    }
    for (needed) |lib| {
        if (list.items.len >= max_libraries) break;
        var resolved: ?[]const u8 = null;
        for (cache) |candidate| {
            if (std.mem.eql(u8, candidate.name, lib.name)) {
                resolved = candidate.path;
                break;
            }
        }
        const library_path = resolved orelse lib.name;
        var symbols: []model.Symbol = &.{};
        if (resolved != null) {
            const nm_d_argv = [_][]const u8{ "nm", "-D", "-S", "-n", "-C", "--defined-only", library_path };
            if (runTool(allocator, io, &nm_d_argv, max_nm_bytes)) |nm_d| {
                defer nm_d.deinit(allocator);
                if (nm_d.success and nm_d.stdout.len != 0)
                    symbols = model.parseNmLimit(allocator, nm_d.stdout, max_library_symbols) catch &.{};
            } else |_| {}
        }
        try list.append(allocator, .{
            .name = try allocator.dupe(u8, model.libraryShortName(lib.name)),
            .path = try allocator.dupe(u8, library_path),
            .symbols = symbols,
        });
    }
    std.mem.sort(model.Library, list.items, {}, struct {
        fn lessThan(_: void, a: model.Library, b: model.Library) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    libraries = try list.toOwnedSlice(allocator);

    return .{
        .generation = 0,
        .app_symbols = app_symbols,
        .libraries = libraries,
    };
}

fn disassemblePath(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    address: u64,
    size: u64,
) ![]model.AsmLine {
    const extent = if (size == 0 or size > 1024 * 1024) model.default_unknown_size else size;
    const stop_address = address + extent;
    const start_arg = try std.fmt.allocPrint(allocator, "--start-address=0x{x}", .{address});
    defer allocator.free(start_arg);
    const stop_arg = try std.fmt.allocPrint(allocator, "--stop-address=0x{x}", .{stop_address});
    defer allocator.free(stop_arg);
    const argv = [_][]const u8{ "objdump", "-d", "-C", "--no-show-raw-insn", start_arg, stop_arg, path };
    const objdump = runTool(allocator, io, &argv, max_objdump_bytes) catch |err| switch (err) {
        error.FileNotFound => return error.MissingObjdump,
        else => return err,
    };
    defer objdump.deinit(allocator);
    if (!objdump.success) return error.ObjdumpFailed;
    const lines = try model.parseObjdumpInstructions(allocator, objdump.stdout);
    if (lines.len == 0) {
        allocator.free(lines);
        return error.NoInstructions;
    }
    return lines;
}

const testing = std.testing;

test "worker analysis and targeted disassembly are safe to drive headless" {
    // /proc/self/exe is a real, unstripped ELF while tests run. Skip on hosts
    // without the binutils this feature requires.
    const io = testing.io;
    var worker = try Worker.create(testing.allocator, io);
    defer worker.destroy();
    worker.analyze(1, "/proc/self/exe") catch return;
    var got_analysis = false;
    for (0..5000) |_| {
        if (worker.poll()) |event| switch (event) {
            .analysis => |value| {
                var result = value;
                defer result.deinit(testing.allocator);
                try testing.expectEqual(@as(u64, 1), result.generation);
                got_analysis = true;
                if (result.err != null) return;
                if (result.app_symbols.len == 0) return;
                const target = model.targetOf(&result.app_symbols[0], null);
                try worker.disassemble(7, "/proc/self/exe", target.display_name, target.address, target.size, null);
            },
            .disassembly => |value| {
                var result = value;
                defer result.deinit(testing.allocator);
                try testing.expectEqual(@as(u64, 7), result.token);
                try testing.expect(result.lines.len != 0);
                return;
            },
        };
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    if (got_analysis) return error.DisassemblyTimedOut;
    return error.AnalysisTimedOut;
}
