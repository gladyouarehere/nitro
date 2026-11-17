//! reverse/analysis — binutils on a worker, never on the frame thread.
//!
//! Analysis is two cheap commands (`nm`, `objdump` headers, `ldd`) plus one
//! `nm -D` per linked library. Disassembly is targeted Intel-syntax objdump
//! around the selected function (context included), so it reads like NASM. It
//! is still a bounded address range: a 100 MB binary is never fully
//! materialised as instruction text.
//! The worker owns every tool invocation; the frame thread polls results and
//! owns their memory.
const std = @import("std");
const model = @import("model.zig");
const projects = @import("projects.zig");
const spsc = @import("../core/spsc.zig");
const callgraph = @import("callgraph.zig");
const dataflow = @import("dataflow.zig");

pub const max_nm_bytes: usize = 64 * 1024 * 1024;
pub const max_objdump_bytes: usize = 256 * 1024 * 1024;

/// Instructions on each side of the selected function so the assembly pane can
/// scroll into its neighbours. Kept modest: objdump materialises text for the
/// whole requested range on the worker.
pub const disassembly_context_bytes: u64 = 0x400;
pub const max_tool_metadata_bytes: usize = 1024 * 1024;
pub const max_strings_bytes: usize = 32 * 1024 * 1024;
pub const max_library_symbols: usize = 4000;
pub const max_libraries: usize = 64;

