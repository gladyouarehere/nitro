//! session — the sidecar runner: JSON-lines dispatch over stdio, worker-threaded
//! provider streaming (Core Decision #9, Phase 4).
//!
//! Ownership split mirrors `src/lsp/client.zig` (worker threads for blocking
//! IO, bounded handoff, staleness by comparison — risk #6):
//!
//! - The `Session` lives on the reader thread. It parses client lines
//!   (`ai.protocol` + `ai.jsonlines`), enforces the handshake and the
//!   request-id discipline, and hands accepted `generate` requests to worker
//!   threads. All output goes through a mutex-serialized `Out` (one JSON line
//!   per message, flushed per message — chunk latency is the product).
//! - Each accepted `generate` gets one worker thread doing the provider round
//!   trip with `std.http.Client`: incremental body reads → `sse.Parser` →
//!   `provider.StreamDecoder` → `chunk` lines. The body is never buffered.
//! - Exactly one terminal message (`done` or `error`) per accepted id, ever:
//!   each worker emits exactly one through a single exit path, and per-id
//!   errors emitted by the reader thread are keyed to ids that never held a
//!   slot. Unknown, duplicated, or stale ids are dropped — never fatal.
//! - Cancellation (editor cancel → sidecar abort): the cancel path sets the
//!   slot's cancel flag and shuts down the provider socket, which wakes a
//!   worker read parked in the kernel; the worker then emits that id's single
//!   terminal message and the process stays healthy for later requests.
//!
//! Secrets: provider-supplied error text and status reasons pass through
//! `keys.redact` before emission; fixed-string messages carry no provider
//! text; keys never enter any message, log, or stderr line.
//!
//! Tests at the bottom drive the whole session against an in-process
//! `std.http.Server` on 127.0.0.1:0 — offline, no TLS, no real credentials.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ai = @import("ai");
const protocol = ai.protocol;
const jsonlines = ai.jsonlines;
const sse = @import("sse.zig");
const keys_mod = @import("keys.zig");
const provider_mod = @import("provider.zig");

/// Bounded request-slot table; announced as `max_concurrent_requests`.
pub const max_concurrent_requests: usize = 8;

/// Upper bound on a whole (non-streamed) provider response body.
const max_response_bytes: usize = 16 * 1024 * 1024;

/// Upper bound on the provider's error explanation echoed in a failure.
const max_error_detail_bytes: usize = 2048;

/// Upper bound for tests waiting on asynchronous worker output.
const Fd = if (@import("builtin").os.tag == .windows) ?std.posix.fd_t else std.posix.fd_t;
const no_fd: Fd = if (@import("builtin").os.tag == .windows) null else 0;

extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;

const poll_deadline_ms: i64 = 10_000;

// Windows bindings std 0.16 does not export (kernel32.zig / ws2_32.zig are
// minimal). WAIT_OBJECT_0 == 0; WriteFile/shutdown return nonzero (BOOL) on
// success / zero on failure respectively.
extern "kernel32" fn WriteFile(
    handle: std.os.windows.HANDLE,
    buffer: [*]const u8,
    bytes_to_write: std.os.windows.DWORD,
    bytes_written: ?*std.os.windows.DWORD,
    overlapped: ?*anyopaque,
) callconv(.winapi) std.os.windows.BOOL;

extern "kernel32" fn WaitForSingleObject(
    handle: std.os.windows.HANDLE,
    milliseconds: std.os.windows.DWORD,
) callconv(.winapi) std.os.windows.DWORD;

extern "ws2_32" fn shutdown(socket: usize, how: c_int) callconv(.winapi) c_int;

// ---------------------------------------------------------------------------
// Output sink
// ---------------------------------------------------------------------------

/// Mutex-serialized protocol writer: stdout in production, an in-memory
/// capture in tests. One JSON line per message, flushed per message so chunk
/// latency is not buffered away.
pub const Out = struct {
    gpa: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    /// Set when a stdout write failed (the editor is gone). All later sends
    /// become no-ops; the reader thread stops and drains.
    broken: bool = false,
    /// Test seam: when set, encoded lines are captured instead of written.
    capture: ?*Capture = null,

    pub const Capture = struct {
        gpa: Allocator,
        entries: std.ArrayList(Entry) = .empty,

        pub const Entry = struct {
            line: []u8,
            /// Monotonic-ish wall clock (ms), for latency assertions.
            at_ms: i64,
        };

        pub fn deinit(self: *Capture) void {
            for (self.entries.items) |entry| self.gpa.free(entry.line);
            self.entries.deinit(self.gpa);
            self.* = undefined;
        }
    };

    pub fn send(self: *Out, msg: protocol.ServerMessage) void {
        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        protocol.writeServerMessage(&aw.writer, msg) catch |err| switch (err) {
            // The allocating writer's only failure mode is allocation, and
            // `writeServerMessage` only fails on WriteFailed.
            error.WriteFailed => return,
        };
        aw.writer.writeByte('\n') catch unreachable;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.broken) return;
        const bytes = aw.written();
        if (self.capture) |cap| {
            const line = self.gpa.dupe(u8, bytes) catch {
                self.broken = true;
                return;
            };
            cap.entries.append(self.gpa, .{ .line = line, .at_ms = nowMs() }) catch {
                self.gpa.free(line);
                self.broken = true;
            };
            return;
        }
        self.broken = !writeAllFd(stdoutFd(), bytes);
    }
};

fn msg_id_matches(msg: protocol.ServerMessage, id: i64) bool {
    return switch (msg) {
        .ready => false,
        .chunk => |c| c.id == id,
        .done => |d| d.id == id,
        .failure => |f| f.id != null and f.id.? == id,
    };
}

/// Full write to a raw fd (raw syscall, matching src/lsp/client.zig's
/// transport conventions — Zig 0.16 removed std.posix.write).
/// Returns false when the peer is gone.
fn stdoutFd() Fd {
    if (@import("builtin").os.tag == .windows)
        return std.os.windows.peb().ProcessParameters.hStdOutput;
    return std.posix.STDOUT_FILENO;
}

/// Full write to a raw descriptor: POSIX uses the raw write(2) syscall
/// (matching src/lsp/client.zig's transport conventions — Zig 0.16 removed
/// std.posix.write); Windows uses WriteFile on the blocking pipe handle.
/// Returns false when the peer is gone.
fn writeAllFd(fd: Fd, bytes: []const u8) bool {
    if (@import("builtin").os.tag == .windows) {
        var sent: usize = 0;
        while (sent < bytes.len) {
            var written: std.os.windows.DWORD = 0;
            if (!WriteFile(fd.?, bytes.ptr + sent, @intCast(bytes.len - sent), &written, null).toBool())
                return false;
            if (written == 0) return false;
            sent += written;
        }
        return true;
    }
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = std.os.linux.write(fd, bytes.ptr + sent, bytes.len - sent);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => sent += @intCast(rc),
            .INTR => continue,
            .AGAIN => {
                var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                _ = std.posix.poll(&fds, -1) catch return false;
                continue;
            },
            else => return false,
        }
    }
    return true;
}

