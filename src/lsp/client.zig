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
//!   main thread allocates only when issuing a document change or request.
//!   didChange sends the negotiated granularity: one minimal ranged change
//!   against the mirror when the server offers incremental sync, the full
//!   text otherwise (also the fallback whenever a ranged change cannot be
//!   mapped exactly). `hover`/`completion` and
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
pub const Definition = protocol.Definition;
pub const Location = protocol.Location;
pub const LocationLink = protocol.LocationLink;
pub const CompletionItem = protocol.CompletionItem;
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

/// kernel32 bindings std 0.16 does not export (kernel32.zig is minimal):
/// WAIT_OBJECT_0 == 0 means the handle is signaled. OVERLAPPED layout per
/// winbase.h; only ever passed as null (no overlapped IO on these pipes).
const Overlapped = extern struct {
    internal: usize,
    internal_high: usize,
    anon: extern union {
        offset: extern struct { lo: u32, hi: u32 },
        pointer: ?*anyopaque,
    },
    h_event: ?std.os.windows.HANDLE,
};

extern "kernel32" fn WaitForSingleObject(
    handle: std.os.windows.HANDLE,
    milliseconds: std.os.windows.DWORD,
) callconv(.winapi) std.os.windows.DWORD;

extern "kernel32" fn WriteFile(
    handle: std.os.windows.HANDLE,
    buffer: [*]const u8,
    bytes_to_write: std.os.windows.DWORD,
    bytes_written: ?*std.os.windows.DWORD,
    overlapped: ?*Overlapped,
) callconv(.winapi) std.os.windows.BOOL;

extern "kernel32" fn ReadFile(
    handle: std.os.windows.HANDLE,
    buffer: [*]u8,
    bytes_to_read: std.os.windows.DWORD,
    bytes_read: ?*std.os.windows.DWORD,
    overlapped: ?*Overlapped,
) callconv(.winapi) std.os.windows.BOOL;

extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;

