//! client — LSP client machinery: stdio JSON-RPC, worker-threaded, SPSC handoff.
//!
//! Ownership split (Core Decision #12: no blocking syscalls or locks on the
//! main thread, SPSC-ring handoff, generation counters for staleness):
//!
//! - `Client` lives on the main thread. It holds the document mirror (the
//!   text last sent to the server), its `position.LineIndex`, the two ring
//!   storages, and the drained results. Send-side entries and receive-side
//!   payloads are always singly-owned: the producer allocates them with the
//!   shared allocator, the SPSC slot carries them across, the consumer frees
//!   them (`Outbound.deinit` / `Inbound.deinit`) — including when a full ring
//!   forces a drop or a staleness comparison rejects an event. The Client
//!   must not be moved once `attachWorker` ran: the worker holds pointers
//!   into its ring storage.
//! - `Worker` lives on the IO thread (or is driven synchronously by tests).
//!   It owns the `Transport`, the frame `jsonrpc.Reader`, the pending-request
//!   table and its scratch buffers; it never touches main-thread state. The
//!   worker may block on transport IO only — never on the rings.
//! - Allocation on the worker (one JSON parse arena per message, one body
//!   copy per frame) is documented and confined to the worker thread; the
//!   main thread allocates only when issuing a document change or request
//!   (full-document sync copies the text once per change — the accepted v1
//!   cost; incremental sync removes it later). `hover`/`completion` and
//!   `poll` themselves never allocate except when queueing a result.
//!
//! Staleness (risk #6): every request carries the document version at issue
//! time and every document mutation bumps `doc_version`. `poll()` drops —
//! by comparison, never by assumption — diagnostics whose version does not
//! match the current document version, and responses whose id is no longer
//! the latest issued request of that kind. Requests also carry a deadline;
//! the worker reports expired ones as `Failure.reason == .timeout`.
//!
//! Tests drive `worker.pump()` synchronously against an in-memory
//! `MemoryTransport` with a fake clock, so the whole protocol surface
//! (handshake, diagnostics, hover, completion, stale drops, timeout, cancel)
//! is deterministic; one test runs the real worker thread to prove the
//! wiring end to end.

const std = @import("std");
const Allocator = std.mem.Allocator;

const jsonrpc = @import("jsonrpc.zig");
const position_mod = @import("position.zig");
const protocol = @import("protocol.zig");
const spsc_mod = @import("../core/spsc.zig");

pub const Position = position_mod.Position;
pub const LineIndex = position_mod.LineIndex;
pub const Kind = protocol.Kind;
pub const Response = protocol.Response;
pub const Failure = protocol.Failure;
pub const Diagnostics = protocol.Diagnostics;
pub const FailureReason = protocol.FailureReason;

pub const send_capacity = 64;
pub const recv_capacity = 64;
pub const max_pending_requests = 64;

// ---------------------------------------------------------------------------
// Transport and clock seams
// ---------------------------------------------------------------------------

/// Byte transport the worker talks to. `readFn` waits up to its own internal
/// deadline and returns 0 when nothing arrived; `error.EndOfStream` means the
/// server closed its output. `writeFn` may block (worker thread only).
pub const Transport = struct {
    ctx: *anyopaque,
    writeFn: *const fn (ctx: *anyopaque, bytes: []const u8) anyerror!void,
    readFn: *const fn (ctx: *anyopaque, buf: []u8) anyerror!usize,
    deinitFn: *const fn (ctx: *anyopaque) void,
};

/// Milliseconds-since-epoch clock, injectable for deterministic timeout tests.
pub const Clock = struct {
    ctx: ?*anyopaque = null,
    nowFn: *const fn (ctx: ?*anyopaque) i64 = defaultNow,

    pub fn now(self: Clock) i64 {
        return self.nowFn(self.ctx);
    }

    fn defaultNow(_: ?*anyopaque) i64 {
        return realTimeMs();
    }
};

/// Wall-clock milliseconds via the Linux vDSO (0.16 removed the old
/// std.time.milliTimestamp direct entry point; the Io clock needs an Io
/// handle the worker does not otherwise use).
fn realTimeMs() i64 {
    var ts: std.os.linux.timespec = undefined;
    const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
    if (rc != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s +
        @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

/// Blocking sleep for worker idle time and test polling (0.16 moved
/// std.Thread.sleep behind Io; Linux-first project, use the raw syscall).
fn sleepMs(ms: i64) void {
    var req: std.os.linux.timespec = .{
        .sec = @divTrunc(ms, std.time.ms_per_s),
        .nsec = @rem(ms, std.time.ms_per_s) * std.time.ns_per_ms,
    };
    var rem: std.os.linux.timespec = undefined;
    _ = std.os.linux.nanosleep(&req, &rem);
}

fn pollOne(fd: std.posix.fd_t, events: i16, timeout_ms: i32) !i16 {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    const n = try std.posix.poll(&fds, timeout_ms);
    if (n == 0) return 0;
    return fds[0].revents;
}

// ---------------------------------------------------------------------------
// Pipe transport (production: the spawned language server's stdio)
// ---------------------------------------------------------------------------
pub const PipeTransport = struct {
    gpa: Allocator,
    out_fd: std.posix.fd_t, // child stdin
    in_fd: std.posix.fd_t, // child stdout
    wait_ms: i32 = 50,

    /// Heap-allocates a PipeTransport over the child's pipes and returns it
    /// as a Transport; the worker's teardown path calls the returned
    /// Transport's deinitFn, which frees the allocation.
    pub fn create(gpa: Allocator, in_fd: std.posix.fd_t, out_fd: std.posix.fd_t) Allocator.Error!*PipeTransport {
        const self = try gpa.create(PipeTransport);
        self.* = .{ .gpa = gpa, .in_fd = in_fd, .out_fd = out_fd };
        return self;
    }
    /// Closes the write end (child stdin) so a stdio server that exits on
    /// EOF can terminate. `shutdown(SHUT_WR)` does not work on pipes (they
    /// are not sockets), so this closes the descriptor; do not write after
    /// calling it. The read side stays open until the server closes it,
    /// which the worker reports as `.server_exited`.
    pub fn closeWrite(self: *PipeTransport) void {
        _ = std.os.linux.close(self.out_fd);
    }

    pub fn transport(self: *PipeTransport) Transport {
        return .{ .ctx = self, .writeFn = write, .readFn = read, .deinitFn = deinitTransport };
    }

    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *PipeTransport = @ptrCast(@alignCast(ctx));
        var sent: usize = 0;
        while (sent < bytes.len) {
            // Zig 0.16 removed std.posix.write; Linux-first project, so use
            // the raw syscall (matches the clock/sleep helpers above).
            const rc = std.os.linux.write(self.out_fd, bytes[sent..].ptr, bytes[sent..].len);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => sent += rc,
                .INTR => continue,
                .AGAIN => {
                    _ = try pollOne(self.out_fd, std.posix.POLL.OUT, -1);
                    continue;
                },
                .PIPE => return error.BrokenPipe,
                else => return error.WriteFailed,
            }
        }
    }

    /// Waits up to `wait_ms` for readable data; 0 = nothing arrived.
    fn read(ctx: *anyopaque, buf: []u8) anyerror!usize {
        const self: *PipeTransport = @ptrCast(@alignCast(ctx));
        const ready = try pollOne(self.in_fd, std.posix.POLL.IN, self.wait_ms);
        if (ready == 0) return 0;
        const n = try std.posix.read(self.in_fd, buf);
        if (n == 0) return error.EndOfStream; // server closed stdout
        return n;
    }

    fn deinitTransport(ctx: *anyopaque) void {
        const self: *PipeTransport = @ptrCast(@alignCast(ctx));
        self.gpa.destroy(self);
    }
};
/// Main thread → worker. Every payload slice is owned by the ring entry and
/// freed by the worker after the message is sent (or by the client on
/// teardown if the entry never left the ring).
pub const Outbound = union(enum) {
    /// Poison: the worker stops processing further entries immediately.
    quit,
    initialize: struct { id: i64, doc_version: i64, root_uri: []u8 },
    /// Handshake step 3, sent automatically after the initialize response.
    initialized,
    did_open: struct { uri: []u8, language_id: []u8, version: i64, text: []u8 },
    /// `textDocument/didClose` for the document the server currently holds.
    /// Sent before re-pointing this client at another file, so the server
    /// stops reporting on a document the editor no longer shows.
    did_close,
    did_change: struct { version: i64, text: []u8 },
    request: struct { id: i64, kind: Kind, doc_version: i64, line: u32, character: u32 },
    cancel: struct { id: i64 },
    shutdown: struct { id: i64 },
    exit,

    pub fn deinit(self: Outbound, gpa: Allocator) void {
        switch (self) {
            .initialize => |p| gpa.free(p.root_uri),
            .did_open => |p| {
                gpa.free(p.uri);
                gpa.free(p.language_id);
                gpa.free(p.text);
            },
            .did_change => |p| gpa.free(p.text),
            else => {},
        }
    }
};