/// Wall-clock milliseconds (Linux vDSO realtime; Windows QPC monotonic —
/// monotonic is sufficient for the chunk pacing and capture timestamps this
/// feeds).
fn nowMs() i64 {
    if (@import("builtin").os.tag == .windows) {
        var frequency: std.os.windows.LARGE_INTEGER = undefined;
        var counter: std.os.windows.LARGE_INTEGER = undefined;
        _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&frequency).toBool();
        _ = std.os.windows.ntdll.RtlQueryPerformanceCounter(&counter).toBool();
        if (frequency <= 0) return 0;
        const c = @as(u64, @intCast(counter));
        const f = @as(u64, @intCast(frequency));
        return @intCast((c / f) * std.time.ns_per_s / std.time.ns_per_ms + (c % f) * std.time.ns_per_s / f / std.time.ns_per_ms);
    }
    var ts: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s +
        @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

fn sleepMs(ms: u64) void {
    if (@import("builtin").os.tag == .windows) {
        Sleep(@intCast(ms));
        return;
    }
    var req: std.os.linux.timespec = .{
        .sec = @intCast(ms / std.time.ms_per_s),
        .nsec = @intCast(@rem(ms, std.time.ms_per_s) * std.time.ns_per_ms),
    };
    var rem: std.os.linux.timespec = undefined;
    _ = std.os.linux.nanosleep(&req, &rem);
}
const Slot = struct {
    state: enum { free, running } = .free,
    id: i64 = 0,
    /// Set once by the cancel path; read by the worker without the lock.
    cancel: std.atomic.Value(bool) = .init(false),
    /// The provider socket fd while the request is in flight; guarded by
    /// Session.mutex. 0 = not yet registered / already torn down.
    fd: Fd = no_fd,
};

const WorkerArgs = struct {
    session: *Session,
    slot: *Slot,
    request: protocol.Generate,
};