fn realTimeMs() i64 {
    if (@import("builtin").os.tag == .windows) {
        return @intCast(@divTrunc(types_monotonicNowNs(), std.time.ns_per_ms));
    }
    var ts: std.os.linux.timespec = undefined;
    const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
    if (rc != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s +
        @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

/// Blocking sleep for worker idle time and test polling.
fn sleepMs(ms: i64) void {
    if (@import("builtin").os.tag == .windows) {
        Sleep(@intCast(@max(ms, 0)));
        return;
    }
    var req: std.os.linux.timespec = .{
        .sec = @divTrunc(ms, std.time.ms_per_s),
        .nsec = @rem(ms, std.time.ms_per_s) * std.time.ns_per_ms,
    };
    var rem: std.os.linux.timespec = undefined;
    _ = std.os.linux.nanosleep(&req, &rem);
}

fn monotonicNowNsWindows() u64 {
    var frequency: std.os.windows.LARGE_INTEGER = undefined;
    var counter: std.os.windows.LARGE_INTEGER = undefined;
    _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&frequency).toBool();
    _ = std.os.windows.ntdll.RtlQueryPerformanceCounter(&counter).toBool();
    if (frequency <= 0) return 0;
    // counter * ns_per_s overflows u64 once QPC crosses ~30 min of uptime
    // at a 10 MHz frequency; split whole seconds from remainder.
    const c = @as(u64, @intCast(counter));
    const f = @as(u64, @intCast(frequency));
    return (c / f) * std.time.ns_per_s + (c % f) * std.time.ns_per_s / f;
}

fn types_monotonicNowNs() u64 {
    if (@import("builtin").os.tag == .windows) return monotonicNowNsWindows();
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Readiness wait on one descriptor. POSIX: poll(2). Windows: a handle wait
/// — anonymous pipes signal when readable/writable, which is the only
/// readiness this transport needs.
fn pollOne(fd: std.posix.fd_t, events: i16, timeout_ms: i32) !i16 {
    if (@import("builtin").os.tag == .windows) {
        const timeout: std.os.windows.DWORD = if (timeout_ms < 0) 0xFFFFFFFF else @intCast(timeout_ms);
        // WAIT_OBJECT_0 (0) = signaled; anything else (WAIT_TIMEOUT, abandoned
        // mutex) reads as "not ready".
        return if (WaitForSingleObject(fd, timeout) == 0) 1 else 0;
    }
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
        if (@import("builtin").os.tag == .windows) {
            std.os.windows.CloseHandle(self.out_fd);
            return;
        }
        _ = std.os.linux.close(self.out_fd);
    }

    pub fn transport(self: *PipeTransport) Transport {
        return .{ .ctx = self, .writeFn = write, .readFn = read, .deinitFn = deinitTransport };
    }

    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *PipeTransport = @ptrCast(@alignCast(ctx));
        if (@import("builtin").os.tag == .windows) {
            var offset: usize = 0;
            while (offset < bytes.len) {
                var written: std.os.windows.DWORD = 0;
                if (!WriteFile(self.out_fd, bytes[offset..].ptr, @intCast(bytes.len - offset), &written, null).toBool())
                    return error.WriteFailed;
                if (written == 0) return error.BrokenPipe;
                offset += written;
            }
            return;
        }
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
        if (@import("builtin").os.tag == .windows) {
            const ready = try pollOne(self.in_fd, 0, self.wait_ms);
            if (ready == 0) return 0;
            var got: std.os.windows.DWORD = 0;
            if (!ReadFile(self.in_fd, buf.ptr, @intCast(buf.len), &got, null).toBool())
                return error.EndOfStream; // server closed stdout (or failed)
            if (got == 0) return error.EndOfStream; // server closed stdout
            return got;
        }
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
    configure_python: []u8,
    /// Handshake step 3, sent automatically after the initialize response.
    initialized,
    did_open: struct { uri: []u8, language_id: []u8, version: i64, text: []u8 },
    /// `textDocument/didClose` for the document the server currently holds.
    /// Sent before re-pointing this client at another file, so the server
    /// stops reporting on a document the editor no longer shows.
    did_close,
    did_change: struct { version: i64, changes: []WireChange },
    request: struct { id: i64, kind: Kind, doc_version: i64, line: u32, character: u32 },
    cancel: struct { id: i64 },
    shutdown: struct { id: i64 },
    exit,

    pub fn deinit(self: Outbound, gpa: Allocator) void {
        switch (self) {
            .initialize => |p| gpa.free(p.root_uri),
            .configure_python => |interpreter| gpa.free(interpreter),
            .did_open => |p| {
                gpa.free(p.uri);
                gpa.free(p.language_id);
                gpa.free(p.text);
            },
            .did_change => |p| {
                for (p.changes) |wc| gpa.free(wc.text);
                gpa.free(p.changes);
            },
            else => {},
        }
    }
};

/// One entry of a didChange `contentChanges` array as it crosses the ring
/// to the worker: an optional LSP range (UTF-16 positions) plus an OWNED
/// replacement text. A null range is a full-document replacement — on the
/// wire the `range` member is omitted, never `null`.
pub const WireChange = struct {
    range: ?protocol.Range = null,
    text: []u8,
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
    python_interpreter: ?[]u8 = null,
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
        if (self.python_interpreter) |interpreter| self.gpa.free(interpreter);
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
                .configure_python => |interpreter| {
                    if (self.python_interpreter) |old| self.gpa.free(old);
                    self.python_interpreter = interpreter;
                },
                .initialize => |p| {
                    defer self.gpa.free(p.root_uri);
                    const folder = .{ .uri = p.root_uri, .name = p.root_uri };
                    const workspace_folders = [_]@TypeOf(folder){folder};
                    const body = try protocol.encodeRequest(self.gpa, p.id, "initialize", .{
                        .processId = null,
                        .rootUri = p.root_uri,
                        .workspaceFolders = workspace_folders,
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
                    // Zig 0.16 stringifies an empty anonymous struct as [];
                    // LSP requires the initialized params to be an object.
                    const body = try protocol.encodeNotification(self.gpa, "initialized", std.json.Value{ .object = .empty });
                    try self.send(body);
                    if (self.python_interpreter) |interpreter| {
                        const settings = try protocol.encodeNotification(self.gpa, "workspace/didChangeConfiguration", .{
                            .settings = .{ .python = .{ .pythonPath = interpreter } },
                        });
                        try self.send(settings);
                    }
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
                    defer {
                        for (p.changes) |wc| self.gpa.free(wc.text);
                        self.gpa.free(p.changes);
                    }
                    const uri = self.server_uri orelse {
                        // did_change before did_open cannot arise through
                        // Client; drop defensively if a test tries it.
                        continue;
                    };
                    // A range-less change omits the member entirely: LSP
                    // makes it optional and `null` is not the same thing.
                    const body = try protocol.encodeNotificationWithOptions(self.gpa, "textDocument/didChange", .{
                        .textDocument = .{ .uri = uri, .version = p.version },
                        .contentChanges = p.changes,
                    }, .{ .emit_null_optional_fields = false });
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
                    const body = try protocol.encodeRequest(self.gpa, p.id, "shutdown", std.json.Value{ .object = .empty });
                    try self.send(body);
                },
                .exit => {
                    const body = try protocol.encodeNotification(self.gpa, "exit", std.json.Value{ .object = .empty });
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
            .definition => try protocol.encodeRequest(self.gpa, p.id, "textDocument/definition", .{
                .textDocument = .{ .uri = uri },
                .position = .{ .line = p.line, .character = p.character },
            }),
            .references => try protocol.encodeRequest(self.gpa, p.id, "textDocument/references", .{
                .textDocument = .{ .uri = uri },
                .position = .{ .line = p.line, .character = p.character },
                .context = .{ .includeDeclaration = true },
            }),
            .symbols => try protocol.encodeRequest(self.gpa, p.id, "textDocument/documentSymbol", .{
                .textDocument = .{ .uri = uri },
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
                // Configuration and progress creation are supported; other
                // requests receive MethodNotFound instead of hanging.
                switch (req_id) {
                    .integer => |id| {
                        if (std.mem.eql(u8, method.string, "workspace/configuration")) {
                            const params = obj.get("params") orelse return;
                            if (params != .object) return;
                            const items = params.object.get("items") orelse return;
                            if (items != .array) return;
                            const values = try self.gpa.alloc(std.json.Value, items.array.items.len);
                            defer {
                                for (values) |*value| if (value.* == .object) value.object.deinit(self.gpa);
                                self.gpa.free(values);
                            }
                            @memset(values, .{ .object = .empty });
                            for (items.array.items, values) |item, *value| {
                                if (item != .object) continue;
                                const section = item.object.get("section") orelse continue;
                                if (section != .string) continue;
                                if (self.python_interpreter) |interpreter| {
                                    if (std.mem.eql(u8, section.string, "python")) {
                                        try value.object.put(self.gpa, "pythonPath", .{ .string = interpreter });
                                    } else if (std.mem.eql(u8, section.string, "python.pythonPath")) {
                                        value.* = .{ .string = interpreter };
                                    }
                                }
                            }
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

/// Maps an LSP position to a byte offset in `text` — the same mapping as
/// `position.positionToByte` (clamping inside an astral codepoint's
/// surrogate gap, mapping line end and file end exactly), except that
/// positions BEYOND the document (line past the end, character past the
/// line's content width) are rejected instead of clamped: a didChange
/// range written at a clamped spot would silently corrupt the mirror, so
/// the caller falls back to one full-document sync instead.
fn strictPositionToByte(text: []const u8, index: *const LineIndex, pos: Position) ?usize {
    if (pos.line >= index.starts.len) return null;
    if (pos.character > index.contentUtf16Length(text, pos.line)) return null;
    return position_mod.positionToByte(text, index, pos);
}

/// Reads the negotiated `textDocumentSync` kind from the initialize
/// result the worker passed through as raw JSON. Handshake-time cost
/// (once per session, never per frame); anything absent or malformed
/// keeps the historical full-document behavior.
fn parseServerSyncKind(gpa: Allocator, result_json: []const u8) protocol.SyncKind {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), result_json, .{
        .max_value_len = std.math.maxInt(u32),
    }) catch return .full;
    return protocol.serverSyncKind(parsed) orelse .full;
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
    /// Sync kind negotiated with the server: incremental when its
    /// initialize result offers `textDocumentSync` 2 (bare or under
    /// `change`), full otherwise — the historical behavior, and the
    /// default until the handshake completes. Read in `poll` from the
    /// initialize response; a client re-pointed at a file served by the
    /// same server keeps it (same server, same negotiation).
    sync_kind: protocol.SyncKind = .full,
    /// Whether the server's stderr reaches this process's terminal.
    server_stderr: bool = false,
    /// The argv this client was spawned with, BORROWED from the caller (the
    /// extension runtime's arena). Lets a caller switching files ask whether
    /// the running server is already the right one instead of respawning.
    command: []const []const u8 = &.{},
    /// Owned optional search path for tools used by the language server itself.
    /// In particular, a managed gopls must find a bootstrapped Go toolchain.
    path_prefix: ?[]u8 = null,
    request_timeout_ms: i64 = 5_000,
    next_request_id: i64 = 1,
    /// Latest issued request id per kind; ids start at 1 so 0 means none.
    latest_request: [std.enums.values(Kind).len]i64 = @splat(0),
    server_alive: bool = true,

    // Drained results, owned by the client until taken by the caller.
    diagnostics: ?Diagnostics = null,
    /// Advances only for accepted publications, including same-version refreshes.
    diagnostics_revision: u64 = 0,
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
            .environ = if (@import("builtin").os.tag == .windows)
                // Windows: no CRT environ array to hand over; the Io instance
                // then scans nothing, which only disables optional env
                // features (NO_COLOR, ZIG_PROGRESS detection).
                .empty
            else
                .{ .block = .{ .slice = std.mem.span(std.c.environ) } },
        });
        errdefer {
            if (self.io_threaded) |*io| io.deinit();
            self.io_threaded = null;
        }

        var environment = std.process.Environ.Map.init(self.gpa);
        defer environment.deinit();
        var pass_environment = false;
        if (@import("builtin").os.tag != .windows) {
            var environment_index: usize = 0;
            while (std.c.environ[environment_index]) |entry| : (environment_index += 1) {
                const value = std.mem.span(entry);
                if (std.mem.indexOfScalar(u8, value, '=')) |split| try environment.put(value[0..split], value[split + 1 ..]);
            }
            pass_environment = true;
        }
        if (self.path_prefix) |prefix| {
            const path = try std.fmt.allocPrint(self.gpa, "{s}:{s}", .{ prefix, environment.get("PATH") orelse "" });
            defer self.gpa.free(path);
            try environment.put("PATH", path);
            pass_environment = true;
        }
        var child = try std.process.spawn(self.io_threaded.?.io(), .{
            .argv = argv,
            // Windows: no environ_map inherits the parent environment, which
            // is what the POSIX copy above reproduces.
            .environ_map = if (pass_environment) &environment else null,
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
        if (self.path_prefix) |prefix| self.gpa.free(prefix);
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
        const notebook_mirror = std.mem.eql(u8, self.language_id, "python") and
            @import("../editor/notebook_lsp.zig").needsProjection(self.uri, text);
        const text_copy = if (notebook_mirror)
            try @import("../editor/notebook_lsp.zig").project(self.gpa, text)
        else
            try self.gpa.dupe(u8, text);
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

    /// `textDocument/didChange` with the whole new text. When the server
    /// negotiated incremental sync, the minimal ranged change turning the
    /// mirror into `text` is computed and sent; otherwise (and as the
    /// fallback) this is a full-document sync. Either way the mirror is
    /// replaced, the line index rebuilt and the version bumped; `text` is
    /// copied.
    pub fn changeDocument(self: *Client, text: []const u8) !void {
        if (self.sync_kind == .incremental) {
            const change = self.minimalReplaceChange(text);
            return self.changeDocumentChanges(&.{change});
        }
        return self.changeDocumentChanges(&.{.{ .text = text }});
    }

    /// Incremental `textDocument/didChange`: applies `changes` to the
    /// document mirror strictly in order — each range resolved against the
    /// text the previous change produced, the LSP rule — then sends the
    /// notification. Ranged entries go on the wire verbatim when the
    /// server negotiated incremental sync; otherwise, or whenever any
    /// change cannot be mapped exactly, the notification downgrades to
    /// ONE full-document sync carrying the final text (the existing error
    /// channels are request-scoped, so the downgrade is silent):
    ///
    /// - a change without a `range` (it replaces the whole document),
    /// - a range that fails to map: a line or UTF-16 character beyond the
    ///   document (the clamping mapping would write at the wrong spot),
    ///   or a start past its end. That change and everything after it
    ///   (computed against its result) cannot be applied; the mirror
    ///   keeps the last good state and the full sync re-states it,
    /// - changes out of order: a mapped start before the previous
    ///   change's mapped start. Applied to the mirror, but never sent
    ///   ranged.
    ///
    /// Positions are UTF-16 code-unit counts per line over this UTF-8
    /// mirror; between the surrogate halves of an astral codepoint they
    /// snap to the codepoint start like every position in this protocol.
    /// One notification per call: the version bumps once. An empty
    /// `changes` array is a no-op.
    pub fn changeDocumentChanges(self: *Client, changes: []const protocol.ContentChange) !void {
        if (changes.len == 0) return;
        var index = try position_mod.LineIndex.init(self.gpa, self.doc);
        errdefer index.deinit();
        var text: []u8 = self.doc; // borrows the mirror until the first apply
        var owned = false;
        errdefer if (owned) self.gpa.free(text);

        var send_ranged = self.sync_kind == .incremental;
        var prev_start: usize = 0;
        for (changes) |change| {
            const range = change.range orelse {
                // Full replacement: the document is exactly `change.text`.
                send_ranged = false;
                const next = try self.gpa.dupe(u8, change.text);
                const next_index = position_mod.LineIndex.init(self.gpa, next) catch |err| {
                    self.gpa.free(next);
                    return err;
                };
                index.deinit();
                index = next_index;
                if (owned) self.gpa.free(text);
                text = next;
                owned = true;
                prev_start = 0;
                continue;
            };
            const start = strictPositionToByte(text, &index, range.start) orelse {
                send_ranged = false;
                break;
            };
            const end = strictPositionToByte(text, &index, range.end) orelse {
                send_ranged = false;
                break;
            };
            if (start > end) {
                send_ranged = false;
                break;
            }
            if (start < prev_start) send_ranged = false; // out of order
            prev_start = start;
            const next = try std.mem.concat(self.gpa, u8, &.{ text[0..start], change.text, text[end..] });
            const next_index = position_mod.LineIndex.init(self.gpa, next) catch |err| {
                self.gpa.free(next);
                return err;
            };
            index.deinit();
            index = next_index;
            if (owned) self.gpa.free(text);
            text = next;
            owned = true;
        }

        // Build the wire payload before touching client state: every
        // fallible step is up front, the commit below cannot fail.
        // Notebook-only syntax can change ownership across a cell boundary,
        // so its wire mirror uses one full sync. The original mirror/index
        // remain authoritative for all editor byte and UTF-16 mappings.
        const notebook_mirror = std.mem.eql(u8, self.language_id, "python") and
            (@import("../editor/notebook_lsp.zig").needsProjection(self.uri, text) or
                @import("../editor/notebook_lsp.zig").needsProjection(self.uri, self.doc));
        const full_wire = !send_ranged or notebook_mirror;
        const wire = try self.gpa.alloc(WireChange, if (full_wire) 1 else changes.len);
        var wire_len: usize = 0;
        errdefer {
            for (wire[0..wire_len]) |wc| self.gpa.free(wc.text);
            self.gpa.free(wire);
        }
        if (full_wire) {
            wire[0] = .{ .text = if (notebook_mirror)
                try @import("../editor/notebook_lsp.zig").project(self.gpa, text)
            else
                try self.gpa.dupe(u8, text) };
            wire_len = 1;
        } else {
            for (changes) |change| {
                wire[wire_len] = .{
                    .range = change.range,
                    .text = try self.gpa.dupe(u8, change.text),
                };
                wire_len += 1;
            }
        }

        self.doc_version += 1;
        try self.pushSend(.{ .did_change = .{ .version = self.doc_version, .changes = wire } });
        // Ownership settled: the ring entry owns `wire`, the client owns
        // text and index. Nothing fallible follows.
        if (owned) {
            self.gpa.free(self.doc);
            self.doc = text;
        }
        self.index.deinit();
        self.index = index;
    }

    /// The single ranged change turning the mirror into `text`: the common
    /// prefix and suffix are trimmed and the middle becomes one
    /// replacement (an empty range at the file end when the texts are
    /// equal). Both byte boundaries are snapped onto UTF-8 codepoint
    /// edges — a naive byte diff can otherwise split a multi-byte
    /// sequence, whose position would then snap into the wrong region.
    fn minimalReplaceChange(self: *Client, text: []const u8) protocol.ContentChange {
        const old = self.doc;
        const min_len = @min(old.len, text.len);
        var prefix: usize = 0;
        while (prefix < min_len and old[prefix] == text[prefix]) prefix += 1;
        while (prefix < old.len and (old[prefix] & 0xC0) == 0x80) prefix -= 1;
        var suffix: usize = 0;
        const max_suffix = min_len - prefix;
        while (suffix < max_suffix and old[old.len - 1 - suffix] == text[text.len - 1 - suffix]) suffix += 1;
        while (suffix > 0 and (old[old.len - suffix] & 0xC0) == 0x80) suffix -= 1;
        return .{
            .range = .{
                .start = position_mod.byteToPosition(old, &self.index, prefix),
                .end = position_mod.byteToPosition(old, &self.index, old.len - suffix),
            },
            .text = text[prefix .. text.len - suffix],
        };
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

    /// Requests definitions at an LSP UTF-16 position. Unlike the
    /// byte-offset convenience APIs above, this accepts the protocol
    /// position directly and does no document-index conversion.
    pub fn definition(self: *Client, pos: Position) !i64 {
        return self.sendRequest(.definition, pos);
    }

    /// Requests all references at an LSP UTF-16 position, including the
    /// declaration so a single result remains useful.
    pub fn references(self: *Client, pos: Position) !i64 {
        return self.sendRequest(.references, pos);
    }

    /// Requests the open document's symbols (textDocument/documentSymbol).
    pub fn documentSymbols(self: *Client) !i64 {
        return self.sendRequest(.symbols, .{});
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
        self.latest_request[@backingInt(kind)] = id;
        return id;
    }

    /// Asks the server to cancel a still-pending request (best effort; the
    /// server may answer with a cancelled error or a normal response).
    pub fn cancelRequest(self: *Client, id: i64) !void {
        try self.pushSend(.{ .cancel = .{ .id = id } });
    }

    /// Select the same interpreter used by notebook execution and module discovery.
    /// Queue before initialize; worker-owned settings survive document switches.
    pub fn configurePython(self: *Client, interpreter: []const u8) !void {
        const owned = try self.gpa.dupe(u8, interpreter);
        errdefer self.gpa.free(owned);
        try self.pushSend(.{ .configure_python = owned });
    }

    /// Starts the LSP initialize handshake.
    pub fn initialize(self: *Client) !void {
        const id = self.next_request_id;
        self.next_request_id += 1;
        const slash = std.mem.lastIndexOfScalar(u8, self.uri, '/') orelse self.uri.len;
        const root_uri = try self.gpa.dupe(u8, self.uri[0..slash]);
        errdefer self.gpa.free(root_uri);
        try self.pushSend(.{ .initialize = .{ .id = id, .doc_version = self.doc_version, .root_uri = root_uri } });
        self.latest_request[@backingInt(Kind.initialize)] = id;
    }

    fn pushSend(self: *Client, entry: Outbound) error{Full}!void {
        return self.send_storage.push(entry);
    }

    // -- receive side (main thread) --

    /// Drains the receive ring, applying staleness rules (risk #6):
    /// diagnostics whose URI differs or version mismatches the current document
    /// and responses no longer matching the latest issued request of their
    /// kind are dropped (and freed) by comparison. Survivors update the
    /// client state: latest diagnostics and the response/failure queues.
    pub fn poll(self: *Client) !void {
        while (self.recv_storage.pop()) |event| {
            switch (event) {
                .diagnostics => |d| {
                    var diag = d;
                    if (!std.mem.eql(u8, diag.uri, self.uri)) {
                        diag.deinit(self.gpa);
                        continue;
                    }
                    if (diag.version) |version| {
                        if (version != self.doc_version) {
                            diag.deinit(self.gpa);
                            continue;
                        }
                    }
                    // version == null: server could not echo a version; accept.
                    if (self.diagnostics) |*old| old.deinit(self.gpa);
                    self.diagnostics = diag;
                    self.diagnostics_revision += 1;
                },
                .response => |r| {
                    var resp = r;
                    if (resp.id != self.latest_request[@backingInt(resp.kind)] or
                        (resp.kind != .initialize and resp.doc_version != self.doc_version))
                    {
                        resp.deinit(self.gpa);
                        continue;
                    }
                    if (resp.kind == .initialize) {
                        // Handshake step 3: announce the client, and read
                        // the negotiated textDocumentSync kind — the only
                        // moment main-thread state learns the server's
                        // capabilities.
                        self.sync_kind = parseServerSyncKind(self.gpa, resp.payload.initialize);
                        self.pushSend(.initialized) catch {};
                    }
                    self.responses.append(self.gpa, resp) catch {
                        resp.deinit(self.gpa);
                        continue;
                    };
                },
                .request_failed => |f| {
                    var failure = f;
                    if (failure.id != self.latest_request[@backingInt(failure.kind)] or
                        (failure.kind != .initialize and failure.doc_version != self.doc_version))
                    {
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
    definition_result_json: ?[]const u8 = null,
    definition_respond: bool = true,
    references_result_json: ?[]const u8 = null,
    references_respond: bool = true,
    diagnostics_on_change: ?[]const u8 = null, // raw diagnostics array
    diagnostics_version_override: ?i64 = null,
    /// Overrides the whole initialize result; defaults to a capability
    /// object without textDocumentSync (a full-sync server).
    initialize_result_json: ?[]const u8 = null,
    // Observation.
    last_hover: ?Position = null,
    last_definition: ?Position = null,
    last_references: ?Position = null,
    last_change_version: ?i64 = null,
    /// contentChanges of the last didChange, parsed into plain records.
    last_changes: std.ArrayList(RecordedChange) = .empty,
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
        for (self.last_changes.items) |*rc| rc.deinit(self.gpa);
        self.last_changes.deinit(self.gpa);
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
            try self.respond(id.?, self.initialize_result_json orelse "{\"capabilities\":{\"hoverProvider\":true}}");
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
            for (self.last_changes.items) |*rc| rc.deinit(self.gpa);
            self.last_changes.clearRetainingCapacity();
            for (params.object.get("contentChanges").?.array.items) |entry| {
                const eo = entry.object;
                var rc = RecordedChange{ .text = try self.gpa.dupe(u8, eo.get("text").?.string) };
                errdefer rc.deinit(self.gpa);
                if (eo.get("range")) |r| {
                    const ro = r.object;
                    const s = ro.get("start").?.object;
                    const e = ro.get("end").?.object;
                    rc.start_line = s.get("line").?.integer;
                    rc.start_character = s.get("character").?.integer;
                    rc.end_line = e.get("line").?.integer;
                    rc.end_character = e.get("character").?.integer;
                }
                try self.last_changes.append(self.gpa, rc);
            }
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
        } else if (std.mem.eql(u8, method.string, "textDocument/definition")) {
            const pos = obj.get("params").?.object.get("position").?.object;
            self.last_definition = .{
                .line = @intCast(pos.get("line").?.integer),
                .character = @intCast(pos.get("character").?.integer),
            };
            if (self.definition_respond) {
                try self.respond(id.?, self.definition_result_json orelse "null");
            }
        } else if (std.mem.eql(u8, method.string, "textDocument/references")) {
            const pos = obj.get("params").?.object.get("position").?.object;
            self.last_references = .{
                .line = @intCast(pos.get("line").?.integer),
                .character = @intCast(pos.get("character").?.integer),
            };
            if (self.references_respond) {
                try self.respond(id.?, self.references_result_json orelse "[]");
            }
        } else if (std.mem.eql(u8, method.string, "$/cancelRequest")) {
            try self.cancelled.append(self.gpa, obj.get("params").?.object.get("id").?.integer);
        }
    }
};

/// One recorded didChange contentChanges entry. A null `start_line` means
/// the entry carried no range (full-document replacement).
const RecordedChange = struct {
    start_line: ?i64 = null,
    start_character: ?i64 = null,
    end_line: ?i64 = null,
    end_character: ?i64 = null,
    text: []u8,

    fn deinit(self: *RecordedChange, gpa: Allocator) void {
        gpa.free(self.text);
        self.* = undefined;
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

test "diagnostic revisions refresh same version and reject stale or foreign publications" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);
    try testing.expectEqual(@as(u64, 0), client.diagnostics_revision);
    try client.openDocument("one");
    _ = try client.worker.?.pump();
    try server.serve();

    try server.notifyDiagnosticsUri(client.uri, client.doc_version, "[{\"message\":\"first\"}]");
    _ = try client.worker.?.pump();
    try client.poll();
    try testing.expectEqual(@as(u64, 1), client.diagnostics_revision);
    try server.notifyDiagnosticsUri(client.uri, client.doc_version, "[{\"message\":\"revised\"}]");
    _ = try client.worker.?.pump();
    try client.poll();
    try testing.expectEqual(@as(u64, 2), client.diagnostics_revision);
    try testing.expectEqualStrings("revised", client.latestDiagnostics().?.items[0].message);

    try server.notifyDiagnosticsUri(client.uri, client.doc_version - 1, "[{\"message\":\"stale\"}]");
    try server.notifyDiagnosticsUri("file:///other.zig", client.doc_version, "[{\"message\":\"foreign\"}]");
    try server.notifyDiagnosticsUri("file:///other.zig", null, "[{\"message\":\"unversioned foreign\"}]");
    _ = try client.worker.?.pump();
    try client.poll();
    try testing.expectEqual(@as(u64, 2), client.diagnostics_revision);
    try testing.expectEqualStrings("revised", client.latestDiagnostics().?.items[0].message);

    try server.notifyDiagnosticsUri(client.uri, null, "[]");
    _ = try client.worker.?.pump();
    try client.poll();
    try testing.expectEqual(@as(u64, 3), client.diagnostics_revision);
    try testing.expectEqual(@as(usize, 0), client.latestDiagnostics().?.items.len);
    try client.setDocument("file:///new.zig", "zig");
    try testing.expect(client.latestDiagnostics() == null);
    try testing.expectEqual(@as(u64, 3), client.diagnostics_revision);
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

test "definition: UTF-16 position and owned location flow through poll" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.definition_result_json =
        "{\"uri\":\"file:///target.zig\",\"range\":{\"start\":{\"line\":4,\"character\":2},\"end\":{\"line\":4,\"character\":8}}}";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.openDocument("abc");
    const id = try client.definition(.{ .line = 2, .character = 7 });
    _ = try client.worker.?.pump();
    try server.serve();
    try testing.expectEqual(Position{ .line = 2, .character = 7 }, server.last_definition.?);
    _ = try client.worker.?.pump();
    try client.poll();

    var response = client.nextResponse().?;
    defer response.deinit(testing.allocator);
    try testing.expectEqual(id, response.id);
    try testing.expectEqual(Kind.definition, response.kind);
    try testing.expectEqual(@as(usize, 1), response.payload.definition.locations.len);
    try testing.expectEqualStrings("file:///target.zig", response.payload.definition.locations[0].uri);
    try testing.expectEqual(@as(u32, 4), response.payload.definition.locations[0].range.start.line);
}

test "references: position and owned locations flow through poll" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.references_result_json =
        "[{\"uri\":\"file:///one.py\",\"range\":{\"start\":{\"line\":4,\"character\":2},\"end\":{\"line\":4,\"character\":6}}}]";
    var client = try Client.init(testing.allocator, "file:///test.py", "python");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.openDocument("value");
    const id = try client.references(.{ .line = 2, .character = 7 });
    _ = try client.worker.?.pump();
    try server.serve();
    try testing.expectEqual(Position{ .line = 2, .character = 7 }, server.last_references.?);
    _ = try client.worker.?.pump();
    try client.poll();

    var response = client.nextResponse().?;
    defer response.deinit(testing.allocator);
    try testing.expectEqual(id, response.id);
    try testing.expectEqual(Kind.references, response.kind);
    try testing.expectEqual(@as(usize, 1), response.payload.references.len);
    try testing.expectEqualStrings("file:///one.py", response.payload.references[0].uri);
    try testing.expectEqual(@as(u32, 4), response.payload.references[0].range.start.line);
}

test "stale definition response is dropped after document version changes" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.definition_result_json =
        "{\"uri\":\"file:///old.zig\",\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":3}}}";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);

    try client.openDocument("old");
    _ = try client.definition(.{ .line = 0, .character = 0 });
    _ = try client.worker.?.pump();
    try server.serve(); // response is queued before the edit
    try client.changeDocument("new");
    _ = try client.worker.?.pump(); // drains didChange and the old response
    try client.poll();
    try testing.expectEqual(@as(?Response, null), client.nextResponse());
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
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // no /bin/cat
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

// ---------------------------------------------------------------------------
// Incremental textDocument/didChange
// ---------------------------------------------------------------------------

/// Applies `changes` with the plain position.zig mapping (clamping, no
/// fallback rules) — the naive oracle the incremental path must match.
fn naiveApply(gpa: Allocator, initial: []const u8, changes: []const protocol.ContentChange) ![]u8 {
    var text = try gpa.dupe(u8, initial);
    errdefer gpa.free(text);
    for (changes) |change| {
        var index = try position_mod.LineIndex.init(gpa, text);
        defer index.deinit();
        const start = if (change.range) |r| position_mod.positionToByte(text, &index, r.start) else 0;
        const end = if (change.range) |r| position_mod.positionToByte(text, &index, r.end) else text.len;
        const next = try std.mem.concat(gpa, u8, &.{ text[0..start], change.text, text[end..] });
        gpa.free(text);
        text = next;
    }
    return text;
}

test "incremental didChange maps UTF-16 positions exactly: ASCII, 2-byte, astral, boundaries" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.initialize_result_json = "{\"capabilities\":{\"textDocumentSync\":2}}";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);
    try client.initialize();
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();
    try client.openDocument("aé🚀x\n🚀y");

    // Replace the astral codepoint (its own surrogate pair, units 2..4).
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 0, .character = 2 },
        .end = .{ .line = 0, .character = 4 },
    }, .text = "XY" }});
    try testing.expectEqualStrings("aéXYx\n🚀y", client.doc);

    // The 2-byte codepoint spans exactly one UTF-16 unit.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 0, .character = 1 },
        .end = .{ .line = 0, .character = 2 },
    }, .text = "e" }});
    try testing.expectEqualStrings("aeXYx\n🚀y", client.doc);

    // Column 0.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 0, .character = 0 },
    }, .text = "> " }});
    try testing.expectEqualStrings("> aeXYx\n🚀y", client.doc);

    // Line end: character == the line's width maps to the content end.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 0, .character = 7 },
        .end = .{ .line = 0, .character = 7 },
    }, .text = "!" }});
    try testing.expectEqualStrings("> aeXYx!\n🚀y", client.doc);

    // Between the surrogate halves of line 1's 🚀: snaps to the
    // codepoint start, so the insert lands BEFORE it.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 1, .character = 1 },
        .end = .{ .line = 1, .character = 1 },
    }, .text = "Z" }});
    try testing.expectEqualStrings("> aeXYx!\nZ🚀y", client.doc);

    // File end: last line, character == its width.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 1, .character = 4 },
        .end = .{ .line = 1, .character = 4 },
    }, .text = "?" }});
    try testing.expectEqualStrings("> aeXYx!\nZ🚀y?", client.doc);
    try testing.expectEqual(@as(i64, 7), client.doc_version);
}

