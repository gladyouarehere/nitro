//! protocol — the versioned editor↔sidecar wire schema (Core Decision #9).
//!
//! ONE definition of the wire format, comptime-imported by both sides: the
//! editor tree pulls this in through `src/ai/root.zig`, and the sidecar
//! binary imports the same source file as the `ai` module (see `build.zig`).
//! Nothing here touches C, `std.http`, or any `src/{editor,gpu,platform,lsp}`
//! module — the editor is allowed to depend on it (risk #10).
//!
//! Wire rules:
//! - One JSON object per line, `\n`-terminated, UTF-8 (framing:
//!   `jsonlines.zig`).
//! - EVERY message carries `"v"`, the schema version. A mismatch is a hard,
//!   explicit failure (`error.VersionMismatch` → `ErrorCode.version_mismatch`
//!   → clean exit); it is never a best-effort parse.
//! - `"type"` selects the message. An unknown type is `error.UnknownType`,
//!   reported and skipped, never fatal.
//! - Request ids are client-chosen and strictly increasing. The sidecar
//!   emits exactly one terminal message (`done` or `error`) per accepted id,
//!   ever; ids that are unknown, duplicated, or stale are dropped by
//!   comparison, never by assumption (risk #6 — same discipline as
//!   `src/lsp/client.zig` generations).
//!
//! Ownership follows `src/lsp/protocol.zig`: parsed messages own every string
//! they carry and free them exactly once through `deinit`, because they cross
//! thread boundaries. Encoding writes straight into a caller-provided
//! `std.Io.Writer`, so the sidecar's per-token `chunk` path allocates nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Schema version carried by every message as `"v"`. Bump on any
/// incompatible change to the shapes below.
pub const schema_version: u32 = 1;

/// Providers the sidecar knows how to stream from.
pub const Provider = enum {
    /// OpenAI API-key `/v1/chat/completions`.
    openai,
    /// Anthropic `/v1/messages` with an API key or Claude website login.
    anthropic,
    /// OpenRouter OpenAI-compatible API, including website login keys.
    openrouter,
    /// ChatGPT subscription through OpenAI's Codex Responses backend.
    chatgpt,
    /// Local llama.cpp server: OpenAI-compatible, no credentials.
    llama_cpp,

    pub fn fromWire(name: []const u8) ?Provider {
        if (std.mem.eql(u8, name, "claude")) return .anthropic;
        return std.meta.stringToEnum(Provider, name);
    }
};

pub const Role = enum { system, user, assistant };

/// One chat turn. Owns `content`.
pub const Message = struct {
    role: Role,
    content: []u8,

    pub fn deinit(self: *Message, gpa: Allocator) void {
        gpa.free(self.content);
        self.* = undefined;
    }
};

/// Sampling parameters. All optional: absent means "provider default", and
/// absent fields are omitted from the provider request too.
pub const Params = struct {
    max_tokens: ?u32 = null,
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    /// Owned stop sequences.
    stop: [][]u8 = &.{},

    pub fn deinit(self: *Params, gpa: Allocator) void {
        for (self.stop) |s| gpa.free(s);
        gpa.free(self.stop);
        self.* = undefined;
    }
};

/// client→sidecar handshake.
pub const Hello = struct { protocol_version: u32 };

/// client→sidecar generation request. Owns `model`, `base_url`, `messages`
/// and `params`.
pub const Generate = struct {
    id: i64,
    provider: Provider,
    model: []u8,
    /// Overrides the provider default endpoint (llama.cpp, self-hosted
    /// gateways, the offline test server).
    base_url: ?[]u8 = null,
    messages: []Message,
    params: Params = .{},
    stream: bool = true,

    pub fn deinit(self: *Generate, gpa: Allocator) void {
        gpa.free(self.model);
        if (self.base_url) |u| gpa.free(u);
        for (self.messages) |*m| m.deinit(gpa);
        gpa.free(self.messages);
        self.params.deinit(gpa);
        self.* = undefined;
    }
};

pub const Cancel = struct { id: i64 };

pub const ClientMessage = union(enum) {
    hello: Hello,
    generate: Generate,
    cancel: Cancel,

    pub fn deinit(self: *ClientMessage, gpa: Allocator) void {
        switch (self.*) {
            .generate => |*g| g.deinit(gpa),
            .hello, .cancel => {},
        }
        self.* = undefined;
    }
};

