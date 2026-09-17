//! Browser OAuth and durable credential storage for nitro's AI providers.
//!
//! `nitro login` forwards here so OAuth networking stays in the sidecar, per
//! Core Decision #9. Login starts a loopback callback before opening the
//! provider website, uses PKCE-S256, validates state where the provider returns
//! it, exchanges the code, and atomically stores mode-0600 credentials under
//! `$XDG_CONFIG_HOME/nitro/auth.json` (or `$NITRO_AUTH_FILE`). OAuth access
//! tokens are refreshed before expiry when the sidecar starts. Secret bytes are
//! wiped before their backing allocations are released and never printed.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const env_auth_file = "NITRO_AUTH_FILE";
pub const max_store_bytes: usize = 256 * 1024;
const callback_timeout_ms: i32 = 5 * 60 * 1000;
const max_token_response_bytes: usize = 1024 * 1024;

const openai_client_id = "app_EMoamEEZ73f0CkXaXp7hrann";
const anthropic_client_id = "9d1c250a-e61b-44d9-88ed-5944d1962f5e";
const claude_user_agent = "claude-cli/2.1.257 (external, cli)";

pub const Env = struct {
    ctx: ?*anyopaque = null,
    getFn: *const fn (ctx: ?*anyopaque, name: []const u8) ?[]const u8,

    pub fn get(self: Env, name: []const u8) ?[]const u8 {
        const raw = self.getFn(self.ctx, name) orelse return null;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        return if (trimmed.len == 0) null else trimmed;
    }
};

pub fn processEnv(environ: *const std.process.Environ) Env {
    return .{ .ctx = @constCast(environ), .getFn = processGet };
}

/// Windows variant: the raw Environ block is WTF-16 (PEB) with no byte view,
/// so copy it into a Map once and serve lookups from that. The returned map
/// is heap-allocated and intentionally never freed — the sidecar process is
/// short-lived.
pub fn processEnvOwned(environ: *const std.process.Environ, gpa: Allocator) !Env {
    const map = try gpa.create(std.process.Environ.Map);
    errdefer gpa.destroy(map);
    map.* = try std.process.Environ.createMap(environ.*, gpa);
    return .{ .ctx = map, .getFn = processGetMap };
}

fn processGet(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
    const environ: *const std.process.Environ = @ptrCast(@alignCast(ctx.?));
    return environ.getPosix(name);
}

fn processGetMap(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
    const map: *const std.process.Environ.Map = @ptrCast(@alignCast(ctx.?));
    return map.get(name);
}

pub const LoginProvider = enum {
    openrouter,
    chatgpt,
    anthropic,

    pub fn parse(name: []const u8) ?LoginProvider {
        if (std.mem.eql(u8, name, "openrouter")) return .openrouter;
        if (std.mem.eql(u8, name, "chatgpt") or std.mem.eql(u8, name, "openai")) return .chatgpt;
        if (std.mem.eql(u8, name, "claude") or std.mem.eql(u8, name, "anthropic")) return .anthropic;
        return null;
    }

    pub fn displayName(self: LoginProvider) []const u8 {
        return switch (self) {
            .openrouter => "OpenRouter",
            .chatgpt => "ChatGPT",
            .anthropic => "Claude",
        };
    }
};

pub const Credential = struct {
    access_token: []const u8,
    refresh_token: ?[]const u8 = null,
    expires_at_ms: ?i64 = null,
    account_id: ?[]const u8 = null,
};

const FileStore = struct {
    version: u32 = 1,
    openrouter: ?Credential = null,
    chatgpt: ?Credential = null,
    anthropic: ?Credential = null,
};

pub const StoreError = error{
    AuthStoreMalformed,
    AuthStoreUnsupported,
    MissingHome,
    OutOfMemory,
};