/// Worker → main thread. Every payload is owned by the ring entry and freed
/// by the consumer (`Client.poll` accepts or drops-with-free; the client's
/// own `deinit` drains whatever is left).
pub const Inbound = union(enum) {
    diagnostics: Diagnostics,
    response: Response,
    request_failed: Failure,
    server_exited,

    pub fn deinit(self: Inbound, gpa: Allocator) void {
        switch (self) {
            .diagnostics => |d| {
                var owned = d;
                owned.deinit(gpa);
            },
            .response => |r| {
                var owned = r;
                owned.deinit(gpa);
            },
            .request_failed => |f| {
                var owned = f;
                owned.deinit(gpa);
            },
            .server_exited => {},
        }
    }
};

// ---------------------------------------------------------------------------
// Worker
// ---------------------------------------------------------------------------

const PendingRequest = struct {
    id: i64,
    kind: Kind,
    doc_version: i64,
    deadline_ms: i64,
};

pub const Worker = struct {
    gpa: Allocator,
    transport: Transport,
    out_ring: *spsc_mod.Spsc(Outbound, send_capacity),
    in_ring: *spsc_mod.Spsc(Inbound, recv_capacity),
    reader: jsonrpc.Reader,
    clock: Clock,
    request_timeout_ms: i64 = 5_000,
    /// Idle sleep for non-blocking transports; bounds quit latency.
    idle_sleep_ms: i64 = 50,
    running: bool = true,
    server_uri: ?[]u8 = null,
    pending: [max_pending_requests]?PendingRequest = @splat(null),
    read_buf: [8192]u8 = undefined,

    pub fn init(gpa: Allocator, transport: Transport, out_ring: *spsc_mod.Spsc(Outbound, send_capacity), in_ring: *spsc_mod.Spsc(Inbound, recv_capacity), clock: Clock) Worker {
        return .{
            .gpa = gpa,
            .transport = transport,
            .out_ring = out_ring,
            .in_ring = in_ring,
            .reader = jsonrpc.Reader.init(gpa),
            .clock = clock,
        };
    }

    /// Frees worker-owned state and the transport. Called once, by whoever
    /// owns the worker's lifetime (client teardown or the test), after the
    /// worker stopped running.
    pub fn deinit(self: *Worker) void {
        self.reader.deinit();
        if (self.server_uri) |uri| self.gpa.free(uri);
        self.transport.deinitFn(self.transport.ctx);
        self.* = undefined;
    }

    /// Thread entry point: pumps until told to stop or the transport dies.
    pub fn run(self: *Worker) void {
        while (self.running) {
            const active = self.pump() catch {
                // Broken pipe / EOF / transport failure: the server is gone.
                self.pushEvent(.server_exited);
                self.running = false;
                break;
            };
            // A transport whose read does not block must not busy-spin.
            if (!active) sleepMs(self.idle_sleep_ms);
        }
    }

    /// One IO cycle: drain outbound, expire deadlines, read and dispatch.
    /// Returns whether anything happened (so idle loops can sleep).
    pub fn pump(self: *Worker) !bool {
        var active = try self.drainOutbound();
        if (!self.running) return true;
        active = self.expireRequests() or active;

        const n = try self.transport.readFn(self.transport.ctx, &self.read_buf);
        if (n == 0) return active;
        try self.reader.feed(self.read_buf[0..n]);
        while (try self.reader.nextMessage()) |body| {
            defer self.gpa.free(body);
            try self.dispatch(body);
        }
        return true;
    }

    fn pushEvent(self: *Worker, event: Inbound) void {
        self.in_ring.push(event) catch {
            // The consumer is slow: the payload dies with the event rather
            // than leaking (documented drop policy).
            var owned = event;
            owned.deinit(self.gpa);
        };
    }

    fn drainOutbound(self: *Worker) !bool {
        var sent_any = false;
        while (self.out_ring.pop()) |entry| {
            switch (entry) {
                .quit => {
                    self.running = false;
                    return true;
                },
                .initialize => |p| {
                    defer self.gpa.free(p.root_uri);
                    const body = try protocol.encodeRequest(self.gpa, p.id, "initialize", .{
                        .processId = null,
                        .rootUri = p.root_uri,
                        .capabilities = protocol.client_capabilities,
                    });
                    // Tracked like any request so its response correlates.
                    if (!self.trackPending(.{
                        .id = p.id,
                        .kind = .initialize,
                        .doc_version = p.doc_version,
                        .deadline_ms = self.clock.now() + self.request_timeout_ms,
                    })) {
                        self.gpa.free(body);
                        self.pushFailure(p.id, .initialize, p.doc_version, .overloaded, "pending table full");
                        continue;
                    }
                    try self.send(body);
                },
                .initialized => {
                    const body = try protocol.encodeNotification(self.gpa, "initialized", .{});
                    try self.send(body);
                },
                .did_open => |p| {
                    if (self.server_uri) |old| self.gpa.free(old);
                    self.server_uri = try self.gpa.dupe(u8, p.uri);
                    defer {
                        self.gpa.free(p.uri);
                        self.gpa.free(p.language_id);
                        self.gpa.free(p.text);
                    }
                    const body = try protocol.encodeNotification(self.gpa, "textDocument/didOpen", .{
                        .textDocument = .{
                            .uri = p.uri,
                            .languageId = p.language_id,
                            .version = p.version,
                            .text = p.text,
                        },
                    });
                    try self.send(body);
                },
                .did_close => {
                    const uri = self.server_uri orelse continue;
                    const body = try protocol.encodeNotification(self.gpa, "textDocument/didClose", .{
                        .textDocument = .{ .uri = uri },
                    });
                    try self.send(body);
                    self.gpa.free(uri);
                    self.server_uri = null;
                },
                .did_change => |p| {
                    defer self.gpa.free(p.text);
                    const uri = self.server_uri orelse {
                        // did_change before did_open cannot arise through
                        // Client; drop defensively if a test tries it.
                        continue;
                    };
                    const body = try protocol.encodeNotification(self.gpa, "textDocument/didChange", .{
                        .textDocument = .{ .uri = uri, .version = p.version },
                        .contentChanges = .{.{ .text = p.text }},
                    });
                    try self.send(body);
                },
                .request => |p| try self.sendRequest(p),
                .cancel => |p| {
                    const body = try protocol.encodeNotification(self.gpa, "$/cancelRequest", .{
                        .id = p.id,
                    });
                    try self.send(body);
                },
                .shutdown => |p| {
                    const body = try protocol.encodeRequest(self.gpa, p.id, "shutdown", .{});
                    try self.send(body);
                },
                .exit => {
                    const body = try protocol.encodeNotification(self.gpa, "exit", .{});
                    try self.send(body);
                },
            }
            sent_any = true;
        }
        return sent_any;
    }

    /// Frames `body` with the Content-Length header and writes it; owns and
    /// frees the body either way.
    fn send(self: *Worker, body: []u8) !void {
        defer self.gpa.free(body);
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(self.gpa);
        try jsonrpc.encodeFrame(&frame, self.gpa, body);
        try self.transport.writeFn(self.transport.ctx, frame.items);
    }

    /// Builds and enqueues a failure record with an owned message (dropped
    /// silently on OOM, like other worker-side events).
    fn pushFailure(self: *Worker, id: i64, kind: Kind, doc_version: i64, reason: FailureReason, message: []const u8) void {
        const msg = self.gpa.dupe(u8, message) catch return;
        self.pushEvent(.{ .request_failed = .{
            .id = id,
            .kind = kind,
            .doc_version = doc_version,
            .reason = reason,
            .message = msg,
        } });
    }

    fn sendRequest(self: *Worker, p: anytype) !void {
        const uri = self.server_uri orelse {
            self.pushFailure(p.id, p.kind, p.doc_version, .no_document, "request before didOpen");
            return;
        };
        const body = switch (p.kind) {
            .initialize => unreachable, // handled as its own Outbound entry
            .hover => try protocol.encodeRequest(self.gpa, p.id, "textDocument/hover", .{
                .textDocument = .{ .uri = uri },
                .position = .{ .line = p.line, .character = p.character },
            }),
            .completion => try protocol.encodeRequest(self.gpa, p.id, "textDocument/completion", .{
                .textDocument = .{ .uri = uri },
                .position = .{ .line = p.line, .character = p.character },
            }),
        };
        if (!self.trackPending(.{
            .id = p.id,
            .kind = p.kind,
            .doc_version = p.doc_version,
            .deadline_ms = self.clock.now() + self.request_timeout_ms,
        })) {
            self.gpa.free(body);
            self.pushFailure(p.id, p.kind, p.doc_version, .overloaded, "pending table full");
            return;
        }
        // `send` takes ownership and frees the body.
        try self.send(body);
    }

    fn trackPending(self: *Worker, request: PendingRequest) bool {
        for (&self.pending) |*slot| {
            if (slot.* == null) {
                slot.* = request;
                return true;
            }
        }
        return false;
    }

    fn takePending(self: *Worker, id: i64) ?PendingRequest {
        for (&self.pending) |*slot| {
            if (slot.*) |p| {
                if (p.id == id) {
                    slot.* = null;
                    return p;
                }
            }
        }
        return null;
    }

    fn expireRequests(self: *Worker) bool {
        const now = self.clock.now();
        var expired_any = false;
        for (&self.pending) |*slot| {
            const p = slot.* orelse continue;
            if (now >= p.deadline_ms) {
                slot.* = null;
                self.pushFailure(p.id, p.kind, p.doc_version, .timeout, "request timed out");
                expired_any = true;
            }
        }
        return expired_any;
    }

    fn dispatch(self: *Worker, body: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{
            .max_value_len = std.math.maxInt(u32),
        }) catch return; // malformed JSON: drop
        if (root != .object) return;
        const obj = root.object;

        if (obj.get("method")) |method| {
            if (method != .string) return;
            if (std.mem.eql(u8, method.string, "textDocument/publishDiagnostics")) {
                const params = obj.get("params") orelse return;
                const diags = protocol.parseDiagnostics(self.gpa, params) catch return;
                self.pushEvent(.{ .diagnostics = diags });
            } else if (obj.get("id")) |req_id| {
                // A server→client REQUEST (e.g. workspace/configuration).
                // Protocol correctness: never leave the server waiting.
                // This client implements no server-to-client methods, so
                // every one of them gets MethodNotFound (-32601).
                switch (req_id) {
                    .integer => |id| {
                        if (std.mem.eql(u8, method.string, "workspace/configuration")) {
                            const params = obj.get("params") orelse return;
                            if (params != .object) return;
                            const items = params.object.get("items") orelse return;
                            if (items != .array) return;
                            // An empty object per item, never null: nitro carries
                            // no per-language server settings, and `null` makes
                            // servers that index into the result crash instead of
                            // falling back to their defaults.
                            const values = try self.gpa.alloc(struct {}, items.array.items.len);
                            defer self.gpa.free(values);
                            @memset(values, .{});
                            const reply = try std.json.Stringify.valueAlloc(self.gpa, .{ .jsonrpc = "2.0", .id = id, .result = values }, .{});
                            try self.send(reply);
                            return;
                        }
                        if (std.mem.eql(u8, method.string, "window/workDoneProgress/create")) {
                            const reply = try std.json.Stringify.valueAlloc(self.gpa, .{ .jsonrpc = "2.0", .id = id, .result = @as(?u8, null) }, .{});
                            try self.send(reply);
                            return;
                        }
                        const err_body = protocol.encodeErrorResponse(
                            self.gpa,
                            id,
                            -32601,
                            "Method not implemented by client",
                        ) catch return;
                        try self.send(err_body);
                    },
                    else => {}, // non-integer id: cannot correlate; drop
                }
            }
            // window/logMessage and other NOTIFICATIONS (no id) are ignored.
            return;
        }

        // Everything left with an id is a response to one of our requests.
        const id = getIntMember(obj.get("id")) orelse return;
        const pending = self.takePending(id) orelse return; // late (past timeout) or unknown: dropped
        if (obj.get("error")) |err_value| {
            const failure = protocol.parseFailure(self.gpa, pending.kind, id, pending.doc_version, err_value) catch return;
            self.pushEvent(.{ .request_failed = failure });
            return;
        }
        const result = obj.get("result") orelse std.json.Value{ .null = {} };
        const response = protocol.parseSuccessResponse(self.gpa, pending.kind, id, pending.doc_version, result) catch return;
        self.pushEvent(.{ .response = response });
    }
};