/// What the sidecar can do, announced in `ready`.
pub const Capabilities = struct {
    streaming: bool = true,
    cancel: bool = true,
    max_concurrent_requests: u32,
    /// Providers for which credentials resolved at startup. Never contains a
    /// credential, only the provider name.
    authenticated: []const Provider = &.{},
};

/// One selectable model for a provider, announced in `ready`. Owns `model`.
pub const ModelChoice = struct {
    provider: Provider,
    model: []u8,

    pub fn deinit(self: *ModelChoice, gpa: Allocator) void {
        gpa.free(self.model);
        self.* = undefined;
    }
};

/// sidecar→client handshake reply. Borrows its slices from the sidecar's
/// long-lived state; `parseServerMessage` returns an owned copy instead.
pub const Ready = struct {
    protocol_version: u32,
    providers: []const Provider,
    capabilities: Capabilities,
    /// Models the provider can serve, provider default first. Only the
    /// sidecar knows installed-CLI configuration, so names stay its; the
    /// editor renders this list and sends the chosen name back verbatim.
    models: []ModelChoice = &.{},

    pub fn deinit(self: *Ready, gpa: Allocator) void {
        gpa.free(self.providers);
        gpa.free(self.capabilities.authenticated);
        for (self.models) |*choice| choice.deinit(gpa);
        gpa.free(self.models);
        self.* = undefined;
    }
};

/// One streamed text delta. `seq` starts at 0 and increases by one per chunk
/// of a given id, so a consumer can assert completeness.
pub const Chunk = struct {
    id: i64,
    seq: u32,
    text: []u8,

    pub fn deinit(self: *Chunk, gpa: Allocator) void {
        gpa.free(self.text);
        self.* = undefined;
    }
};

pub const FinishReason = enum {
    /// Model stopped on its own (or hit a stop sequence).
    stop,
    /// Token budget reached.
    length,
    /// Client asked for cancellation and the request was aborted.
    cancelled,
    /// Provider refused to continue.
    content_filter,
    /// Provider reported a reason this schema does not model.
    other,
};

pub const Usage = struct {
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
};

/// Terminal success message for an id.
pub const Done = struct {
    id: i64,
    finish_reason: FinishReason,
    usage: ?Usage = null,
};

pub const ErrorCode = enum {
    /// Peer speaks another schema version. Terminal for the session.
    version_mismatch,
    /// Line was not parsable JSON, or not an object.
    malformed_message,
    /// Well-formed line, unknown `"type"`.
    unknown_message,
    /// Line exceeded the framing limit and was discarded.
    message_too_large,
    /// Required field missing or of the wrong type.
    invalid_request,
    /// `generate` before `hello`.
    handshake_required,
    /// Id was not strictly greater than every id seen before.
    stale_id,
    /// All request slots are busy.
    too_many_requests,
    /// No credential for the requested provider (env or config file).
    missing_api_key,
    /// `base_url` was not a usable absolute http(s) URL.
    invalid_base_url,
    /// TCP/TLS connect or request write failed.
    connect_failed,
    /// Provider answered with a non-2xx status.
    http_status,
    /// Provider's event stream violated SSE framing or the size bounds.
    stream_malformed,
    /// Provider reported an error inside the stream.
    provider_error,
    /// Sidecar-side failure (allocation, thread spawn).
    internal,
};

/// Terminal failure message. `id` is null for session-level problems that
/// belong to no request — which is what keeps "exactly one terminal message
/// per id" true even while reporting garbage input.
pub const Failure = struct {
    id: ?i64 = null,
    code: ErrorCode,
    message: []u8,

    pub fn deinit(self: *Failure, gpa: Allocator) void {
        gpa.free(self.message);
        self.* = undefined;
    }
};

pub const ServerMessage = union(enum) {
    ready: Ready,
    chunk: Chunk,
    done: Done,
    failure: Failure,

    pub fn deinit(self: *ServerMessage, gpa: Allocator) void {
        switch (self.*) {
            .ready => |*r| r.deinit(gpa),
            .chunk => |*c| c.deinit(gpa),
            .failure => |*f| f.deinit(gpa),
            .done => {},
        }
        self.* = undefined;
    }

    /// True for the two message kinds that end a request id.
    pub fn isTerminal(self: ServerMessage) bool {
        return switch (self) {
            .done, .failure => true,
            .ready, .chunk => false,
        };
    }
};