test "incremental didChange: insert, delete, replace, then two changes in one array" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.initialize_result_json = "{\"capabilities\":{\"textDocumentSync\":2}}";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);
    try client.initialize();
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();
    try client.openDocument("hello world\n");

    // Insert in the middle.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 0, .character = 6 },
        .end = .{ .line = 0, .character = 6 },
    }, .text = "beautiful " }});
    try testing.expectEqualStrings("hello beautiful world\n", client.doc);

    // Delete a range.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 0, .character = 5 },
        .end = .{ .line = 0, .character = 15 },
    }, .text = "" }});
    try testing.expectEqualStrings("hello world\n", client.doc);

    // Replace a range.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 0, .character = 6 },
        .end = .{ .line = 0, .character = 11 },
    }, .text = "there" }});
    try testing.expectEqualStrings("hello there\n", client.doc);

    // Two changes in one notification, the second resolved against the
    // first's result: ">>hello there\n" → ">>hello WORLD\n".
    const two = [_]protocol.ContentChange{
        .{ .range = .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 0, .character = 0 },
        }, .text = ">>" },
        .{ .range = .{
            .start = .{ .line = 0, .character = 8 },
            .end = .{ .line = 0, .character = 13 },
        }, .text = "WORLD" },
    };
    try client.changeDocumentChanges(&two);
    try testing.expectEqualStrings(">>hello WORLD\n", client.doc);

    // The end text matches the naive sequential apply.
    const naive = try naiveApply(testing.allocator, "hello there\n", &two);
    defer testing.allocator.free(naive);
    try testing.expectEqualStrings(naive, client.doc);

    _ = try client.worker.?.pump();
    try server.serve();

    // The wire carried the two ranged entries verbatim, one version bump.
    try testing.expectEqual(@as(usize, 2), server.last_changes.items.len);
    try testing.expectEqual(@as(?i64, 0), server.last_changes.items[0].start_line);
    try testing.expectEqual(@as(?i64, 0), server.last_changes.items[0].start_character);
    try testing.expectEqual(@as(?i64, 8), server.last_changes.items[1].start_character);
    try testing.expectEqual(@as(?i64, 13), server.last_changes.items[1].end_character);
    try testing.expectEqualStrings("WORLD", server.last_changes.items[1].text);
    try testing.expectEqual(@as(?i64, 5), server.last_change_version);
}