fn getIntMember(value: ?std.json.Value) ?i64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| i,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Client (main-thread facade)
// ---------------------------------------------------------------------------

/// Main-thread LSP client facade.
///
/// VALUE SEMANTICS: a `Client` is a plain value — embed it by value, or if
/// you must heap-allocate it, allocate the struct yourself and call
/// `deinit` on the pointer; `deinit` releases all resources but never frees
/// the Client struct itself. (The editor integration wraps it accordingly.)
///
/// The Client must not be moved after `attachWorker`/`spawn`: the worker
/// holds pointers into its ring storage.
pub const Client = struct {
    gpa: Allocator,

    // Ring storage lives here; the worker holds pointers into it, so the
    // Client must not be moved after attachWorker.
    send_storage: spsc_mod.Spsc(Outbound, send_capacity) = .{},
    recv_storage: spsc_mod.Spsc(Inbound, recv_capacity) = .{},

    worker: ?*Worker = null,
    thread: ?std.Thread = null,
    child: ?std.process.Child = null,
    io_threaded: ?std.Io.Threaded = null,
    /// Set by `spawn`; enables `closeStdin` and is cleared on shutdown.
    pipe: ?*PipeTransport = null,
    // Main-thread document state.
    uri: []u8,
    language_id: []u8,
    /// Mirror of the text last sent to the server; byte offsets handed to
    /// `hover`/`completion` are offsets into this text (rope bytes when the
    /// editor mirrors a rope snapshot here).
    doc: []u8 = &.{},
    index: LineIndex,
    doc_version: i64 = 0,
    /// Whether the server's stderr reaches this process's terminal.
    server_stderr: bool = false,
    /// The argv this client was spawned with, BORROWED from the caller (the
    /// extension runtime's arena). Lets a caller switching files ask whether
    /// the running server is already the right one instead of respawning.
    command: []const []const u8 = &.{},
    request_timeout_ms: i64 = 5_000,
    next_request_id: i64 = 1,
    /// Latest issued request id per kind; ids start at 1 so 0 means none.
    latest_request: [3]i64 = @splat(0),
    server_alive: bool = true,

    // Drained results, owned by the client until taken by the caller.
    diagnostics: ?Diagnostics = null,
    responses: std.ArrayList(Response) = .empty,
    failures: std.ArrayList(Failure) = .empty,

    pub fn init(gpa: Allocator, uri: []const u8, language_id: []const u8) Allocator.Error!Client {
        var index = try position_mod.LineIndex.init(gpa, "");
        errdefer index.deinit();
        const uri_copy = try gpa.dupe(u8, uri);
        errdefer gpa.free(uri_copy);
        const lang_copy = try gpa.dupe(u8, language_id);
        errdefer gpa.free(lang_copy);
        return .{
            .gpa = gpa,
            .uri = uri_copy,
            .language_id = lang_copy,
            .index = index,
        };
    }

    /// Starts the worker over `transport`. `clock` is injectable for tests;
    /// production passes `.{}` (real clock). With `spawn_thread` the worker
    /// runs on its own thread; otherwise the caller drives `worker.pump()`.
    pub fn attachWorker(self: *Client, transport: Transport, clock: Clock, spawn_thread: bool) !void {
        std.debug.assert(self.worker == null);
        const w = try self.gpa.create(Worker);
        errdefer self.gpa.destroy(w);
        w.* = Worker.init(self.gpa, transport, &self.send_storage, &self.recv_storage, clock);
        w.request_timeout_ms = self.request_timeout_ms;
        if (spawn_thread) {
            self.thread = try std.Thread.spawn(.{}, workerMain, .{w});
        }
        self.worker = w;
    }

    fn workerMain(worker: *Worker) void {
        worker.run();
    }

    /// Spawns `argv` (e.g. `&.{"zls"}`) with piped stdio and attaches the
    /// worker thread to it. The allocator must be thread-safe; it is shared
    /// with the worker thread.
    pub fn spawn(self: *Client, argv: []const []const u8) !void {
        std.debug.assert(self.child == null and self.io_threaded == null);
        self.io_threaded = std.Io.Threaded.init(self.gpa, .{
            .environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } },
        });
        errdefer {
            if (self.io_threaded) |*io| io.deinit();
            self.io_threaded = null;
        }

        var environment = std.process.Environ.Map.init(self.gpa);
        defer environment.deinit();
        var environment_index: usize = 0;
        while (std.c.environ[environment_index]) |entry| : (environment_index += 1) {
            const value = std.mem.span(entry);
            if (std.mem.indexOfScalar(u8, value, '=')) |split| try environment.put(value[0..split], value[split + 1 ..]);
        }
        var child = try std.process.spawn(self.io_threaded.?.io(), .{
            .argv = argv,
            .environ_map = &environment,
            .stdin = .pipe,
            .stdout = .pipe,
            // Servers log freely to stderr; in the editor that would scribble
            // over the terminal nitro is drawing in. The check runner turns it
            // back on, where the log is the whole point.
            .stderr = if (self.server_stderr) .inherit else .ignore,
        });
        errdefer {
            if (self.io_threaded) |*io| child.kill(io.io());
            self.child = null;
        }

        const pipe_transport = try PipeTransport.create(
            self.gpa,
            child.stdout.?.handle,
            child.stdin.?.handle,
        );
        errdefer self.gpa.destroy(pipe_transport);

        self.pipe = pipe_transport;
        self.child = child;
        try self.attachWorker(pipe_transport.transport(), .{}, true);
    }

    /// Closes the write side of a spawned child's stdin so a stdio server
    /// that exits on EOF can terminate cleanly; the read side stays open
    /// until the server closes it, which the worker reports as
    /// `.server_exited`. No-op when no child was spawned. Do not send
    /// further messages afterwards (writes would hit a closed descriptor);
    /// this also detaches the fd from the Child so teardown never
    /// double-closes it.
    pub fn closeStdin(self: *Client) void {
        const pipe = self.pipe orelse return;
        pipe.closeWrite();
        if (self.child) |*child| child.stdin = null;
    }

    /// Protocol teardown + thread/child reaping. Safe to call twice; called
    /// by `deinit`. Does NOT free drained results (they stay available).
    pub fn shutdown(self: *Client) void {
        // Ask the server to stop the way the protocol says to. Killing a live
        // server instead makes it log a transport error and exit non-zero,
        // which is indistinguishable from a real crash in the check runner.
        if (self.thread != null) {
            self.next_request_id += 1;
            self.pushSend(.{ .shutdown = .{ .id = self.next_request_id } }) catch {};
            self.pushSend(.exit) catch {};
        }
        self.pushSend(.quit) catch {};
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        if (self.worker) |w| {
            w.deinit();
            self.gpa.destroy(w);
            self.worker = null;
        }
        self.pipe = null;
        if (self.child) |*child| {
            if (self.io_threaded) |*io| child.kill(io.io());
            self.child = null;
        }
        if (self.io_threaded) |*io| {
            io.deinit();
            self.io_threaded = null;
        }
    }

    pub fn deinit(self: *Client) void {
        self.shutdown();
        // Any entries still queued were never consumed: free their payloads.
        while (self.send_storage.pop()) |entry| entry.deinit(self.gpa);
        while (self.recv_storage.pop()) |event| event.deinit(self.gpa);
        if (self.diagnostics) |*d| d.deinit(self.gpa);
        for (self.responses.items) |*r| r.deinit(self.gpa);
        self.responses.deinit(self.gpa);
        for (self.failures.items) |*f| f.deinit(self.gpa);
        self.failures.deinit(self.gpa);
        self.index.deinit();
        self.gpa.free(self.uri);
        self.gpa.free(self.language_id);
        self.gpa.free(self.doc);
        self.* = undefined;
    }

    // -- document sync (main thread) --

    /// Opens (or re-opens after a lost sync) the document. Replaces the
    /// mirror, rebuilds the line index, bumps the version and enqueues
    /// `textDocument/didOpen`. `text` is copied.
    pub fn openDocument(self: *Client, text: []const u8) !void {
        var index = try position_mod.LineIndex.init(self.gpa, text);
        errdefer index.deinit();
        const mirror = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(mirror);
        const text_copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(text_copy);
        const uri_copy = try self.gpa.dupe(u8, self.uri);
        errdefer self.gpa.free(uri_copy);
        const lang_copy = try self.gpa.dupe(u8, self.language_id);
        errdefer self.gpa.free(lang_copy);

        self.doc_version += 1;
        try self.pushSend(.{ .did_open = .{
            .uri = uri_copy,
            .language_id = lang_copy,
            .version = self.doc_version,
            .text = text_copy,
        } });
        // Ownership settled: the ring entry owns the three wire copies,
        // the client owns mirror and index. Nothing fallible follows.
        self.gpa.free(self.doc);
        self.doc = mirror;
        self.index.deinit();
        self.index = index;
    }

    /// Tells the server to forget the current document. Safe before any
    /// `openDocument` — the worker drops a close for a document it never
    /// opened.
    pub fn closeDocument(self: *Client) !void {
        try self.pushSend(.did_close);
    }

    /// Re-points this client at another file. The caller closes the previous
    /// document first and calls `openDocument` after; splitting it this way
    /// keeps every wire message in the order the protocol requires.
    ///
    /// Held diagnostics are dropped here rather than left to expire: they
    /// describe a file this client is no longer about, and the version guard
    /// in `poll` only helps for servers that stamp a version.
    pub fn setDocument(self: *Client, uri: []const u8, language_id: []const u8) !void {
        const uri_copy = try self.gpa.dupe(u8, uri);
        errdefer self.gpa.free(uri_copy);
        const lang_copy = try self.gpa.dupe(u8, language_id);
        errdefer self.gpa.free(lang_copy);
        // Nothing fallible past here.
        self.gpa.free(self.uri);
        self.uri = uri_copy;
        self.gpa.free(self.language_id);
        self.language_id = lang_copy;
        if (self.diagnostics) |*d| {
            d.deinit(self.gpa);
            self.diagnostics = null;
        }
    }

    /// The file this client currently reports on.
    pub fn documentUri(self: *const Client) []const u8 {
        return self.uri;
    }

    /// Full-document `textDocument/didChange` sync: replaces the mirror,
    /// rebuilds the line index, bumps the version. `text` is copied. (v1
    /// sync granularity; incremental sync is a later optimization.)
    pub fn changeDocument(self: *Client, text: []const u8) !void {
        var index = try position_mod.LineIndex.init(self.gpa, text);
        errdefer index.deinit();
        const mirror = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(mirror);
        const text_copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(text_copy);

        self.doc_version += 1;
        try self.pushSend(.{ .did_change = .{
            .version = self.doc_version,
            .text = text_copy,
        } });
        // Ownership settled: ring entry owns text_copy, client owns
        // mirror and index. Nothing fallible follows.
        self.gpa.free(self.doc);
        self.doc = mirror;
        self.index.deinit();
        self.index = index;
    }

    // -- requests (main thread; zero allocation) --

    /// Requests hover at `byte_offset` (an offset into the current mirror,
    /// i.e. the same byte currency as the rope the editor mirrors here).
    /// Returns the JSON-RPC request id for cancellation.
    pub fn hover(self: *Client, byte_offset: usize) !i64 {
        const pos = position_mod.byteToPosition(self.doc, &self.index, byte_offset);
        return self.sendRequest(.hover, pos);
    }

    /// Requests completions at `byte_offset`. Returns the request id.
    pub fn completion(self: *Client, byte_offset: usize) !i64 {
        const pos = position_mod.byteToPosition(self.doc, &self.index, byte_offset);
        return self.sendRequest(.completion, pos);
    }

    fn sendRequest(self: *Client, kind: Kind, pos: Position) !i64 {
        const id = self.next_request_id;
        self.next_request_id += 1;
        try self.pushSend(.{ .request = .{
            .id = id,
            .kind = kind,
            .doc_version = self.doc_version,
            .line = pos.line,
            .character = pos.character,
        } });
        self.latest_request[@intFromEnum(kind)] = id;
        return id;
    }

    /// Asks the server to cancel a still-pending request (best effort; the
    /// server may answer with a cancelled error or a normal response).
    pub fn cancelRequest(self: *Client, id: i64) !void {
        try self.pushSend(.{ .cancel = .{ .id = id } });
    }

    /// Starts the LSP initialize handshake.
    pub fn initialize(self: *Client) !void {
        const id = self.next_request_id;
        self.next_request_id += 1;
        const slash = std.mem.lastIndexOfScalar(u8, self.uri, '/') orelse self.uri.len;
        const root_uri = try self.gpa.dupe(u8, self.uri[0..slash]);
        errdefer self.gpa.free(root_uri);
        try self.pushSend(.{ .initialize = .{ .id = id, .doc_version = self.doc_version, .root_uri = root_uri } });
        self.latest_request[@intFromEnum(Kind.initialize)] = id;
    }

    fn pushSend(self: *Client, entry: Outbound) error{Full}!void {
        return self.send_storage.push(entry);
    }

    // -- receive side (main thread) --

    /// Drains the receive ring, applying staleness rules (risk #6):
    /// diagnostics whose version mismatches the current document version
    /// and responses no longer matching the latest issued request of their
    /// kind are dropped (and freed) by comparison. Survivors update the
    /// client state: latest diagnostics and the response/failure queues.
    pub fn poll(self: *Client) !void {
        while (self.recv_storage.pop()) |event| {
            switch (event) {
                .diagnostics => |d| {
                    var diag = d;
                    if (diag.version) |version| {
                        if (version != self.doc_version) {
                            diag.deinit(self.gpa);
                            continue;
                        }
                    }
                    // version == null: server could not echo a version; accept.
                    if (self.diagnostics) |*old| old.deinit(self.gpa);
                    self.diagnostics = diag;
                },
                .response => |r| {
                    var resp = r;
                    if (resp.id != self.latest_request[@intFromEnum(resp.kind)]) {
                        resp.deinit(self.gpa);
                        continue;
                    }
                    if (resp.kind == .initialize) {
                        // Handshake step 3: announce the client.
                        self.pushSend(.initialized) catch {};
                    }
                    self.responses.append(self.gpa, resp) catch {
                        resp.deinit(self.gpa);
                        continue;
                    };
                },
                .request_failed => |f| {
                    var failure = f;
                    if (failure.id != self.latest_request[@intFromEnum(failure.kind)]) {
                        failure.deinit(self.gpa);
                        continue;
                    }
                    self.failures.append(self.gpa, failure) catch {
                        failure.deinit(self.gpa);
                        continue;
                    };
                },
                .server_exited => self.server_alive = false,
            }
        }
    }

    /// Takes ownership of the oldest completed response, if any. The caller
    /// frees it with the client's allocator via `Response.deinit`.
    pub fn nextResponse(self: *Client) ?Response {
        if (self.responses.items.len == 0) return null;
        return self.responses.orderedRemove(0);
    }

    /// Takes ownership of the oldest failed request record, if any.
    pub fn nextFailure(self: *Client) ?Failure {
        if (self.failures.items.len == 0) return null;
        return self.failures.orderedRemove(0);
    }

    /// The freshest accepted diagnostics (borrowed; client-owned). Parse and
    /// copy what you need before the next `poll`.
    pub fn latestDiagnostics(self: *const Client) ?*const Diagnostics {
        if (self.diagnostics) |*d| return d;
        return null;
    }
};