// ---------------------------------------------------------------------------
// Encoding
// ---------------------------------------------------------------------------

const stringify_options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

/// Writes one message body (no newline) to `w`. Allocation-free.
pub fn writeServerMessage(w: *std.Io.Writer, msg: ServerMessage) std.Io.Writer.Error!void {
    switch (msg) {
        .ready => |r| try std.json.Stringify.value(.{
            .v = schema_version,
            .type = "ready",
            .protocol_version = r.protocol_version,
            .providers = r.providers,
            .capabilities = r.capabilities,
            .models = r.models,
        }, stringify_options, w),
        .chunk => |c| try std.json.Stringify.value(.{
            .v = schema_version,
            .type = "chunk",
            .id = c.id,
            .seq = c.seq,
            .text = c.text,
        }, stringify_options, w),
        .done => |d| try std.json.Stringify.value(.{
            .v = schema_version,
            .type = "done",
            .id = d.id,
            .finish_reason = d.finish_reason,
            .usage = d.usage,
        }, stringify_options, w),
        .failure => |f| try std.json.Stringify.value(.{
            .v = schema_version,
            .type = "error",
            .id = f.id,
            .code = f.code,
            .message = f.message,
        }, stringify_options, w),
    }
}

/// Writes one client message body (no newline) to `w`. Allocation-free.
pub fn writeClientMessage(w: *std.Io.Writer, msg: ClientMessage) std.Io.Writer.Error!void {
    switch (msg) {
        .hello => |h| try std.json.Stringify.value(.{
            .v = schema_version,
            .type = "hello",
            .protocol_version = h.protocol_version,
        }, stringify_options, w),
        .generate => |g| try std.json.Stringify.value(.{
            .v = schema_version,
            .type = "generate",
            .id = g.id,
            .provider = g.provider,
            .model = g.model,
            .base_url = g.base_url,
            .messages = g.messages,
            .params = .{
                .max_tokens = g.params.max_tokens,
                .temperature = g.params.temperature,
                .top_p = g.params.top_p,
                .stop = g.params.stop,
            },
            .stream = g.stream,
        }, stringify_options, w),
        .cancel => |c| try std.json.Stringify.value(.{
            .v = schema_version,
            .type = "cancel",
            .id = c.id,
        }, stringify_options, w),
    }
}

// ---------------------------------------------------------------------------
// Decoding
// ---------------------------------------------------------------------------

pub const DecodeError = error{
    /// Not JSON, or not a JSON object.
    MalformedJson,
    /// `"v"` present but not `schema_version`, or absent.
    VersionMismatch,
    /// `"type"` missing or not a string this direction knows.
    UnknownType,
    /// A field required by the selected type is missing or mistyped.
    InvalidField,
    OutOfMemory,
};

/// Parses a client→sidecar line. The result owns its strings.
pub fn parseClientMessage(gpa: Allocator, line: []const u8) DecodeError!ClientMessage {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const obj = try parseEnvelope(arena_state.allocator(), line);
    const kind = try typeName(obj);

    if (std.mem.eql(u8, kind, "hello")) {
        const v = getUint(obj.get("protocol_version")) orelse return error.InvalidField;
        if (v != schema_version) return error.VersionMismatch;
        return .{ .hello = .{ .protocol_version = @intCast(v) } };
    }
    if (std.mem.eql(u8, kind, "cancel")) {
        return .{ .cancel = .{ .id = getInt(obj.get("id")) orelse return error.InvalidField } };
    }
    if (std.mem.eql(u8, kind, "generate")) return .{ .generate = try parseGenerate(gpa, obj) };
    return error.UnknownType;
}