test "incremental didChange: a change without a range falls back to one full sync, client keeps working" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.initialize_result_json = "{\"capabilities\":{\"textDocumentSync\":2}}";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);
    try client.initialize();
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();
    try client.openDocument("keep me\n");

    try client.changeDocumentChanges(&.{.{ .text = "replaced entirely\n" }});
    try testing.expectEqualStrings("replaced entirely\n", client.doc);
    _ = try client.worker.?.pump();
    try server.serve();

    // One entry, no range, the whole text.
    try testing.expectEqual(@as(usize, 1), server.last_changes.items.len);
    try testing.expectEqual(@as(?i64, null), server.last_changes.items[0].start_line);
    try testing.expectEqualStrings("replaced entirely\n", server.last_changes.items[0].text);
    try testing.expectEqual(@as(?i64, 2), server.last_change_version);

    // The client keeps working: the next ranged change goes out ranged.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 0, .character = 17 },
        .end = .{ .line = 0, .character = 17 },
    }, .text = "!" }});
    try testing.expectEqualStrings("replaced entirely!\n", client.doc);
    _ = try client.worker.?.pump();
    try server.serve();

    try testing.expectEqual(@as(usize, 1), server.last_changes.items.len);
    try testing.expectEqual(@as(?i64, 0), server.last_changes.items[0].start_line.?);
    try testing.expectEqualStrings("!", server.last_changes.items[0].text);
}