// ---------------------------------------------------------------------------
// Tests — in-memory transport + fake language server + fake clock
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Bidirectional in-memory pipe pair: `to_server` collects what the client
/// writes; `to_client` holds what the fake server produced. Test-only mutex
/// (std.Thread.Mutex does not exist in Zig 0.16; std.Io.Mutex needs an Io
/// instance) so the same transport works synchronously and threaded.
const TestMutex = struct {
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(self: *TestMutex) void {
        while (self.locked.swap(true, .acquire)) {
            while (self.locked.load(.monotonic)) std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *TestMutex) void {
        self.locked.store(false, .release);
    }
};

const MemoryTransport = struct {
    gpa: Allocator,
    mutex: TestMutex = .{},
    to_server: std.ArrayList(u8) = .empty,
    to_client: std.ArrayList(u8) = .empty,
    fn init(gpa: Allocator) MemoryTransport {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *MemoryTransport) void {
        self.to_server.deinit(self.gpa);
        self.to_client.deinit(self.gpa);
        self.* = undefined;
    }

    fn transport(self: *MemoryTransport) Transport {
        return .{ .ctx = self, .writeFn = write, .readFn = read, .deinitFn = deinitTransport };
    }

    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *MemoryTransport = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.to_server.appendSlice(self.gpa, bytes);
    }

    fn read(ctx: *anyopaque, buf: []u8) anyerror!usize {
        const self: *MemoryTransport = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        const n = @min(buf.len, self.to_client.items.len);
        if (n == 0) return 0;
        @memcpy(buf[0..n], self.to_client.items[0..n]);
        std.mem.copyForwards(u8, self.to_client.items[0 .. self.to_client.items.len - n], self.to_client.items[n..]);
        self.to_client.shrinkRetainingCapacity(self.to_client.items.len - n);
        return n;
    }

    fn deinitTransport(_: *anyopaque) void {} // the test owns the struct

    /// Bytes the "server" emits toward the client.
    fn serverSend(self: *MemoryTransport, bytes: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.to_client.appendSlice(self.gpa, bytes);
    }
};

