//! provider — endpoint, request body, headers, and delta decoding per provider.
//!
//! Five providers, three wire dialects:
//! - OpenAI chat completions (`openai`, `openrouter`, `llama_cpp`).
//! - Anthropic Messages (`anthropic`), with API-key or Claude OAuth headers.
//! - OpenAI Codex Responses (`chatgpt`) for ChatGPT subscription login.
//!
//! Provider, model and base URL always come from the request; defaults apply
//! only when `base_url` is absent. Credentials are injected only into headers.
//! Frame decoding is stateful because finish reason and usage arrive separately.
//! Unparsable SSE payloads are ignored; every request still produces one
//! terminal sidecar message.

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
/// Recent Claude Code client version used when the installed one cannot be
/// probed. The OAuth backend refuses models newer than the claimed client.
pub const claude_code_version = "2.1.337";
/// OpenAI Codex wire version used by the ChatGPT subscription backend. The
/// backend refuses models newer than the claimed client version, so callers
/// pass the installed one when it is known.
pub const codex_client_version = "0.174.0";

pub fn defaultBaseUrl(provider: Provider) []const u8 {
    return switch (provider) {
        .openai => "https://api.openai.com",
        .anthropic => "https://api.anthropic.com",
        .openrouter => "https://openrouter.ai/api",
        .chatgpt => "https://chatgpt.com/backend-api",
        .llama_cpp => "http://127.0.0.1:8080",
    };
}