fn parseGenerate(gpa: Allocator, obj: std.json.ObjectMap) DecodeError!Generate {
    const id = getInt(obj.get("id")) orelse return error.InvalidField;
    const provider_name = getString(obj.get("provider")) orelse return error.InvalidField;
    const provider = Provider.fromWire(provider_name) orelse return error.InvalidField;
    const model_name = getString(obj.get("model")) orelse return error.InvalidField;

    var result: Generate = .{
        .id = id,
        .provider = provider,
        .model = try gpa.dupe(u8, model_name),
        .messages = &.{},
    };
    errdefer result.deinit(gpa);

    if (getString(obj.get("base_url"))) |url| result.base_url = try gpa.dupe(u8, url);
    if (obj.get("stream")) |s| switch (s) {
        .bool => |b| result.stream = b,
        else => return error.InvalidField,
    };

    // `messages` is authoritative; `prompt` is the one-shot shorthand.
    if (obj.get("messages")) |messages| {
        if (messages != .array) return error.InvalidField;
        var list: std.ArrayList(Message) = .empty;
        errdefer {
            for (list.items) |*m| m.deinit(gpa);
            list.deinit(gpa);
        }
        for (messages.array.items) |entry| {
            if (entry != .object) return error.InvalidField;
            const role_name = getString(entry.object.get("role")) orelse return error.InvalidField;
            const role = std.meta.stringToEnum(Role, role_name) orelse return error.InvalidField;
            const content = getString(entry.object.get("content")) orelse return error.InvalidField;
            try list.append(gpa, .{ .role = role, .content = try gpa.dupe(u8, content) });
        }
        result.messages = try list.toOwnedSlice(gpa);
    } else if (getString(obj.get("prompt"))) |prompt| {
        const messages = try gpa.alloc(Message, 1);
        errdefer gpa.free(messages);
        messages[0] = .{ .role = .user, .content = try gpa.dupe(u8, prompt) };
        result.messages = messages;
    } else return error.InvalidField;
    if (result.messages.len == 0) return error.InvalidField;

    if (obj.get("params")) |params| {
        if (params != .object) return error.InvalidField;
        const p = params.object;
        if (getUint(p.get("max_tokens"))) |v| result.params.max_tokens = @intCast(@min(v, std.math.maxInt(u32)));
        if (getFloat(p.get("temperature"))) |v| result.params.temperature = v;
        if (getFloat(p.get("top_p"))) |v| result.params.top_p = v;
        if (p.get("stop")) |stop| {
            if (stop != .array) return error.InvalidField;
            var list: std.ArrayList([]u8) = .empty;
            errdefer {
                for (list.items) |s| gpa.free(s);
                list.deinit(gpa);
            }
            for (stop.array.items) |entry| {
                const s = getString(entry) orelse return error.InvalidField;
                try list.append(gpa, try gpa.dupe(u8, s));
            }
            result.params.stop = try list.toOwnedSlice(gpa);
        }
    }
    return result;
}

/// Parses a sidecar→client line. The result owns its strings and slices.
/// This is the editor-side half of the schema; it exists here so the wire
/// format has exactly one definition.
pub fn parseServerMessage(gpa: Allocator, line: []const u8) DecodeError!ServerMessage {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const obj = try parseEnvelope(arena_state.allocator(), line);
    const kind = try typeName(obj);

    if (std.mem.eql(u8, kind, "chunk")) {
        const id = getInt(obj.get("id")) orelse return error.InvalidField;
        const seq = getUint(obj.get("seq")) orelse return error.InvalidField;
        const text = getString(obj.get("text")) orelse return error.InvalidField;
        return .{ .chunk = .{
            .id = id,
            .seq = @intCast(@min(seq, std.math.maxInt(u32))),
            .text = try gpa.dupe(u8, text),
        } };
    }
    if (std.mem.eql(u8, kind, "done")) {
        const id = getInt(obj.get("id")) orelse return error.InvalidField;
        const reason_name = getString(obj.get("finish_reason")) orelse return error.InvalidField;
        const reason = std.meta.stringToEnum(FinishReason, reason_name) orelse return error.InvalidField;
        var usage: ?Usage = null;
        if (obj.get("usage")) |u| {
            if (u != .object) return error.InvalidField;
            usage = .{
                .prompt_tokens = getUint(u.object.get("prompt_tokens")),
                .completion_tokens = getUint(u.object.get("completion_tokens")),
            };
        }
        return .{ .done = .{ .id = id, .finish_reason = reason, .usage = usage } };
    }
    if (std.mem.eql(u8, kind, "error")) {
        const code_name = getString(obj.get("code")) orelse return error.InvalidField;
        const code = std.meta.stringToEnum(ErrorCode, code_name) orelse return error.InvalidField;
        const message = getString(obj.get("message")) orelse return error.InvalidField;
        return .{ .failure = .{
            .id = getInt(obj.get("id")),
            .code = code,
            .message = try gpa.dupe(u8, message),
        } };
    }
    if (std.mem.eql(u8, kind, "ready")) return .{ .ready = try parseReady(gpa, obj) };
    return error.UnknownType;
}

