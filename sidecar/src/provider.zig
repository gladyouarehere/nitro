//! provider — endpoint, request body, headers, and delta decoding per provider.
//!
//! Four providers, two wire dialects:
//! - OpenAI-compatible (`openai`, `openrouter`, `llama_cpp`):
//!   `POST {base}/v1/chat/completions`, SSE frames whose `data:` payload is
//!   a chunk object with `choices[0].delta.content`, terminated by the
//!   literal `data: [DONE]` sentinel.
//! - Anthropic Messages (`anthropic`): `POST {base}/v1/messages`, SSE frames
//!   carrying `event:` names — `message_start`, `content_block_delta`
//!   (`delta.text`), `message_delta` (`delta.stop_reason`, output token
//!   usage), `message_stop`, `ping`, `error`.
//!
//! Provider, model and base URL always come from the request; the defaults
//! here are only used when the request omits `base_url`. Credentials are
//! injected as headers and never appear in the body or in any decoded value.
//!
//! Frame decoding is stateful because finish reason and usage arrive in
//! different frames than the text. `StreamDecoder.frame` returns text that
//! borrows the caller's arena, so the caller emits it before the next frame.
//! A `data:` payload that is not parsable JSON is IGNORED rather than fatal
//! (gateways inject junk and heartbeats); the stream still terminates through
//! exactly one terminal message.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ai = @import("ai");
const protocol = ai.protocol;
const Provider = protocol.Provider;
const Generate = protocol.Generate;
const FinishReason = protocol.FinishReason;
const Usage = protocol.Usage;

/// Anthropic requires `max_tokens`; this is the value used when the request
/// does not specify one.
pub const default_anthropic_max_tokens: u32 = 4096;

/// Anthropic's dated API version header value.
pub const anthropic_version = "2023-06-01";

pub fn defaultBaseUrl(provider: Provider) []const u8 {
    return switch (provider) {
        .openai => "https://api.openai.com",
        .anthropic => "https://api.anthropic.com",
        .openrouter => "https://openrouter.ai/api",
        .llama_cpp => "http://127.0.0.1:8080",
    };
}

pub fn endpointPath(provider: Provider) []const u8 {
    return switch (provider) {
        .anthropic => "/v1/messages",
        .openai, .openrouter, .llama_cpp => "/v1/chat/completions",
    };
}

pub const UrlError = error{ InvalidBaseUrl, OutOfMemory };

/// Builds the absolute request URL. `base_url` may be a bare origin
/// (`http://127.0.0.1:8080`), an origin plus prefix
/// (`https://gateway/openai`), or the full endpoint — in which case it is
/// used verbatim so a caller who already knows the path is not double-suffixed.
pub fn buildUrl(gpa: Allocator, provider: Provider, base_url: ?[]const u8) UrlError![]u8 {
    const raw = base_url orelse defaultBaseUrl(provider);
    const base = std.mem.trimEnd(u8, raw, "/");
    if (base.len == 0) return error.InvalidBaseUrl;
    if (!std.mem.startsWith(u8, base, "http://") and !std.mem.startsWith(u8, base, "https://"))
        return error.InvalidBaseUrl;
    const uri = std.Uri.parse(base) catch return error.InvalidBaseUrl;
    if (uri.host == null) return error.InvalidBaseUrl;
    if (uri.query != null or uri.fragment != null) return error.InvalidBaseUrl;

    const path = endpointPath(provider);
    if (std.mem.endsWith(u8, base, path)) return gpa.dupe(u8, base);
    return std.mem.concat(gpa, u8, &.{ base, path });
}

// ---------------------------------------------------------------------------
// Headers
// ---------------------------------------------------------------------------

/// Longest supported `Authorization: Bearer <key>` value.
pub const max_auth_bytes = 512;