pub const AnalysisResult = struct {
    generation: u64,
    app_symbols: []model.Symbol = &.{},
    libraries: []model.Library = &.{},
    strings: []model.StringEntry = &.{},
    image_base: u64 = 0,
    err: ?[]u8 = null,

    pub fn deinit(self: *AnalysisResult, allocator: std.mem.Allocator) void {
        for (self.app_symbols) |*symbol| symbol.deinit(allocator);
        allocator.free(self.app_symbols);
        for (self.libraries) |*library| library.deinit(allocator);
        allocator.free(self.libraries);
        for (self.strings) |*entry| entry.deinit(allocator);
        allocator.free(self.strings);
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

pub const DecompilationResult = struct {
    token: u64,
    label: []u8,
    library_index: ?usize,
    address: u64,
    size: u64,
    decompilation: model.Decompilation = .{},
    err: ?[]u8 = null,

    pub fn deinit(self: *DecompilationResult, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
        self.decompilation.deinit(allocator);
        if (self.err) |message| allocator.free(message);
    }
};

pub const XrefsResult = struct {
    token: u64,
    address: u64,
    entries: []model.Xref = &.{},
    err: ?[]u8 = null,

    pub fn deinit(self: *XrefsResult, allocator: std.mem.Allocator) void {
        for (self.entries) |*xref| xref.deinit(allocator);
        allocator.free(self.entries);
        if (self.err) |message| allocator.free(message);
    }
};

pub const CallGraphResult = struct {
    token: u64,
    graph: callgraph.CallGraph = .{},
    err: ?[]u8 = null,

    pub fn deinit(self: *CallGraphResult, allocator: std.mem.Allocator) void {
        self.graph.deinit(allocator);
        if (self.err) |message| allocator.free(message);
    }
};

/// What a value trace starts from, as the UI names it.
pub const TraceSeed = struct {
    kind: enum(u8) { memory, param, result, constant, local },
    /// Data address, function address (param/result/local) or the constant itself.
    value: u64,
    /// Parameter slot (`dataflow.param_count` layout).
    index: u8 = 0,
    /// Local: instruction addresses of the C line that assigns it.
    lo: u64 = 0,
    hi: u64 = 0,
    /// Symbol name: widens a memory seed to the whole symbol; names an
    /// import for a result seed.
    name: []const u8 = "",

    pub fn key(self: TraceSeed) u64 {
        var hasher = std.hash.Wyhash.init(0x7472_6163_65);
        hasher.update(&.{ @intFromEnum(self.kind), self.index });
        hasher.update(std.mem.asBytes(&self.value));
        hasher.update(std.mem.asBytes(&self.lo));
        hasher.update(std.mem.asBytes(&self.hi));
        hasher.update(self.name);
        return hasher.final();
    }
};

pub const TraceResult = struct {
    token: u64,
    trace: dataflow.Trace = .{},
    err: ?[]u8 = null,

    pub fn deinit(self: *TraceResult, allocator: std.mem.Allocator) void {
        self.trace.deinit(allocator);
        if (self.err) |message| allocator.free(message);
    }
};

/// Size and modification time; a changed stamp means the file was written.
pub const FileStamp = struct { size: u64 = 0, mtime: i96 = 0 };

pub const FileResult = struct {
    token: u64,
    stamp: FileStamp = .{},
    /// Null when the file is missing or unchanged since the request's stamp.
    bytes: ?[]u8 = null,

    pub fn deinit(self: *FileResult, allocator: std.mem.Allocator) void {
        if (self.bytes) |bytes| allocator.free(bytes);
    }
};

pub const Event = union(enum) {
    analysis: AnalysisResult,
    disassembly: DisassemblyResult,
    decompilation: DecompilationResult,
    xrefs: XrefsResult,
    callgraph: CallGraphResult,
    trace: TraceResult,
    file: FileResult,

    pub fn deinit(self: Event, allocator: std.mem.Allocator) void {
        switch (self) {
            inline else => |value| {
                var owned = value;
                owned.deinit(allocator);
            },
        }
    }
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
    decompile: struct {
        token: u64,
        path: []u8,
        label: []u8,
        address: u64,
        size: u64,
        library_index: ?usize,
    },
    xrefs: struct { token: u64, path: []u8, address: u64 },
    /// `spans` is owned by the request (`Project.app_symbols` extents).
    callgraph: struct { token: u64, path: []u8, spans: []callgraph.Span },
    /// `spans` and `seed.name` are owned by the request.
    trace: struct { token: u64, path: []u8, spans: []callgraph.Span, seed: TraceSeed },
    /// Reads `path` when its stamp differs from `stamp` (the agent mirror's
    /// editable names file); IO stays off the frame thread.
    read_file: struct { token: u64, path: []u8, stamp: FileStamp, limit: usize },
};

fn freeRequest(allocator: std.mem.Allocator, request: Request) void {
    switch (request) {
        .analyze => |job| allocator.free(job.path),
        .disassemble => |job| {
            allocator.free(job.path);
            allocator.free(job.label);
        },
        .decompile => |job| {
            allocator.free(job.path);
            allocator.free(job.label);
        },
        .xrefs => |job| allocator.free(job.path),
        .callgraph => |job| {
            allocator.free(job.path);
            allocator.free(job.spans);
        },
        .trace => |job| {
            allocator.free(job.path);
            allocator.free(job.spans);
            allocator.free(job.seed.name);
        },
        .read_file => |job| allocator.free(job.path),
    }
}

pub const Worker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    requests: spsc.Spsc(Request, 8) = .{},
    results: spsc.Spsc(Event, 8) = .{},
    stop: std.atomic.Value(bool) = .init(false),
    save_failed: std.atomic.Value(bool) = .init(false),
    group: std.Io.Group = .init,
    /// Metadata writes run on their own task: never queued behind a
    /// 120 s Ghidra run, never refused by a full request ring, and a burst
    /// of renames to one path collapses into its newest bytes.
    save_group: std.Io.Group = .init,
    save_mutex: std.Io.Mutex = .init,
    pending_saves: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    /// Whole-image disassembly shared by call graphs and value traces;
    /// worker-thread only, rebuilt when the binary or its symbols change.
    program: ?dataflow.Program = null,
    program_key: u64 = 0,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: ?*const std.process.Environ.Map) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .environ = environ };
        try self.save_group.concurrent(io, saverMain, .{self});
        errdefer {
            self.stop.store(true, .release);
            self.save_group.cancel(io);
        }
        try self.group.concurrent(io, workerMain, .{self});
        return self;
    }

    pub fn destroy(self: *Worker) void {
        self.stop.store(true, .release);
        self.group.cancel(self.io);
        // The saver drains every pending write before it exits.
        self.save_group.await(self.io) catch self.save_group.cancel(self.io);
        while (self.pending_saves.pop()) |job| {
            self.writeSave(job.key, job.value);
            self.allocator.free(job.key);
            self.allocator.free(job.value);
        }
        self.pending_saves.deinit(self.allocator);
        while (self.requests.pop()) |request| freeRequest(self.allocator, request);
        while (self.results.pop()) |event| self.freeEvent(event);
        if (self.program) |*program| program.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn poll(self: *Worker) ?Event {
        return self.results.pop();
    }

    pub fn takeSaveError(self: *Worker) bool {
        return self.save_failed.swap(false, .acq_rel);
    }

    fn writeSave(self: *Worker, path: []const u8, bytes: []const u8) void {
        projects.writeBytes(self.allocator, self.io, path, bytes) catch |err| {
            self.save_failed.store(true, .release);
            std.log.warn("RE project save failed for {s}: {s}", .{ path, @errorName(err) });
        };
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
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const request: Request = .{ .disassemble = .{
            .token = token,
            .path = owned_path,
            .label = try self.allocator.dupe(u8, label),
            .address = address,
            .size = size,
            .library_index = library_index,
        } };
        errdefer self.allocator.free(request.disassemble.label);
        try self.requests.push(request);
    }

    pub fn decompile(
        self: *Worker,
        token: u64,
        path: []const u8,
        label: []const u8,
        address: u64,
        size: u64,
        library_index: ?usize,
    ) !void {
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const request: Request = .{ .decompile = .{
            .token = token,
            .path = owned_path,
            .label = try self.allocator.dupe(u8, label),
            .address = address,
            .size = size,
            .library_index = library_index,
        } };
        errdefer self.allocator.free(request.decompile.label);
        try self.requests.push(request);
    }

    pub fn xrefs(self: *Worker, token: u64, path: []const u8, address: u64) !void {
        const request: Request = .{ .xrefs = .{
            .token = token,
            .path = try self.allocator.dupe(u8, path),
            .address = address,
        } };
        errdefer freeRequest(self.allocator, request);
        try self.requests.push(request);
    }

    /// Takes ownership of `spans` (allocated with the worker's allocator),
    /// also when queueing fails.
    pub fn callGraph(self: *Worker, token: u64, path: []const u8, spans: []callgraph.Span) !void {
        const owned_path = self.allocator.dupe(u8, path) catch |err| {
            self.allocator.free(spans);
            return err;
        };
        const request: Request = .{ .callgraph = .{ .token = token, .path = owned_path, .spans = spans } };
        errdefer freeRequest(self.allocator, request);
        try self.requests.push(request);
    }

    /// Takes ownership of `spans`, also when queueing fails.
    pub fn trace(self: *Worker, token: u64, path: []const u8, spans: []callgraph.Span, seed: TraceSeed) !void {
        const owned_path = self.allocator.dupe(u8, path) catch |err| {
            self.allocator.free(spans);
            return err;
        };
        const name = self.allocator.dupe(u8, seed.name) catch |err| {
            self.allocator.free(spans);
            self.allocator.free(owned_path);
            return err;
        };
        var owned_seed = seed;
        owned_seed.name = name;
        const request: Request = .{ .trace = .{ .token = token, .path = owned_path, .spans = spans, .seed = owned_seed } };
        errdefer freeRequest(self.allocator, request);
        try self.requests.push(request);
    }

    fn programFor(self: *Worker, path: []const u8, spans: []const callgraph.Span) !*dataflow.Program {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(path);
        hasher.update(std.mem.sliceAsBytes(spans));
        const key = hasher.final();
        if (self.program) |*program| {
            if (self.program_key == key) return program;
            program.deinit(self.allocator);
            self.program = null;
        }
        self.program = try loadProgram(self.allocator, self.io, path, spans);
        self.program_key = key;
        return &self.program.?;
    }

    fn runTrace(self: *Worker, path: []const u8, spans: []const callgraph.Span, seed: TraceSeed) !dataflow.Trace {
        const program = try self.programFor(path, spans);
        const resolved: dataflow.Seed = switch (seed.kind) {
            .memory => .{ .memory = .{ .address = seed.value, .name = seed.name } },
            .param => .{ .param = .{ .function = program.functionAt(seed.value) orelse return error.SeedNotFound, .index = seed.index } },
            .result => .{ .result = program.functionAt(seed.value) orelse program.externalNode(seed.name) orelse return error.SeedNotFound },
            .constant => .{ .constant = seed.value },
            .local => .{ .local = .{ .function = program.functionAt(seed.value) orelse return error.SeedNotFound, .lo = seed.lo, .hi = seed.hi } },
        };
        return program.trace(self.allocator, resolved);
    }

    pub fn readFile(self: *Worker, token: u64, path: []const u8, stamp: FileStamp, limit: usize) !void {
        const request: Request = .{ .read_file = .{ .token = token, .path = try self.allocator.dupe(u8, path), .stamp = stamp, .limit = limit } };
        errdefer freeRequest(self.allocator, request);
        try self.requests.push(request);
    }

    /// Replaces any not-yet-written bytes for `path`.
    pub fn save(self: *Worker, path: []const u8, bytes: []const u8) !void {
        const owned = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(owned);
        self.save_mutex.lockUncancelable(self.io);
        defer self.save_mutex.unlock(self.io);
        const entry = try self.pending_saves.getOrPut(self.allocator, path);
        if (entry.found_existing) {
            self.allocator.free(entry.value_ptr.*);
        } else {
            entry.key_ptr.* = self.allocator.dupe(u8, path) catch |err| {
                self.pending_saves.swapRemoveAt(entry.index);
                return err;
            };
        }
        entry.value_ptr.* = owned;
    }

    fn saverMain(self: *Worker) std.Io.Cancelable!void {
        while (true) {
            // Read before taking the lock: a save published before `stop`
            // is then guaranteed to be visible below.
            const stopping = self.stop.load(.acquire);
            self.save_mutex.lockUncancelable(self.io);
            const job = self.pending_saves.pop();
            self.save_mutex.unlock(self.io);
            if (job) |pending| {
                self.writeSave(pending.key, pending.value);
                self.allocator.free(pending.key);
                self.allocator.free(pending.value);
                continue;
            }
            if (stopping) return;
            try std.Io.sleep(self.io, .fromNanoseconds(5 * std.time.ns_per_ms), .awake);
        }
    }

    fn freeEvent(self: *Worker, event: Event) void {
        event.deinit(self.allocator);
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

    fn workerMain(self: *Worker) std.Io.Cancelable!void {
        while (!self.stop.load(.acquire)) {
            const request = self.requests.pop() orelse {
                try std.Io.sleep(self.io, .fromNanoseconds(2 * std.time.ns_per_ms), .awake);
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
                .decompile => |job| {
                    var result = DecompilationResult{
                        .token = job.token,
                        .label = job.label,
                        .library_index = job.library_index,
                        .address = job.address,
                        .size = job.size,
                    };
                    result.decompilation = decompilePath(
                        self.allocator,
                        self.io,
                        self.environ,
                        job.path,
                        job.address,
                    ) catch |err| blk: {
                        result.err = decompileErrorMessage(self.allocator, err);
                        break :blk .{};
                    };
                    self.allocator.free(job.path);
                    self.publish(.{ .decompilation = result });
                },
                .xrefs => |job| {
                    var result = XrefsResult{ .token = job.token, .address = job.address };
                    result.entries = xrefsPath(
                        self.allocator,
                        self.io,
                        self.environ,
                        job.path,
                        job.address,
                    ) catch |err| blk: {
                        result.err = xrefErrorMessage(self.allocator, err);
                        break :blk &.{};
                    };
                    self.allocator.free(job.path);
                    self.publish(.{ .xrefs = result });
                },
                .callgraph => |job| {
                    var result = CallGraphResult{ .token = job.token };
                    result.graph = blk: {
                        const program = self.programFor(job.path, job.spans) catch |err| {
                            result.err = callGraphErrorMessage(self.allocator, err);
                            break :blk .{};
                        };
                        break :blk callgraph.build(self.allocator, program.text, program.spans) catch |err| {
                            result.err = callGraphErrorMessage(self.allocator, err);
                            break :blk .{};
                        };
                    };
                    self.allocator.free(job.path);
                    self.allocator.free(job.spans);
                    self.publish(.{ .callgraph = result });
                },
                .trace => |job| {
                    var result = TraceResult{ .token = job.token };
                    result.trace = self.runTrace(job.path, job.spans, job.seed) catch |err| blk: {
                        result.err = traceErrorMessage(self.allocator, err);
                        break :blk .{};
                    };
                    freeRequest(self.allocator, request);
                    self.publish(.{ .trace = result });
                },
                .read_file => |job| {
                    var result = FileResult{ .token = job.token, .stamp = job.stamp };
                    if (std.Io.Dir.cwd().statFile(self.io, job.path, .{})) |stat| {
                        const stamp = FileStamp{ .size = stat.size, .mtime = stat.mtime.nanoseconds };
                        if (!std.meta.eql(stamp, job.stamp)) {
                            result.stamp = stamp;
                            result.bytes = std.Io.Dir.cwd().readFileAlloc(self.io, job.path, self.allocator, .limited(job.limit)) catch null;
                        }
                    } else |_| {}
                    self.allocator.free(job.path);
                    self.publish(.{ .file = result });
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
    return runToolTimeout(allocator, io, argv, limit, 30 * std.time.ns_per_s, null);
}

fn runToolTimeout(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    limit: usize,
    timeout_ns: u64,
    environ: ?*const std.process.Environ.Map,
) !Tool {
    try io.checkCancel();
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromNanoseconds(timeout_ns), .clock = .awake } },
        .environ_map = environ,
    });
    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .success = result.term.success(),
    };
}

