//! ai/client — main-thread facade for the stdio sidecar.
//!
//! All pipe reads/writes and JSON allocation live on one worker thread. The
//! editor exchanges owned requests and fixed-size result events through the
//! shared lock-free SPSC primitive. `nextEvent` drops any result whose request
//! id is no longer the latest issued id; the document-generation/cursor guard
//! belongs to the consuming layer (ghost text today, streaming edits next).

const std = @import("std");
const Allocator = std.mem.Allocator;
const protocol = @import("protocol.zig");
const jsonlines = @import("jsonlines.zig");
const spsc = @import("../core/spsc.zig");
const lsp_client = @import("../lsp/client.zig");
// editor-tree only: imports ../lsp/client.zig and is deliberately NOT exported
// through src/ai/root.zig, which the sidecar shares — see root.zig's
// dependency promise.

pub const send_capacity = 16;
pub const recv_capacity = 64;
pub const max_chunk_bytes = 8 * 1024;
pub const context_bytes = 64 * 1024;
pub const BodyEdit = enum {
    none,
    local,
    with_file_scope,

    fn tokenBudget(self: BodyEdit) u32 {
        return if (self == .none) 512 else 1536;
    }
};

fn bodyEditInstruction(scope: BodyEdit) []const u8 {
    const body = "Implement the actual requested operation and keep any requested output variable available to the following code. " ++
        "For a file read into a buffer, the calling block must receive the bytes in that buffer, including when a helper performs the read. " ++
        "Use existing APIs and declarations. Never substitute a placeholder, an invented extern declaration, or a call whose implementation is missing. " ++
        "The final blank line in <TARGET> is where local statements and declarations go. Preserve the surrounding function.\n";
    return switch (scope) {
        .none => "",
        .local => body,
        .with_file_scope => body ++ "In <TARGET>, every byte before the final blank line is a fixed prefix, including whitespace. " ++
            "Return that prefix exactly and replace the final blank line with the new local code. " ++
            "You may prepend needed headers, declarations, or helper definitions ahead of the fixed prefix. " ++
            "If you introduce a helper, provide its complete implementation and use its result in the calling block.\n",
    };
}

/// Both local and system installations keep the daemon beside the editor.
/// Resolve through the actual executable, so launching through a symlink or
/// from another project directory never changes which daemon is selected.
pub fn bundledSidecarPath(allocator: Allocator, io: std.Io) ![]u8 {
    const executable_dir = try std.process.executableDirPathAlloc(io, allocator);
    defer allocator.free(executable_dir);
    const basename = if (@import("builtin").os.tag == .windows) "sidecar.exe" else "sidecar";
    return std.fs.path.join(allocator, &.{ executable_dir, basename });
}