pub const Session = struct {
    gpa: Allocator,
    io: std.Io,
    keys: *const keys_mod.Keys,
    out: *Out,
    /// Shared, thread-safe HTTP client; one connection pool for all workers.
    client: std.http.Client,
    /// Guards `slots`. Never held across IO.
    mutex: std.Io.Mutex = .init,
    slots: [max_concurrent_requests]Slot = @splat(.{}),
    /// Ids that received (or were refused) a terminal message. Reader-thread
    /// only. One small entry per request; the editor's protocol contract
    /// (strictly increasing ids) keeps this tiny in practice.
    seen: std.AutoHashMapUnmanaged(i64, void) = .empty,
    max_id: i64 = 0,
    handshook: bool = false,
    /// Thread-safe count of live workers.
    in_flight: std.atomic.Value(usize) = .init(0),
    /// Test seam: framing limit for client lines.
    max_line_bytes: usize = jsonlines.default_max_line_bytes,

    pub fn init(gpa: Allocator, io: std.Io, keys: *const keys_mod.Keys, out: *Out) Session {
        return .{
            .gpa = gpa,
            .io = io,
            .keys = keys,
            .out = out,
            .client = .{ .allocator = gpa, .io = io },
        };
    }

    pub fn deinit(self: *Session) void {
        self.client.deinit();
        self.seen.deinit(self.gpa);
        self.* = undefined;
    }

    pub const RunError = error{ OutOfMemory, VersionMismatch };

    /// Pumps `in` until EOF (or the output sink dies), then waits for all
    /// in-flight workers to finish emitting their single terminal messages.
    pub fn run(self: *Session, in: *std.Io.Reader) RunError!void {
        defer self.awaitWorkers();
        var line_reader = jsonlines.Reader.init(self.gpa);
        defer line_reader.deinit();
        line_reader.max_line_bytes = self.max_line_bytes;

        while (!self.out.broken) {
            // Take whatever arrived; never wait for a full buffer, so a
            // complete line is dispatched the moment it completes.
            const data = in.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream, error.ReadFailed => break,
            };
            if (data.len == 0) break;
            line_reader.feed(data) catch return error.OutOfMemory;
            in.toss(data.len);

            while (line_reader.nextLine()) |maybe| {
                const line = maybe orelse break;
                self.handleLine(line) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // Explicit terminal for the session: the peer speaks
                    // another schema version. Clean exit, never a misparse.
                    error.VersionMismatch => return error.VersionMismatch,
                };
                if (self.out.broken) break;
            } else |err| switch (err) {
                error.LineTooLong => self.emitFailure(null, .message_too_large, "line exceeded the framing limit and was discarded"),
            }
        }
    }

    const HandleError = error{ OutOfMemory, VersionMismatch };

    fn handleLine(self: *Session, line: []const u8) HandleError!void {
        var msg = protocol.parseClientMessage(self.gpa, line) catch |err| switch (err) {
            error.MalformedJson => {
                self.emitFailure(null, .malformed_message, "line was not a parsable JSON object");
                return;
            },
            error.VersionMismatch => return error.VersionMismatch,
            error.UnknownType => {
                self.emitFailure(null, .unknown_message, "message type is not part of this schema version");
                return;
            },
            error.InvalidField => {
                self.emitFailure(null, .invalid_request, "required field missing or of the wrong type");
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer msg.deinit(self.gpa);

        switch (msg) {
            .hello => {
                if (self.handshook) {
                    self.emitFailure(null, .invalid_request, "hello already completed");
                    return;
                }
                // `hello` carries protocol_version, validated by the parser
                // (a mismatch is `error.VersionMismatch` above).
                self.handshook = true;
                self.emitReady();
            },
            .cancel => |c| {
                if (!self.handshook) {
                    // The id belongs to no accepted request.
                    self.emitFailure(null, .handshake_required, "cancel before hello");
                    return;
                }
                self.cancelRequest(c.id);
            },
            .generate => |g| {
                // Transfer the owned payload out of the union: the deferred
                // `msg.deinit` then sees a non-owning variant. The generate's
                // heap allocations move to the worker (or are freed here).
                var request = g;
                msg = .{ .cancel = .{ .id = 0 } };
                try self.handleGenerate(&request);
            },
        }
    }

    fn emitReady(self: *Session) void {
        var auth_buf: [5]protocol.Provider = undefined;
        const authed = self.keys.authenticated(&auth_buf);
        const all: []const protocol.Provider = &.{ .openai, .anthropic, .openrouter, .chatgpt, .llama_cpp };
        // Model names stay sidecar-owned (installed CLI configuration decides
        // them); the editor's inline row renders exactly this list.
        var models_buf: [5 * keys_mod.Keys.model_choices_capacity]protocol.ModelChoice = undefined;
        var models_len: usize = 0;
        var choice_buf: [keys_mod.Keys.model_choices_capacity][]const u8 = undefined;
        for (authed) |provider| {
            for (self.keys.modelChoices(provider, &choice_buf)) |model| {
                models_buf[models_len] = .{ .provider = provider, .model = @constCast(model) };
                models_len += 1;
            }
        }
        self.out.send(.{ .ready = .{
            .protocol_version = protocol.schema_version,
            .providers = all,
            .capabilities = .{
                .max_concurrent_requests = @intCast(max_concurrent_requests),
                .authenticated = authed,
            },
            .models = models_buf[0..models_len],
        } });
    }

    fn handleGenerate(self: *Session, request: *protocol.Generate) HandleError!void {
        const id = request.id;
        if (!self.handshook) {
            defer request.deinit(self.gpa);
            try self.emitIdFailure(id, .handshake_required, "generate before hello");
            return;
        }

        // The editor may leave the model empty and let the sidecar choose the
        // provider's default. That keeps model names in one place — the
        // sidecar already knows the installed CLI's configuration.
        if (request.model.len == 0) {
            const resolved = self.keys.defaultModel(request.provider) orelse {
                defer request.deinit(self.gpa);
                try self.emitIdFailure(id, .invalid_request, "no model selected for this provider (pass --ai-model)");
                return;
            };
            const copy = try self.gpa.dupe(u8, resolved);
            self.gpa.free(request.model);
            request.model = copy;
        }

        self.mutex.lockUncancelable(self.io);
        if (self.seen.contains(id)) {
            // Duplicate of an id that already received (or holds) a terminal:
            // drop silently — a second terminal would break exactly-once.
            self.mutex.unlock(self.io);
            request.deinit(self.gpa);
            return;
        }
        if (id <= self.max_id) {
            self.mutex.unlock(self.io);
            request.deinit(self.gpa);
            try self.emitIdFailure(id, .stale_id, "request id was not strictly greater than every id seen before");
            return;
        }
        var slot_index: ?usize = null;
        for (&self.slots, 0..) |*slot, i| {
            if (slot.state == .free) {
                slot_index = i;
                break;
            }
        }
        if (slot_index == null) {
            self.mutex.unlock(self.io);
            request.deinit(self.gpa);
            try self.emitIdFailure(id, .too_many_requests, "all request slots are busy");
            return;
        }
        self.seen.put(self.gpa, id, {}) catch {
            self.mutex.unlock(self.io);
            return error.OutOfMemory;
        };
        self.max_id = id;
        const slot = &self.slots[slot_index.?];
        slot.* = .{ .state = .running, .id = id };
        self.mutex.unlock(self.io);

        const args = self.gpa.create(WorkerArgs) catch |err| {
            self.mutex.lockUncancelable(self.io);
            slot.state = .free;
            self.mutex.unlock(self.io);
            request.deinit(self.gpa);
            return err;
        };
        args.* = .{ .session = self, .slot = slot, .request = request.* };
        _ = self.in_flight.fetchAdd(1, .monotonic);
        const thread = std.Thread.spawn(.{}, workerMain, .{args}) catch {
            _ = self.in_flight.fetchSub(1, .monotonic);
            self.gpa.destroy(args);
            self.mutex.lockUncancelable(self.io);
            slot.state = .free;
            self.mutex.unlock(self.io);
            try self.emitIdFailure(id, .internal, "failed to spawn request worker");
            return;
        };
        thread.detach();
    }

    /// Aborts the in-flight request for `id`, if any: sets the cancel flag
    /// and shuts the provider socket down so a read parked in the kernel
    /// returns immediately. Unknown, stale, or already-finished ids are
    /// dropped without side effects.
    fn cancelRequest(self: *Session, id: i64) void {
        var fd: Fd = no_fd;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (&self.slots) |*slot| {
                if (slot.state != .running or slot.id != id) continue;
                slot.cancel.store(true, .seq_cst);
                fd = slot.fd;
                slot.fd = no_fd;
                break;
            }
        }
        if (fd != no_fd) {
            if (@import("builtin").os.tag == .windows) {
                // SD_BOTH: the parked provider read returns immediately.
                _ = shutdown(@intFromPtr(fd.?), 2); // SD_BOTH
            } else {
                _ = std.os.linux.shutdown(fd, std.os.linux.SHUT.RDWR);
            }
        }
    }

    /// Waits for every in-flight worker to emit its single terminal message.
    /// Runs when the input stream ends: stdin EOF means the client stopped
    /// sending, but a request that was already accepted must still complete
    /// (its terminal is the exactly-once contract). A genuinely dead editor
    /// shows up as a broken stdout instead, which makes `out.broken` end the
    /// stream loop early and the workers return through the cancel path.
    /// Only an explicit `cancel` message aborts an otherwise healthy request.
    fn awaitWorkers(self: *Session) void {
        while (self.in_flight.load(.acquire) != 0) sleepMs(1);
    }

    /// Session-level or per-id failure. Provider-supplied text passes the
    /// redactor so a resolved credential can never appear in an emitted
    /// message.
    fn emitFailure(self: *Session, id: ?i64, code: protocol.ErrorCode, message: []const u8) void {
        const clean = self.keys.redact(self.gpa, message) catch {
            self.out.send(.{ .failure = .{
                .id = id,
                .code = code,
                .message = @constCast(@tagName(code)),
            } });
            return;
        };
        defer self.gpa.free(clean);
        self.out.send(.{ .failure = .{ .id = id, .code = code, .message = @constCast(clean) } });
    }

    /// Per-id failure, marking the id seen so a resend can never produce a
    /// second terminal for it.
    fn emitIdFailure(self: *Session, id: i64, code: protocol.ErrorCode, message: []const u8) HandleError!void {
        self.mutex.lockUncancelable(self.io);
        self.seen.put(self.gpa, id, {}) catch {
            self.mutex.unlock(self.io);
            return error.OutOfMemory;
        };
        self.mutex.unlock(self.io);
        if (id > self.max_id) self.max_id = id;
        self.emitFailure(id, code, message);
    }

    // -----------------------------------------------------------------
    // Worker thread
    // -----------------------------------------------------------------

    fn workerMain(args: *WorkerArgs) void {
        const session = args.session;
        const slot = args.slot;
        const id = args.request.id;
        var request = args.request;
        session.gpa.destroy(args);
        defer {
            request.deinit(session.gpa);
            session.mutex.lockUncancelable(session.io);
            slot.state = .free;
            session.mutex.unlock(session.io);
            _ = session.in_flight.fetchSub(1, .release);
        }
        workerRun(session, slot, id, &request);
    }

    const Outcome = union(enum) {
        done: struct { finish_reason: protocol.FinishReason, usage: ?protocol.Usage },
        cancelled: struct { usage: ?protocol.Usage },
        fail: struct { code: protocol.ErrorCode, message: []u8 },
    };

    fn failOwned(gpa: Allocator, code: protocol.ErrorCode, message: []const u8) Outcome {
        const copy = gpa.dupe(u8, message) catch
            return .{ .fail = .{ .code = code, .message = @constCast(@tagName(code)) } };
        return .{ .fail = .{ .code = code, .message = copy } };
    }

    /// Single-exit wrapper: exactly one terminal message per request.
    fn workerRun(session: *Session, slot: *Slot, id: i64, request: *const protocol.Generate) void {
        const outcome = streamProvider(session, slot, id, request);
        if (session.out.broken) return; // peer gone; nothing more to say
        switch (outcome) {
            .done => |d| session.out.send(.{ .done = .{
                .id = id,
                .finish_reason = d.finish_reason,
                .usage = d.usage,
            } }),
            .cancelled => |c| session.out.send(.{ .done = .{
                .id = id,
                .finish_reason = .cancelled,
                .usage = c.usage,
            } }),
            .fail => |f| {
                session.emitFailure(id, f.code, f.message);
                session.gpa.free(f.message);
            },
        }
    }

    /// The provider round trip: connect, stream, decode — never buffering
    /// the body. Returns the outcome the caller turns into one terminal.
    fn streamProvider(
        session: *Session,
        slot: *Slot,
        id: i64,
        request: *const protocol.Generate,
    ) Outcome {
        const gpa = session.gpa;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const credential = session.keys.forProvider(request.provider);
        if (credential == null and keys_mod.Keys.required(request.provider)) {
            return failOwned(gpa, .missing_api_key, "no credential resolved for this provider (sign in with `nitro login openrouter|chatgpt|claude`, set an API key, or sign in to Codex CLI / Claude Code)");
        }

        const url = provider_mod.buildUrl(gpa, request.provider, request.base_url) catch |err| switch (err) {
            error.InvalidBaseUrl => return failOwned(gpa, .invalid_base_url, "base_url was not a usable absolute http(s) URL"),
            error.OutOfMemory => return failOwned(gpa, .internal, "allocation failed"),
        };
        defer gpa.free(url);
        const uri = std.Uri.parse(url) catch
            return failOwned(gpa, .internal, "internal URL construction failure");

        const oauth = session.keys.isOauth(request.provider);
        const body = provider_mod.buildBody(gpa, request, oauth) catch
            return failOwned(gpa, .internal, "allocation failed");
        defer gpa.free(body);

        var headers: provider_mod.Headers = .{};
        defer headers.deinit();
        headers.build(
            request.provider,
            credential,
            oauth,
            session.keys.accountId(request.provider),
            request.model,
            session.keys.clientVersion(request.provider),
        ) catch return failOwned(gpa, .internal, "credential exceeded header size");

        var typed_headers: std.http.Client.Request.Headers = .{
            // A streamed token should arrive as it is produced. Compression
            // adds a flate buffer between the provider's flush and our
            // decoder; identity keeps the delta path direct.
            .accept_encoding = .{ .override = "identity" },
        };
        if (headers.user_agent) |agent| typed_headers.user_agent = .{ .override = agent };
        var req = session.client.request(.POST, uri, .{
            .redirect_behavior = .not_allowed,
            .headers = typed_headers,
            .extra_headers = headers.slice(),
        }) catch return failOwned(gpa, .connect_failed, "provider connection failed");
        defer req.deinit();

        // Abnormal exits before the response head was received leave the
        // request reader in `.ready`, so `req.deinit` would pool the (possibly
        // dead) connection for reuse. Mark it closing: it must be destroyed.
        const abandon = struct {
            fn mark(r: *std.http.Client.Request) void {
                if (r.connection) |conn| conn.closing = true;
            }
        }.mark;

        // Publish the socket fd so a cancel can wake a kernel-parked read.
        {
            const fd = req.connection.?.stream_reader.stream.socket.handle;
            session.mutex.lockUncancelable(session.io);
            defer session.mutex.unlock(session.io);
            if (slot.cancel.load(.seq_cst)) {
                abandon(&req);
                return .{ .cancelled = .{ .usage = null } };
            }
            slot.fd = fd;
        }

        req.sendBodyComplete(body) catch {
            abandon(&req);
            return failOwned(gpa, .connect_failed, "provider request write failed");
        };
        var redirect_buf: [1024]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch |err| {
            abandon(&req);
            if (slot.cancel.load(.seq_cst)) return .{ .cancelled = .{ .usage = null } };
            return failOwned(gpa, .connect_failed, @errorName(err));
        };
        var transfer_buf: [16384]u8 = undefined;
        // `identity` is requested, but a server is allowed to compress
        // anyway: decompress whatever Content-Encoding it chose instead of
        // feeding flate/zstd bytes to the SSE parser.
        const decompress_len: usize = switch (response.head.content_encoding) {
            .identity => 0,
            .zstd => std.compress.zstd.default_window_len,
            else => std.compress.flate.max_window_len,
        };
        const decompress_buf = gpa.alloc(u8, decompress_len) catch
            return failOwned(gpa, .internal, "allocation failed");
        defer gpa.free(decompress_buf);
        var decompress: std.http.Decompress = undefined;
        const body_reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        if (@backingInt(response.head.status) / 100 != 2) {
            const status = response.head.status;
            // A status alone is useless for "why did the model not run".
            // Include the provider's own explanation, bounded and redacted:
            // it is the only place that names a rejected parameter, model
            // version, or missing scope.
            const detail = body_reader.allocRemaining(gpa, .limited(max_error_detail_bytes)) catch null;
            defer if (detail) |bytes| gpa.free(bytes);
            const cleaned: ?[]u8 = if (detail) |bytes|
                session.keys.redact(gpa, std.mem.trim(u8, bytes, " \t\r\n")) catch null
            else
                null;
            defer if (cleaned) |text| gpa.free(text);
            const msg = if (cleaned) |text|
                if (text.len != 0)
                    std.fmt.allocPrint(gpa, "provider answered HTTP {d} {s}: {s}", .{
                        @backingInt(status),
                        status.phrase() orelse "",
                        text,
                    }) catch return failOwned(gpa, .internal, "allocation failed")
                else
                    std.fmt.allocPrint(gpa, "provider answered HTTP {d} {s}", .{
                        @backingInt(status),
                        status.phrase() orelse "",
                    }) catch return failOwned(gpa, .internal, "allocation failed")
            else
                std.fmt.allocPrint(gpa, "provider answered HTTP {d} {s}", .{
                    @backingInt(status),
                    status.phrase() orelse "",
                }) catch return failOwned(gpa, .internal, "allocation failed");
            return .{ .fail = .{ .code = .http_status, .message = msg } };
        }

        if (!request.stream) {
            const bytes = body_reader.allocRemaining(gpa, .limited(max_response_bytes)) catch |err| switch (err) {
                error.StreamTooLong => return failOwned(gpa, .internal, "provider response exceeded the 16 MiB bound"),
                error.ReadFailed => {
                    if (slot.cancel.load(.seq_cst)) return .{ .cancelled = .{ .usage = null } };
                    return failOwned(gpa, .connect_failed, "provider stream read failed");
                },
                error.OutOfMemory => return failOwned(gpa, .internal, "allocation failed"),
            };
            defer gpa.free(bytes);
            if (slot.cancel.load(.seq_cst)) return .{ .cancelled = .{ .usage = null } };
            const completion = provider_mod.parseCompletion(arena, request.provider, bytes) catch
                return failOwned(gpa, .stream_malformed, "provider response was not a parsable completion");
            session.out.send(.{ .chunk = .{
                .id = id,
                .seq = 0,
                .text = @constCast(completion.text),
            } });
            if (session.out.broken) return .{ .cancelled = .{ .usage = null } };
            return .{ .done = .{
                .finish_reason = completion.finish_reason,
                .usage = completion.usage,
            } };
        }

        var parser = sse.Parser.init(gpa);
        defer parser.deinit();
        var decoder = provider_mod.StreamDecoder.init(request.provider);
        var seq: u32 = 0;
        var saw_end = false;

        stream: while (true) {
            if (slot.cancel.load(.seq_cst)) return .{ .cancelled = .{ .usage = decoder.reportedUsage() } };
            if (session.out.broken) return .{ .cancelled = .{ .usage = decoder.reportedUsage() } };
            // Blocks until at least one byte is available (or EOF); returns
            // everything currently buffered, so each SSE frame is processed
            // the moment it completes. Never buffers the whole stream.
            const piece = body_reader.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => {
                    if (slot.cancel.load(.seq_cst)) return .{ .cancelled = .{ .usage = decoder.reportedUsage() } };
                    return failOwned(gpa, .connect_failed, "provider stream read failed");
                },
            };
            if (piece.len == 0) break;
            parser.feed(piece) catch return failOwned(gpa, .internal, "allocation failed");
            body_reader.toss(piece.len);

            while (parser.next()) |maybe_event| {
                const event = maybe_event orelse break;
                const frame = decoder.frame(arena, event.name, event.data) catch
                    return failOwned(gpa, .internal, "allocation failed");
                switch (frame) {
                    .none => {},
                    .text => |t| {
                        session.out.send(.{ .chunk = .{
                            .id = id,
                            .seq = seq,
                            .text = @constCast(t),
                        } });
                        seq += 1;
                    },
                    .end => {
                        saw_end = true;
                        break :stream;
                    },
                    .provider_error => |m| {
                        const redacted = session.keys.redact(gpa, m) catch
                            return failOwned(gpa, .internal, "allocation failed");
                        return .{ .fail = .{ .code = .provider_error, .message = redacted } };
                    },
                }
                // Frame scratch only: every chunk was emitted above.
                _ = arena_state.reset(.retain_capacity);
            } else |err| switch (err) {
                error.LineTooLong, error.EventTooLarge => return failOwned(gpa, .stream_malformed, "provider SSE stream violated the size bounds"),
                error.OutOfMemory => return failOwned(gpa, .internal, "allocation failed"),
            }
        }

        if (!saw_end) {
            if (slot.cancel.load(.seq_cst)) return .{ .cancelled = .{ .usage = decoder.reportedUsage() } };
            // Provider closed after signaling completion in its own frames.
            if (decoder.finish_reason) |reason| return .{ .done = .{
                .finish_reason = reason,
                .usage = decoder.reportedUsage(),
            } };
            return failOwned(gpa, .stream_malformed, "provider stream ended before completion");
        }
        return .{ .done = .{
            .finish_reason = decoder.finish_reason orelse .stop,
            .usage = decoder.reportedUsage(),
        } };
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A scripted in-process provider: std.http.Server over a real loopback TCP
/// socket. The response script is chosen by a marker in the request body's
/// model string. Per-connection threads; all state is per-connection.
const FakeServer = struct {
    gpa: Allocator,
    io: std.Io,
    listener: std.Io.net.Server,
    accept_thread: std.Thread,
    stopping: std.atomic.Value(bool) = .init(false),
    const openai_stream =
        "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\", world\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2}}\n\n" ++
        "data: [DONE]\n\n";

    const anthropic_stream =
        "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":7}}}\n\n" ++
        "event: ping\ndata: {\"type\":\"ping\"}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Bon\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"jour\"}}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";

    const junk_stream =
        ": heartbeat\n\n" ++
        "data: not json at all\n\n" ++
        "data: [1,2,3]\n\n" ++
        "retry: 100\n" ++
        "id: 1\n" ++
        "\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"A\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"B\"}}]}\n\n" ++
        "data: [DONE]\n\n";

    fn start(gpa: Allocator, io: std.Io) !*FakeServer {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        const self = try gpa.create(FakeServer);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .listener = try addr.listen(io, .{ .reuse_address = true }),
            .accept_thread = undefined,
        };
        // On spawn failure the listener is closed explicitly; `stop` is the
        // normal-path owner of the teardown.
        self.accept_thread = std.Thread.spawn(.{}, acceptLoop, .{self}) catch |err| {
            self.listener.deinit(io);
            return err; // errdefer frees self
        };
        return self;
    }

    /// Signals the accept loop, joins it, and frees. The accept loop polls
    /// the listener fd with a timeout (a thread parked in blocking accept()
    /// is not reliably woken by close()), so shutdown latency is bounded.
    /// Windows exception: std.Io sockets are raw AFD handles on which
    /// WaitForSingleObject, WSAPoll and select all fail (the NT-native socket
    /// layer bypasses winsock), so the accept is blocking and `stop` wakes it
    /// with one loopback connect before joining.
    fn stop(self: *FakeServer) void {
        self.stopping.store(true, .seq_cst);
        if (@import("builtin").os.tag == .windows) {
            var wake_addr = self.listener.socket.address;
            if (std.Io.net.IpAddress.connect(&wake_addr, self.io, .{ .mode = .stream })) |wake| {
                wake.close(self.io);
            } else |_| {}
        }
        self.accept_thread.join();
        self.listener.deinit(self.io);
        self.gpa.destroy(self);
    }

    fn port(self: *FakeServer) u16 {
        return self.listener.socket.address.getPort();
    }

    fn acceptLoop(self: *FakeServer) void {
        if (@import("builtin").os.tag == .windows) {
            // AFD handles: no waitable/readiness API; a blocking accept is
            // the only mechanism, woken by the loopback connect in `stop`.
            while (!self.stopping.load(.seq_cst)) {
                const stream = self.listener.accept(self.io) catch {
                    if (self.stopping.load(.seq_cst)) return;
                    continue;
                };
                self.serve(stream);
            }
            return;
        }
        const fd = self.listener.socket.handle;
        while (!self.stopping.load(.seq_cst)) {
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, 20) catch return;
            if (ready == 0) continue;
            const stream = self.listener.accept(self.io) catch {
                if (self.stopping.load(.seq_cst)) return;
                continue;
            };
            self.serve(stream);
        }
    }

    fn serve(self: *FakeServer, stream: std.Io.net.Stream) void {
        const t = std.Thread.spawn(.{}, serveConnection, .{ self.gpa, self.io, stream }) catch {
            var copy = stream;
            copy.close(self.io);
            return;
        };
        t.detach();
    }

    fn serveConnection(gpa: Allocator, io: std.Io, stream: std.Io.net.Stream) void {
        defer {
            var copy = stream;
            copy.close(io);
        }
        var recv_buf: [16384]u8 = undefined;
        var send_buf: [16384]u8 = undefined;
        var conn_reader = stream.reader(io, &recv_buf);
        var conn_writer = stream.writer(io, &send_buf);
        var server: std.http.Server = .init(&conn_reader.interface, &conn_writer.interface);
        while (true) {
            var request = server.receiveHead() catch return;
            serveRequest(gpa, &request, &conn_reader) catch return;
        }
    }

    /// Blocks until the client disconnects, so a "never ends" script does
    /// not spin and exits cleanly when the sidecar shuts the socket down.
    fn parkUntilClosed(conn_reader: *std.Io.net.Stream.Reader) void {
        var sink: [256]u8 = undefined;
        while (true) {
            const n = conn_reader.interface.readSliceShort(&sink) catch return;
            if (n == 0) return;
        }
    }

    fn serveRequest(gpa: Allocator, request: *std.http.Server.Request, conn_reader: *std.Io.net.Stream.Reader) !void {
        var body_buf: [16384]u8 = undefined;
        const body_reader = request.readerExpectNone(&body_buf);
        const body = body_reader.allocRemaining(gpa, .limited(1 << 20)) catch return;
        defer gpa.free(body);

        const never = std.mem.indexOf(u8, body, "never-ending") != null;
        const http_500 = std.mem.indexOf(u8, body, "http-500") != null;
        const nonstream = std.mem.indexOf(u8, body, "\"stream\":false") != null;
        const script: []const u8 = if (std.mem.indexOf(u8, body, "anthropic-marker") != null)
            anthropic_stream
        else if (std.mem.indexOf(u8, body, "junk-stream") != null)
            junk_stream
        else
            openai_stream;

        if (never) {
            var out_buf: [4096]u8 = undefined;
            var bw = try request.respondStreaming(&out_buf, .{});
            try bw.writer.writeAll("data: {\"choices\":[{\"delta\":{\"content\":\"first\"}}]}\n\n");
            // The writer flush drives the chunked drain (frames the chunk);
            // `BodyWriter.flush` then pushes the protocol output to the socket.
            try bw.writer.flush();
            try bw.flush();
            parkUntilClosed(conn_reader);
            bw.end() catch {};
            return;
        }
        if (http_500) {
            try request.respond("server exploded", .{ .status = .internal_server_error });
            return;
        }
        if (nonstream) {
            try request.respond(
                \\{"choices":[{"message":{"role":"assistant","content":"whole answer"},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2}}
            , .{});
            return;
        }

        var out_buf: [16384]u8 = undefined;
        var bw = try request.respondStreaming(&out_buf, .{});
        // Chunk-boundary-hostile: dribble the script out in 1..7 byte writes,
        // flushed, so the sidecar's parser sees hostile split frames.
        var i: usize = 0;
        while (i < script.len) {
            const piece = @min(7, script.len - i);
            try bw.writer.writeAll(script[i..][0..piece]);
            try bw.writer.flush();
            try bw.flush();
            i += piece;
        }
        try bw.end();
    }
};