fn analyzePath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !AnalysisResult {
    const file_stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    if (file_stat.kind != .file) return error.NotAFile;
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
    defer {
        for (nm_symbols) |*symbol| symbol.deinit(allocator);
        allocator.free(nm_symbols);
    }

    // A normal binary's nm table is authoritative and much cheaper than
    // asking objdump for every instruction header. Stripped files fall back
    // to dynamic exports, objdump labels and direct-branch discovery.
    if (nm_symbols.len != 0) {
        app_symbols = try model.joinSymbols(allocator, nm_symbols, &.{});
    } else {
        const nm_d_argv = [_][]const u8{ "nm", "-D", "-S", "-n", "-C", "--defined-only", path };
        var dynamic: []model.Symbol = &.{};
        if (runTool(allocator, io, &nm_d_argv, max_nm_bytes)) |nm_d| {
            defer nm_d.deinit(allocator);
            if (nm_d.success and nm_d.stdout.len != 0)
                dynamic = model.parseNmLimit(allocator, nm_d.stdout, model.max_symbols) catch &.{};
        } else |err| {
            if (err == error.Canceled) return err;
        }
        defer {
            for (dynamic) |*symbol| symbol.deinit(allocator);
            allocator.free(dynamic);
        }

        const objdump_argv = [_][]const u8{ "objdump", "-d", "-C", "--no-show-raw-insn", path };
        if (runTool(allocator, io, &objdump_argv, max_objdump_bytes)) |objdump| {
            defer objdump.deinit(allocator);
            if (objdump.success) {
                const headers = try model.parseObjdumpHeaders(allocator, objdump.stdout);
                defer {
                    for (headers) |header| allocator.free(header.name);
                    allocator.free(headers);
                }
                app_symbols = try model.discoverStrippedFunctions(allocator, objdump.stdout, dynamic, headers);
            }
        } else |err| switch (err) {
            error.FileNotFound, error.StreamTooLong => {},
            else => return err,
        }
        if (app_symbols.len == 0)
            app_symbols = try model.joinSymbols(allocator, dynamic, &.{});
    }

    // Strings are display data; the section table turns `strings -t x` file
    // offsets into the virtual addresses the disassembler reports.
    var sections: []model.Section = &.{};
    var image_base: u64 = 0;
    if (runTool(allocator, io, &.{ "readelf", "-S", "-W", "-l", path }, max_tool_metadata_bytes)) |section_tool| {
        defer section_tool.deinit(allocator);
        if (section_tool.success) {
            sections = model.parseSections(allocator, section_tool.stdout) catch &.{};
            image_base = model.parseImageBase(section_tool.stdout) orelse 0;
        }
    } else |err| {
        if (err == error.Canceled) return err;
    }
    defer allocator.free(sections);

    var strings: []model.StringEntry = &.{};
    errdefer {
        for (strings) |*entry| entry.deinit(allocator);
        allocator.free(strings);
    }
    if (runTool(allocator, io, &.{ "strings", "-a", "-n", "4", "-t", "x", path }, max_strings_bytes)) |strings_tool| {
        defer strings_tool.deinit(allocator);
        if (strings_tool.success) strings = model.parseStrings(allocator, strings_tool.stdout, sections) catch &.{};
    } else |err| {
        if (err == error.Canceled) return err;
    }

    // NEEDED sonames plus the ldconfig cache, not `ldd`: analysing a
    // potentially hostile binary must never execute its loader.
    const readelf_argv = [_][]const u8{ "readelf", "-d", path };
    var needed: []model.LibraryPath = &.{};
    if (runTool(allocator, io, &readelf_argv, max_tool_metadata_bytes)) |readelf| {
        defer readelf.deinit(allocator);
        if (readelf.success) needed = try model.parseReadelfNeeded(allocator, readelf.stdout);
    } else |err| {
        if (err == error.Canceled) return err;
    }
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
    } else |err| {
        if (err == error.Canceled) return err;
    }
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
        // Private/relocated libraries are not in ldconfig: look beside the
        // analysed binary before giving up. $ORIGIN-relative fixtures and
        // portable app bundles resolve here.
        var sibling_path: ?[]u8 = null;
        defer if (sibling_path) |owned| allocator.free(owned);
        if (resolved == null) {
            const directory = std.fs.path.dirname(path) orelse ".";
            const candidate_path = try std.fs.path.join(allocator, &.{ directory, lib.name });
            if (std.Io.Dir.cwd().statFile(io, candidate_path, .{})) |stat| {
                if (stat.kind == .file) {
                    sibling_path = candidate_path;
                    resolved = sibling_path.?;
                } else allocator.free(candidate_path);
            } else |err| {
                allocator.free(candidate_path);
                if (err == error.Canceled) return err;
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
            } else |err| {
                if (err == error.Canceled) return err;
            }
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
        .strings = strings,
        .image_base = image_base,
    };
}