const FakeClock = struct {
    now_ms: i64 = 1_000,
    fn clock(self: *FakeClock) Clock {
        return .{ .ctx = self, .nowFn = nowFn };
    }
    fn nowFn(ctx: ?*anyopaque) i64 {
        const self: *FakeClock = @ptrCast(@alignCast(ctx.?));
        return self.now_ms;
    }
};

/// A fake language server speaking the real wire format over a
/// MemoryTransport, driven synchronously by `serve()`.
const FakeServer = struct {
    gpa: Allocator,
    mem: *MemoryTransport,
    reader: jsonrpc.Reader,
    // Scripting knobs.
    hover_result_json: ?[]const u8 = null, // raw JSON placed under "result"
    hover_respond: bool = true,
    hover_target_id: ?i64 = null, // answer with THIS id instead of the request's
    completion_result_json: ?[]const u8 = null,
    completion_respond: bool = true,
    diagnostics_on_change: ?[]const u8 = null, // raw diagnostics array
    diagnostics_version_override: ?i64 = null,
    // Observation.
    last_hover: ?Position = null,
    last_change_version: ?i64 = null,
    last_open_text: ?[]u8 = null,
    last_open_uri: ?[]u8 = null,
    last_open_language: ?[]u8 = null,
    closed_uris: std.ArrayList([]u8) = .empty,
    cancelled: std.ArrayList(i64) = .empty,
    saw_initialized: bool = false,
    last_error_response_id: ?i64 = null,
    last_error_response_code: ?i64 = null,

    fn init(gpa: Allocator, mem: *MemoryTransport) FakeServer {
        return .{ .gpa = gpa, .mem = mem, .reader = jsonrpc.Reader.init(gpa) };
    }

    fn deinit(self: *FakeServer) void {
        self.reader.deinit();
        if (self.last_open_text) |t| self.gpa.free(t);
        if (self.last_open_uri) |u| self.gpa.free(u);
        if (self.last_open_language) |l| self.gpa.free(l);
        for (self.closed_uris.items) |u| self.gpa.free(u);
        self.closed_uris.deinit(self.gpa);
        self.cancelled.deinit(self.gpa);
        self.* = undefined;
    }

    /// Consumes everything the client has written so far and produces the
    /// scripted responses.
    fn serve(self: *FakeServer) !void {
        {
            self.mem.mutex.lock();
            defer self.mem.mutex.unlock();
            try self.reader.feed(self.mem.to_server.items);
            self.mem.to_server.clearRetainingCapacity();
        }
        while (try self.reader.nextMessage()) |body| {
            defer self.gpa.free(body);
            try self.handle(body);
        }
    }

    fn respond(self: *FakeServer, id: i64, result_json: []const u8) !void {
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(self.gpa);
        const body = try std.fmt.allocPrint(self.gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id, result_json });
        defer self.gpa.free(body);
        try jsonrpc.encodeFrame(&wire, self.gpa, body);
        try self.mem.serverSend(wire.items);
    }

    fn respondError(self: *FakeServer, id: i64, code: i64, message: []const u8) !void {
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(self.gpa);
        const body = try std.fmt.allocPrint(self.gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}", .{ id, code, message });
        defer self.gpa.free(body);
        try jsonrpc.encodeFrame(&wire, self.gpa, body);
        try self.mem.serverSend(wire.items);
    }

    fn notifyDiagnosticsUri(self: *FakeServer, uri: []const u8, version: ?i64, diagnostics_json: []const u8) !void {
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(self.gpa);
        const body = if (version) |v|
            try std.fmt.allocPrint(self.gpa, "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"version\":{d},\"diagnostics\":{s}}}}}", .{ uri, v, diagnostics_json })
        else
            try std.fmt.allocPrint(self.gpa, "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":{s}}}}}", .{ uri, diagnostics_json });
        defer self.gpa.free(body);
        try jsonrpc.encodeFrame(&wire, self.gpa, body);
        try self.mem.serverSend(wire.items);
    }

    /// Echoes diagnostics for a didOpen/didChange params object.
    fn notifyDiagnosticsParams(self: *FakeServer, params: std.json.Value, diagnostics_json: []const u8) !void {
        const td = params.object.get("textDocument").?.object;
        const version: ?i64 = if (self.diagnostics_version_override) |v| v else switch (td.get("version") orelse .null) {
            .integer => |i| i,
            else => null,
        };
        try self.notifyDiagnosticsUri(td.get("uri").?.string, version, diagnostics_json);
    }

    fn handle(self: *FakeServer, body: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{}) catch return;
        if (parsed != .object) return;
        const obj = parsed.object;
        if (obj.get("method") == null) {
            // A response from the CLIENT (server-request reply): record
            // error responses for the MethodNotFound assertions.
            if (obj.get("error")) |err_value| {
                if (err_value == .object) {
                    self.last_error_response_id = switch (obj.get("id") orelse .null) {
                        .integer => |i| i,
                        else => null,
                    };
                    self.last_error_response_code = switch (err_value.object.get("code") orelse .null) {
                        .integer => |i| i,
                        else => null,
                    };
                }
            }
            return;
        }
        const method = obj.get("method").?;
        if (method != .string) return;
        const id: ?i64 = switch (obj.get("id") orelse .null) {
            .integer => |i| i,
            else => null,
        };

        if (std.mem.eql(u8, method.string, "initialize")) {
            try self.respond(id.?, "{\"capabilities\":{\"hoverProvider\":true}}");
        } else if (std.mem.eql(u8, method.string, "initialized")) {
            self.saw_initialized = true;
        } else if (std.mem.eql(u8, method.string, "textDocument/didOpen")) {
            const params = obj.get("params").?;
            const td = params.object.get("textDocument").?.object;
            if (self.last_open_text) |old| self.gpa.free(old);
            self.last_open_text = try self.gpa.dupe(u8, td.get("text").?.string);
            if (self.last_open_uri) |old| self.gpa.free(old);
            self.last_open_uri = try self.gpa.dupe(u8, td.get("uri").?.string);
            if (self.last_open_language) |old| self.gpa.free(old);
            self.last_open_language = try self.gpa.dupe(u8, td.get("languageId").?.string);
            if (self.diagnostics_on_change) |diags| {
                try self.notifyDiagnosticsParams(params, diags);
            }
        } else if (std.mem.eql(u8, method.string, "textDocument/didClose")) {
            const td = obj.get("params").?.object.get("textDocument").?.object;
            try self.closed_uris.append(self.gpa, try self.gpa.dupe(u8, td.get("uri").?.string));
        } else if (std.mem.eql(u8, method.string, "textDocument/didChange")) {
            const params = obj.get("params").?;
            self.last_change_version = params.object.get("textDocument").?.object.get("version").?.integer;
            if (self.diagnostics_on_change) |diags| {
                try self.notifyDiagnosticsParams(params, diags);
            }
        } else if (std.mem.eql(u8, method.string, "textDocument/hover")) {
            const pos = obj.get("params").?.object.get("position").?.object;
            self.last_hover = .{
                .line = @intCast(pos.get("line").?.integer),
                .character = @intCast(pos.get("character").?.integer),
            };
            if (self.hover_respond) {
                const target = self.hover_target_id orelse id.?;
                try self.respond(target, self.hover_result_json orelse "null");
            }
        } else if (std.mem.eql(u8, method.string, "textDocument/completion")) {
            if (self.completion_respond) {
                try self.respond(id.?, self.completion_result_json orelse "[]");
            }
        } else if (std.mem.eql(u8, method.string, "$/cancelRequest")) {
            try self.cancelled.append(self.gpa, obj.get("params").?.object.get("id").?.integer);
        }
    }
};