pub const Store = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    path: []u8,
    data: FileStore = .{},

    pub fn load(gpa: Allocator, io: std.Io, env: Env) !Store {
        const path = resolvePath(gpa, env) catch |err| switch (err) {
            error.MissingHome => try gpa.dupe(u8, ""),
            else => return err,
        };
        var self: Store = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .path = path,
        };
        errdefer self.deinit();
        if (self.path.len == 0) return self;

        const bytes = std.Io.Dir.cwd().readFileAlloc(io, self.path, gpa, .limited(max_store_bytes)) catch |err| switch (err) {
            error.FileNotFound => return self,
            else => return err,
        };
        defer {
            @memset(bytes, 0);
            gpa.free(bytes);
        }
        self.data = std.json.parseFromSliceLeaky(FileStore, self.arena.allocator(), bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return error.AuthStoreMalformed;
        if (self.data.version != 1) return error.AuthStoreUnsupported;
        return self;
    }

    pub fn deinit(self: *Store) void {
        wipeCredential(self.data.openrouter);
        wipeCredential(self.data.chatgpt);
        wipeCredential(self.data.anthropic);
        self.arena.deinit();
        self.gpa.free(self.path);
        self.* = undefined;
    }

    pub fn get(self: *const Store, provider: LoginProvider) ?Credential {
        return switch (provider) {
            .openrouter => self.data.openrouter,
            .chatgpt => self.data.chatgpt,
            .anthropic => self.data.anthropic,
        };
    }

    pub fn usable(self: *const Store, provider: LoginProvider) ?Credential {
        const credential = self.get(provider) orelse return null;
        if (credential.access_token.len == 0) return null;
        if (credential.expires_at_ms) |expires| {
            if (expires <= realTimeMs()) return null;
        }
        return credential;
    }

    pub fn set(self: *Store, provider: LoginProvider, credential: Credential) !void {
        const stored: Credential = .{
            .access_token = try self.arena.allocator().dupe(u8, credential.access_token),
            .refresh_token = if (credential.refresh_token) |value| try self.arena.allocator().dupe(u8, value) else null,
            .expires_at_ms = credential.expires_at_ms,
            .account_id = if (credential.account_id) |value| try self.arena.allocator().dupe(u8, value) else null,
        };
        const destination = self.slot(provider);
        wipeCredential(destination.*);
        destination.* = stored;
    }

    pub fn remove(self: *Store, provider: LoginProvider) void {
        const destination = self.slot(provider);
        wipeCredential(destination.*);
        destination.* = null;
    }

    pub fn save(self: *Store, io: std.Io) !void {
        if (self.path.len == 0) return error.MissingHome;
        var bytes: std.Io.Writer.Allocating = .init(self.gpa);
        defer {
            @memset(bytes.written(), 0);
            bytes.deinit();
        }
        try std.json.Stringify.value(self.data, .{ .whitespace = .indent_2 }, &bytes.writer);
        try bytes.writer.writeByte('\n');

        var file = try std.Io.Dir.cwd().createFileAtomic(io, self.path, .{
            .permissions = privatePermissions(),
            .make_path = true,
            .replace = true,
        });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, bytes.written());
        try file.file.sync(io);
        try file.replace(io);
    }

    fn slot(self: *Store, provider: LoginProvider) *?Credential {
        return switch (provider) {
            .openrouter => &self.data.openrouter,
            .chatgpt => &self.data.chatgpt,
            .anthropic => &self.data.anthropic,
        };
    }
};

fn wipeCredential(maybe: ?Credential) void {
    const credential = maybe orelse return;
    @memset(@constCast(credential.access_token), 0);
    if (credential.refresh_token) |value| @memset(@constCast(value), 0);
    if (credential.account_id) |value| @memset(@constCast(value), 0);
}

fn privatePermissions() std.Io.File.Permissions {
    if (@import("builtin").os.tag == .windows) return .default_file;
    if (std.posix.mode_t != u0) return .fromMode(0o600);
    return .default_file;
}

fn resolvePath(gpa: Allocator, env: Env) ![]u8 {
    if (env.get(env_auth_file)) |path| return gpa.dupe(u8, path);
    if (env.get("XDG_CONFIG_HOME")) |root|
        return std.fs.path.join(gpa, &.{ root, "nitro", "auth.json" });
    const home = env.get("HOME") orelse return error.MissingHome;
    return std.fs.path.join(gpa, &.{ home, ".config", "nitro", "auth.json" });
}

const OAuthConfig = struct {
    provider: LoginProvider,
    authorize_url: []const u8,
    token_url: []const u8,
    client_id: ?[]const u8,
    scopes: []const []const u8,
    port: u16,
    callback_path: []const u8,
    exact_port: bool = false,
    validates_state: bool = true,
    expiry_skew_ms: i64 = 60 * std.time.ms_per_s,
};