/// Harness: keys (no real credentials), stdout capture, session.
const Harness = struct {
    keys: keys_mod.Keys,
    capture: Out.Capture,
    out: Out,
    session: Session,

    fn start() !*Harness {
        const self = try testing.allocator.create(Harness);
        const anthropic_key = try testing.allocator.dupe(u8, "test-anthropic-key");
        errdefer testing.allocator.free(anthropic_key);
        self.* = .{
            .keys = .{ .gpa = testing.allocator, .anthropic = anthropic_key },
            .out = undefined,
            .capture = .{ .gpa = testing.allocator },
            .session = undefined,
        };
        self.out = .{ .gpa = testing.allocator, .io = testing.io, .capture = &self.capture };
        self.session = Session.init(testing.allocator, testing.io, &self.keys, &self.out);
        return self;
    }

    fn stop(self: *Harness) void {
        self.session.deinit();
        self.capture.deinit();
        self.keys.deinit();
        testing.allocator.destroy(self);
    }

    /// Runs the session to EOF over the given encoded input.
    fn runInput(self: *Harness, input: []const u8) !void {
        var reader = std.Io.Reader.fixed(input);
        try self.session.run(&reader);
    }
};

fn appendClientLine(gpa: Allocator, out: *std.ArrayList(u8), msg: protocol.ClientMessage) !void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try protocol.writeClientMessage(&aw.writer, msg);
    try jsonlines.encodeLine(out, gpa, aw.written());
}