test "handshake: initialize → response → initialized notification" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);
    try client.initialize();
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();

    var response = client.nextResponse().?;
    defer response.deinit(testing.allocator);
    try testing.expectEqual(Kind.initialize, response.kind);
    try testing.expect(response.payload.initialize.len > 0);

    // The worker auto-queued the "initialized" notification on the response.
    _ = try client.worker.?.pump();
    try server.serve();
    try testing.expect(server.saw_initialized);
}

test "didOpen/didChange deliver text and publishDiagnostics flows back" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.diagnostics_on_change = "[{\"message\":\"syntax error\",\"severity\":1,\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}}}]";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.openDocument("hello\nworld");
    try client.changeDocument("hello wörld\n");
    _ = try client.worker.?.pump();
    try server.serve();
    try testing.expectEqual(@as(?i64, 2), server.last_change_version);
    try testing.expectEqualStrings("hello\nworld", server.last_open_text.?);

    _ = try client.worker.?.pump();
    try client.poll();
    const diags = client.latestDiagnostics().?;
    try testing.expectEqual(@as(?i64, 2), diags.version);
    try testing.expectEqual(@as(usize, 1), diags.items.len);
    try testing.expectEqualStrings("syntax error", diags.items[0].message);
    try testing.expectEqual(@as(?u8, 1), diags.items[0].severity);
}