test "incremental didChange: unmappable ranges fall back to one full sync" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.initialize_result_json = "{\"capabilities\":{\"textDocumentSync\":2}}";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);
    try client.initialize();
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();
    try client.openDocument("abc\n");

    // Character past the line's width cannot map: nothing is applied,
    // the wire gets one full-document sync re-stating the mirror.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 0, .character = 99 },
        .end = .{ .line = 0, .character = 99 },
    }, .text = "nope" }});
    try testing.expectEqualStrings("abc\n", client.doc);
    _ = try client.worker.?.pump();
    try server.serve();
    try testing.expectEqual(@as(usize, 1), server.last_changes.items.len);
    try testing.expectEqual(@as(?i64, null), server.last_changes.items[0].start_line);
    try testing.expectEqualStrings("abc\n", server.last_changes.items[0].text);

    // A line past the end fails the same way.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 7, .character = 0 },
        .end = .{ .line = 7, .character = 0 },
    }, .text = "y" }});
    _ = try client.worker.?.pump();
    try server.serve();

    try testing.expectEqualStrings("abc\n", client.doc);
    try testing.expectEqual(@as(?i64, null), server.last_changes.items[0].start_line);

    // A valid change followed by an unmappable one: the valid change is
    // applied, the rest dropped, one full sync re-states the mirror.
    try client.changeDocumentChanges(&.{
        .{ .range = .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 0, .character = 0 },
        }, .text = "X" },
        .{ .range = .{
            .start = .{ .line = 7, .character = 0 },
            .end = .{ .line = 7, .character = 0 },
        }, .text = "y" },
    });
    try testing.expectEqualStrings("Xabc\n", client.doc);
    _ = try client.worker.?.pump();
    try server.serve();

    try testing.expectEqual(@as(?i64, null), server.last_changes.items[0].start_line);
    try testing.expectEqualStrings("Xabc\n", server.last_changes.items[0].text);
}