fn configFor(provider: LoginProvider) OAuthConfig {
    return switch (provider) {
        .openrouter => .{
            .provider = provider,
            .authorize_url = "https://openrouter.ai/auth",
            .token_url = "https://openrouter.ai/api/v1/auth/keys",
            .client_id = null,
            .scopes = &.{},
            .port = 54549,
            .callback_path = "/callback",
            .validates_state = false,
            .expiry_skew_ms = 0,
        },
        .chatgpt => .{
            .provider = provider,
            .authorize_url = "https://auth.openai.com/oauth/authorize",
            .token_url = "https://auth.openai.com/oauth/token",
            .client_id = openai_client_id,
            .scopes = &.{ "openid", "profile", "email", "offline_access", "api.connectors.read", "api.connectors.invoke" },
            .port = 1455,
            .callback_path = "/auth/callback",
            .exact_port = true,
            .expiry_skew_ms = 0,
        },
        .anthropic => .{
            .provider = provider,
            .authorize_url = "https://claude.ai/oauth/authorize",
            .token_url = "https://api.anthropic.com/v1/oauth/token",
            .client_id = anthropic_client_id,
            .scopes = &.{ "org:create_api_key", "user:profile", "user:inference", "user:sessions:claude_code", "user:mcp_servers", "user:file_upload" },
            .port = 54545,
            .callback_path = "/callback",
            .expiry_skew_ms = 5 * 60 * std.time.ms_per_s,
        },
    };
}

const Pkce = struct {
    verifier: [43]u8,
    challenge: [43]u8,
    state: [43]u8,

    fn create(io: std.Io) !Pkce {
        var verifier_seed: [32]u8 = undefined;
        defer @memset(&verifier_seed, 0);
        var state_seed: [32]u8 = undefined;
        defer @memset(&state_seed, 0);
        try io.randomSecure(&verifier_seed);
        try io.randomSecure(&state_seed);
        var result: Pkce = undefined;
        _ = std.base64.url_safe_no_pad.Encoder.encode(&result.verifier, &verifier_seed);
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        defer @memset(&digest, 0);
        std.crypto.hash.sha2.Sha256.hash(&result.verifier, &digest, .{});
        _ = std.base64.url_safe_no_pad.Encoder.encode(&result.challenge, &digest);
        _ = std.base64.url_safe_no_pad.Encoder.encode(&result.state, &state_seed);
        return result;
    }

    fn wipe(self: *Pkce) void {
        @memset(&self.verifier, 0);
        @memset(&self.challenge, 0);
        @memset(&self.state, 0);
    }
};

pub fn login(gpa: Allocator, io: std.Io, env: Env, child_env: *const std.process.Environ.Map, provider: LoginProvider) !void {
    const config = configFor(provider);
    var listener = try listenCallback(io, config.port, config.exact_port);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    const redirect_uri = try std.fmt.allocPrint(gpa, "http://localhost:{d}{s}", .{ port, config.callback_path });
    defer gpa.free(redirect_uri);

    var pkce = try Pkce.create(io);
    defer pkce.wipe();
    const auth_url = try buildAuthorizeUrl(gpa, config, redirect_uri, &pkce);
    defer gpa.free(auth_url);

    std.debug.print("Opening {s} sign-in in your browser.\nIf it does not open, visit:\n{s}\n", .{ provider.displayName(), auth_url });
    openBrowser(io, child_env, auth_url) catch |err|
        std.debug.print("Could not open the browser ({s}); use the URL above.\n", .{@errorName(err)});

    const code = try waitForCode(gpa, io, &listener, config.callback_path, if (config.validates_state) &pkce.state else null);
    defer {
        @memset(code, 0);
        gpa.free(code);
    }
    var token = try exchangeCode(gpa, io, config, redirect_uri, &pkce, code);
    defer token.deinit();

    var store = try Store.load(gpa, io, env);
    defer store.deinit();
    try store.set(provider, token.credential());
    try store.save(io);
    std.debug.print("Signed in to {s}. Credentials saved to {s}.\n", .{ provider.displayName(), store.path });
}

pub fn logout(gpa: Allocator, io: std.Io, env: Env, provider: LoginProvider) !void {
    var store = try Store.load(gpa, io, env);
    defer store.deinit();
    store.remove(provider);
    try store.save(io);
    std.debug.print("Signed out of {s}.\n", .{provider.displayName()});
}

pub fn status(gpa: Allocator, io: std.Io, env: Env) !void {
    var store = try Store.load(gpa, io, env);
    defer store.deinit();
    for ([_]LoginProvider{ .openrouter, .chatgpt, .anthropic }) |provider| {
        const state: []const u8 = if (store.usable(provider) != null) "signed in" else if (store.get(provider) != null) "expired" else "signed out";
        std.debug.print("{s}: {s}\n", .{ provider.displayName(), state });
    }
}