test "stale diagnostics (old version) are dropped by comparison" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.diagnostics_on_change = "[{\"message\":\"current\"}]";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.openDocument("one");
    _ = try client.worker.?.pump();
    try server.serve(); // diagnostics v1 accepted later
    try client.changeDocument("two");
    _ = try client.worker.?.pump();
    try server.serve(); // diagnostics v2 (current)
    _ = try client.worker.?.pump();
    try client.poll();
    try testing.expectEqualStrings("current", client.latestDiagnostics().?.items[0].message);

    // The server replays diagnostics for the OLD version; poll must drop.
    try server.notifyDiagnosticsUri("file:///test.zig", 1, "[{\"message\":\"stale\"}]");
    _ = try client.worker.?.pump();
    try client.poll();
    try testing.expectEqual(@as(?i64, 2), client.latestDiagnostics().?.version);
    try testing.expectEqualStrings("current", client.latestDiagnostics().?.items[0].message);
}

test "hover: byte offset maps to UTF-16 position on the wire" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.openDocument("hello\nwörld"); // 'ö' at bytes 7..9
    _ = try client.hover(9); // byte offset of 'r' → line 1, character 2
    _ = try client.worker.?.pump();
    try server.serve();
    try testing.expectEqual(Position{ .line = 1, .character = 2 }, server.last_hover.?);

    server.hover_result_json = "{\"contents\":\"hover text\",\"range\":{\"start\":{\"line\":1,\"character\":0},\"end\":{\"line\":1,\"character\":5}}}";
    _ = try client.hover(6); // 'w' → line 1, character 0
    _ = try client.worker.?.pump();
    try server.serve();
    try testing.expectEqual(Position{ .line = 1, .character = 0 }, server.last_hover.?);
    _ = try client.worker.?.pump();
    try client.poll();

    var response = client.nextResponse().?;
    defer response.deinit(testing.allocator);
    try testing.expectEqual(Kind.hover, response.kind);
    const hover = response.payload.hover.?;
    try testing.expectEqualStrings("hover text", hover.contents);
    try testing.expectEqual(@as(u32, 1), hover.range.?.start.line);
}

test "completion: items flow back as typed structures" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.completion_result_json = "[{\"label\":\"alpha\",\"kind\":2},{\"label\":\"beta\"}]";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.openDocument("al");
    const id = try client.completion(2);
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();

    var response = client.nextResponse().?;
    defer response.deinit(testing.allocator);
    try testing.expectEqual(id, response.id);
    try testing.expectEqual(@as(usize, 2), response.payload.completion.len);
    try testing.expectEqualStrings("alpha", response.payload.completion[0].label);
    try testing.expectEqual(@as(?u8, 2), response.payload.completion[0].kind);
}

test "stale hover response is dropped when a newer request was issued" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.openDocument("hello");
    const first = try client.hover(0);
    _ = try client.worker.?.pump();
    try server.serve(); // response for `first` is now queued in the ring
    const second = try client.hover(3); // supersedes `first` (same doc version)
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump(); // ingest the second response too
    try client.poll(); // both responses hit the staleness comparison now

    // `first` dropped by id comparison; `second` delivered.
    var seen_second = false;
    while (client.nextResponse()) |response| {
        var resp = response;
        defer resp.deinit(testing.allocator);
        try testing.expect(resp.id != first);
        seen_second = resp.id == second;
    }
    try testing.expect(seen_second);

    // A response fabricated for an id that was never issued is dropped too.
    server.hover_target_id = 9999;
    _ = try client.hover(1);
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();
    try testing.expectEqual(@as(?Response, null), client.nextResponse());
}