pub const ChunkEvent = struct {
    id: i64,
    seq: u32,
    len: u16,
    bytes: [max_chunk_bytes]u8 = undefined,

    pub fn text(self: *const ChunkEvent) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Bounds for the handshake's model list; the sidecar announces at most four
/// choices per provider.
pub const max_model_choices = 24;
pub const max_model_name = 64;

pub const ModelChoiceEvent = struct {
    provider: protocol.Provider,
    len: u8,
    bytes: [max_model_name]u8 = undefined,

    pub fn text(self: *const ModelChoiceEvent) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// The handshake payload. The sidecar resolves credentials at startup, so
/// only it can say which providers can actually serve; the editor chooses one
/// by preference instead of guessing from the CLI flags. Model names are
/// copied here too, because the inline row renders them after the ring slot
/// has been reused.
pub const ReadyEvent = struct {
    authenticated: [5]protocol.Provider = undefined,
    len: u8 = 0,
    models: [max_model_choices]ModelChoiceEvent = undefined,
    models_len: u8 = 0,

    pub fn providers(self: *const ReadyEvent) []const protocol.Provider {
        return self.authenticated[0..self.len];
    }

    pub fn modelChoices(self: *const ReadyEvent) []const ModelChoiceEvent {
        return self.models[0..self.models_len];
    }
};

pub const Event = union(enum) {
    ready: ReadyEvent,
    chunk: ChunkEvent,
    done: struct { id: i64, finish_reason: protocol.FinishReason },
    failure: struct { id: ?i64, code: protocol.ErrorCode },
    sidecar_exited,
};

const Outbound = union(enum) {
    hello,
    generate: protocol.Generate,
    cancel: protocol.Cancel,
    quit,

    fn deinit(self: Outbound, allocator: Allocator) void {
        switch (self) {
            .generate => |g_const| {
                var g = g_const;
                g.deinit(allocator);
            },
            else => {},
        }
    }
};

pub const Worker = struct {
    allocator: Allocator,
    transport: lsp_client.Transport,
    outbound: *spsc.Spsc(Outbound, send_capacity),
    inbound: *spsc.Spsc(Event, recv_capacity),
    reader: jsonlines.Reader,
    running: bool = true,
    read_buf: [8192]u8 = undefined,

    pub fn init(allocator: Allocator, transport: lsp_client.Transport, outbound: *spsc.Spsc(Outbound, send_capacity), inbound: *spsc.Spsc(Event, recv_capacity)) Worker {
        return .{
            .allocator = allocator,
            .transport = transport,
            .outbound = outbound,
            .inbound = inbound,
            .reader = jsonlines.Reader.init(allocator),
        };
    }

    pub fn deinit(self: *Worker) void {
        self.reader.deinit();
        self.transport.deinitFn(self.transport.ctx);
        self.* = undefined;
    }

    pub fn run(self: *Worker) void {
        while (self.running) {
            const active = self.pump() catch {
                self.push(.sidecar_exited);
                self.running = false;
                break;
            };
            if (!active) sleepMs(2);
        }
    }

    /// One non-blocking protocol cycle. Public for deterministic fake-pipe
    /// tests; production drives it only from the worker thread.
    pub fn pump(self: *Worker) !bool {
        const active = try self.drainOutbound();
        if (!self.running) return true;
        const n = try self.transport.readFn(self.transport.ctx, &self.read_buf);
        if (n == 0) return active;
        try self.reader.feed(self.read_buf[0..n]);
        while (self.reader.nextLine() catch return error.MalformedSidecarLine) |line| {
            var msg = protocol.parseServerMessage(self.allocator, line) catch continue;
            defer msg.deinit(self.allocator);
            self.dispatch(msg);
        }
        return true;
    }

    fn drainOutbound(self: *Worker) !bool {
        var active = false;
        while (self.outbound.pop()) |entry| {
            active = true;
            switch (entry) {
                .quit => {
                    self.running = false;
                    return true;
                },
                .hello => try self.writeMessage(.{ .hello = .{ .protocol_version = protocol.schema_version } }),
                .generate => |g_const| {
                    var g = g_const;
                    defer g.deinit(self.allocator);
                    try self.writeMessage(.{ .generate = g });
                },
                .cancel => |cancel| try self.writeMessage(.{ .cancel = cancel }),
            }
        }
        return active;
    }

    fn writeMessage(self: *Worker, msg: protocol.ClientMessage) !void {
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();
        try protocol.writeClientMessage(&writer.writer, msg);
        try writer.writer.writeByte('\n');
        try self.transport.writeFn(self.transport.ctx, writer.written());
    }

    fn dispatch(self: *Worker, msg: protocol.ServerMessage) void {
        switch (msg) {
            .ready => |ready| {
                var event: ReadyEvent = .{};
                const authed = ready.capabilities.authenticated;
                const count = @min(authed.len, event.authenticated.len);
                @memcpy(event.authenticated[0..count], authed[0..count]);
                event.len = @intCast(count);
                var models: usize = 0;
                for (ready.models) |choice| {
                    if (models == event.models.len) break;
                    if (choice.model.len > max_model_name) continue;
                    const slot = &event.models[models];
                    slot.provider = choice.provider;
                    slot.len = @intCast(choice.model.len);
                    @memcpy(slot.bytes[0..choice.model.len], choice.model);
                    models += 1;
                }
                event.models_len = @intCast(models);
                self.push(.{ .ready = event });
            },
            .chunk => |chunk| {
                if (chunk.text.len > max_chunk_bytes) {
                    self.push(.{ .failure = .{ .id = chunk.id, .code = .message_too_large } });
                    return;
                }
                var event: ChunkEvent = .{
                    .id = chunk.id,
                    .seq = chunk.seq,
                    .len = @intCast(chunk.text.len),
                };
                @memcpy(event.bytes[0..chunk.text.len], chunk.text);
                self.push(.{ .chunk = event });
            },
            .done => |done| self.push(.{ .done = .{ .id = done.id, .finish_reason = done.finish_reason } }),
            .failure => |failure| self.push(.{ .failure = .{ .id = failure.id, .code = failure.code } }),
        }
    }

    fn push(self: *Worker, event: Event) void {
        self.inbound.push(event) catch {};
    }
};

pub const Client = struct {
    allocator: Allocator,
    send_ring: spsc.Spsc(Outbound, send_capacity) = .{},
    recv_ring: spsc.Spsc(Event, recv_capacity) = .{},
    worker: ?*Worker = null,
    thread: ?std.Thread = null,
    child: ?std.process.Child = null,
    io_threaded: ?std.Io.Threaded = null,
    pipe: ?*lsp_client.PipeTransport = null,
    next_request_id: i64 = 1,
    latest_request_id: i64 = 0,
    ready: bool = false,
    server_alive: bool = true,
    stale_events_dropped: u64 = 0,
    /// Environment handed to the spawned sidecar child. The Io layer gives a
    /// child an EMPTY environment unless a map is provided explicitly, so the
    /// editor installs its own process environment here (the sidecar reads
    /// provider API keys and NITRO_SIDECAR_CONFIG from it).
    child_environ: ?*const std.process.Environ.Map = null,

    pub fn init(allocator: Allocator) Client {
        return .{ .allocator = allocator };
    }

    /// Must be called only after the Client has reached its final address: the
    /// worker retains pointers into the embedded ring storage.
    pub fn attachWorker(self: *Client, transport: lsp_client.Transport, spawn_thread: bool) !void {
        const worker = try self.allocator.create(Worker);
        errdefer self.allocator.destroy(worker);
        worker.* = Worker.init(self.allocator, transport, &self.send_ring, &self.recv_ring);
        errdefer worker.deinit();
        self.worker = worker;
        errdefer self.worker = null;
        if (spawn_thread) self.thread = try std.Thread.spawn(.{}, workerMain, .{worker});
        try self.push(.hello);
    }

    pub fn spawn(self: *Client, argv: []const []const u8) !void {
        self.io_threaded = std.Io.Threaded.init(self.allocator, .{});
        errdefer {
            if (self.io_threaded) |*threaded| threaded.deinit();
            self.io_threaded = null;
        }
        var child = try std.process.spawn(self.io_threaded.?.io(), .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            // `environ_map == null` hands the child an EMPTY environment in
            // this Io implementation, which would strip the provider API
            // keys the sidecar reads from its environment. The editor passes
            // its own process environment explicitly.
            .environ_map = self.child_environ,
        });
        errdefer child.kill(self.io_threaded.?.io());
        const pipe = try lsp_client.PipeTransport.create(
            self.allocator,
            child.stdout.?.handle,
            child.stdin.?.handle,
        );
        errdefer self.allocator.destroy(pipe);
        self.child = child;
        self.pipe = pipe;
        try self.attachWorker(pipe.transport(), true);
    }

    fn workerMain(worker: *Worker) void {
        worker.run();
    }

    /// Enqueues one completion request and returns its monotonically
    /// increasing id. Context is bounded before copying so a file cannot turn
    /// one idle completion into unbounded wire memory.
    pub fn requestCompletion(self: *Client, provider: protocol.Provider, model: []const u8, base_url: ?[]const u8, document: []const u8, cursor: usize) !i64 {
        const at = @min(cursor, document.len);
        const prefix_start = at -| context_bytes;
        const suffix_end = @min(document.len, at + context_bytes);
        const prompt = try std.fmt.allocPrint(
            self.allocator,
            "Complete the code at <CURSOR>. Return only the exact text to insert, with no markdown fences.\n\n{s}<CURSOR>{s}",
            .{ document[prefix_start..at], document[at..suffix_end] },
        );
        return self.enqueueGenerate(provider, model, base_url, prompt, 512);
    }

    /// Enqueues one streaming replacement of `document[start..end)` and
    /// returns its monotonically increasing id: the request half of a
    /// streaming AI edit, whose chunks are the exact replacement bytes.
    ///
    /// `start == end` is a pure insertion at that point. Errors, checked in
    /// this order: `error.OutOfBounds` for `start > end` or an `end` past the
    /// document; `error.NotCodepointBoundary` when an edge lands inside a
    /// multi-byte codepoint — the same rule `editor/staging.zig` enforces at
    /// stage time, so a request can only ever describe a stageable range;
    /// `error.TargetTooLarge` when the range itself exceeds `context_bytes`.
    /// The target is never truncated: a replacement generated for a partial
    /// range would corrupt the document, so an oversized range is refused.
    ///
    /// Both context flanks are bounded by `context_bytes` and cut back onto
    /// codepoint boundaries, so one request copies at most three budgets and
    /// the prompt is always valid UTF-8 for the JSON wire.
    pub fn requestEdit(
        self: *Client,
        provider: protocol.Provider,
        model: []const u8,
        base_url: ?[]const u8,
        document: []const u8,
        start: usize,
        end: usize,
    ) !i64 {
        return self.requestEditWithInstruction(provider, model, base_url, document, start, end, "", .none);
    }

    /// Same request with an instruction typed by the user (Ctrl+E's inline
    /// box). The instruction is wrapped in its own marker so the model can
    /// tell the user's request apart from the surrounding source; an empty or
    /// whitespace-only instruction produces the plain rewrite prompt.
    pub fn requestEditWithInstruction(
        self: *Client,
        provider: protocol.Provider,
        model: []const u8,
        base_url: ?[]const u8,
        document: []const u8,
        start: usize,
        end: usize,
        instruction: []const u8,
        body_edit: BodyEdit,
    ) !i64 {
        if (start > end or end > document.len) return error.OutOfBounds;
        if (!isCodepointBoundary(document, start) or !isCodepointBoundary(document, end)) {
            return error.NotCodepointBoundary;
        }
        if (end - start > context_bytes) return error.TargetTooLarge;
        if (!std.unicode.utf8ValidateSlice(instruction)) return error.InvalidInstruction;
        const before_start = boundaryAtOrAfter(document, start -| context_bytes);
        const after_end = boundaryAtOrBefore(document, @min(document.len, end + context_bytes));
        const wanted = std.mem.trim(u8, instruction, " \t\r\n");
        const prompt = if (wanted.len == 0)
            try std.fmt.allocPrint(
                self.allocator,
                "Rewrite the marked target range. Return only the exact replacement bytes for " ++
                    "<TARGET>, with no markdown fences, no explanation, and no surrounding " ++
                    "context. An empty target means the exact text to insert at that point." ++
                    "\n\n<CONTEXT_BEFORE>{s}</CONTEXT_BEFORE><TARGET>{s}</TARGET>" ++
                    "<CONTEXT_AFTER>{s}</CONTEXT_AFTER>",
                .{ document[before_start..start], document[start..end], document[end..after_end] },
            )
        else
            try std.fmt.allocPrint(
                self.allocator,
                "{s}Rewrite the marked target range as the user asked. The user's request is the " ++
                    "instruction between <INSTRUCTION> markers. Return only the exact replacement " ++
                    "bytes for <TARGET>, with no markdown fences, no explanation, and no " ++
                    "surrounding context. An empty target means the exact text to insert at that " ++
                    "point.\n<INSTRUCTION>{s}</INSTRUCTION>" ++
                    "\n\n<CONTEXT_BEFORE>{s}</CONTEXT_BEFORE><TARGET>{s}</TARGET>" ++
                    "<CONTEXT_AFTER>{s}</CONTEXT_AFTER>",
                .{ bodyEditInstruction(body_edit), wanted, document[before_start..start], document[start..end], document[end..after_end] },
            );
        return self.enqueueGenerate(provider, model, base_url, prompt, body_edit.tokenBudget());
    }

    pub fn requestMissingCode(
        self: *Client,
        provider: protocol.Provider,
        model: []const u8,
        base_url: ?[]const u8,
        document: []const u8,
        target: struct { start: usize, end: usize },
        instruction: []const u8,
        sites: struct { local: usize, outer: usize, file: usize },
    ) !i64 {
        if (target.start > target.end or target.end > document.len or target.end - target.start > context_bytes) return error.TargetTooLarge;
        const before = boundaryAtOrAfter(document, target.start -| context_bytes);
        const after = boundaryAtOrBefore(document, @min(document.len, target.end + context_bytes));
        const prompt = try std.fmt.allocPrint(
            self.allocator,
            "Add only the missing code needed by <STATEMENT>, using the surrounding source. " ++
                "Preserve the existing statement and every other source byte. This can be an import, type, " ++
                "declaration, initialization, or definition, whichever is missing. Infer types and behavior from the code. " ++
                "If the necessary code is already present, or the statement needs a change to an existing function's " ++
                "signature or implementation, output @none on its own line. Never use a macro, overload, or wrapper " ++
                "to make a call to an existing function accept a different argument list. Only add declarations " ++
                "when the complete insertion resolves the statement. For an insertion, the first line " ++
                "must be exactly @local, @outer, or @file. This selects the insertion position given below. " ++
                "Follow it with only the new source code, indented for the selected scope, with no fences or explanation. " ++
                "Use @outer for a standalone C function definition. Never repeat the original statement.\n" ++
                "Insertion positions (byte offsets): @local at byte {d} before the statement, " ++
                "@outer at byte {d} before the enclosing definition, @file at byte {d} near the start of the file.\n" ++
                "<INSTRUCTION>{s}</INSTRUCTION>\n<CONTEXT_BEFORE>{s}</CONTEXT_BEFORE>" ++
                "<STATEMENT>{s}</STATEMENT><CONTEXT_AFTER>{s}</CONTEXT_AFTER>",
            .{ sites.local, sites.outer, sites.file, instruction, document[before..target.start], document[target.start..target.end], document[target.end..after] },
        );
        return self.enqueueGenerate(provider, model, base_url, prompt, 512);
    }

    pub fn requestEditRefinement(
        self: *Client,
        provider: protocol.Provider,
        model: []const u8,
        base_url: ?[]const u8,
        document: []const u8,
        target: struct { start: usize, end: usize },
        proposal: []const u8,
        previous_instruction: []const u8,
        instruction: []const u8,
        body_edit: BodyEdit,
    ) !i64 {
        if (target.start > target.end or target.end > document.len) return error.OutOfBounds;
        if (!isCodepointBoundary(document, target.start) or !isCodepointBoundary(document, target.end)) return error.NotCodepointBoundary;
        if (!std.unicode.utf8ValidateSlice(instruction)) return error.InvalidInstruction;
        const before = boundaryAtOrAfter(document, target.start -| context_bytes);
        const after = boundaryAtOrBefore(document, @min(document.len, target.end + context_bytes));
        const prompt = try std.fmt.allocPrint(
            self.allocator,
            "{s}Revise the existing <PROPOSAL> according to the new <INSTRUCTION>. Keep the rest of the proposal. " ++
                "Return only the full replacement for <TARGET>, with no fences, explanation or surrounding context.\n" ++
                "<PREVIOUS_INSTRUCTION>{s}</PREVIOUS_INSTRUCTION>\n<INSTRUCTION>{s}</INSTRUCTION>\n" ++
                "<CONTEXT_BEFORE>{s}</CONTEXT_BEFORE><TARGET>{s}</TARGET><CONTEXT_AFTER>{s}</CONTEXT_AFTER>\n" ++
                "<PROPOSAL>{s}</PROPOSAL>",
            .{ bodyEditInstruction(body_edit), previous_instruction, instruction, document[before..target.start], document[target.start..target.end], document[target.end..after], proposal },
        );
        return self.enqueueGenerate(provider, model, base_url, prompt, body_edit.tokenBudget());
    }

    /// Enqueues one streaming `generate` carrying `prompt` and returns its
    /// monotonically increasing id.
    ///
    /// Takes ownership of `prompt` on every path, success or failure: each
    /// request entry point builds exactly one allocation and hands it over,
    /// so none of them carries a cleanup obligation of its own. Every editor
    /// request uses streaming and a bounded token budget. Temperature is
    /// deliberately unset: recent Anthropic
    /// models reject `temperature`, and a provider default is the only value
    /// that is valid everywhere. A failed enqueue consumes the id without
    /// publishing it: `latest_request_id` advances only once the request is
    /// queued, so a rejected request can never claim results.
    fn enqueueGenerate(
        self: *Client,
        provider: protocol.Provider,
        model: []const u8,
        base_url: ?[]const u8,
        prompt: []u8,
        max_tokens: u32,
    ) !i64 {
        errdefer self.allocator.free(prompt);
        const model_copy = try self.allocator.dupe(u8, model);
        errdefer self.allocator.free(model_copy);
        const base_copy = if (base_url) |url| try self.allocator.dupe(u8, url) else null;
        errdefer if (base_copy) |url| self.allocator.free(url);
        const messages = try self.allocator.alloc(protocol.Message, 1);
        errdefer self.allocator.free(messages);
        messages[0] = .{ .role = .user, .content = prompt };
        const stop = try self.allocator.alloc([]u8, 0);
        errdefer self.allocator.free(stop);

        const id = self.next_request_id;
        self.next_request_id += 1;
        try self.push(.{ .generate = .{
            .id = id,
            .provider = provider,
            .model = model_copy,
            .base_url = base_copy,
            .messages = messages,
            .params = .{ .max_tokens = max_tokens, .stop = stop },
            .stream = true,
        } });
        self.latest_request_id = id;
        return id;
    }

    pub fn cancel(self: *Client, id: i64) void {
        self.push(.{ .cancel = .{ .id = id } }) catch {};
    }

    /// Pops one current event. Old request ids are destroyed by comparison,
    /// not arrival order. Ready/death are session events and always survive.
    pub fn nextEvent(self: *Client) ?Event {
        while (self.recv_ring.pop()) |event| {
            switch (event) {
                .ready => {
                    self.ready = true;
                    return event;
                },
                .sidecar_exited => {
                    self.ready = false;
                    self.server_alive = false;
                    return event;
                },
                .chunk => |chunk| if (chunk.id != self.latest_request_id) {
                    self.stale_events_dropped += 1;
                    continue;
                },
                .done => |done| if (done.id != self.latest_request_id) {
                    self.stale_events_dropped += 1;
                    continue;
                },
                .failure => |failure| if (failure.id != null and failure.id.? != self.latest_request_id) {
                    self.stale_events_dropped += 1;
                    continue;
                },
            }
            return event;
        }
        return null;
    }

    pub fn shutdown(self: *Client) void {
        self.push(.quit) catch {};
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        if (self.worker) |worker| {
            worker.deinit();
            self.allocator.destroy(worker);
            self.worker = null;
        }
        self.pipe = null;
        if (self.child) |*child| {
            if (self.io_threaded) |*threaded| child.kill(threaded.io());
            self.child = null;
        }
        if (self.io_threaded) |*threaded| {
            threaded.deinit();
            self.io_threaded = null;
        }
    }

    pub fn deinit(self: *Client) void {
        self.shutdown();
        while (self.send_ring.pop()) |entry| entry.deinit(self.allocator);
        self.* = undefined;
    }

    fn push(self: *Client, outbound: Outbound) !void {
        try self.send_ring.push(outbound);
    }
};

/// Whether `offset` is a UTF-8 codepoint boundary of `document`: both ends
/// always are, and an interior offset is unless it holds a continuation byte
/// (10xxxxxx). This is the rule `editor/staging.zig` applies to rope offsets,
/// expressed over a plain slice because the AI tree never imports the editor.
fn isCodepointBoundary(document: []const u8, offset: usize) bool {
    if (offset == 0 or offset >= document.len) return true;
    return (document[offset] & 0xC0) != 0x80;
}

/// First codepoint boundary at or after `offset`. A context window cut to a
/// byte budget can land mid-codepoint; the head-side cut moves forward, so the
/// window shrinks rather than carrying a partial sequence onto the wire.
fn boundaryAtOrAfter(document: []const u8, offset: usize) usize {
    var at = @min(offset, document.len);
    while (!isCodepointBoundary(document, at)) at += 1;
    return at;
}

/// Last codepoint boundary at or before `offset`: the tail-side mirror, so
/// that window shrinks too.
fn boundaryAtOrBefore(document: []const u8, offset: usize) usize {
    var at = @min(offset, document.len);
    while (!isCodepointBoundary(document, at)) at -= 1;
    return at;
}

extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;

fn sleepMs(ms: usize) void {
    if (@import("builtin").os.tag == .windows) {
        Sleep(@intCast(ms));
        return;
    }
    var req: std.os.linux.timespec = .{
        .sec = @intCast(ms / std.time.ms_per_s),
        .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms),
    };
    var rem: std.os.linux.timespec = undefined;
    _ = std.os.linux.nanosleep(&req, &rem);
}