/// Request headers for one provider call. Owns the storage the header values
/// point at, so it must outlive the request. Credentials live here and
/// nowhere else.
pub const Headers = struct {
    auth_buf: [max_auth_bytes]u8 = undefined,
    storage: [4]std.http.Header = undefined,
    len: usize = 0,

    pub const BuildError = error{KeyTooLong};

    /// `api_key` is null for unauthenticated providers (local llama.cpp).
    pub fn build(self: *Headers, provider: Provider, api_key: ?[]const u8) BuildError!void {
        self.len = 0;
        self.push(.{ .name = "content-type", .value = "application/json" });
        self.push(.{ .name = "accept", .value = "text/event-stream" });
        switch (provider) {
            .anthropic => {
                self.push(.{ .name = "anthropic-version", .value = anthropic_version });
                if (api_key) |key| {
                    if (key.len > max_auth_bytes) return error.KeyTooLong;
                    @memcpy(self.auth_buf[0..key.len], key);
                    self.push(.{ .name = "x-api-key", .value = self.auth_buf[0..key.len] });
                }
            },
            .openai, .openrouter, .llama_cpp => {
                if (api_key) |key| {
                    const value = std.fmt.bufPrint(&self.auth_buf, "Bearer {s}", .{key}) catch
                        return error.KeyTooLong;
                    self.push(.{ .name = "authorization", .value = value });
                }
            },
        }
    }

    fn push(self: *Headers, header: std.http.Header) void {
        self.storage[self.len] = header;
        self.len += 1;
    }

    pub fn slice(self: *const Headers) []const std.http.Header {
        return self.storage[0..self.len];
    }

    /// Wipes credential bytes once the request is over.
    pub fn deinit(self: *Headers) void {
        @memset(&self.auth_buf, 0);
        self.len = 0;
    }
};

// ---------------------------------------------------------------------------
// Request body
// ---------------------------------------------------------------------------

/// Renders the provider request body for `request`. Caller owns the result.
pub fn buildBody(gpa: Allocator, request: *const Generate) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    // The only way an Allocating writer fails is allocation.
    writeBody(&out.writer, request) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeBody(w: *std.Io.Writer, request: *const Generate) std.Io.Writer.Error!void {
    var js: std.json.Stringify = .{ .writer = w, .options = .{ .emit_null_optional_fields = false } };
    try js.beginObject();
    try js.objectField("model");
    try js.write(request.model);
    try js.objectField("stream");
    try js.write(request.stream);

    switch (request.provider) {
        .anthropic => {
            // Anthropic takes `system` out of band and requires max_tokens.
            try js.objectField("max_tokens");
            try js.write(request.params.max_tokens orelse default_anthropic_max_tokens);

            var system_count: usize = 0;
            for (request.messages) |m| {
                if (m.role == .system) system_count += 1;
            }
            if (system_count > 0) {
                try js.objectField("system");
                try js.beginWriteRaw();
                try w.writeByte('"');
                var written: usize = 0;
                for (request.messages) |m| {
                    if (m.role != .system) continue;
                    if (written > 0) try std.json.Stringify.encodeJsonStringChars("\n\n", .{}, w);
                    try std.json.Stringify.encodeJsonStringChars(m.content, .{}, w);
                    written += 1;
                }
                try w.writeByte('"');
                js.endWriteRaw();
            }
            try js.objectField("messages");
            try js.beginArray();
            for (request.messages) |m| {
                if (m.role == .system) continue;
                try js.beginObject();
                try js.objectField("role");
                try js.write(m.role);
                try js.objectField("content");
                try js.write(m.content);
                try js.endObject();
            }
            try js.endArray();
            if (request.params.stop.len > 0) {
                try js.objectField("stop_sequences");
                try writeStringArray(&js, request.params.stop);
            }
        },
        .openai, .openrouter, .llama_cpp => {
            try js.objectField("messages");
            try js.beginArray();
            for (request.messages) |m| {
                try js.beginObject();
                try js.objectField("role");
                try js.write(m.role);
                try js.objectField("content");
                try js.write(m.content);
                try js.endObject();
            }
            try js.endArray();
            if (request.params.max_tokens) |v| {
                try js.objectField("max_tokens");
                try js.write(v);
            }
            if (request.params.stop.len > 0) {
                try js.objectField("stop");
                try writeStringArray(&js, request.params.stop);
            }
            // `stream_options` is an OpenAI/OpenRouter extension; a local
            // llama.cpp build may reject unknown fields, so it is omitted
            // there.
            if (request.stream and request.provider != .llama_cpp) {
                try js.objectField("stream_options");
                try js.beginObject();
                try js.objectField("include_usage");
                try js.write(true);
                try js.endObject();
            }
        },
    }

    if (request.params.temperature) |v| {
        try js.objectField("temperature");
        try js.write(v);
    }
    if (request.params.top_p) |v| {
        try js.objectField("top_p");
        try js.write(v);
    }
    try js.endObject();
}