/// Refreshes an expiring OAuth record. Returns true only when the store changed.
/// Callers may treat a refresh failure as one unavailable provider rather than
/// preventing unrelated providers from starting.
pub fn refreshIfNeeded(gpa: Allocator, io: std.Io, store: *Store, provider: LoginProvider) !bool {
    if (provider == .openrouter) return false;
    const current = store.get(provider) orelse return false;
    const expires = current.expires_at_ms orelse return false;
    if (expires > realTimeMs()) return false;
    const refresh_token = current.refresh_token orelse return error.RefreshTokenMissing;
    var token = try exchangeRefresh(gpa, io, configFor(provider), refresh_token, current.account_id);
    defer token.deinit();
    try store.set(provider, token.credential());
    return true;
}

fn listenCallback(io: std.Io, preferred_port: u16, exact: bool) !std.Io.net.Server {
    const preferred = try std.Io.net.IpAddress.parseIp4("127.0.0.1", preferred_port);
    return preferred.listen(io, .{ .reuse_address = true }) catch |err| {
        if (exact) return err;
        const fallback = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        return fallback.listen(io, .{ .reuse_address = true });
    };
}

fn openBrowser(io: std.Io, child_env: *const std.process.Environ.Map, url: []const u8) !void {
    const argv: []const []const u8 = if (@import("builtin").os.tag == .windows)
        // Explorer delegates HTTP(S) URLs to the user's default browser.
        &.{ "explorer.exe", url }
    else
        &.{ "xdg-open", url };
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = child_env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.BrowserOpenFailed,
        else => return error.BrowserOpenFailed,
    }
}

/// One blocking accept, run in a helper thread: std.Io sockets on Windows
/// are raw AFD handles on which WaitForSingleObject, WSAPoll and select all
/// fail (the NT-native socket layer bypasses winsock), so there is no
/// readiness API with a timeout — the timeout is enforced by the caller.
extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;

const AcceptSlot = struct {
    stream: ?std.Io.net.Stream = null,
    done: std.atomic.Value(bool) = .init(false),
};
fn acceptOnce(io: std.Io, listener: *std.Io.net.Server, slot: *AcceptSlot) void {
    slot.stream = listener.accept(io) catch null;
    slot.done.store(true, .release);
}

fn waitForCode(gpa: Allocator, io: std.Io, listener: *std.Io.net.Server, callback_path: []const u8, expected_state: ?*const [43]u8) ![]u8 {
    const deadline = realTimeMs() + callback_timeout_ms;
    while (true) {
        const remaining = deadline - realTimeMs();
        if (remaining <= 0) return error.LoginTimedOut;
        var slot: AcceptSlot = .{};
        var helper: std.Thread = undefined;
        if (@import("builtin").os.tag == .windows) {
            helper = std.Thread.spawn(.{}, acceptOnce, .{ io, listener, &slot }) catch
                return error.LoginTimedOut;
            while (!slot.done.load(.acquire)) {
                if (realTimeMs() >= deadline) {
                    // Wake the blocking AFD accept with one loopback
                    // connection before joining. The helper borrows this
                    // stack's listener and slot, so it must never outlive us.
                    var wake_addr = listener.socket.address;
                    if (std.Io.net.IpAddress.connect(&wake_addr, io, .{ .mode = .stream })) |wake| {
                        wake.close(io);
                    } else |_| {}
                    helper.join();
                    if (slot.stream) |timed_out_stream| {
                        var stream_copy = timed_out_stream;
                        stream_copy.close(io);
                    }
                    return error.LoginTimedOut;
                }
                Sleep(20);
            }
            helper.join();
        } else {
            var fds = [_]std.posix.pollfd{.{ .fd = listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, @intCast(@min(remaining, callback_timeout_ms))) == 0) return error.LoginTimedOut;
        }
        var stream = if (@import("builtin").os.tag == .windows)
            slot.stream orelse return error.LoginTimedOut
        else
            try listener.accept(io);
        defer stream.close(io);
        var recv_buf: [16 * 1024]u8 = undefined;
        var send_buf: [4096]u8 = undefined;
        var conn_reader = stream.reader(io, &recv_buf);
        var conn_writer = stream.writer(io, &send_buf);
        var server: std.http.Server = .init(&conn_reader.interface, &conn_writer.interface);
        var request = server.receiveHead() catch continue;
        const target = request.head.target;
        const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
        if (!std.mem.eql(u8, target[0..path_end], callback_path)) {
            request.respond("Not found", .{ .status = .not_found }) catch {};
            continue;
        }

        const query = if (path_end < target.len) target[path_end + 1 ..] else "";
        const callback_error = queryValue(gpa, query, "error") catch null;
        if (callback_error) |message| {
            defer gpa.free(message);
            request.respond(successPage(false), .{}) catch {};
            return error.ProviderDeniedLogin;
        }
        const code = try queryValue(gpa, query, "code") orelse {
            request.respond(successPage(false), .{}) catch {};
            continue;
        };
        errdefer gpa.free(code);
        if (expected_state) |want| {
            const got = try queryValue(gpa, query, "state") orelse {
                gpa.free(code);
                request.respond(successPage(false), .{}) catch {};
                return error.StateMismatch;
            };
            defer gpa.free(got);
            if (got.len != want.len or !std.crypto.timing_safe.eql([43]u8, want.*, @as(*const [43]u8, @ptrCast(got.ptr)).*)) {
                gpa.free(code);
                request.respond(successPage(false), .{}) catch {};
                return error.StateMismatch;
            }
        }
        request.respond(successPage(true), .{}) catch {};
        return code;
    }
}