fn helloLine(gpa: Allocator, out: *std.ArrayList(u8)) !void {
    try appendClientLine(gpa, out, .{ .hello = .{ .protocol_version = protocol.schema_version } });
}

fn generateLine(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    id: i64,
    provider: protocol.Provider,
    model: []const u8,
    base_url: []const u8,
) !void {
    var messages = [_]protocol.Message{.{ .role = .user, .content = @constCast("hi") }};
    try appendClientLine(gpa, out, .{ .generate = .{
        .id = id,
        .provider = provider,
        .model = @constCast(model),
        .base_url = @constCast(base_url),
        .messages = &messages,
    } });
}

fn cancelLine(gpa: Allocator, out: *std.ArrayList(u8), id: i64) !void {
    try appendClientLine(gpa, out, .{ .cancel = .{ .id = id } });
}

/// Accumulates one request id's messages out of a capture. Asserts chunk
/// sequence numbers are exactly 0..n-1 (monotonic per-id contract).
const StreamView = struct {
    text: std.ArrayList(u8) = .empty,
    seqs: std.ArrayList(u32) = .empty,
    /// Terminal count plus the observed outcome (plain values: parsed
    /// messages are freed per iteration, so no borrowed pointers are kept).
    terminals: usize = 0,
    finish_reason: ?protocol.FinishReason = null,
    failure_code: ?protocol.ErrorCode = null,
    chunks: usize = 0,

    fn deinit(self: *StreamView) void {
        self.text.deinit(testing.allocator);
        self.seqs.deinit(testing.allocator);
        self.* = undefined;
    }

    fn fold(self: *StreamView, cap: *Out.Capture, id: i64) !void {
        for (cap.entries.items) |entry| {
            var msg = try protocol.parseServerMessage(testing.allocator, entry.line);
            defer msg.deinit(testing.allocator);
            switch (msg) {
                .chunk => |c| if (c.id == id) {
                    self.chunks += 1;
                    try self.seqs.append(testing.allocator, c.seq);
                    try self.text.appendSlice(testing.allocator, c.text);
                },
                .done => if (msg.done.id == id) {
                    self.terminals += 1;
                    self.finish_reason = msg.done.finish_reason;
                },
                .failure => if (msg.failure.id != null and msg.failure.id.? == id) {
                    self.terminals += 1;
                    self.failure_code = msg.failure.code;
                },
                .ready => {},
            }
        }
        for (self.seqs.items, 0..) |s, i| try testing.expectEqual(@as(u32, @intCast(i)), s);
    }

    /// Asserts exactly one terminal was observed and it was a success.
    fn expectTerminalOnce(self: *StreamView) !void {
        try testing.expectEqual(@as(usize, 1), self.terminals);
        try testing.expect(self.failure_code == null);
        try testing.expect(self.finish_reason != null);
    }
};