fn writeStringArray(js: *std.json.Stringify, items: []const []u8) std.Io.Writer.Error!void {
    try js.beginArray();
    for (items) |item| try js.write(item);
    try js.endArray();
}

// ---------------------------------------------------------------------------
// Stream decoding
// ---------------------------------------------------------------------------

/// What one SSE frame meant.
pub const Frame = union(enum) {
    /// Nothing to forward (heartbeat, metadata, unparsable payload).
    none,
    /// Text delta, borrowed from the arena passed to `frame`.
    text: []const u8,
    /// The provider says the stream is complete.
    end,
    /// The provider reported a failure inside the stream; borrowed message.
    provider_error: []const u8,
};

/// Accumulates the finish reason and usage that arrive in their own frames.
pub const StreamDecoder = struct {
    provider: Provider,
    finish_reason: ?FinishReason = null,
    usage: Usage = .{},

    pub fn init(provider: Provider) StreamDecoder {
        return .{ .provider = provider };
    }

    /// Decodes one SSE event. `arena` is scratch for this frame only:
    /// returned slices are invalid once the caller resets it.
    pub fn frame(
        self: *StreamDecoder,
        arena: Allocator,
        event: ?[]const u8,
        data: []const u8,
    ) Allocator.Error!Frame {
        switch (self.provider) {
            .openai, .openrouter, .llama_cpp => return self.openaiFrame(arena, data),
            .anthropic => return self.anthropicFrame(arena, event, data),
        }
    }

    fn openaiFrame(self: *StreamDecoder, arena: Allocator, data: []const u8) Allocator.Error!Frame {
        const trimmed = std.mem.trim(u8, data, " \t\r");
        if (std.mem.eql(u8, trimmed, "[DONE]")) return .end;
        const root = parseObject(arena, trimmed) orelse return .none;

        if (root.get("error")) |err| {
            return .{ .provider_error = errorMessage(err) };
        }
        self.readUsage(root.get("usage"), "prompt_tokens", "completion_tokens");

        const choices = root.get("choices") orelse return .none;
        if (choices != .array or choices.array.items.len == 0) return .none;
        const choice = choices.array.items[0];
        if (choice != .object) return .none;

        if (getString(choice.object.get("finish_reason"))) |reason|
            self.finish_reason = openaiFinishReason(reason);

        const delta = choice.object.get("delta") orelse return .none;
        if (delta != .object) return .none;
        const content = getString(delta.object.get("content")) orelse return .none;
        if (content.len == 0) return .none;
        return .{ .text = content };
    }

    fn anthropicFrame(
        self: *StreamDecoder,
        arena: Allocator,
        event: ?[]const u8,
        data: []const u8,
    ) Allocator.Error!Frame {
        const root = parseObject(arena, data) orelse return .none;
        // The `event:` line is authoritative; the payload's own `type` is the
        // fallback for servers that omit it.
        const kind = event orelse getString(root.get("type")) orelse return .none;

        if (std.mem.eql(u8, kind, "message_start")) {
            const message = root.get("message") orelse return .none;
            if (message != .object) return .none;
            self.readUsage(message.object.get("usage"), "input_tokens", "output_tokens");
            return .none;
        }
        if (std.mem.eql(u8, kind, "content_block_delta")) {
            const delta = root.get("delta") orelse return .none;
            if (delta != .object) return .none;
            // Only text deltas are forwarded; thinking/tool deltas are not
            // buffer text.
            const delta_type = getString(delta.object.get("type")) orelse "text_delta";
            if (!std.mem.eql(u8, delta_type, "text_delta")) return .none;
            const text = getString(delta.object.get("text")) orelse return .none;
            if (text.len == 0) return .none;
            return .{ .text = text };
        }
        if (std.mem.eql(u8, kind, "message_delta")) {
            if (root.get("delta")) |delta| {
                if (delta == .object) {
                    if (getString(delta.object.get("stop_reason"))) |reason|
                        self.finish_reason = anthropicFinishReason(reason);
                }
            }
            self.readUsage(root.get("usage"), "input_tokens", "output_tokens");
            return .none;
        }
        if (std.mem.eql(u8, kind, "message_stop")) return .end;
        if (std.mem.eql(u8, kind, "error")) {
            return .{ .provider_error = errorMessage(root.get("error") orelse .null) };
        }
        return .none;
    }

    fn readUsage(
        self: *StreamDecoder,
        value: ?std.json.Value,
        comptime prompt_field: []const u8,
        comptime completion_field: []const u8,
    ) void {
        const v = value orelse return;
        if (v != .object) return;
        if (getUint(v.object.get(prompt_field))) |n| self.usage.prompt_tokens = n;
        if (getUint(v.object.get(completion_field))) |n| self.usage.completion_tokens = n;
    }

    /// Usage is reported only when the provider actually sent numbers.
    pub fn reportedUsage(self: *const StreamDecoder) ?Usage {
        if (self.usage.prompt_tokens == null and self.usage.completion_tokens == null) return null;
        return self.usage;
    }
};