fn successPage(ok: bool) []const u8 {
    return if (ok)
        "<!doctype html><title>Nitro sign-in complete</title><h1>Signed in</h1><p>You can close this tab and return to nitro.</p>"
    else
        "<!doctype html><title>Nitro sign-in failed</title><h1>Sign-in failed</h1><p>Return to the terminal for details.</p>";
}

fn queryValue(gpa: Allocator, query: []const u8, wanted: []const u8) !?[]u8 {
    var fields = std.mem.splitScalar(u8, query, '&');
    while (fields.next()) |field| {
        const eq = std.mem.indexOfScalar(u8, field, '=') orelse continue;
        if (!std.mem.eql(u8, field[0..eq], wanted)) continue;
        return try percentDecode(gpa, field[eq + 1 ..]);
    }
    return null;
}

fn percentDecode(gpa: Allocator, encoded: []const u8) ![]u8 {
    var out = try gpa.alloc(u8, encoded.len);
    errdefer gpa.free(out);
    var read_index: usize = 0;
    var write_index: usize = 0;
    while (read_index < encoded.len) {
        if (encoded[read_index] == '%' and read_index + 2 < encoded.len) {
            const high = std.fmt.charToDigit(encoded[read_index + 1], 16) catch return error.InvalidCallbackEncoding;
            const low = std.fmt.charToDigit(encoded[read_index + 2], 16) catch return error.InvalidCallbackEncoding;
            out[write_index] = (high << 4) | low;
            read_index += 3;
        } else {
            out[write_index] = if (encoded[read_index] == '+') ' ' else encoded[read_index];
            read_index += 1;
        }
        write_index += 1;
    }
    return gpa.realloc(out, write_index);
}

fn buildAuthorizeUrl(gpa: Allocator, config: OAuthConfig, redirect_uri: []const u8, pkce: *const Pkce) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll(config.authorize_url);
    var first = true;
    if (config.provider == .openrouter) {
        try appendQuery(&out.writer, &first, "callback_url", redirect_uri);
        try appendQuery(&out.writer, &first, "code_challenge", &pkce.challenge);
        try appendQuery(&out.writer, &first, "code_challenge_method", "S256");
        return out.toOwnedSlice();
    }
    try appendQuery(&out.writer, &first, "response_type", "code");
    try appendQuery(&out.writer, &first, "client_id", config.client_id.?);
    try appendQuery(&out.writer, &first, "redirect_uri", redirect_uri);
    if (config.scopes.len != 0) {
        var scopes: std.Io.Writer.Allocating = .init(gpa);
        defer scopes.deinit();
        for (config.scopes, 0..) |scope, index| {
            if (index != 0) try scopes.writer.writeByte(' ');
            try scopes.writer.writeAll(scope);
        }
        try appendQuery(&out.writer, &first, "scope", scopes.written());
    }
    try appendQuery(&out.writer, &first, "code_challenge", &pkce.challenge);
    try appendQuery(&out.writer, &first, "code_challenge_method", "S256");
    try appendQuery(&out.writer, &first, "state", &pkce.state);
    switch (config.provider) {
        .chatgpt => {
            try appendQuery(&out.writer, &first, "id_token_add_organizations", "true");
            try appendQuery(&out.writer, &first, "codex_cli_simplified_flow", "true");
            try appendQuery(&out.writer, &first, "originator", "omp");
        },
        .anthropic => try appendQuery(&out.writer, &first, "code", "true"),
        .openrouter => unreachable,
    }
    return out.toOwnedSlice();
}

fn appendQuery(writer: *std.Io.Writer, first: *bool, name: []const u8, value: []const u8) !void {
    try writer.writeByte(if (first.*) '?' else '&');
    first.* = false;
    try writer.writeAll(name);
    try writer.writeByte('=');
    try percentEncode(writer, value);
}