test "timeout path: expired request becomes a failure and late answers are ignored" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    var clock = FakeClock{};
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), clock.clock(), false);
    client.request_timeout_ms = 1_000;
    client.worker.?.request_timeout_ms = 1_000;

    try client.openDocument("hover doc");
    const id = try client.hover(4);
    _ = try client.worker.?.pump();
    // The server never answers; advance past the deadline and pump again.
    clock.now_ms += 1_001;
    _ = try client.worker.?.pump();
    try client.poll();

    var failure = client.nextFailure().?;
    defer failure.deinit(testing.allocator);
    try testing.expectEqual(id, failure.id);
    try testing.expectEqual(FailureReason.timeout, failure.reason);

    // A response arriving after the timeout has no pending entry: dropped.
    try server.respond(id, "{\"contents\":\"too late\"}");
    _ = try client.worker.?.pump();
    try client.poll();
    try testing.expectEqual(@as(?Response, null), client.nextResponse());
    try testing.expectEqual(@as(?Failure, null), client.nextFailure());
}

test "cancel request reaches the server as $/cancelRequest" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    const id = try client.hover(0);
    try client.cancelRequest(id);
    _ = try client.worker.?.pump();
    try server.serve();
    try testing.expectEqual(@as(usize, 1), server.cancelled.items.len);
    try testing.expectEqual(id, server.cancelled.items[0]);
}

test "a client re-points at another document: didClose, then didOpen the new uri" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    var client = try Client.init(testing.allocator, "file:///old.c", "c");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.openDocument("int old(void);\n");
    _ = try client.worker.?.pump();
    try server.serve();
    try testing.expectEqualStrings("file:///old.c", server.last_open_uri.?);

    // Switching files: close the old document, re-point, open the new one.
    try client.closeDocument();
    try client.setDocument("file:///new.cpp", "cpp");
    try client.openDocument("int fresh();\n");
    _ = try client.worker.?.pump();
    try server.serve();

    try testing.expectEqual(@as(usize, 1), server.closed_uris.items.len);
    try testing.expectEqualStrings("file:///old.c", server.closed_uris.items[0]);
    try testing.expectEqualStrings("file:///new.cpp", server.last_open_uri.?);
    try testing.expectEqualStrings("cpp", server.last_open_language.?);
    try testing.expectEqualStrings("int fresh();\n", server.last_open_text.?);
    try testing.expectEqualStrings("file:///new.cpp", client.documentUri());
}

test "re-pointing drops the previous document's diagnostics" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.diagnostics_on_change = "[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"message\":\"stale\",\"severity\":1}]";
    var client = try Client.init(testing.allocator, "file:///old.c", "c");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.openDocument("int old(void);\n");
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();
    try testing.expect(client.diagnostics != null);

    // The held diagnostics describe a file this client is no longer about.
    try client.setDocument("file:///new.cpp", "cpp");
    try testing.expectEqual(@as(?Diagnostics, null), client.diagnostics);
}

test "closing a document that was never opened is a no-op, not a crash" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    var client = try Client.init(testing.allocator, "file:///none.c", "c");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.closeDocument();
    _ = try client.worker.?.pump();
    try server.serve();
    try testing.expectEqual(@as(usize, 0), server.closed_uris.items.len);
}

test "server error object becomes a failure with the cancelled reason" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.openDocument("x");
    const id = try client.completion(0);
    _ = try client.worker.?.pump();
    try server.respondError(id, -32800, "cancelled by client");
    _ = try client.worker.?.pump();
    try client.poll();

    var failure = client.nextFailure().?;
    defer failure.deinit(testing.allocator);
    try testing.expectEqual(id, failure.id);
    try testing.expectEqual(FailureReason.cancelled, failure.reason);
}

test "worker thread wiring: handshake, diagnostics and hover through a real thread" {
    const gpa = std.heap.page_allocator; // thread-safe, shared with the worker
    var mem = MemoryTransport.init(gpa);
    defer mem.deinit();
    var server = FakeServer.init(gpa, &mem);
    defer server.deinit();
    server.diagnostics_on_change = "[{\"message\":\"hello diag\"}]";
    server.hover_result_json = "{\"contents\":\"thread hover\"}";

    var client = try Client.init(gpa, "file:///thread.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, true);

    try client.initialize();
    try client.openDocument("threaded\n");

    // Bounded by iteration count, not a wall clock: outcome is deterministic,
    // only latency varies.
    var handshake_done = false;
    var tries: usize = 0;
    while (tries < 5_000) : (tries += 1) {
        try server.serve();
        try client.poll();
        if (client.nextResponse()) |r| {
            var resp = r;
            resp.deinit(gpa);
            handshake_done = true;
        }
        if (handshake_done and client.latestDiagnostics() != null) break;
        sleepMs(1);
    }
    _ = try client.hover(0);
    tries = 0;
    var got_hover = false;
    while (tries < 5_000) : (tries += 1) {
        try server.serve();
        try client.poll();
        if (client.nextResponse()) |r| {
            var resp = r;
            defer resp.deinit(gpa);
            try testing.expectEqual(Kind.hover, resp.kind);
            try testing.expectEqualStrings("thread hover", resp.payload.hover.?.contents);
            got_hover = true;
        }
        sleepMs(1);
    }
    try testing.expect(got_hover);

    client.shutdown();
    try testing.expect(client.server_alive);
}

test "server-to-client requests are answered with MethodNotFound" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    // The "server" asks the client something it does not implement.
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(testing.allocator);
    try jsonrpc.encodeFrame(&wire, testing.allocator,
        \\{"jsonrpc":"2.0","id":42,"method":"nitro/unknown","params":{"items":[]}}
    );
    try mem.serverSend(wire.items);

    _ = try client.worker.?.pump(); // ingest the server request, send the reply
    try server.serve(); // fake observes the client's error response

    try testing.expectEqual(@as(?i64, 42), server.last_error_response_id);
    try testing.expectEqual(@as(?i64, -32601), server.last_error_response_code);
}

test "spawn /bin/cat: framed echo does not crash, stdin EOF yields server_exited" {
    const gpa = std.heap.page_allocator; // thread-safe, shared with the worker
    var client = try Client.init(gpa, "file:///cat.zig", "zig");
    defer client.deinit();
    try client.spawn(&.{"/bin/cat"});

    // didOpen is written framed by the worker; /bin/cat echoes it verbatim
    // and the worker must parse the loop-back notification without crashing.
    try client.openDocument("hello cat\n");
    sleepMs(200);
    try client.poll();

    // Close our write side: cat exits on stdin EOF, closing stdout, and the
    // worker's read gets EOF -> .server_exited -> server_alive flips false.
    client.closeStdin();
    var exited = false;
    var tries: usize = 0;
    while (tries < 5_000) : (tries += 1) {
        try client.poll();
        if (!client.server_alive) {
            exited = true;
            break;
        }
        sleepMs(1);
    }
    try testing.expect(exited);

    client.shutdown();
}