fn disassemblePath(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    address: u64,
    size: u64,
) ![]model.AsmLine {
    const extent = model.instructionExtent(size);
    const start_address = address -| disassembly_context_bytes;
    const stop_address = std.math.add(u64, address, extent + disassembly_context_bytes) catch return error.AddressOutOfRange;
    const start_arg = try std.fmt.allocPrint(allocator, "--start-address=0x{x}", .{start_address});
    defer allocator.free(start_arg);
    const stop_arg = try std.fmt.allocPrint(allocator, "--stop-address=0x{x}", .{stop_address});
    defer allocator.free(stop_arg);
    // NASM-style: Intel operand order and `[base+disp]` memory syntax. objdump
    // has no NASM printer, so this is the closest available rendering.
    const argv = [_][]const u8{ "objdump", "-d", "-C", "-M", "intel", "--no-show-raw-insn", start_arg, stop_arg, path };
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

/// The whole image once, in Intel syntax (traces read operands; the call
/// graph only branch targets), so every later caller/callee query or value
/// trace is an in-memory pass.
fn loadProgram(allocator: std.mem.Allocator, io: std.Io, path: []const u8, spans: []const callgraph.Span) !dataflow.Program {
    const argv = [_][]const u8{ "objdump", "-d", "-C", "-M", "intel", "--no-show-raw-insn", path };
    // shortcut: objdump output is captured whole (256 MiB cap); stream-parse it if larger binaries matter.
    const objdump = runToolTimeout(allocator, io, &argv, max_objdump_bytes, 120 * std.time.ns_per_s, null) catch |err| switch (err) {
        error.FileNotFound => return error.MissingObjdump,
        else => return err,
    };
    allocator.free(objdump.stderr);
    if (!objdump.success) {
        allocator.free(objdump.stdout);
        return error.ObjdumpFailed;
    }
    const owned_spans = allocator.dupe(callgraph.Span, spans) catch |err| {
        allocator.free(objdump.stdout);
        return err;
    };
    return dataflow.Program.init(allocator, objdump.stdout, owned_spans) catch |err| {
        allocator.free(objdump.stdout);
        allocator.free(owned_spans);
        return err;
    };
}

fn traceErrorMessage(allocator: std.mem.Allocator, err: anyerror) ?[]u8 {
    return switch (err) {
        error.SeedNotFound => allocator.dupe(u8, "nothing to trace: the disassembly never refers to it") catch null,
        error.UnsupportedArchitecture => allocator.dupe(u8, "value traces support x86-64 binaries only") catch null,
        error.MissingObjdump, error.StreamTooLong, error.ObjdumpFailed => callGraphErrorMessage(allocator, err),
        else => std.fmt.allocPrint(allocator, "trace failed: {s}", .{@errorName(err)}) catch null,
    };
}

fn callGraphErrorMessage(allocator: std.mem.Allocator, err: anyerror) ?[]u8 {
    return switch (err) {
        error.MissingObjdump => allocator.dupe(u8, "objdump is required for the call graph") catch null,
        error.StreamTooLong => allocator.dupe(u8, "binary too large for the call graph (objdump output over 256 MiB)") catch null,
        error.ObjdumpFailed => allocator.dupe(u8, "objdump could not disassemble this file") catch null,
        else => std.fmt.allocPrint(allocator, "call graph failed: {s}", .{@errorName(err)}) catch null,
    };
}

test "disassembly rejects overflowing addresses before launching tools" {
    try std.testing.expectError(error.AddressOutOfRange, disassemblePath(std.testing.allocator, undefined, "unused", std.math.maxInt(u64), 1));
}

/// A user-local r2ghidra unpacked under `$XDG_DATA_HOME/nitro/r2ghidra` (or
/// `~/.local/share/nitro/r2ghidra`) makes the pane work without root. An
/// explicit SLEIGHHOME in the launch environment always wins.
fn localGhidraEnvironment(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
) !?std.process.Environ.Map {
    const base = environ orelse return null;
    if (base.get("SLEIGHHOME") != null) return null;
    var owned_data: ?[]u8 = null;
    defer if (owned_data) |owned| allocator.free(owned);
    const data_home = base.get("XDG_DATA_HOME") orelse blk: {
        const home = base.get("HOME") orelse return null;
        owned_data = try std.fs.path.join(allocator, &.{ home, ".local/share" });
        break :blk owned_data.?;
    };
    const root = try std.fs.path.join(allocator, &.{ data_home, "nitro", "r2ghidra" });
    defer allocator.free(root);
    const sleigh = try std.fs.path.join(allocator, &.{ root, "r2ghidra_sleigh" });
    defer allocator.free(sleigh);
    _ = std.Io.Dir.cwd().statFile(io, sleigh, .{}) catch |err| {
        if (err == error.Canceled) return err;
        return null;
    };

    var child = std.process.Environ.Map.init(allocator);
    errdefer child.deinit();
    try child.putAll(base);
    try child.put("R2_LIBR_PLUGINS", root);
    try child.put("SLEIGHHOME", sleigh);
    return child;
}

fn decompilePath(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    path: []const u8,
    address: u64,
) !model.Decompilation {
    var local_env = try localGhidraEnvironment(allocator, io, environ);
    defer if (local_env) |*map| map.deinit();
    const run_env = if (local_env) |*map| map else environ;
    // `aa` resolves call targets and argument types; the plugin's JSON form
    // carries source-offset annotations the hover link needs.
    const script = try std.fmt.allocPrint(allocator, "e scr.color=0; aa; s 0x{x}; pdgj", .{address});
    defer allocator.free(script);
    const argv = [_][]const u8{ "r2", "-q", "-e", "bin.cache=true", "-c", script, path };
    const r2 = runToolTimeout(allocator, io, &argv, model.max_decompile_bytes, 120 * std.time.ns_per_s, run_env) catch |err| switch (err) {
        error.FileNotFound => return error.MissingR2,
        else => return err,
    };
    defer r2.deinit(allocator);
    if (!r2.success) {
        std.debug.print("nitro re: r2 decompiler exited unsuccessfully: {s}\n", .{std.mem.trim(u8, r2.stderr, " \t\r\n")});
        return error.DecompilerFailed;
    }
    const trimmed = std.mem.trim(u8, r2.stdout, " \t\r\n");
    if (trimmed.len == 0) {
        std.debug.print("nitro re: r2 decompiler produced no output: {s}\n", .{std.mem.trim(u8, r2.stderr, " \t\r\n")});
        return error.DecompilerUnavailable;
    }
    return model.parseDecompilation(allocator, trimmed) catch |err| switch (err) {
        error.NoFunction => return error.NoFunction,
        error.DecompilationTooLarge => return error.DecompilationTooLarge,
        else => return error.InvalidDecompilerOutput,
    };
}

pub const max_xrefs_bytes: usize = 16 * 1024 * 1024;

/// `axtj` is radare2's cross-reference list in JSON. It needs the same `aa`
/// pass the decompiler runs; both execute on this worker so neither one can
/// stall the frame loop. The address argument is explicit, so no seek state
/// has to be kept between commands.
fn xrefsPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: ?*const std.process.Environ.Map,
    path: []const u8,
    address: u64,
) ![]model.Xref {
    const script = try std.fmt.allocPrint(allocator, "e scr.color=0; aa; axtj 0x{x}", .{address});
    defer allocator.free(script);
    const argv = [_][]const u8{ "r2", "-q", "-e", "bin.cache=true", "-c", script, path };
    const r2 = runToolTimeout(allocator, io, &argv, max_xrefs_bytes, 120 * std.time.ns_per_s, environ) catch |err| switch (err) {
        error.FileNotFound => return error.MissingR2,
        else => return err,
    };
    defer r2.deinit(allocator);
    if (!r2.success) {
        std.debug.print("nitro re: r2 xref lookup exited unsuccessfully: {s}\n", .{std.mem.trim(u8, r2.stderr, " \t\r\n")});
        return error.XrefsFailed;
    }
    const trimmed = std.mem.trim(u8, r2.stdout, " \t\r\n");
    if (trimmed.len == 0) return &.{};
    return model.parseXrefs(allocator, trimmed) catch return error.InvalidXrefs;
}