test "incremental didChange: out-of-order changes apply to the mirror but sync fully" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.initialize_result_json = "{\"capabilities\":{\"textDocumentSync\":2}}";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);
    try client.initialize();
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();
    try client.openDocument("abcdef\n");

    try client.changeDocumentChanges(&.{
        .{ .range = .{
            .start = .{ .line = 0, .character = 3 },
            .end = .{ .line = 0, .character = 3 },
        }, .text = "X" },
        .{ .range = .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 0, .character = 0 },
        }, .text = "Y" },
    });
    // Applied sequentially against the evolving text…
    try testing.expectEqualStrings("YabcXdef\n", client.doc);
    // …but the wire got one range-less full sync instead.
    _ = try client.worker.?.pump();
    try server.serve();

    try testing.expectEqual(@as(usize, 1), server.last_changes.items.len);
    try testing.expectEqual(@as(?i64, null), server.last_changes.items[0].start_line);
    try testing.expectEqualStrings("YabcXdef\n", server.last_changes.items[0].text);
}

test "full-sync server: ranged changes still arrive as one full-document change" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    // Numeric full sync: the server offers textDocumentSync 1 explicitly.
    server.initialize_result_json = "{\"capabilities\":{\"textDocumentSync\":1,\"hoverProvider\":true}}";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);
    try client.initialize();
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();
    try client.openDocument("hello world\n");

    // The caller hands over a ranged change; the wire must not.
    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 0, .character = 6 },
        .end = .{ .line = 0, .character = 11 },
    }, .text = "there" }});
    try testing.expectEqualStrings("hello there\n", client.doc);
    _ = try client.worker.?.pump();
    try server.serve();

    try testing.expectEqual(@as(usize, 1), server.last_changes.items.len);
    try testing.expectEqual(@as(?i64, null), server.last_changes.items[0].start_line);
    try testing.expectEqualStrings("hello there\n", server.last_changes.items[0].text);
}