test "handshake: generate before hello refused, ready announces capabilities, duplicate hello rejected" {
    var harness = try Harness.start();
    defer harness.stop();

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    try generateLine(testing.allocator, &input, 1, .llama_cpp, "m", "http://127.0.0.1:9");
    try helloLine(testing.allocator, &input);
    try helloLine(testing.allocator, &input);

    try harness.runInput(input.items);

    try testing.expectEqual(@as(usize, 3), harness.capture.entries.items.len);
    var msg0 = try protocol.parseServerMessage(testing.allocator, harness.capture.entries.items[0].line);
    defer msg0.deinit(testing.allocator);
    try testing.expectEqual(protocol.ErrorCode.handshake_required, msg0.failure.code);
    try testing.expectEqual(@as(?i64, 1), msg0.failure.id);

    var msg1 = try protocol.parseServerMessage(testing.allocator, harness.capture.entries.items[1].line);
    defer msg1.deinit(testing.allocator);
    const ready = msg1.ready;
    try testing.expectEqual(protocol.schema_version, ready.protocol_version);
    try testing.expectEqual(@as(usize, 5), ready.providers.len);
    try testing.expectEqual(@as(u32, max_concurrent_requests), ready.capabilities.max_concurrent_requests);
    try testing.expect(ready.capabilities.streaming and ready.capabilities.cancel);
    // Harness resolves a test Anthropic credential; llama_cpp needs none.
    try testing.expectEqualSlices(protocol.Provider, &.{ .anthropic, .llama_cpp }, ready.capabilities.authenticated);
    // The inline model row renders exactly the authenticated providers'
    // known models, provider default first.
    const external = @import("external.zig");
    try testing.expectEqual(@as(usize, 4), ready.models.len);
    try testing.expectEqual(protocol.Provider.anthropic, ready.models[0].provider);
    try testing.expectEqualStrings(external.fallback_claude_model, ready.models[0].model);
    try testing.expectEqualStrings(external.claude_sonnet_model, ready.models[1].model);
    try testing.expectEqualStrings(external.claude_haiku_model, ready.models[2].model);
    try testing.expectEqual(protocol.Provider.llama_cpp, ready.models[3].provider);

    var msg2 = try protocol.parseServerMessage(testing.allocator, harness.capture.entries.items[2].line);
    defer msg2.deinit(testing.allocator);
    try testing.expectEqual(protocol.ErrorCode.invalid_request, msg2.failure.code);
}