pub fn endpointPath(provider: Provider) []const u8 {
    return switch (provider) {
        .anthropic => "/v1/messages",
        .chatgpt => "/codex/responses",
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

/// Longest supported bearer value. ChatGPT access tokens are JWTs and are
/// substantially larger than API keys.
pub const max_auth_bytes = 8192;

/// Request headers for one provider call. Owns backing storage for formatted
/// values, so it must outlive the request.
pub const Headers = struct {
    auth_buf: [max_auth_bytes]u8 = undefined,
    routing_buf: [512]u8 = undefined,
    ua_buf: [128]u8 = undefined,
    storage: [12]std.http.Header = undefined,
    len: usize = 0,
    /// Set as `std.http.Request.Headers.user_agent` (an override), never as
    /// an extra header: the HTTP client always emits its own default first,
    /// and a second `user-agent` line leaves the server reading Zig's.
    user_agent: ?[]const u8 = null,

    pub const BuildError = error{KeyTooLong};

    pub fn build(
        self: *Headers,
        provider: Provider,
        credential: ?[]const u8,
        oauth: bool,
        account_id: ?[]const u8,
        model: []const u8,
        client_version: ?[]const u8,
    ) BuildError!void {
        self.len = 0;
        self.user_agent = null;
        self.push(.{ .name = "content-type", .value = "application/json" });
        self.push(.{ .name = "accept", .value = if (provider == .anthropic and oauth) "application/json" else "text/event-stream" });
        switch (provider) {
            .anthropic => {
                self.push(.{ .name = "anthropic-version", .value = anthropic_version });
                if (oauth) {
                    const version = client_version orelse claude_code_version;
                    self.push(.{ .name = "anthropic-beta", .value = "oauth-2025-04-20" });
                    self.push(.{ .name = "anthropic-dangerous-direct-browser-access", .value = "true" });
                    self.push(.{ .name = "x-app", .value = "cli" });
                    self.user_agent = std.fmt.bufPrint(&self.ua_buf, "claude-cli/{s} (external, cli)", .{version}) catch return error.KeyTooLong;
                }
                if (credential) |token| {
                    if (oauth) {
                        const value = std.fmt.bufPrint(&self.auth_buf, "Bearer {s}", .{token}) catch return error.KeyTooLong;
                        self.push(.{ .name = "authorization", .value = value });
                    } else {
                        if (token.len > max_auth_bytes) return error.KeyTooLong;
                        @memcpy(self.auth_buf[0..token.len], token);
                        self.push(.{ .name = "x-api-key", .value = self.auth_buf[0..token.len] });
                    }
                }
            },
            .chatgpt => {
                const version = client_version orelse codex_client_version;
                if (credential) |token| {
                    const value = std.fmt.bufPrint(&self.auth_buf, "Bearer {s}", .{token}) catch return error.KeyTooLong;
                    self.push(.{ .name = "authorization", .value = value });
                }
                if (account_id) |account| self.push(.{ .name = "chatgpt-account-id", .value = account });
                self.push(.{ .name = "openai-beta", .value = "responses=experimental" });
                self.push(.{ .name = "originator", .value = "codex_cli_rs" });
                self.push(.{ .name = "version", .value = version });
                self.user_agent = std.fmt.bufPrint(&self.ua_buf, "nitro/{s}", .{version}) catch return error.KeyTooLong;
                const route = std.fmt.bufPrint(&self.routing_buf, "model={s}", .{model}) catch return error.KeyTooLong;
                self.push(.{ .name = "x-codex-routing-hint", .value = route });
            },
            .openai, .openrouter, .llama_cpp => if (credential) |key| {
                const value = std.fmt.bufPrint(&self.auth_buf, "Bearer {s}", .{key}) catch return error.KeyTooLong;
                self.push(.{ .name = "authorization", .value = value });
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

    pub fn deinit(self: *Headers) void {
        @memset(&self.auth_buf, 0);
        @memset(&self.routing_buf, 0);
        @memset(&self.ua_buf, 0);
        self.len = 0;
        self.user_agent = null;
    }
};

// ---------------------------------------------------------------------------
// Request body
// ---------------------------------------------------------------------------

/// Renders the provider request body for `request`. Caller owns the result.
pub fn buildBody(gpa: Allocator, request: *const Generate, oauth: bool) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    // The only way an Allocating writer fails is allocation.
    writeBody(&out.writer, request, oauth) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeBody(w: *std.Io.Writer, request: *const Generate, oauth: bool) std.Io.Writer.Error!void {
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

            var system_count: usize = if (oauth) 1 else 0;
            for (request.messages) |message| {
                if (message.role == .system) system_count += 1;
            }
            if (system_count > 0) {
                try js.objectField("system");
                try js.beginWriteRaw();
                try w.writeByte('"');
                var written: usize = 0;
                if (oauth) {
                    try std.json.Stringify.encodeJsonStringChars("You are Claude Code, Anthropic's official CLI for Claude.", .{}, w);
                    written = 1;
                }
                for (request.messages) |message| {
                    if (message.role != .system) continue;
                    if (written > 0) try std.json.Stringify.encodeJsonStringChars("\n\n", .{}, w);
                    try std.json.Stringify.encodeJsonStringChars(message.content, .{}, w);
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
        .chatgpt => {
            try js.objectField("store");
            try js.write(false);
            try js.objectField("input");
            try js.beginArray();
            for (request.messages) |message| {
                try js.beginObject();
                try js.objectField("type");
                try js.write("message");
                try js.objectField("role");
                try js.write(if (message.role == .system) "developer" else @tagName(message.role));
                try js.objectField("content");
                try js.beginArray();
                try js.beginObject();
                try js.objectField("type");
                try js.write(if (message.role == .assistant) "output_text" else "input_text");
                try js.objectField("text");
                try js.write(message.content);
                try js.endObject();
                try js.endArray();
                try js.endObject();
            }
            try js.endArray();
            try js.objectField("include");
            try js.beginArray();
            try js.write("reasoning.encrypted_content");
            try js.endArray();
        },
        .openai, .openrouter, .llama_cpp => {
            try js.objectField("messages");
            try js.beginArray();
            for (request.messages) |message| {
                try js.beginObject();
                try js.objectField("role");
                try js.write(message.role);
                try js.objectField("content");
                try js.write(message.content);
                try js.endObject();
            }
            try js.endArray();
            if (request.params.max_tokens) |value| {
                try js.objectField("max_tokens");
                try js.write(value);
            }
            if (request.params.stop.len > 0) {
                try js.objectField("stop");
                try writeStringArray(&js, request.params.stop);
            }
            if (request.stream and request.provider != .llama_cpp) {
                try js.objectField("stream_options");
                try js.beginObject();
                try js.objectField("include_usage");
                try js.write(true);
                try js.endObject();
            }
        },
    }
    if (request.provider != .chatgpt) {
        if (request.params.temperature) |value| {
            try js.objectField("temperature");
            try js.write(value);
        }
        if (request.params.top_p) |value| {
            try js.objectField("top_p");
            try js.write(value);
        }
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
            .chatgpt => return self.chatgptFrame(arena, data),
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

    fn chatgptFrame(self: *StreamDecoder, arena: Allocator, data: []const u8) Allocator.Error!Frame {
        const trimmed = std.mem.trim(u8, data, " \t\r");
        if (std.mem.eql(u8, trimmed, "[DONE]")) return .end;
        const root = parseObject(arena, trimmed) orelse return .none;
        const kind = getString(root.get("type")) orelse return .none;
        if (std.mem.eql(u8, kind, "response.output_text.delta")) {
            const text = getString(root.get("delta")) orelse return .none;
            return if (text.len == 0) .none else .{ .text = text };
        }
        if (std.mem.eql(u8, kind, "response.completed")) {
            if (root.get("response")) |response| {
                if (response == .object) self.readUsage(response.object.get("usage"), "input_tokens", "output_tokens");
            }
            self.finish_reason = .stop;
            return .end;
        }
        if (std.mem.eql(u8, kind, "response.failed") or std.mem.eql(u8, kind, "error")) {
            return .{ .provider_error = errorMessage(root.get("error") orelse .null) };
        }
        return .none;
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
                .finish_reason = if (getString(choice.object.get("finish_reason"))) |reason| openaiFinishReason(reason) else .stop,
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
                .finish_reason = if (getString(root.get("stop_reason"))) |reason| anthropicFinishReason(reason) else .stop,
                .usage = decoder.reportedUsage(),
            };
        },
        .chatgpt => {
            decoder.readUsage(root.get("usage"), "input_tokens", "output_tokens");
            const output = root.get("output") orelse return error.MalformedResponse;
            if (output != .array) return error.MalformedResponse;
            var text: std.ArrayList(u8) = .empty;
            for (output.array.items) |item| {
                if (item != .object) continue;
                const content = item.object.get("content") orelse continue;
                if (content != .array) continue;
                for (content.array.items) |part| {
                    if (part != .object) continue;
                    if (!std.mem.eql(u8, getString(part.object.get("type")) orelse "", "output_text")) continue;
                    try text.appendSlice(arena, getString(part.object.get("text")) orelse continue);
                }
            }
            if (text.items.len == 0) return error.MalformedResponse;
            return .{ .text = text.items, .finish_reason = .stop, .usage = decoder.reportedUsage() };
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
        .{ .provider = .chatgpt, .base = null, .want = "https://chatgpt.com/backend-api/codex/responses" },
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

    try headers.build(.openai, "sk-abc", false, null, "gpt", null);
    try testing.expectEqualStrings("authorization", headers.slice()[2].name);
    try testing.expectEqualStrings("Bearer sk-abc", headers.slice()[2].value);

    try headers.build(.anthropic, "sk-ant", false, null, "claude", null);
    var saw_x_api_key = false;
    for (headers.slice()) |header| {
        if (std.mem.eql(u8, header.name, "x-api-key")) {
            saw_x_api_key = true;
            try testing.expectEqualStrings("sk-ant", header.value);
        }
        try testing.expect(!std.ascii.eqlIgnoreCase(header.name, "authorization"));
    }
    try testing.expect(saw_x_api_key);

    try headers.build(.anthropic, "sk-ant-oat-test", true, null, "claude", "2.1.337");
    try testing.expect(std.mem.indexOf(u8, headers.slice()[headers.slice().len - 1].value, "sk-ant-oat-test") != null);
    var saw_agent = false;
    for (headers.slice()) |header| {
        if (std.mem.eql(u8, header.name, "user-agent")) {
            saw_agent = true;
        }
    }
    // The user agent is a typed override, not an extra header: std.http
    // always emits its own default first, so a second line would win for
    // servers that read the first.
    try testing.expect(!saw_agent);
    try testing.expectEqualStrings("claude-cli/2.1.337 (external, cli)", headers.user_agent.?);
    try headers.build(.chatgpt, "jwt", true, "acct", "gpt-5", "0.174.0");
    var saw_account = false;
    var saw_version = false;
    for (headers.slice()) |header| {
        if (std.mem.eql(u8, header.name, "chatgpt-account-id")) saw_account = true;
        if (std.mem.eql(u8, header.name, "version")) {
            saw_version = true;
            try testing.expectEqualStrings("0.174.0", header.value);
        }
    }
    try testing.expect(saw_account);
    try testing.expect(saw_version);

    try headers.build(.llama_cpp, null, false, null, "local", null);
    for (headers.slice()) |header| {
        try testing.expect(!std.ascii.eqlIgnoreCase(header.name, "authorization"));
        try testing.expect(!std.ascii.eqlIgnoreCase(header.name, "x-api-key"));
    }
    try testing.expectError(error.KeyTooLong, headers.build(.openai, &@as([9000]u8, @splat('x')), false, null, "gpt", null));
}

fn expectBody(request: *const Generate, oauth: bool, want: []const u8) !void {
    const body = try buildBody(testing.allocator, request, oauth);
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
    try expectBody(&request, false,
        \\{"model":"gpt-4o-mini","stream":true,"messages":[{"role":"system","content":"sys"},{"role":"user","content":"hi"}],"stream_options":{"include_usage":true}}
    );

    var stop = [_][]u8{@constCast("STOP")};
    request.params = .{ .max_tokens = 32, .temperature = 0.5, .stop = &stop };
    request.stream = false;
    try expectBody(&request, false,
        \\{"model":"gpt-4o-mini","stream":false,"messages":[{"role":"system","content":"sys"},{"role":"user","content":"hi"}],"max_tokens":32,"stop":["STOP"],"temperature":0.5}
    );

    // Local llama.cpp gets no OpenAI-only stream_options extension.
    request.provider = .llama_cpp;
    request.params = .{};
    request.stream = true;
    try expectBody(&request, false,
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
    try expectBody(&request, false,
        \\{"model":"claude-sonnet-4","stream":true,"max_tokens":4096,"system":"first \"rule\"\n\nsecond\nrule","messages":[{"role":"user","content":"hi"},{"role":"assistant","content":"ok"}]}
    );

    var stop = [_][]u8{@constCast("END")};
    request.params = .{ .max_tokens = 7, .stop = &stop, .top_p = 0.25 };
    try expectBody(&request, false,
        \\{"model":"claude-sonnet-4","stream":true,"max_tokens":7,"system":"first \"rule\"\n\nsecond\nrule","messages":[{"role":"user","content":"hi"},{"role":"assistant","content":"ok"}],"stop_sequences":["END"],"top_p":0.25}
    );
}

test "ChatGPT body uses Codex Responses input and ignores rejected sampling params" {
    var messages = [_]protocol.Message{
        .{ .role = .system, .content = @constCast("edit only") },
        .{ .role = .user, .content = @constCast("hello") },
    };
    var request: Generate = .{
        .id = 1,
        .provider = .chatgpt,
        .model = @constCast("gpt-5"),
        .messages = &messages,
        .params = .{ .temperature = 0.2, .top_p = 0.5 },
    };
    try expectBody(&request, true,
        \\{"model":"gpt-5","stream":true,"store":false,"input":[{"type":"message","role":"developer","content":[{"type":"input_text","text":"edit only"}]},{"type":"message","role":"user","content":[{"type":"input_text","text":"hello"}]}],"include":["reasoning.encrypted_content"]}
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

test "ChatGPT Responses deltas and completion usage decode" {
    var decoder = StreamDecoder.init(.chatgpt);
    var saw_end = false;
    const text = try decodeStream(&.{
        .{ "", "{\"type\":\"response.created\"}" },
        .{ "", "{\"type\":\"response.output_text.delta\",\"delta\":\"Hello\"}" },
        .{ "", "{\"type\":\"response.output_text.delta\",\"delta\":\" Codex\"}" },
        .{ "", "{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":8,\"output_tokens\":2}}}" },
    }, &decoder, &saw_end);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Hello Codex", text);
    try testing.expect(saw_end);
    try testing.expectEqual(@as(?u64, 8), decoder.reportedUsage().?.prompt_tokens);
    try testing.expectEqual(@as(?u64, 2), decoder.reportedUsage().?.completion_tokens);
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

    const chatgpt = try parseCompletion(arena, .chatgpt,
        \\{"output":[{"type":"message","content":[{"type":"output_text","text":"Codex answer"}]}],"usage":{"input_tokens":4,"output_tokens":2}}
    );
    try testing.expectEqualStrings("Codex answer", chatgpt.text);
    try testing.expectEqual(@as(?u64, 2), chatgpt.usage.?.completion_tokens);

    for ([_][]const u8{ "nope", "{}", "{\"choices\":[]}", "{\"choices\":[{}]}" }) |bad| {
        try testing.expectError(error.MalformedResponse, parseCompletion(arena, .openai, bad));
    }
    try testing.expectError(error.MalformedResponse, parseCompletion(arena, .anthropic, "{}"));
}