test "textDocumentSync as an options object also negotiates incremental sync" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.initialize_result_json =
        "{\"capabilities\":{\"textDocumentSync\":{\"change\":2,\"openClose\":true}}}";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);
    try client.initialize();
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();
    try client.openDocument("abc\n");

    try client.changeDocumentChanges(&.{.{ .range = .{
        .start = .{ .line = 0, .character = 3 },
        .end = .{ .line = 0, .character = 3 },
    }, .text = "!" }});
    try testing.expectEqualStrings("abc!\n", client.doc);
    _ = try client.worker.?.pump();
    try server.serve();

    try testing.expectEqual(@as(?i64, 0), server.last_changes.items[0].start_line.?);
    try testing.expectEqualStrings("!", server.last_changes.items[0].text);
}

test "changeDocument sends one minimal ranged change under incremental sync" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.initialize_result_json = "{\"capabilities\":{\"textDocumentSync\":2}}";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);
    try client.initialize();
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();
    try client.openDocument("int main(void) {\n    return 0;\n}\n");

    // The editor hands over the whole new text; only the '0' → '1'
    // difference crosses the wire.
    try client.changeDocument("int main(void) {\n    return 1;\n}\n");
    try testing.expectEqualStrings("int main(void) {\n    return 1;\n}\n", client.doc);
    _ = try client.worker.?.pump();
    try server.serve();

    try testing.expectEqual(@as(usize, 1), server.last_changes.items.len);
    try testing.expectEqual(@as(?i64, 1), server.last_changes.items[0].start_line);
    try testing.expectEqual(@as(?i64, 11), server.last_changes.items[0].start_character);
    try testing.expectEqual(@as(?i64, 12), server.last_changes.items[0].end_character);
    try testing.expectEqualStrings("1", server.last_changes.items[0].text);
}