const testing = std.testing;

test "main-thread request guard drops superseded sidecar events" {
    var client = Client.init(testing.allocator);
    defer client.deinit();
    client.latest_request_id = 12;
    var old: ChunkEvent = .{ .id = 11, .seq = 0, .len = 3 };
    @memcpy(old.bytes[0..3], "old");
    var current: ChunkEvent = .{ .id = 12, .seq = 0, .len = 3 };
    @memcpy(current.bytes[0..3], "new");
    try client.recv_ring.push(.{ .chunk = old });
    try client.recv_ring.push(.{ .done = .{ .id = 11, .finish_reason = .stop } });
    try client.recv_ring.push(.{ .chunk = current });
    const got = client.nextEvent().?;
    try testing.expectEqualStrings("new", got.chunk.text());
    try testing.expectEqual(@as(u64, 2), client.stale_events_dropped);
}

test "worker parses hostile line boundaries into fixed allocation-free events" {
    const Memory = struct {
        allocator: Allocator,
        input: []const u8,
        offset: usize = 0,
        output: std.ArrayList(u8) = .empty,

        fn transport(self: *@This()) lsp_client.Transport {
            return .{ .ctx = self, .writeFn = write, .readFn = read, .deinitFn = deinit };
        }
        fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.output.appendSlice(self.allocator, bytes);
        }
        fn read(ctx: *anyopaque, buf: []u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.offset == self.input.len) return 0;
            const n = @min(@as(usize, 3), @min(buf.len, self.input.len - self.offset));
            @memcpy(buf[0..n], self.input[self.offset .. self.offset + n]);
            self.offset += n;
            return n;
        }
        fn deinit(_: *anyopaque) void {}
    };

    const wire =
        "{\"v\":1,\"type\":\"ready\",\"protocol_version\":1,\"providers\":[\"llama_cpp\"],\"capabilities\":{\"streaming\":true,\"cancel\":true,\"max_concurrent_requests\":8,\"authenticated\":[\"chatgpt\",\"llama_cpp\"]},\"models\":[{\"provider\":\"chatgpt\",\"model\":\"gpt-x\"},{\"provider\":\"llama_cpp\",\"model\":\"local-model\"}]}\n" ++
        "{\"v\":1,\"type\":\"chunk\",\"id\":4,\"seq\":0,\"text\":\"a\\nb\"}\n" ++
        "{\"v\":1,\"type\":\"done\",\"id\":4,\"finish_reason\":\"stop\"}\n";
    var memory: Memory = .{ .allocator = testing.allocator, .input = wire };
    defer memory.output.deinit(testing.allocator);
    var outbound: spsc.Spsc(Outbound, send_capacity) = .{};
    var inbound: spsc.Spsc(Event, recv_capacity) = .{};
    var worker = Worker.init(testing.allocator, memory.transport(), &outbound, &inbound);
    defer worker.deinit();
    try outbound.push(.hello);
    while (memory.offset < wire.len) _ = try worker.pump();
    const ready_event = inbound.pop().?;
    try testing.expectEqual(std.meta.Tag(Event).ready, std.meta.activeTag(ready_event));
    try testing.expectEqualSlices(
        protocol.Provider,
        &.{ .chatgpt, .llama_cpp },
        ready_event.ready.providers(),
    );
    const models = ready_event.ready.modelChoices();
    try testing.expectEqual(@as(usize, 2), models.len);
    try testing.expectEqual(protocol.Provider.chatgpt, models[0].provider);
    try testing.expectEqualStrings("gpt-x", models[0].text());
    try testing.expectEqualStrings("local-model", models[1].text());
    const chunk = inbound.pop().?.chunk;
    try testing.expectEqualStrings("a\nb", chunk.text());
    try testing.expectEqual(protocol.FinishReason.stop, inbound.pop().?.done.finish_reason);
    try testing.expect(std.mem.indexOf(u8, memory.output.items, "\"type\":\"hello\"") != null);
}