fn xrefErrorMessage(allocator: std.mem.Allocator, err: anyerror) ?[]u8 {
    const text = switch (err) {
        error.MissingR2 => "radare2 (r2) is required for cross references",
        error.InvalidXrefs => "r2 did not return reference JSON",
        error.XrefsFailed => "r2 cross-reference lookup failed",
        else => "cross-reference lookup failed",
    };
    return std.fmt.allocPrint(allocator, "{s}", .{text}) catch null;
}

fn decompileErrorMessage(allocator: std.mem.Allocator, err: anyerror) ?[]u8 {
    const text = switch (err) {
        error.MissingR2 => "radare2 (r2) is required for decompilation",
        error.DecompilerUnavailable => "Ghidra decompiler unavailable: install r2ghidra (sudo pacman -S r2ghidra)",
        error.NoFunction => "the decompiler found no function at this address",
        error.DecompilerFailed => "r2 decompilation failed",
        error.InvalidDecompilerOutput => "r2 did not return decompiler JSON",
        error.DecompilationTooLarge => "decompiled output exceeded the size limit",
        else => "decompilation failed",
    };
    return std.fmt.allocPrint(allocator, "{s}", .{text}) catch null;
}

const testing = std.testing;

test "worker analysis and targeted disassembly are safe to drive headless" {
    // /proc/self/exe is a real, unstripped ELF while tests run. Skip on hosts
    // without the binutils this feature requires.
    const io = testing.io;
    var worker = try Worker.create(testing.allocator, io, null);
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
            else => event.deinit(testing.allocator),
        };
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    if (got_analysis) return error.DisassemblyTimedOut;
    return error.AnalysisTimedOut;
}

test "worker decompilation succeeds or reports a usable backend error" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var worker = try Worker.create(testing.allocator, io, null);
    defer worker.destroy();
    var analysis = waitAnalysis(testing.allocator, io, worker, 11, "/proc/self/exe", 30_000) catch return;
    defer analysis.deinit(testing.allocator);
    if (analysis.app_symbols.len == 0) return error.SkipZigTest;
    const target = model.targetOf(&analysis.app_symbols[0], null);
    try worker.decompile(9, "/proc/self/exe", target.display_name, target.address, target.size, null);
    var result = try waitDecompilation(testing.allocator, io, worker, 9, 120_000);
    defer result.deinit(testing.allocator);
    if (result.err) |message| {
        try testing.expect(message.len != 0);
        return;
    }
    try testing.expect(result.decompilation.code.len != 0);
    try testing.expect(result.decompilation.lineCount() > 0);
}

const support = @import("test_support.zig");