/// A complete non-streaming response.
pub const Completion = struct {
    text: []const u8,
    finish_reason: FinishReason,
    usage: ?Usage,
};

pub const ParseError = error{ MalformedResponse, OutOfMemory };

/// Parses a whole (non-streamed) provider response body. Returned text
/// borrows `arena`.
pub fn parseCompletion(arena: Allocator, provider: Provider, body: []const u8) ParseError!Completion {
    const root = parseObject(arena, body) orelse return error.MalformedResponse;
    var decoder = StreamDecoder.init(provider);
    switch (provider) {
        .openai, .openrouter, .llama_cpp => {
            decoder.readUsage(root.get("usage"), "prompt_tokens", "completion_tokens");
            const choices = root.get("choices") orelse return error.MalformedResponse;
            if (choices != .array or choices.array.items.len == 0) return error.MalformedResponse;
            const choice = choices.array.items[0];
            if (choice != .object) return error.MalformedResponse;
            const message = choice.object.get("message") orelse return error.MalformedResponse;
            if (message != .object) return error.MalformedResponse;
            const text = getString(message.object.get("content")) orelse return error.MalformedResponse;
            return .{
                .text = text,
                .finish_reason = if (getString(choice.object.get("finish_reason"))) |r|
                    openaiFinishReason(r)
                else
                    .stop,
                .usage = decoder.reportedUsage(),
            };
        },
        .anthropic => {
            decoder.readUsage(root.get("usage"), "input_tokens", "output_tokens");
            const blocks = root.get("content") orelse return error.MalformedResponse;
            if (blocks != .array) return error.MalformedResponse;
            var text: std.ArrayList(u8) = .empty;
            for (blocks.array.items) |block| {
                if (block != .object) continue;
                const block_type = getString(block.object.get("type")) orelse continue;
                if (!std.mem.eql(u8, block_type, "text")) continue;
                try text.appendSlice(arena, getString(block.object.get("text")) orelse continue);
            }
            return .{
                .text = text.items,
                .finish_reason = if (getString(root.get("stop_reason"))) |r|
                    anthropicFinishReason(r)
                else
                    .stop,
                .usage = decoder.reportedUsage(),
            };
        },
    }
}

fn openaiFinishReason(reason: []const u8) FinishReason {
    if (std.mem.eql(u8, reason, "stop")) return .stop;
    if (std.mem.eql(u8, reason, "length")) return .length;
    if (std.mem.eql(u8, reason, "content_filter")) return .content_filter;
    return .other;
}