fn percentEncode(writer: *std.Io.Writer, value: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~') {
            try writer.writeByte(byte);
        } else {
            try writer.writeByte('%');
            try writer.writeByte(hex[byte >> 4]);
            try writer.writeByte(hex[byte & 0x0f]);
        }
    }
}

const OwnedToken = struct {
    gpa: Allocator,
    access_token: []u8,
    refresh_token: ?[]u8,
    expires_at_ms: ?i64,
    account_id: ?[]u8,

    fn credential(self: *const OwnedToken) Credential {
        return .{
            .access_token = self.access_token,
            .refresh_token = self.refresh_token,
            .expires_at_ms = self.expires_at_ms,
            .account_id = self.account_id,
        };
    }

    fn deinit(self: *OwnedToken) void {
        @memset(self.access_token, 0);
        self.gpa.free(self.access_token);
        if (self.refresh_token) |value| {
            @memset(value, 0);
            self.gpa.free(value);
        }
        if (self.account_id) |value| {
            @memset(value, 0);
            self.gpa.free(value);
        }
        self.* = undefined;
    }
};

fn exchangeCode(gpa: Allocator, io: std.Io, config: OAuthConfig, redirect_uri: []const u8, pkce: *const Pkce, code: []const u8) !OwnedToken {
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer {
        @memset(body.written(), 0);
        body.deinit();
    }
    const content_type: []const u8 = switch (config.provider) {
        .chatgpt => blk: {
            var first = true;
            try appendForm(&body.writer, &first, "grant_type", "authorization_code");
            try appendForm(&body.writer, &first, "client_id", config.client_id.?);
            try appendForm(&body.writer, &first, "code", code);
            try appendForm(&body.writer, &first, "code_verifier", &pkce.verifier);
            try appendForm(&body.writer, &first, "redirect_uri", redirect_uri);
            break :blk "application/x-www-form-urlencoded";
        },
        .openrouter => blk: {
            try writeJsonObject(&body.writer, &.{
                .{ "code", code },
                .{ "code_verifier", &pkce.verifier },
                .{ "code_challenge_method", "S256" },
            });
            break :blk "application/json";
        },
        .anthropic => blk: {
            try writeJsonObject(&body.writer, &.{
                .{ "grant_type", "authorization_code" },
                .{ "code", code },
                .{ "client_id", config.client_id.? },
                .{ "redirect_uri", redirect_uri },
                .{ "code_verifier", &pkce.verifier },
                .{ "state", &pkce.state },
            });
            break :blk "application/json";
        },
    };
    return exchange(gpa, io, config, content_type, body.written(), null, null);
}

fn exchangeRefresh(gpa: Allocator, io: std.Io, config: OAuthConfig, refresh_token: []const u8, account_id: ?[]const u8) !OwnedToken {
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer {
        @memset(body.written(), 0);
        body.deinit();
    }
    const content_type: []const u8 = switch (config.provider) {
        .chatgpt => blk: {
            var first = true;
            try appendForm(&body.writer, &first, "grant_type", "refresh_token");
            try appendForm(&body.writer, &first, "client_id", config.client_id.?);
            try appendForm(&body.writer, &first, "refresh_token", refresh_token);
            break :blk "application/x-www-form-urlencoded";
        },
        .anthropic => blk: {
            try writeJsonObject(&body.writer, &.{
                .{ "grant_type", "refresh_token" },
                .{ "refresh_token", refresh_token },
                .{ "client_id", config.client_id.? },
            });
            break :blk "application/json";
        },
        .openrouter => unreachable,
    };
    return exchange(gpa, io, config, content_type, body.written(), refresh_token, account_id);
}

fn appendForm(writer: *std.Io.Writer, first: *bool, name: []const u8, value: []const u8) !void {
    if (!first.*) try writer.writeByte('&');
    first.* = false;
    try writer.writeAll(name);
    try writer.writeByte('=');
    try percentEncode(writer, value);
}

fn writeJsonObject(writer: *std.Io.Writer, fields: []const struct { []const u8, []const u8 }) !void {
    var stringify: std.json.Stringify = .{ .writer = writer };
    try stringify.beginObject();
    for (fields) |field| {
        try stringify.objectField(field[0]);
        try stringify.write(field[1]);
    }
    try stringify.endObject();
}