test "openai-shaped stream: chunks arrive in order before exactly one done" {
    var harness = try Harness.start();
    defer harness.stop();
    const fake = try FakeServer.start(testing.allocator, testing.io);
    defer fake.stop();
    var base_buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{fake.port()});

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    try helloLine(testing.allocator, &input);
    try generateLine(testing.allocator, &input, 7, .llama_cpp, "ok-openai", base);
    try harness.runInput(input.items);

    var view: StreamView = .{};
    defer view.deinit();
    try view.fold(&harness.capture, 7);
    try testing.expectEqualStrings("Hello, world", view.text.items);
    try view.expectTerminalOnce();
    try testing.expectEqual(protocol.FinishReason.stop, view.finish_reason.?);
    // No session-level failures slipped out.
    for (harness.capture.entries.items) |entry| {
        var m = try protocol.parseServerMessage(testing.allocator, entry.line);
        defer m.deinit(testing.allocator);
        if (m == .failure) try testing.expect(m.failure.id != null);
    }
}

test "anthropic-shaped stream: event decoding end to end" {
    var harness = try Harness.start();
    defer harness.stop();
    const fake = try FakeServer.start(testing.allocator, testing.io);
    defer fake.stop();
    var base_buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{fake.port()});

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    try helloLine(testing.allocator, &input);
    try generateLine(testing.allocator, &input, 11, .anthropic, "anthropic-marker", base);
    try harness.runInput(input.items);

    var view: StreamView = .{};
    defer view.deinit();
    try view.fold(&harness.capture, 11);
    try testing.expectEqualStrings("Bonjour", view.text.items);
    try view.expectTerminalOnce();
    try testing.expectEqual(protocol.FinishReason.stop, view.finish_reason.?);
}

test "an empty model is resolved from the provider default" {
    var harness = try Harness.start();
    defer harness.stop();
    // The fake server switches to its Anthropic script only when this marker
    // reaches the request body, so the successful stream proves the empty
    // model was replaced before the provider call.
    harness.keys.anthropic_default_model = try testing.allocator.dupe(u8, "anthropic-marker");
    const fake = try FakeServer.start(testing.allocator, testing.io);
    defer fake.stop();
    var base_buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{fake.port()});

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    try helloLine(testing.allocator, &input);
    try generateLine(testing.allocator, &input, 12, .anthropic, "", base);
    try harness.runInput(input.items);

    var view: StreamView = .{};
    defer view.deinit();
    try view.fold(&harness.capture, 12);
    try testing.expectEqualStrings("Bonjour", view.text.items);
    try view.expectTerminalOnce();
}

test "an empty model with no provider default is refused before dialing" {
    var harness = try Harness.start();
    defer harness.stop();
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    try helloLine(testing.allocator, &input);
    try generateLine(testing.allocator, &input, 13, .openrouter, "", "http://127.0.0.1:9");
    try harness.runInput(input.items);

    var view: StreamView = .{};
    defer view.deinit();
    try view.fold(&harness.capture, 13);
    try testing.expectEqual(@as(usize, 1), view.terminals);
    try testing.expectEqual(protocol.ErrorCode.invalid_request, view.failure_code.?);
}