fn parseReady(gpa: Allocator, obj: std.json.ObjectMap) DecodeError!Ready {
    const version = getUint(obj.get("protocol_version")) orelse return error.InvalidField;
    if (version != schema_version) return error.VersionMismatch;
    const providers = try parseProviderList(gpa, obj.get("providers") orelse return error.InvalidField);
    errdefer gpa.free(providers);

    const caps = obj.get("capabilities") orelse return error.InvalidField;
    if (caps != .object) return error.InvalidField;
    const max_concurrent = getUint(caps.object.get("max_concurrent_requests")) orelse return error.InvalidField;
    const authenticated = if (caps.object.get("authenticated")) |a|
        try parseProviderList(gpa, a)
    else
        try gpa.alloc(Provider, 0);
    errdefer gpa.free(authenticated);

    // Absent on a peer that predates the inline model row: the editor then
    // offers the sidecar's default alone.
    const models = if (obj.get("models")) |value|
        try parseModelChoices(gpa, value)
    else
        try gpa.alloc(ModelChoice, 0);
    errdefer {
        for (models) |*choice| choice.deinit(gpa);
        gpa.free(models);
    }

    return .{
        .protocol_version = @intCast(version),
        .providers = providers,
        .capabilities = .{
            .streaming = getBool(caps.object.get("streaming")) orelse true,
            .cancel = getBool(caps.object.get("cancel")) orelse true,
            .max_concurrent_requests = @intCast(@min(max_concurrent, std.math.maxInt(u32))),
            .authenticated = authenticated,
        },
        .models = models,
    };
}

fn parseModelChoices(gpa: Allocator, value: std.json.Value) DecodeError![]ModelChoice {
    if (value != .array) return error.InvalidField;
    const out = try gpa.alloc(ModelChoice, value.array.items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |*choice| choice.deinit(gpa);
        gpa.free(out);
    }
    for (value.array.items, out) |entry, *slot| {
        if (entry != .object) return error.InvalidField;
        const provider_name = getString(entry.object.get("provider")) orelse return error.InvalidField;
        const provider = Provider.fromWire(provider_name) orelse return error.InvalidField;
        const model_name = getString(entry.object.get("model")) orelse return error.InvalidField;
        slot.* = .{ .provider = provider, .model = try gpa.dupe(u8, model_name) };
        filled += 1;
    }
    return out;
}

fn parseProviderList(gpa: Allocator, value: std.json.Value) DecodeError![]Provider {
    if (value != .array) return error.InvalidField;
    const out = try gpa.alloc(Provider, value.array.items.len);
    errdefer gpa.free(out);
    for (value.array.items, out) |entry, *slot| {
        const name = getString(entry) orelse return error.InvalidField;
        slot.* = Provider.fromWire(name) orelse return error.InvalidField;
    }
    return out;
}

/// Shared envelope check: JSON object carrying the right schema version.
fn parseEnvelope(arena: Allocator, line: []const u8) DecodeError!std.json.ObjectMap {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{
        .max_value_len = std.math.maxInt(u32),
    }) catch return error.MalformedJson;
    if (root != .object) return error.MalformedJson;
    const version = getUint(root.object.get("v")) orelse return error.VersionMismatch;
    if (version != schema_version) return error.VersionMismatch;
    return root.object;
}

fn typeName(obj: std.json.ObjectMap) DecodeError![]const u8 {
    return getString(obj.get("type")) orelse error.UnknownType;
}

fn getInt(value: ?std.json.Value) ?i64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| i,
        else => null,
    };
}

fn getUint(value: ?std.json.Value) ?u64 {
    const i = getInt(value) orelse return null;
    if (i < 0) return null;
    return @intCast(i);
}