fn exchange(gpa: Allocator, io: std.Io, config: OAuthConfig, content_type: []const u8, body: []u8, fallback_refresh: ?[]const u8, fallback_account: ?[]const u8) !OwnedToken {
    const uri = try std.Uri.parse(config.token_url);
    const extra_headers: []const std.http.Header = if (config.provider == .anthropic and fallback_refresh != null)
        &.{
            .{ .name = "content-type", .value = content_type },
            .{ .name = "accept", .value = "application/json" },
            .{ .name = "anthropic-beta", .value = "oauth-2025-04-20" },
            .{ .name = "user-agent", .value = "anthropic-sdk-typescript/0.112.1 userOAuthProvider" },
        }
    else
        &.{
            .{ .name = "content-type", .value = content_type },
            .{ .name = "accept", .value = "application/json" },
        };
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var request = try client.request(.POST, uri, .{ .redirect_behavior = .not_allowed, .extra_headers = extra_headers });
    defer request.deinit();
    try request.sendBodyComplete(body);
    var redirect_buf: [1024]u8 = undefined;
    var response = try request.receiveHead(&redirect_buf);
    if (@intFromEnum(response.head.status) / 100 != 2) return error.TokenExchangeRejected;
    var transfer_buf: [16 * 1024]u8 = undefined;
    const response_reader = response.reader(&transfer_buf);
    const response_body = try response_reader.allocRemaining(gpa, .limited(max_token_response_bytes));
    defer {
        @memset(response_body, 0);
        gpa.free(response_body);
    }
    return parseTokenResponse(gpa, config, response_body, fallback_refresh, fallback_account);
}

fn parseTokenResponse(gpa: Allocator, config: OAuthConfig, bytes: []const u8, fallback_refresh: ?[]const u8, fallback_account: ?[]const u8) !OwnedToken {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), bytes, .{}) catch return error.TokenResponseMalformed;
    if (root != .object) return error.TokenResponseMalformed;
    const access_name: []const u8 = if (config.provider == .openrouter) "key" else "access_token";
    const access = jsonString(root.object.get(access_name)) orelse return error.TokenResponseMalformed;
    const refresh = jsonString(root.object.get("refresh_token")) orelse fallback_refresh;
    const expires_at = if (jsonInteger(root.object.get("expires_in"))) |seconds|
        realTimeMs() + seconds * std.time.ms_per_s - config.expiry_skew_ms
    else
        null;

    var account: ?[]const u8 = fallback_account;
    if (config.provider == .chatgpt) {
        account = jwtAccountId(arena_state.allocator(), access);
        if (account == null) {
            if (jsonString(root.object.get("id_token"))) |id_token|
                account = jwtAccountId(arena_state.allocator(), id_token);
        }
    }
    if (config.provider == .anthropic) {
        if (root.object.get("account")) |value| {
            if (value == .object) account = jsonString(value.object.get("uuid")) orelse fallback_account;
        }
    }
    if (config.provider != .openrouter and (refresh == null or expires_at == null))
        return error.TokenResponseMalformed;
    if (config.provider == .chatgpt and account == null)
        return error.TokenResponseMalformed;

    const access_copy = try gpa.dupe(u8, access);
    errdefer gpa.free(access_copy);
    const refresh_copy = if (refresh) |value| try gpa.dupe(u8, value) else null;
    errdefer if (refresh_copy) |value| gpa.free(value);
    const account_copy = if (account) |value| try gpa.dupe(u8, value) else null;
    errdefer if (account_copy) |value| gpa.free(value);
    return .{
        .gpa = gpa,
        .access_token = access_copy,
        .refresh_token = refresh_copy,
        .expires_at_ms = expires_at,
        .account_id = account_copy,
    };
}

fn jsonString(value: ?std.json.Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string and present.string.len != 0) present.string else null;
}

fn jsonInteger(value: ?std.json.Value) ?i64 {
    const present = value orelse return null;
    return switch (present) {
        .integer => |number| number,
        .float => |number| @intFromFloat(number),
        else => null,
    };
}

fn jwtAccountId(arena: Allocator, token: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return null;
    const payload = parts.next() orelse return null;
    _ = parts.next() orelse return null;
    if (parts.next() != null) return null;
    const decoded_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(payload) catch return null;
    const decoded = arena.alloc(u8, decoded_len) catch return null;
    std.base64.url_safe_no_pad.Decoder.decode(decoded, payload) catch return null;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, decoded, .{}) catch return null;
    if (root != .object) return null;
    const auth_value = root.object.get("https://api.openai.com/auth") orelse return null;
    if (auth_value != .object) return null;
    return jsonString(auth_value.object.get("chatgpt_account_id"));
}