fn anthropicFinishReason(reason: []const u8) FinishReason {
    if (std.mem.eql(u8, reason, "end_turn")) return .stop;
    if (std.mem.eql(u8, reason, "stop_sequence")) return .stop;
    if (std.mem.eql(u8, reason, "max_tokens")) return .length;
    if (std.mem.eql(u8, reason, "refusal")) return .content_filter;
    return .other;
}

/// Best-effort human message out of a provider error value.
fn errorMessage(value: std.json.Value) []const u8 {
    switch (value) {
        .string => |s| return s,
        .object => |obj| {
            if (getString(obj.get("message"))) |m| return m;
            if (getString(obj.get("type"))) |t| return t;
            return "provider reported an error";
        },
        else => return "provider reported an error",
    }
}

fn parseObject(arena: Allocator, text: []const u8) ?std.json.ObjectMap {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{
        .max_value_len = std.math.maxInt(u32),
    }) catch return null;
    if (root != .object) return null;
    return root.object;
}

fn getString(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn getUint(value: ?std.json.Value) ?u64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| if (i < 0) null else @intCast(i),
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "url building: defaults, overrides, verbatim endpoints, rejects junk" {
    const cases = [_]struct { provider: Provider, base: ?[]const u8, want: []const u8 }{
        .{ .provider = .openai, .base = null, .want = "https://api.openai.com/v1/chat/completions" },
        .{ .provider = .anthropic, .base = null, .want = "https://api.anthropic.com/v1/messages" },
        .{ .provider = .openrouter, .base = null, .want = "https://openrouter.ai/api/v1/chat/completions" },
        .{ .provider = .llama_cpp, .base = null, .want = "http://127.0.0.1:8080/v1/chat/completions" },
        .{ .provider = .openai, .base = "http://127.0.0.1:9/", .want = "http://127.0.0.1:9/v1/chat/completions" },
        .{ .provider = .openai, .base = "http://h/v1/chat/completions", .want = "http://h/v1/chat/completions" },
        .{ .provider = .anthropic, .base = "https://gw.example/proxy", .want = "https://gw.example/proxy/v1/messages" },
    };
    for (cases) |case| {
        const url = try buildUrl(testing.allocator, case.provider, case.base);
        defer testing.allocator.free(url);
        try testing.expectEqualStrings(case.want, url);
    }
    const bad = [_][]const u8{ "", "/", "example.com", "ftp://example.com", "http://", "http://h?x=1", "http://h#f" };
    for (bad) |base| {
        try testing.expectError(error.InvalidBaseUrl, buildUrl(testing.allocator, .openai, base));
    }
}

test "headers carry the credential in the provider's own scheme, nowhere else" {
    var headers: Headers = .{};
    defer headers.deinit();

    try headers.build(.openai, "sk-abc");
    try testing.expectEqualStrings("authorization", headers.slice()[2].name);
    try testing.expectEqualStrings("Bearer sk-abc", headers.slice()[2].value);

    try headers.build(.anthropic, "sk-ant");
    var saw_x_api_key = false;
    for (headers.slice()) |h| {
        if (std.mem.eql(u8, h.name, "x-api-key")) {
            saw_x_api_key = true;
            try testing.expectEqualStrings("sk-ant", h.value);
        }
        try testing.expect(!std.ascii.eqlIgnoreCase(h.name, "authorization"));
    }
    try testing.expect(saw_x_api_key);

    // Unauthenticated provider sends no credential header at all.
    try headers.build(.llama_cpp, null);
    for (headers.slice()) |h| {
        try testing.expect(!std.ascii.eqlIgnoreCase(h.name, "authorization"));
        try testing.expect(!std.ascii.eqlIgnoreCase(h.name, "x-api-key"));
    }
    try testing.expectError(error.KeyTooLong, headers.build(.openai, "x" ** 600));
}

fn expectBody(request: *const Generate, want: []const u8) !void {
    const body = try buildBody(testing.allocator, request);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings(want, body);
}

test "openai body carries the chat shape; params appear only when set" {
    var messages = [_]protocol.Message{
        .{ .role = .system, .content = @constCast("sys") },
        .{ .role = .user, .content = @constCast("hi") },
    };
    var request: Generate = .{
        .id = 1,
        .provider = .openai,
        .model = @constCast("gpt-4o-mini"),
        .messages = &messages,
    };
    try expectBody(&request,
        \\{"model":"gpt-4o-mini","stream":true,"messages":[{"role":"system","content":"sys"},{"role":"user","content":"hi"}],"stream_options":{"include_usage":true}}
    );

    var stop = [_][]u8{@constCast("STOP")};
    request.params = .{ .max_tokens = 32, .temperature = 0.5, .stop = &stop };
    request.stream = false;
    try expectBody(&request,
        \\{"model":"gpt-4o-mini","stream":false,"messages":[{"role":"system","content":"sys"},{"role":"user","content":"hi"}],"max_tokens":32,"stop":["STOP"],"temperature":0.5}
    );

    // Local llama.cpp gets no OpenAI-only stream_options extension.
    request.provider = .llama_cpp;
    request.params = .{};
    request.stream = true;
    try expectBody(&request,
        \\{"model":"gpt-4o-mini","stream":true,"messages":[{"role":"system","content":"sys"},{"role":"user","content":"hi"}]}
    );
}

test "anthropic body hoists system messages and always sets max_tokens" {
    var messages = [_]protocol.Message{
        .{ .role = .system, .content = @constCast("first \"rule\"") },
        .{ .role = .user, .content = @constCast("hi") },
        .{ .role = .system, .content = @constCast("second\nrule") },
        .{ .role = .assistant, .content = @constCast("ok") },
    };
    var request: Generate = .{
        .id = 1,
        .provider = .anthropic,
        .model = @constCast("claude-sonnet-4"),
        .messages = &messages,
    };
    try expectBody(&request,
        \\{"model":"claude-sonnet-4","stream":true,"max_tokens":4096,"system":"first \"rule\"\n\nsecond\nrule","messages":[{"role":"user","content":"hi"},{"role":"assistant","content":"ok"}]}
    );

    var stop = [_][]u8{@constCast("END")};
    request.params = .{ .max_tokens = 7, .stop = &stop, .top_p = 0.25 };
    try expectBody(&request,
        \\{"model":"claude-sonnet-4","stream":true,"max_tokens":7,"system":"first \"rule\"\n\nsecond\nrule","messages":[{"role":"user","content":"hi"},{"role":"assistant","content":"ok"}],"stop_sequences":["END"],"top_p":0.25}
    );
}

/// Feeds a scripted event list through a decoder and returns the joined text.
fn decodeStream(
    events: []const [2][]const u8,
    decoder: *StreamDecoder,
    saw_end: *bool,
) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for (events) |event| {
        _ = arena_state.reset(.retain_capacity);
        const name: ?[]const u8 = if (event[0].len == 0) null else event[0];
        switch (try decoder.frame(arena_state.allocator(), name, event[1])) {
            .none => {},
            .text => |t| try text.appendSlice(testing.allocator, t),
            .end => saw_end.* = true,
            .provider_error => |m| {
                try text.appendSlice(testing.allocator, "ERR:");
                try text.appendSlice(testing.allocator, m);
            },
        }
    }
    return text.toOwnedSlice(testing.allocator);
}