fn getFloat(value: ?std.json.Value) ?f64 {
    const v = value orelse return null;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

fn getBool(value: ?std.json.Value) ?bool {
    const v = value orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn getString(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn encodeServerAlloc(msg: ServerMessage) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try writeServerMessage(&out.writer, msg);
    return out.toOwnedSlice();
}

fn encodeClientAlloc(msg: ClientMessage) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try writeClientMessage(&out.writer, msg);
    return out.toOwnedSlice();
}

test "generate round trip preserves every field the provider layer reads" {
    var messages = [_]Message{
        .{ .role = .system, .content = @constCast("be terse") },
        .{ .role = .user, .content = @constCast("hi\n\"quoted\"\t日本") },
    };
    var stop = [_][]u8{@constCast("\n\n")};
    const sent: ClientMessage = .{ .generate = .{
        .id = 42,
        .provider = .anthropic,
        .model = @constCast("claude-sonnet-4"),
        .base_url = @constCast("http://127.0.0.1:8080"),
        .messages = &messages,
        .params = .{ .max_tokens = 256, .temperature = 0.25, .top_p = 0.9, .stop = &stop },
        .stream = false,
    } };

    const line = try encodeClientAlloc(sent);
    defer testing.allocator.free(line);
    var got = try parseClientMessage(testing.allocator, line);
    defer got.deinit(testing.allocator);

    const g = got.generate;
    try testing.expectEqual(@as(i64, 42), g.id);
    try testing.expectEqual(Provider.anthropic, g.provider);
    try testing.expectEqualStrings("claude-sonnet-4", g.model);
    try testing.expectEqualStrings("http://127.0.0.1:8080", g.base_url.?);
    try testing.expectEqual(@as(usize, 2), g.messages.len);
    try testing.expectEqual(Role.system, g.messages[0].role);
    try testing.expectEqualStrings("hi\n\"quoted\"\t日本", g.messages[1].content);
    try testing.expectEqual(@as(?u32, 256), g.params.max_tokens);
    try testing.expectEqualStrings("\n\n", g.params.stop[0]);
    try testing.expectEqual(false, g.stream);
}

test "server messages round trip and terminal kinds are marked" {
    const cases = [_]ServerMessage{
        .{ .chunk = .{ .id = 1, .seq = 7, .text = @constCast("tok\n\"x\"") } },
        .{ .done = .{ .id = 1, .finish_reason = .length, .usage = .{ .prompt_tokens = 11, .completion_tokens = 3 } } },
        .{ .done = .{ .id = 2, .finish_reason = .cancelled } },
        .{ .failure = .{ .id = 3, .code = .http_status, .message = @constCast("429 Too Many Requests") } },
        .{ .failure = .{ .code = .malformed_message, .message = @constCast("bad line") } },
    };
    for (cases) |sent| {
        const line = try encodeServerAlloc(sent);
        defer testing.allocator.free(line);
        // Framing invariant: an encoded body never contains a raw newline.
        try testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, line, '\n'));
        var got = try parseServerMessage(testing.allocator, line);
        defer got.deinit(testing.allocator);
        try testing.expectEqual(sent.isTerminal(), got.isTerminal());
        switch (sent) {
            .chunk => |c| {
                try testing.expectEqual(c.seq, got.chunk.seq);
                try testing.expectEqualStrings(c.text, got.chunk.text);
            },
            .done => |d| {
                try testing.expectEqual(d.finish_reason, got.done.finish_reason);
                try testing.expectEqual(d.usage != null, got.done.usage != null);
                if (d.usage) |u| try testing.expectEqual(u.completion_tokens, got.done.usage.?.completion_tokens);
            },
            .failure => |f| {
                try testing.expectEqual(f.id, got.failure.id);
                try testing.expectEqual(f.code, got.failure.code);
                try testing.expectEqualStrings(f.message, got.failure.message);
            },
            .ready => unreachable,
        }
    }
}

test "ready round trip carries providers and capabilities, never a credential" {
    const providers = [_]Provider{ .openai, .anthropic, .openrouter, .llama_cpp };
    const authed = [_]Provider{.anthropic};
    var models = [_]ModelChoice{
        .{ .provider = .anthropic, .model = @constCast("claude-opus-5-5") },
        .{ .provider = .anthropic, .model = @constCast("claude-sonnet-5-5") },
    };
    const line = try encodeServerAlloc(.{ .ready = .{
        .protocol_version = schema_version,
        .providers = &providers,
        .capabilities = .{ .max_concurrent_requests = 8, .authenticated = &authed },
        .models = &models,
    } });
    defer testing.allocator.free(line);
    var got = try parseServerMessage(testing.allocator, line);
    defer got.deinit(testing.allocator);
    try testing.expectEqualSlices(Provider, &providers, got.ready.providers);
    try testing.expectEqualSlices(Provider, &authed, got.ready.capabilities.authenticated);
    try testing.expectEqual(@as(u32, 8), got.ready.capabilities.max_concurrent_requests);
    try testing.expectEqual(@as(usize, 2), got.ready.models.len);
    try testing.expectEqual(Provider.anthropic, got.ready.models[0].provider);
    try testing.expectEqualStrings("claude-opus-5-5", got.ready.models[0].model);
    try testing.expectEqualStrings("claude-sonnet-5-5", got.ready.models[1].model);
}