test "requestEdit refuses unstageable ranges and queues a UTF-8-safe streaming replacement" {
    var client = Client.init(testing.allocator);
    defer client.deinit();

    const small = "let x = 1;";
    try testing.expectError(error.OutOfBounds, client.requestEdit(.llama_cpp, "m", null, small, 4, 3));
    try testing.expectError(error.OutOfBounds, client.requestEdit(.llama_cpp, "m", null, small, 0, small.len + 1));
    // "é" is two bytes, so offset 2 is a continuation byte: neither edge of a
    // replacement may land there, exactly as staging demands at stage time.
    const multibyte = "aébc";
    try testing.expectError(error.NotCodepointBoundary, client.requestEdit(.llama_cpp, "m", null, multibyte, 2, 3));
    try testing.expectError(error.NotCodepointBoundary, client.requestEdit(.llama_cpp, "m", null, multibyte, 0, 2));
    // A target the wire budget cannot carry is refused, never truncated.
    const oversized = try testing.allocator.alloc(u8, context_bytes + 2);
    defer testing.allocator.free(oversized);
    @memset(oversized, 'x');
    try testing.expectError(
        error.TargetTooLarge,
        client.requestEdit(.llama_cpp, "m", null, oversized, 0, oversized.len),
    );
    // A rejected request queues nothing and never claims an id.
    try testing.expect(client.send_ring.pop() == null);
    try testing.expectEqual(@as(i64, 0), client.latest_request_id);

    // Both flanks exceed the budget and every flank codepoint is three bytes,
    // so an unsnapped cut would slice one in half: `context_bytes` is not a
    // multiple of three, so the raw cut lands inside a codepoint on each side.
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(testing.allocator);
    const flank_codepoints = context_bytes / 3 + 16;
    for (0..flank_codepoints) |_| try doc.appendSlice(testing.allocator, "日");
    const target_start = doc.items.len;
    try doc.appendSlice(testing.allocator, "old();");
    const target_end = doc.items.len;
    for (0..flank_codepoints) |_| try doc.appendSlice(testing.allocator, "日");

    const id = try client.requestEdit(
        .openai,
        "model-x",
        "http://127.0.0.1:8080/v1",
        doc.items,
        target_start,
        target_end,
    );
    try testing.expectEqual(@as(i64, 1), id);
    try testing.expectEqual(id, client.latest_request_id);

    const queued = client.send_ring.pop().?;
    defer queued.deinit(testing.allocator);
    const generate = queued.generate;
    try testing.expectEqual(id, generate.id);
    try testing.expectEqual(protocol.Provider.openai, generate.provider);
    try testing.expectEqualStrings("model-x", generate.model);
    try testing.expectEqualStrings("http://127.0.0.1:8080/v1", generate.base_url.?);
    try testing.expect(generate.stream);
    try testing.expectEqual(@as(?u32, 512), generate.params.max_tokens);
    try testing.expectEqual(@as(?f64, null), generate.params.temperature);
    try testing.expectEqual(@as(usize, 0), generate.params.stop.len);
    try testing.expectEqual(@as(usize, 1), generate.messages.len);

    const prompt = generate.messages[0].content;
    // A truncated flank must never put a partial codepoint on the JSON wire.
    try testing.expect(std.unicode.utf8ValidateSlice(prompt));
    // The target range is carried verbatim between its own markers.
    const marked = try std.fmt.allocPrint(
        testing.allocator,
        "<TARGET>{s}</TARGET>",
        .{doc.items[target_start..target_end]},
    );
    defer testing.allocator.free(marked);
    try testing.expect(std.mem.indexOf(u8, prompt, marked) != null);
    // Each flank stays inside one context budget.
    const before_open = std.mem.indexOf(u8, prompt, "<CONTEXT_BEFORE>").? + "<CONTEXT_BEFORE>".len;
    const before_close = std.mem.indexOf(u8, prompt, "</CONTEXT_BEFORE>").?;
    try testing.expect(before_close - before_open <= context_bytes);
    const after_open = std.mem.indexOf(u8, prompt, "<CONTEXT_AFTER>").? + "<CONTEXT_AFTER>".len;
    const after_close = std.mem.indexOf(u8, prompt, "</CONTEXT_AFTER>").?;
    try testing.expect(after_close - after_open <= context_bytes);

    // A later edit request supersedes the earlier one by id comparison, and an
    // empty range is accepted as a pure insertion.
    const newest = try client.requestEdit(.openai, "model-x", null, small, 3, 3);
    try testing.expectEqual(id + 1, newest);
    try testing.expectEqual(newest, client.latest_request_id);
    var old_chunk: ChunkEvent = .{ .id = id, .seq = 0, .len = 3 };
    @memcpy(old_chunk.bytes[0..3], "old");
    var new_chunk: ChunkEvent = .{ .id = newest, .seq = 0, .len = 3 };
    @memcpy(new_chunk.bytes[0..3], "new");
    try client.recv_ring.push(.{ .chunk = old_chunk });
    try client.recv_ring.push(.{ .chunk = new_chunk });
    try testing.expectEqualStrings("new", client.nextEvent().?.chunk.text());
    try testing.expectEqual(@as(u64, 1), client.stale_events_dropped);
}