test "openai deltas concatenate in order; usage and finish reason are captured" {
    var decoder = StreamDecoder.init(.openai);
    var saw_end = false;
    const text = try decodeStream(&.{
        .{ "", "{\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}" },
        .{ "", "{\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}" },
        .{ "", "{\"choices\":[{\"delta\":{\"content\":\", 世界\"}}]}" },
        .{ "", "{\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}" },
        .{ "", "{\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":9}}" },
        .{ "", "[DONE]" },
    }, &decoder, &saw_end);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Hello, 世界", text);
    try testing.expect(saw_end);
    try testing.expectEqual(FinishReason.length, decoder.finish_reason.?);
    try testing.expectEqual(@as(?u64, 5), decoder.reportedUsage().?.prompt_tokens);
    try testing.expectEqual(@as(?u64, 9), decoder.reportedUsage().?.completion_tokens);
}

test "anthropic event stream: text deltas only, stop reason and usage captured" {
    var decoder = StreamDecoder.init(.anthropic);
    var saw_end = false;
    const text = try decodeStream(&.{
        .{ "message_start", "{\"message\":{\"usage\":{\"input_tokens\":11}}}" },
        .{ "ping", "{\"type\":\"ping\"}" },
        .{ "content_block_start", "{\"content_block\":{\"type\":\"text\",\"text\":\"\"}}" },
        .{ "content_block_delta", "{\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}" },
        .{ "content_block_delta", "{\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hmm\"}}" },
        .{ "content_block_delta", "{\"delta\":{\"type\":\"text_delta\",\"text\":\" there\"}}" },
        .{ "content_block_stop", "{}" },
        .{ "message_delta", "{\"delta\":{\"stop_reason\":\"max_tokens\"},\"usage\":{\"output_tokens\":4}}" },
        .{ "message_stop", "{}" },
    }, &decoder, &saw_end);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Hi there", text);
    try testing.expect(saw_end);
    try testing.expectEqual(FinishReason.length, decoder.finish_reason.?);
    try testing.expectEqual(@as(?u64, 11), decoder.reportedUsage().?.prompt_tokens);
    try testing.expectEqual(@as(?u64, 4), decoder.reportedUsage().?.completion_tokens);
}