fn waitAnalysis(
    allocator: std.mem.Allocator,
    io: std.Io,
    worker: *Worker,
    generation: u64,
    path: []const u8,
    timeout_ms: usize,
) !AnalysisResult {
    try worker.analyze(generation, path);
    for (0..timeout_ms) |_| {
        while (worker.poll()) |event| switch (event) {
            .analysis => |value| {
                if (value.generation != generation) {
                    var stale = value;
                    stale.deinit(allocator);
                    continue;
                }
                return value;
            },
            else => event.deinit(allocator),
        };
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    return error.AnalysisTimedOut;
}

fn waitDisassembly(
    allocator: std.mem.Allocator,
    io: std.Io,
    worker: *Worker,
    token: u64,
    timeout_ms: usize,
) !DisassemblyResult {
    for (0..timeout_ms) |_| {
        while (worker.poll()) |event| switch (event) {
            .disassembly => |value| {
                if (value.token != token) {
                    var stale = value;
                    stale.deinit(allocator);
                    continue;
                }
                return value;
            },
            else => event.deinit(allocator),
        };
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    return error.DisassemblyTimedOut;
}

fn waitDecompilation(
    allocator: std.mem.Allocator,
    io: std.Io,
    worker: *Worker,
    token: u64,
    timeout_ms: usize,
) !DecompilationResult {
    for (0..timeout_ms) |_| {
        while (worker.poll()) |event| switch (event) {
            .decompilation => |value| {
                if (value.token != token) {
                    var stale = value;
                    stale.deinit(allocator);
                    continue;
                }
                return value;
            },
            else => event.deinit(allocator),
        };
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    return error.DecompilationTimedOut;
}

test "worker cross references find a real fixture call site" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(path);
    var worker = try Worker.create(allocator, io, null);
    defer worker.destroy();
    var analysis = try waitAnalysis(allocator, io, worker, 21, path, 30_000);
    defer analysis.deinit(allocator);
    if (analysis.err != null) return error.SkipZigTest;
    const packet = findTestSymbol(analysis.app_symbols, "packet_parse") orelse return error.MissingFixtureSymbol;
    try worker.xrefs(5, path, packet.address);
    var result = try waitXrefs(allocator, io, worker, 5, 120_000);
    defer result.deinit(allocator);
    if (result.err) |message| {
        // r2 is an optional runtime dependency, like the decompiler backend.
        try testing.expect(message.len != 0);
        return;
    }
    try testing.expect(result.entries.len >= 1);
    for (result.entries) |xref| {
        try testing.expect(xref.from != 0);
        try testing.expect(xref.kind.len != 0);
    }
}

fn waitXrefs(
    allocator: std.mem.Allocator,
    io: std.Io,
    worker: *Worker,
    token: u64,
    timeout_ms: usize,
) !XrefsResult {
    for (0..timeout_ms) |_| {
        while (worker.poll()) |event| switch (event) {
            .xrefs => |value| {
                if (value.token != token) {
                    var stale = value;
                    stale.deinit(allocator);
                    continue;
                }
                return value;
            },
            else => event.deinit(allocator),
        };
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    return error.XrefsTimedOut;
}

test "fixture call graph links main to its callees and libc imports" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(path);
    var analysis = try analyzePath(allocator, io, path);
    defer analysis.deinit(allocator);
    const spans = try allocator.alloc(callgraph.Span, analysis.app_symbols.len);
    defer allocator.free(spans);
    for (analysis.app_symbols, spans) |symbol, *span| span.* = .{ .address = symbol.address, .size = symbol.size };
    var program = try loadProgram(allocator, io, path, spans);
    defer program.deinit(allocator);
    const graph = &program.calls;
    var main_index: ?u32 = null;
    var packet_index: ?u32 = null;
    for (analysis.app_symbols, 0..) |symbol, index| {
        if (std.mem.eql(u8, symbol.raw_name, "main")) main_index = @intCast(index);
        if (std.mem.eql(u8, symbol.raw_name, "packet_parse")) packet_index = @intCast(index);
    }
    const main = main_index orelse return error.MissingFixtureSymbol;
    const packet = packet_index orelse return error.MissingFixtureSymbol;
    try testing.expect(std.mem.indexOfScalar(u32, graph.callers(packet), main) != null);
    try testing.expect(std.mem.indexOfScalar(u32, graph.callees(main), packet) != null);
    const stack_fail = graph.findExternal("__stack_chk_fail") orelse return error.MissingImport;
    try testing.expect(std.mem.indexOfScalar(u32, graph.callers(stack_fail), main) != null);
}

test "fixture value traces follow a global, a parameter and a return value" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(path);
    var analysis = try analyzePath(allocator, io, path);
    defer analysis.deinit(allocator);
    const spans = try allocator.alloc(callgraph.Span, analysis.app_symbols.len);
    defer allocator.free(spans);
    for (analysis.app_symbols, spans) |symbol, *span| span.* = .{ .address = symbol.address, .size = symbol.size };
    var program = try loadProgram(allocator, io, path, spans);
    defer program.deinit(allocator);
    const node = struct {
        fn of(symbols: []const model.Symbol, name: []const u8) !u32 {
            for (symbols, 0..) |symbol, index| if (std.mem.eql(u8, symbol.raw_name, name)) return @intCast(index);
            return error.MissingFixtureSymbol;
        }
    }.of;
    const main = try node(analysis.app_symbols, "main");
    const packet = try node(analysis.app_symbols, "packet_parse");
    const client = try node(analysis.app_symbols, "handle_client");
    const header = try node(analysis.app_symbols, "parse_header");
    const crc = try node(analysis.app_symbols, "crc32_update");
    const hidden = try node(analysis.app_symbols, "hidden_api");

    // fixture_sink is only ever reached through `lea reg,[rip+x]` pointers.
    var sink = try program.trace(allocator, .{ .memory = .{ .address = 0, .name = "fixture_sink" } });
    defer sink.deinit(allocator);
    const seed = sink.flow.seed_node.?;
    for ([_]u32{ packet, client, main }) |writer| {
        try testing.expect(sink.flow.access[writer] & dataflow.access_write != 0);
        try testing.expect(sink.edge(writer, seed) != null);
    }
    try testing.expect(sink.flow.access[main] & dataflow.access_read != 0);

    var buffer = try program.trace(allocator, .{ .param = .{ .function = packet, .index = 0 } });
    defer buffer.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), buffer.edge(packet, header).?.index);
    try testing.expectEqual(@as(u8, 1), buffer.edge(packet, crc).?.index); // buffer + 8
    // main passes its stack buffer: a caller below packet_parse.
    try testing.expectEqual(dataflow.EdgeKind.arg, buffer.flow.edgeIn(&buffer.graph, main, packet).?.kind);

    var returned = try program.trace(allocator, .{ .result = hidden });
    defer returned.deinit(allocator);
    try testing.expectEqual(dataflow.EdgeKind.ret, returned.edge(hidden, main).?.kind);
    try testing.expect(returned.flow.access[main] & dataflow.access_write != 0); // added into fixture_sink
}

fn findTestSymbol(symbols: []const model.Symbol, name: []const u8) ?*const model.Symbol {
    for (symbols) |*symbol| if (std.mem.eql(u8, symbol.display_name, name) or std.mem.eql(u8, symbol.raw_name, name)) return symbol;
    return null;
}

fn expectContainsName(symbols: []const model.Symbol, needle: []const u8) !void {
    for (symbols) |symbol| {
        if (std.mem.indexOf(u8, symbol.display_name, needle) != null) return;
    }
    std.debug.print("missing symbol containing: {s}\n", .{needle});
    return error.MissingFixtureSymbol;
}

test "unstripped fixture exposes C functions, stack-protected helpers and libraries" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(path);
    var result = try analyzePath(allocator, io, path);
    defer result.deinit(allocator);
    try testing.expectEqual(@as(?[]u8, null), result.err);
    try testing.expect(result.app_symbols.len >= 10);
    try testing.expect(findTestSymbol(result.app_symbols, "main") != null);
    try testing.expect(findTestSymbol(result.app_symbols, "packet_parse") != null);
    try testing.expect(findTestSymbol(result.app_symbols, "crc32_update") != null);
    try testing.expect(findTestSymbol(result.app_symbols, "hidden_api") != null);
    const packet = findTestSymbol(result.app_symbols, "packet_parse").?;
    try testing.expect(packet.size > 16);
    var previous: u64 = 0;
    for (result.app_symbols) |symbol| {
        try testing.expect(symbol.address >= previous);
        previous = symbol.address;
    }
    var saw_libc = false;
    var saw_libm = false;
    for (result.libraries) |library| {
        if (std.mem.eql(u8, library.name, "libc")) saw_libc = true;
        if (std.mem.eql(u8, library.name, "libm")) saw_libm = true;
        try testing.expect(library.path.len != 0);
    }
    try testing.expect(saw_libc);
    var saw_hello = false;
    for (result.strings) |entry| {
        if (std.mem.indexOf(u8, entry.text, "hello-world") != null) saw_hello = true;
    }
    try testing.expect(saw_hello);
}