test "version mismatch is explicit, not a best-effort parse" {
    try testing.expectError(
        error.VersionMismatch,
        parseClientMessage(testing.allocator, "{\"v\":2,\"type\":\"hello\",\"protocol_version\":2}"),
    );
    // Missing version is treated as a mismatch: a versionless peer is not
    // this protocol.
    try testing.expectError(
        error.VersionMismatch,
        parseClientMessage(testing.allocator, "{\"type\":\"cancel\",\"id\":1}"),
    );
    // Envelope version right, negotiated version wrong.
    try testing.expectError(
        error.VersionMismatch,
        parseClientMessage(testing.allocator, "{\"v\":1,\"type\":\"hello\",\"protocol_version\":99}"),
    );
    try testing.expectError(
        error.VersionMismatch,
        parseServerMessage(testing.allocator, "{\"v\":1,\"type\":\"ready\",\"protocol_version\":99,\"providers\":[],\"capabilities\":{\"max_concurrent_requests\":1}}"),
    );
}

test "garbage and wrong-shape lines are classified, never accepted" {
    const bad_json = [_][]const u8{ "", "not json", "[1,2]", "{", "\"str\"", "null" };
    for (bad_json) |line| {
        try testing.expectError(error.MalformedJson, parseClientMessage(testing.allocator, line));
        try testing.expectError(error.MalformedJson, parseServerMessage(testing.allocator, line));
    }
    try testing.expectError(
        error.UnknownType,
        parseClientMessage(testing.allocator, "{\"v\":1,\"type\":\"telepathy\"}"),
    );
    try testing.expectError(
        error.UnknownType,
        parseClientMessage(testing.allocator, "{\"v\":1}"),
    );
    // A `chunk` is not a client message and vice versa.
    try testing.expectError(
        error.UnknownType,
        parseClientMessage(testing.allocator, "{\"v\":1,\"type\":\"chunk\",\"id\":1,\"seq\":0,\"text\":\"x\"}"),
    );
    try testing.expectError(
        error.UnknownType,
        parseServerMessage(testing.allocator, "{\"v\":1,\"type\":\"cancel\",\"id\":1}"),
    );
    const invalid = [_][]const u8{
        "{\"v\":1,\"type\":\"cancel\"}",
        "{\"v\":1,\"type\":\"cancel\",\"id\":\"7\"}",
        "{\"v\":1,\"type\":\"generate\",\"id\":1,\"provider\":\"openai\",\"model\":\"m\"}",
        "{\"v\":1,\"type\":\"generate\",\"id\":1,\"provider\":\"nope\",\"model\":\"m\",\"prompt\":\"x\"}",
        "{\"v\":1,\"type\":\"generate\",\"id\":1,\"provider\":\"openai\",\"model\":\"m\",\"messages\":[]}",
        "{\"v\":1,\"type\":\"generate\",\"id\":1,\"provider\":\"openai\",\"model\":\"m\",\"messages\":[{\"role\":\"wizard\",\"content\":\"x\"}]}",
        "{\"v\":1,\"type\":\"generate\",\"id\":1,\"provider\":\"openai\",\"model\":\"m\",\"prompt\":\"x\",\"stream\":\"yes\"}",
    };
    for (invalid) |line| {
        try testing.expectError(error.InvalidField, parseClientMessage(testing.allocator, line));
    }
}

test "prompt shorthand becomes a single user message" {
    var got = try parseClientMessage(
        testing.allocator,
        "{\"v\":1,\"type\":\"generate\",\"id\":3,\"provider\":\"llama_cpp\",\"model\":\"q\",\"prompt\":\"ping\"}",
    );
    defer got.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), got.generate.messages.len);
    try testing.expectEqual(Role.user, got.generate.messages[0].role);
    try testing.expectEqualStrings("ping", got.generate.messages[0].content);
    // Streaming is the default; absent params stay absent.
    try testing.expect(got.generate.stream);
    try testing.expectEqual(@as(?u32, null), got.generate.params.max_tokens);
}