test "chunk-boundary-hostile stream and a non-streamed request through one session" {
    var harness = try Harness.start();
    defer harness.stop();
    const fake = try FakeServer.start(testing.allocator, testing.io);
    defer fake.stop();
    var base_buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{fake.port()});

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    try helloLine(testing.allocator, &input);
    try generateLine(testing.allocator, &input, 21, .llama_cpp, "split-hostile", base);
    var nonstream_messages = [_]protocol.Message{.{ .role = .user, .content = @constCast("hi") }};
    try appendClientLine(testing.allocator, &input, .{ .generate = .{
        .id = 22,
        .provider = .llama_cpp,
        .model = @constCast("nonstream"),
        .base_url = @constCast(base),
        .stream = false,
        .messages = &nonstream_messages,
    } });
    try harness.runInput(input.items);

    var view21: StreamView = .{};
    defer view21.deinit();
    try view21.fold(&harness.capture, 21);
    try testing.expectEqualStrings("Hello, world", view21.text.items);
    _ = try view21.expectTerminalOnce();

    var view22: StreamView = .{};
    defer view22.deinit();
    try view22.fold(&harness.capture, 22);
    try testing.expectEqual(@as(usize, 1), view22.chunks);
    try testing.expectEqualStrings("whole answer", view22.text.items);
    try view22.expectTerminalOnce();
    try testing.expectEqual(protocol.FinishReason.stop, view22.finish_reason.?);
}

test "junk SSE frames are ignored; the stream still terminates exactly once" {
    var harness = try Harness.start();
    defer harness.stop();
    const fake = try FakeServer.start(testing.allocator, testing.io);
    defer fake.stop();
    var base_buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{fake.port()});

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    try helloLine(testing.allocator, &input);
    try generateLine(testing.allocator, &input, 31, .llama_cpp, "junk-stream", base);
    try harness.runInput(input.items);

    var view: StreamView = .{};
    defer view.deinit();
    try view.fold(&harness.capture, 31);
    try testing.expectEqualStrings("AB", view.text.items);
    try view.expectTerminalOnce();
    try testing.expectEqual(protocol.FinishReason.stop, view.finish_reason.?);
}

test "cancel mid-stream: prompt single terminal, session stays healthy" {
    // AF_UNIX socketpair below is a Linux raw syscall wrapper; other hosts
    // would need an Io socket pair.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var harness = try Harness.start();
    defer harness.stop();
    const fake = try FakeServer.start(testing.allocator, testing.io);
    defer fake.stop();
    var base_buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{fake.port()});

    // stdin is a real socketpair so the driver can time the cancel against
    // observed stream progress — the same choreography as the E2E driver.
    // (std.Io's createPair is AF_INET-only; use the raw AF_UNIX syscall.)
    var pair_fds: [2]std.posix.fd_t = undefined;
    {
        const rc = std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM, 0, &pair_fds);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.SocketPairFailed;
    }
    var rbuf: [4096]u8 = undefined;
    var read_stream: std.Io.net.Stream = .{ .socket = .{ .handle = pair_fds[0], .address = undefined } };
    var conn_reader = read_stream.reader(testing.io, &rbuf);
    const in_fd = pair_fds[1];

    var session_thread: ?std.Thread = null;
    var run_failed = false;
    const run_fn = struct {
        fn go(session: *Session, in: *std.Io.Reader, failed: *bool) void {
            session.run(in) catch {
                failed.* = true;
            };
        }
    }.go;

    // Feed generate; wait for its first chunk; cancel; expect prompt
    // terminal; then a normal request must succeed on the same process.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    try helloLine(testing.allocator, &input);
    if (!writeAllFd(in_fd, input.items)) return error.BrokenPipe;
    input.clearRetainingCapacity();
    try generateLine(testing.allocator, &input, 41, .llama_cpp, "never-ending", base);
    if (!writeAllFd(in_fd, input.items)) return error.BrokenPipe;

    session_thread = try std.Thread.spawn(.{}, run_fn, .{ &harness.session, &conn_reader.interface, &run_failed });

    // Wait for the first chunk of id 41.
    var deadline = nowMs() + poll_deadline_ms;
    var any_chunk = false;
    while (nowMs() < deadline and !any_chunk) {
        for (harness.capture.entries.items) |entry| {
            var m = protocol.parseServerMessage(testing.allocator, entry.line) catch continue;
            defer m.deinit(testing.allocator);
            if (m == .chunk and m.chunk.id == 41) any_chunk = true;
        }
        if (any_chunk) break;
        sleepMs(1);
    }
    try testing.expect(any_chunk);

    // Mid-stream cancel; measure terminal latency.
    const t_cancel = nowMs();
    input.clearRetainingCapacity();
    try cancelLine(testing.allocator, &input, 41);
    if (!writeAllFd(in_fd, input.items)) return error.BrokenPipe;

    deadline = nowMs() + poll_deadline_ms;
    var terminal_latency_ms: i64 = -1;
    while (nowMs() < deadline) {
        for (harness.capture.entries.items) |entry| {
            var m = protocol.parseServerMessage(testing.allocator, entry.line) catch continue;
            defer m.deinit(testing.allocator);
            if (m == .done and m.done.id == 41) {
                try testing.expectEqual(protocol.FinishReason.cancelled, m.done.finish_reason);
                terminal_latency_ms = entry.at_ms - t_cancel;
            }
        }
        if (terminal_latency_ms >= 0) break;
        sleepMs(1);
    }
    try testing.expect(terminal_latency_ms >= 0);
    try testing.expect(terminal_latency_ms < 5000);
    std.debug.print("cancel→terminal latency: {d}ms\n", .{terminal_latency_ms});

    // Exactly one terminal for id 41, no failure for it.
    var terminals_41: usize = 0;
    for (harness.capture.entries.items) |entry| {
        var m = try protocol.parseServerMessage(testing.allocator, entry.line);
        defer m.deinit(testing.allocator);
        switch (m) {
            .done => {
                if (m.done.id == 41) terminals_41 += 1;
            },
            .failure => {
                if (m.failure.id != null and m.failure.id.? == 41) return error.UnexpectedFailure;
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 1), terminals_41);

    // A subsequent request on the same (still healthy) process.
    input.clearRetainingCapacity();
    try generateLine(testing.allocator, &input, 42, .llama_cpp, "ok-openai", base);
    if (!writeAllFd(in_fd, input.items)) return error.BrokenPipe;
    // Wait for id 42's terminal by counting (no repeated folds: fold owns
    // nothing and must run once over the final capture).
    var have_terminal_42 = false;
    deadline = nowMs() + poll_deadline_ms;
    while (nowMs() < deadline and !have_terminal_42) {
        for (harness.capture.entries.items) |entry| {
            var m = protocol.parseServerMessage(testing.allocator, entry.line) catch continue;
            defer m.deinit(testing.allocator);
            if (m == .done and m.done.id == 42) have_terminal_42 = true;
            if (m == .failure and m.failure.id != null and m.failure.id.? == 42) return error.UnexpectedFailure;
        }
        if (!have_terminal_42) sleepMs(1);
    }
    try testing.expect(have_terminal_42);
    var view42: StreamView = .{};
    defer view42.deinit();
    try view42.fold(&harness.capture, 42);
    try testing.expectEqualStrings("Hello, world", view42.text.items);
    try view42.expectTerminalOnce();

    // EOF: the session drains and returns cleanly.
    _ = std.os.linux.close(pair_fds[1]);
    session_thread.?.join();
    try testing.expect(!run_failed);
    _ = std.os.linux.close(pair_fds[0]);
}