fn realTimeMs() i64 {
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
    const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
    if (rc != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s +
        @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

const testing = std.testing;

const FakeEnv = struct {
    entries: []const [2][]const u8,

    fn get(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
        const self: *const FakeEnv = @ptrCast(@alignCast(ctx.?));
        for (self.entries) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
        return null;
    }

    fn env(self: *const FakeEnv) Env {
        return .{ .ctx = @constCast(self), .getFn = get };
    }
};

test "authorize URLs use provider-specific PKCE callback contracts" {
    var pkce: Pkce = undefined;
    @memset(&pkce.verifier, 'v');
    @memset(&pkce.challenge, 'c');
    @memset(&pkce.state, 's');

    const openrouter = try buildAuthorizeUrl(testing.allocator, configFor(.openrouter), "http://localhost:54549/callback", &pkce);
    defer testing.allocator.free(openrouter);
    try testing.expect(std.mem.indexOf(u8, openrouter, "callback_url=http%3A%2F%2Flocalhost%3A54549%2Fcallback") != null);
    try testing.expect(std.mem.indexOf(u8, openrouter, "state=") == null);

    const chatgpt = try buildAuthorizeUrl(testing.allocator, configFor(.chatgpt), "http://localhost:1455/auth/callback", &pkce);
    defer testing.allocator.free(chatgpt);
    try testing.expect(std.mem.indexOf(u8, chatgpt, "client_id=app_EMoamEEZ73f0CkXaXp7hrann") != null);
    try testing.expect(std.mem.indexOf(u8, chatgpt, "state=ssss") != null);

    const anthropic = try buildAuthorizeUrl(testing.allocator, configFor(.anthropic), "http://localhost:54545/callback", &pkce);
    defer testing.allocator.free(anthropic);
    try testing.expect(std.mem.indexOf(u8, anthropic, "user%3Ainference") != null);
    try testing.expect(std.mem.indexOf(u8, anthropic, "code=true") != null);
}

test "auth store is private, round trips credentials, and logout removes one provider" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &path_buf);
    const path = try std.mem.concat(testing.allocator, u8, &.{ path_buf[0..root_len], "/auth.json" });
    defer testing.allocator.free(path);
    const fake: FakeEnv = .{ .entries = &.{.{ env_auth_file, path }} };

    {
        var store = try Store.load(testing.allocator, testing.io, fake.env());
        defer store.deinit();
        try store.set(.openrouter, .{ .access_token = "sk-or-test" });
        try store.set(.chatgpt, .{ .access_token = "jwt-test", .refresh_token = "refresh-test", .account_id = "acct-test" });
        try store.save(testing.io);
    }
    {
        var store = try Store.load(testing.allocator, testing.io, fake.env());
        defer store.deinit();
        try testing.expectEqualStrings("sk-or-test", store.usable(.openrouter).?.access_token);
        try testing.expectEqualStrings("acct-test", store.usable(.chatgpt).?.account_id.?);
        store.remove(.openrouter);
        try store.save(testing.io);
    }
    var store = try Store.load(testing.allocator, testing.io, fake.env());
    defer store.deinit();
    try testing.expectEqual(@as(?Credential, null), store.get(.openrouter));
    try testing.expect(store.get(.chatgpt) != null);
    if (@import("builtin").os.tag != .windows and std.posix.mode_t != u0) {
        var file = try std.Io.Dir.cwd().openFile(testing.io, path, .{});
        defer file.close(testing.io);
        const stat = try file.stat(testing.io);
        try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
}

test "token responses retain refresh tokens and decode ChatGPT account id" {
    const payload = "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct-42\"}}";
    var encoded_buf: [256]u8 = undefined;
    const encoded = std.base64.url_safe_no_pad.Encoder.encode(&encoded_buf, payload);
    const jwt = try std.mem.concat(testing.allocator, u8, &.{ "header.", encoded, ".signature" });
    defer testing.allocator.free(jwt);
    const response = try std.fmt.allocPrint(testing.allocator, "{{\"access_token\":\"{s}\",\"expires_in\":3600}}", .{jwt});
    defer testing.allocator.free(response);
    var token = try parseTokenResponse(testing.allocator, configFor(.chatgpt), response, "old-refresh", null);
    defer token.deinit();
    try testing.expectEqualStrings("old-refresh", token.refresh_token.?);
    try testing.expectEqualStrings("acct-42", token.account_id.?);
    try testing.expect(token.expires_at_ms.? > realTimeMs());
}

test "callback query decoding rejects malformed escapes" {
    const code = (try queryValue(testing.allocator, "code=a%2Fb+z&state=s", "code")).?;
    defer testing.allocator.free(code);
    try testing.expectEqualStrings("a/b z", code);
    try testing.expectError(error.InvalidCallbackEncoding, percentDecode(testing.allocator, "%xz"));
}