test "an inline edit instruction reaches the model in its own marker" {
    var client = Client.init(testing.allocator);
    defer client.deinit();

    const document = "before\nold line\nafter";
    const start = "before\n".len;
    const end = start + "old line".len;
    const id = try client.requestEditWithInstruction(
        .openai,
        "model-x",
        null,
        document,
        start,
        end,
        "  make it return a bool  ",
        .none,
    );
    const queued = client.send_ring.pop().?;
    defer queued.deinit(testing.allocator);
    const prompt = queued.generate.messages[0].content;
    try testing.expect(id == queued.generate.id);
    try testing.expect(std.mem.indexOf(u8, prompt, "<INSTRUCTION>make it return a bool</INSTRUCTION>") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "<TARGET>old line</TARGET>") != null);

    // Whitespace-only instructions fall back to the plain rewrite wording.
    const plain = try client.requestEditWithInstruction(.openai, "model-x", null, document, start, end, " \t\n ", .none);
    const plain_queued = client.send_ring.pop().?;
    defer plain_queued.deinit(testing.allocator);
    try testing.expect(plain == plain_queued.generate.id);
    try testing.expect(std.mem.indexOf(u8, plain_queued.generate.messages[0].content, "<INSTRUCTION>") == null);

    // Invalid UTF-8 would corrupt the JSON wire; refuse it before queuing.
    try testing.expectError(
        error.InvalidInstruction,
        client.requestEditWithInstruction(.openai, "model-x", null, document, start, end, "\xff", .none),
    );
}