test "stripped fixture recovers sub_ functions from direct calls" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "demo_stripped");
    defer allocator.free(path);
    var result = try analyzePath(allocator, io, path);
    defer result.deinit(allocator);
    try testing.expectEqual(@as(?[]u8, null), result.err);
    try testing.expect(result.app_symbols.len >= 8);
    // The static symbol table is gone; names must be synthetic.
    try testing.expect(findTestSymbol(result.app_symbols, "packet_parse") == null);
    var synthetic: usize = 0;
    for (result.app_symbols) |symbol| {
        if (std.mem.startsWith(u8, symbol.raw_name, "sub_")) synthetic += 1;
        try testing.expect(symbol.size > 0);
    }
    try testing.expect(synthetic >= 5);
    const nm = try support.runTool(allocator, io, &.{ "nm", "-S", "--defined-only", path }, 1024 * 1024);
    defer nm.deinit(allocator);
    try testing.expect(!nm.success or std.mem.indexOf(u8, nm.stdout, "packet_parse") == null);
}

test "C++ fixture keeps namespaces, overloads and template instantiations" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "demo_cpp");
    defer allocator.free(path);
    var result = try analyzePath(allocator, io, path);
    defer result.deinit(allocator);
    try testing.expectEqual(@as(?[]u8, null), result.err);
    try expectContainsName(result.app_symbols, "wire::BinaryParser::parse");
    try expectContainsName(result.app_symbols, "wire::clamp_add<int>");
    try expectContainsName(result.app_symbols, "wire::overloaded(int)");
    try expectContainsName(result.app_symbols, "wire::overloaded(double)");
    try testing.expect(findTestSymbol(result.app_symbols, "cpp_entry") != null);
}

test "stripped C++ falls back to a large synthetic function list" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "demo_cpp_stripped");
    defer allocator.free(path);
    var result = try analyzePath(allocator, io, path);
    defer result.deinit(allocator);
    try testing.expectEqual(@as(?[]u8, null), result.err);
    try testing.expect(result.app_symbols.len > 100);
    var synthetic: usize = 0;
    for (result.app_symbols) |symbol| {
        if (std.mem.startsWith(u8, symbol.raw_name, "sub_")) synthetic += 1;
    }
    try testing.expect(synthetic > 100);
}

test "partially stripped and non-PIE fixtures analyse without symbol loss" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const partial = try support.requireFixture(allocator, "demo_partial");
    defer allocator.free(partial);
    var partial_result = try analyzePath(allocator, io, partial);
    defer partial_result.deinit(allocator);
    try testing.expect(findTestSymbol(partial_result.app_symbols, "packet_parse") != null);

    const nopie = try support.requireFixture(allocator, "demo_nopie");
    defer allocator.free(nopie);
    var nopie_result = try analyzePath(allocator, io, nopie);
    defer nopie_result.deinit(allocator);
    try testing.expect(nopie_result.app_symbols.len >= 8);
    for (nopie_result.app_symbols) |symbol| {
        if (std.mem.startsWith(u8, symbol.raw_name, "sub_"))
            try testing.expect(symbol.address >= 0x100000);
    }
}

test "stripped shared library exposes only dynamic exports" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "libfixture_stripped.so");
    defer allocator.free(path);
    var result = try analyzePath(allocator, io, path);
    defer result.deinit(allocator);
    try testing.expect(findTestSymbol(result.app_symbols, "lib_add") != null);
    try testing.expect(findTestSymbol(result.app_symbols, "lib_transform") != null);
    try testing.expect(findTestSymbol(result.app_symbols, "lib_internal") == null);
}

test "linked executable resolves a sibling .so and disassembles its export" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "demo_linked");
    defer allocator.free(path);
    var result = try analyzePath(allocator, io, path);
    defer result.deinit(allocator);
    var fixture_library: ?*const model.Library = null;
    for (result.libraries) |*library| {
        if (std.mem.eql(u8, library.name, "libfixture")) fixture_library = library;
    }
    try testing.expect(fixture_library != null);
    try testing.expect(std.mem.endsWith(u8, fixture_library.?.path, "libfixture.so"));
    const target = findTestSymbol(fixture_library.?.symbols, "lib_add") orelse
        return error.MissingFixtureSymbol;
    const lines = try disassemblePath(allocator, io, fixture_library.?.path, target.address, target.size);
    defer {
        for (lines) |line| allocator.free(line.text);
        allocator.free(lines);
    }
    try testing.expect(lines.len != 0);
    // The range includes context before the symbol so the pane can scroll up.
    try testing.expect(lines[0].address <= target.address);
    var inside = false;
    for (lines) |line| {
        if (line.address >= target.address and line.address < target.address + target.size) inside = true;
    }
    try testing.expect(inside);
}

test "targeted disassembly is deterministic, Intel-syntax and adds context" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(path);
    var result = try analyzePath(allocator, io, path);
    defer result.deinit(allocator);
    const target = findTestSymbol(result.app_symbols, "packet_parse") orelse return error.MissingFixtureSymbol;
    const first = try disassemblePath(allocator, io, path, target.address, target.size);
    defer {
        for (first) |line| allocator.free(line.text);
        allocator.free(first);
    }
    const second = try disassemblePath(allocator, io, path, target.address, target.size);
    defer {
        for (second) |line| allocator.free(line.text);
        allocator.free(second);
    }
    try testing.expectEqual(first.len, second.len);
    for (first, second) |a, b| {
        try testing.expectEqual(a.address, b.address);
        try testing.expectEqualStrings(a.text, b.text);
        if (a.address >= target.address and a.address < target.address + target.size) {
            // Intel operand order has no AT&T register sigils.
            try testing.expect(std.mem.indexOfScalar(u8, a.text, '%') == null);
        }
    }
    try testing.expect(first.len > 4);
    // Both neighbours are present: scrolling is not stopped at the boundaries.
    try testing.expect(first[0].address < target.address);
    try testing.expect(first[first.len - 1].address >= target.address + target.size);
}

test "analysis never executes the target constructor" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(path);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const marker = try std.fmt.allocPrint(allocator, "{s}/marker", .{dir_buffer[0..len]});
    defer allocator.free(marker);
    std.Io.Dir.cwd().deleteFile(io, marker) catch {};
    support.setEnv("NITRO_RE_EXEC_MARKER", marker);
    defer support.unsetEnv("NITRO_RE_EXEC_MARKER");
    var result = try analyzePath(allocator, io, path);
    result.deinit(allocator);
    try testing.expectError(error.FileNotFound, support.statPath(io, marker));
}