test "changeDocument diff snaps to codepoint boundaries in multi-byte text" {
    var mem = MemoryTransport.init(testing.allocator);
    defer mem.deinit();
    var server = FakeServer.init(testing.allocator, &mem);
    defer server.deinit();
    server.initialize_result_json = "{\"capabilities\":{\"textDocumentSync\":2}}";
    var client = try Client.init(testing.allocator, "file:///test.zig", "zig");
    defer client.deinit();
    try client.attachWorker(mem.transport(), .{}, false);
    try client.initialize();
    _ = try client.worker.?.pump();
    try server.serve();
    _ = try client.worker.?.pump();
    try client.poll();
    try client.openDocument("aé🚀b\n");

    // 🚀 and 🌟 share the F0 9F prefix: a naive byte diff would split
    // inside the sequence and its position would snap into the wrong
    // region. The range must cover the whole codepoint (units 2..4).
    try client.changeDocument("aé🌟b\n");
    try testing.expectEqualStrings("aé🌟b\n", client.doc);
    _ = try client.worker.?.pump();
    try server.serve();

    try testing.expectEqual(@as(?i64, 2), server.last_changes.items[0].start_character.?);
    try testing.expectEqual(@as(?i64, 4), server.last_changes.items[0].end_character.?);
    try testing.expectEqualStrings("🌟", server.last_changes.items[0].text);
}