test "garbage payloads are ignored, in-stream provider errors are surfaced" {
    var decoder = StreamDecoder.init(.openai);
    var saw_end = false;
    const text = try decodeStream(&.{
        .{ "", "not json at all" },
        .{ "", "[1,2,3]" },
        .{ "", "{\"choices\":\"wrong type\"}" },
        .{ "", "{\"choices\":[{\"delta\":{\"content\":42}}]}" },
        .{ "", "{\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}" },
        .{ "", "{\"error\":{\"message\":\"rate limited\",\"type\":\"rate_limit\"}}" },
    }, &decoder, &saw_end);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("okERR:rate limited", text);
    try testing.expect(!saw_end);
    try testing.expectEqual(@as(?Usage, null), decoder.reportedUsage());

    var anth = StreamDecoder.init(.anthropic);
    const anth_text = try decodeStream(&.{
        .{ "", "}{" },
        .{ "error", "{\"error\":{\"type\":\"overloaded_error\"}}" },
    }, &anth, &saw_end);
    defer testing.allocator.free(anth_text);
    try testing.expectEqualStrings("ERR:overloaded_error", anth_text);
}

test "non-streamed responses parse for both dialects" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const openai = try parseCompletion(arena, .openai,
        \\{"choices":[{"message":{"role":"assistant","content":"full text"},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2}}
    );
    try testing.expectEqualStrings("full text", openai.text);
    try testing.expectEqual(FinishReason.stop, openai.finish_reason);
    try testing.expectEqual(@as(?u64, 2), openai.usage.?.completion_tokens);

    const anthropic = try parseCompletion(arena, .anthropic,
        \\{"content":[{"type":"text","text":"a"},{"type":"thinking","thinking":"skip"},{"type":"text","text":"b"}],"stop_reason":"end_turn","usage":{"input_tokens":1}}
    );
    try testing.expectEqualStrings("ab", anthropic.text);
    try testing.expectEqual(FinishReason.stop, anthropic.finish_reason);
    try testing.expectEqual(@as(?u64, 1), anthropic.usage.?.prompt_tokens);

    for ([_][]const u8{ "nope", "{}", "{\"choices\":[]}", "{\"choices\":[{}]}" }) |bad| {
        try testing.expectError(error.MalformedResponse, parseCompletion(arena, .openai, bad));
    }
    try testing.expectError(error.MalformedResponse, parseCompletion(arena, .anthropic, "{}"));
}