test "worker reports missing files and persists metadata requests" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var worker = try Worker.create(allocator, io, null);
    defer worker.destroy();
    var missing = try waitAnalysis(allocator, io, worker, 77, "/definitely/not/a/binary", 5000);
    defer missing.deinit(allocator);
    try testing.expect(missing.err != null);
    try testing.expect(std.mem.indexOf(u8, missing.err.?, "FileNotFound") != null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const path = try std.fmt.allocPrint(allocator, "{s}/project.json", .{dir_buffer[0..len]});
    defer allocator.free(path);
    try worker.save(path, "{\"version\":1}");
    try support.waitForPath(io, path, 5000);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64));
    defer allocator.free(bytes);
    try testing.expectEqualStrings("{\"version\":1}", bytes);
    try worker.save(dir_buffer[0..len], "cannot replace a directory");
    var failed = false;
    for (0..5000) |_| {
        if (worker.takeSaveError()) {
            failed = true;
            break;
        }
        try std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake);
    }
    try testing.expect(failed);
    try testing.expect(!worker.takeSaveError());
}

test "real system /usr/bin/ls is analysed without symbols" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const stat = support.statPath(io, "/usr/bin/ls") catch return error.SkipZigTest;
    if (stat.kind != .file) return error.SkipZigTest;
    var result = try analyzePath(allocator, io, "/usr/bin/ls");
    defer result.deinit(allocator);
    try testing.expectEqual(@as(?[]u8, null), result.err);
    try testing.expect(result.app_symbols.len > 10);
    try testing.expect(result.libraries.len > 0);
}

test "worker routes analysis and targeted disassembly with independent tokens" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const path = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(path);
    var worker = try Worker.create(allocator, io, null);
    defer worker.destroy();
    var analysis_result = try waitAnalysis(allocator, io, worker, 42, path, 15_000);
    defer analysis_result.deinit(allocator);
    const target = findTestSymbol(analysis_result.app_symbols, "packet_parse") orelse return error.MissingFixtureSymbol;
    try worker.disassemble(7, path, target.display_name, target.address, target.size, null);
    var disassembly_result = try waitDisassembly(allocator, io, worker, 7, 15_000);
    defer disassembly_result.deinit(allocator);
    try testing.expectEqual(@as(u64, 42), analysis_result.generation);
    try testing.expectEqual(@as(u64, 7), disassembly_result.token);
    try testing.expectEqualStrings("packet_parse", disassembly_result.label);
    try testing.expect(disassembly_result.lines.len > 4);
}

test "worker destruction cancels running tools and preserves queued saves" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const host_io = testing.io;
    const Job = enum { analyze, optional_analysis, stripped_analysis, disassemble, decompile, xrefs };
    for (std.enums.values(Job)) |job| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const directory_len = try tmp.dir.realPath(host_io, &directory_buffer);
        const directory = directory_buffer[0..directory_len];
        const marker = try std.fs.path.join(allocator, &.{ directory, "running" });
        defer allocator.free(marker);
        const save_path = try std.fs.path.join(allocator, &.{ directory, "project.json" });
        defer allocator.free(save_path);
        const script =
            \\#!/bin/sh
            \\printf 'partial stdout\n'
            \\printf 'partial stderr\n' >&2
            \\printf '%s\n' "$$" > "$NITRO_RE_CANCEL_MARKER"
            \\exec /bin/sleep 30
            \\
        ;
        for ([_][]const u8{ "nm", "objdump", "readelf", "r2" }) |name| {
            try tmp.dir.writeFile(host_io, .{
                .sub_path = name,
                .data = if (job == .optional_analysis and std.mem.eql(u8, name, "nm"))
                    "#!/bin/sh\nprintf '0000000000001000 0000000000000020 T main\\n'\n"
                else if (job == .stripped_analysis and std.mem.eql(u8, name, "nm"))
                    "#!/bin/sh\nif [ \"$1\" = -D ]; then printf '0000000000001000 0000000000000020 T main\\n'; fi\n"
                else
                    script,
                .flags = .{ .permissions = .fromMode(0o700) },
            });
        }
        // A private IO backend resolves tools against its own PATH, never the test process's.
        var environ = std.process.Environ.Map.init(allocator);
        defer environ.deinit();
        try environ.put("PATH", directory);
        try environ.put("NITRO_RE_CANCEL_MARKER", marker);
        const block = try environ.createPosixBlock(allocator, .{});
        defer block.deinit(allocator);
        var threaded = std.Io.Threaded.init(allocator, .{ .environ = .{ .block = block } });
        defer threaded.deinit();
        const io = threaded.io();
        const worker = try Worker.create(allocator, io, &environ);
        var destroyed = false;
        defer if (!destroyed) worker.destroy();
        switch (job) {
            .analyze, .optional_analysis, .stripped_analysis => try worker.analyze(1, "/proc/self/exe"),
            .disassemble => try worker.disassemble(2, "/proc/self/exe", "main", 0x1000, 32, null),
            .decompile => try worker.decompile(3, "/proc/self/exe", "main", 0x1000, 32, null),
            .xrefs => try worker.xrefs(4, "/proc/self/exe", 0x1000),
        }
        // The child itself publishes its PID only after writing both output streams.
        var pid: ?u32 = null;
        for (0..5000) |_| {
            const bytes = tmp.dir.readFileAlloc(host_io, "running", allocator, .limited(64)) catch |err| {
                if (err != error.FileNotFound) return err;
                try std.Io.sleep(host_io, .fromMilliseconds(1), .awake);
                continue;
            };
            defer allocator.free(bytes);
            pid = std.fmt.parseInt(u32, std.mem.trim(u8, bytes, " \t\r\n"), 10) catch null;
            if (pid != null) break;
            try std.Io.sleep(host_io, .fromMilliseconds(1), .awake);
        }
        const running_pid = pid orelse return error.ToolDidNotStart;
        const proc_path = try std.fmt.allocPrint(allocator, "/proc/{d}", .{running_pid});
        defer allocator.free(proc_path);
        _ = try std.Io.Dir.cwd().statFile(host_io, proc_path, .{});
        // procfs reports size 0, so readFileAlloc sees empty comm; the exe link is exact.
        const exe_path = try std.fmt.allocPrint(allocator, "{s}/exe", .{proc_path});
        defer allocator.free(exe_path);
        var sleeping = false;
        for (0..5000) |_| {
            var exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const exe_len = try std.Io.Dir.cwd().readLink(host_io, exe_path, &exe_buffer);
            sleeping = std.mem.eql(u8, std.fs.path.basename(exe_buffer[0..exe_len]), "sleep");
            if (sleeping) break;
            try std.Io.sleep(host_io, .fromMilliseconds(1), .awake);
        }
        try testing.expect(sleeping);
        try worker.save(save_path, "{\"rename\":\"kept on close\"}");
        const start = std.Io.Timestamp.now(host_io, .awake);
        worker.destroy();
        destroyed = true;
        const elapsed = start.durationTo(std.Io.Timestamp.now(host_io, .awake));
        try testing.expect(elapsed.toNanoseconds() < 2 * std.time.ns_per_s);
        // A zombie retains /proc/PID: absence proves the child was reaped as well as killed.
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(host_io, proc_path, .{}));
        const saved = try tmp.dir.readFileAlloc(host_io, "project.json", allocator, .limited(128));
        defer allocator.free(saved);
        try testing.expectEqualStrings("{\"rename\":\"kept on close\"}", saved);
    }
}
