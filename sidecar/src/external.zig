//! external — reuse the Codex CLI and Claude Code logins already installed.
//!
//! Many users sign in once to Codex CLI (`~/.codex/auth.json`, written by
//! `codex login`) or Claude Code (`~/.claude/.credentials.json`) and expect an
//! editor to use that session. Nitro's own browser login (`nitro login …`)
//! stays authoritative, but when it has no credential for a provider these
//! stores are read as a fallback:
//!
//! - Codex `auth.json` → `chatgpt` (ChatGPT subscription) and, when the file
//!   carries an API key instead, `openai`.
//! - Claude Code `.credentials.json` → `anthropic` OAuth.
//!
//! Two headers are gated on the *installed tool version*, not on Nitro's:
//! the Codex backend refuses models below their `minimal_client_version`, and
//! the Claude Code OAuth gate refuses models above the claimed client version
//! ("2.1.257 does not support this model"). So the version is read from the
//! tool itself (`version.json`, `--version`), with an environment override.
//!
//! Nothing here writes to another tool's files: an expired external token is
//! reported as unavailable instead of refreshed, because both CLIs rotate
//! refresh tokens and a refresh here would silently break their next start.
//! Every parse is best-effort — a foreign file changing shape must never stop
//! the sidecar from serving the providers it can still resolve.

const std = @import("std");
const Allocator = std.mem.Allocator;
const auth = @import("auth.zig");

pub const env_codex_home = "CODEX_HOME";
pub const env_claude_config = "CLAUDE_CONFIG_DIR";
pub const env_codex_version = "NITRO_CODEX_VERSION";
pub const env_claude_version = "NITRO_CLAUDE_CODE_VERSION";
pub const env_codex_model = "NITRO_CODEX_MODEL";
pub const env_claude_model = "NITRO_ANTHROPIC_MODEL";
pub const env_openai_model = "NITRO_OPENAI_MODEL";

/// Fallbacks used when neither the installed tool nor the environment
/// answers. They are deliberately recent: both backends reject models whose
/// minimum client version is newer than the claimed one.
pub const fallback_codex_version = "0.174.0";
pub const fallback_claude_version = "2.1.337";
pub const fallback_codex_model = "gpt-6.2-sol";
pub const fallback_openai_model = "gpt-6.2-sol";
pub const fallback_claude_model = "claude-opus-5-5";
pub const claude_sonnet_model = "claude-sonnet-5-5";
pub const claude_haiku_model = "claude-haiku-5-5";

/// Upper bounds on the foreign files. Auth stores are small; the model list
/// and settings are larger, but a multi-megabyte file is not a credential.
pub const max_auth_bytes: usize = 256 * 1024;
pub const max_settings_bytes: usize = 1024 * 1024;
pub const max_config_bytes: usize = 256 * 1024;
pub const max_probe_bytes: usize = 4096;
const probe_timeout_s: i64 = 2;

const VersionFile = struct {
    latest_version: ?[]const u8 = null,
};

const CodexAuth = struct {
    OPENAI_API_KEY: ?[]const u8 = null,
    tokens: ?Tokens = null,

    const Tokens = struct {
        access_token: ?[]const u8 = null,
        refresh_token: ?[]const u8 = null,
        account_id: ?[]const u8 = null,
    };
};

pub const max_codex_model_choices = 12;
const CodexModels = struct {
    models: []const struct {
        slug: []const u8,
        visibility: []const u8 = "",
    },
};

fn codexModelChoices(a: Allocator, io: std.Io, root: []const u8, out: *[max_codex_model_choices][]const u8) Allocator.Error!usize {
    const path = try std.fs.path.join(a, &.{ root, "models_cache.json" });
    const bytes = try readOptional(a, io, path, 4 * 1024 * 1024) orelse return 0;
    const cache = parse(CodexModels, a, bytes) orelse return 0;
    var count: usize = 0;
    for (cache.models) |model| {
        if (!std.mem.eql(u8, model.visibility, "list") or model.slug.len == 0 or model.slug.len > 64) continue;
        out[count] = model.slug;
        count += 1;
        if (count == out.len) break;
    }
    return count;
}

const ClaudeCredentials = struct {
    claudeAiOauth: ?Oauth = null,

    const Oauth = struct {
        accessToken: ?[]const u8 = null,
        refreshToken: ?[]const u8 = null,
        expiresAt: ?i64 = null,
    };
};

const ClaudeSettings = struct {
    model: ?[]const u8 = null,
};

/// Codex CLI state resolved from `$CODEX_HOME` (or `~/.codex`). All strings
/// live in `arena`.
pub const Codex = struct {
    arena: std.heap.ArenaAllocator,
    api_key: ?[]const u8 = null,
    credential: ?auth.Credential = null,
    default_model: ?[]const u8 = null,
    client_version: ?[]const u8 = null,
    models: [max_codex_model_choices][]const u8 = undefined,
    model_count: usize = 0,

    pub fn load(gpa: Allocator, io: std.Io, env: auth.Env) Allocator.Error!Codex {
        var self: Codex = .{ .arena = .init(gpa) };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();

        self.client_version = try copiedEnv(a, env, env_codex_version);
        self.default_model = try copiedEnv(a, env, env_codex_model);
        const dir = try toolDir(a, env, env_codex_home, ".codex");
        if (dir == null) {
            self.fillFallbacks(a);
            return self;
        }
        const root = dir.?;

        const auth_path = try std.fs.path.join(a, &.{ root, "auth.json" });
        const bytes = try readOptional(a, io, auth_path, max_auth_bytes);
        if (bytes) |text| {
            if (parse(CodexAuth, a, text)) |file| {
                if (trimmed(file.OPENAI_API_KEY)) |key| self.api_key = try a.dupe(u8, key);
                if (file.tokens) |tokens| {
                    if (trimmed(tokens.access_token)) |token| {
                        const expires = jwtExpiryMs(a, token);
                        // An expired token is left out: both CLIs refresh on
                        // their own next start, and refreshing here would
                        // rotate a credential we do not own.
                        if (expires == null or expires.? > nowMs(io)) {
                            self.credential = .{
                                .access_token = token,
                                .refresh_token = trimmed(tokens.refresh_token),
                                .expires_at_ms = expires,
                                .account_id = trimmed(tokens.account_id),
                            };
                        }
                    }
                }
            }
        }
        // Only describe the tool when it actually supplied something: an
        // uninstalled CLI must not cost a version probe on every start.
        if (self.api_key != null or self.credential != null) {
            if (self.client_version == null) {
                self.client_version = try versionFromFile(a, io, root);
                if (self.client_version == null) self.client_version = try versionFromProbe(a, io, "codex");
            }
            if (self.default_model == null) self.default_model = try modelFromCodexConfig(a, io, root);
        }
        self.model_count = try codexModelChoices(a, io, root, &self.models);
        self.fillFallbacks(a);
        return self;
    }

    fn fillFallbacks(self: *Codex, a: Allocator) void {
        if (self.default_model == null) self.default_model = a.dupe(u8, fallback_codex_model) catch null;
        if (self.client_version == null) self.client_version = a.dupe(u8, fallback_codex_version) catch null;
    }

    pub fn deinit(self: *Codex) void {
        // The same posture as auth.zig: resolved secret bytes are wiped before
        // their backing arena is released.
        if (self.api_key) |key| @memset(@constCast(key), 0);
        wipe(self.credential);
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Claude Code state resolved from `$CLAUDE_CONFIG_DIR` (or `~/.claude`).
pub const Claude = struct {
    arena: std.heap.ArenaAllocator,
    credential: ?auth.Credential = null,
    default_model: ?[]const u8 = null,
    client_version: ?[]const u8 = null,

    pub fn load(gpa: Allocator, io: std.Io, env: auth.Env) Allocator.Error!Claude {
        var self: Claude = .{ .arena = .init(gpa) };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();

        self.client_version = try copiedEnv(a, env, env_claude_version);
        self.default_model = try copiedEnv(a, env, env_claude_model);
        const dir = try toolDir(a, env, env_claude_config, ".claude");
        if (dir == null) {
            self.fillFallbacks(a);
            return self;
        }
        const root = dir.?;

        const credentials_path = try std.fs.path.join(a, &.{ root, ".credentials.json" });
        const bytes = try readOptional(a, io, credentials_path, max_auth_bytes);
        if (bytes) |text| {
            if (parse(ClaudeCredentials, a, text)) |file| {
                if (file.claudeAiOauth) |oauth| {
                    if (trimmed(oauth.accessToken)) |token| {
                        if (oauth.expiresAt == null or oauth.expiresAt.? > nowMs(io)) {
                            self.credential = .{
                                .access_token = token,
                                .refresh_token = trimmed(oauth.refreshToken),
                                .expires_at_ms = oauth.expiresAt,
                            };
                        }
                    }
                }
            }
        }
        if (self.credential != null) {
            if (self.client_version == null) self.client_version = try versionFromProbe(a, io, "claude");
            if (self.default_model == null) self.default_model = try modelFromClaudeSettings(a, io, root);
        }
        self.fillFallbacks(a);
        return self;
    }

    fn fillFallbacks(self: *Claude, a: Allocator) void {
        if (self.default_model == null) self.default_model = a.dupe(u8, fallback_claude_model) catch null;
        if (self.client_version == null) self.client_version = a.dupe(u8, fallback_claude_version) catch null;
    }

    pub fn deinit(self: *Claude) void {
        wipe(self.credential);
        self.arena.deinit();
        self.* = undefined;
    }
};

fn wipe(maybe: ?auth.Credential) void {
    const credential = maybe orelse return;
    @memset(@constCast(credential.access_token), 0);
    if (credential.refresh_token) |value| @memset(@constCast(value), 0);
    if (credential.account_id) |value| @memset(@constCast(value), 0);
}

/// Resolves `env_name`, else `$HOME/<default>`, into `arena`. Null when the
/// host has neither (Windows exposes HOME only in some shells).
fn toolDir(arena: Allocator, env: auth.Env, comptime env_name: []const u8, comptime default_name: []const u8) Allocator.Error!?[]const u8 {
    if (trimmed(env.get(env_name))) |overridden| return try arena.dupe(u8, overridden);
    const home = trimmed(env.get("HOME")) orelse trimmed(env.get("USERPROFILE")) orelse return null;
    return try std.fs.path.join(arena, &.{ home, default_name });
}

fn copiedEnv(arena: Allocator, env: auth.Env, comptime name: []const u8) Allocator.Error!?[]const u8 {
    const value = trimmed(env.get(name)) orelse return null;
    return try arena.dupe(u8, value);
}

fn trimmed(value: ?[]const u8) ?[]const u8 {
    const raw = value orelse return null;
    const clean = std.mem.trim(u8, raw, " \t\r\n");
    return if (clean.len == 0) null else clean;
}

fn readOptional(arena: Allocator, io: std.Io, path: []const u8, limit: usize) Allocator.Error!?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(limit)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn parse(comptime T: type, arena: Allocator, bytes: []const u8) ?T {
    return std.json.parseFromSliceLeaky(T, arena, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
        .max_value_len = std.math.maxInt(u32),
    }) catch null;
}

fn validVersion(value: []const u8) bool {
    if (value.len == 0 or value.len > 32) return false;
    for (value) |c| {
        if ((c < '0' or c > '9') and c != '.') return false;
    }
    return true;
}

fn versionFromFile(arena: Allocator, io: std.Io, root: []const u8) Allocator.Error!?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ root, "version.json" });
    const bytes = (try readOptional(arena, io, path, max_config_bytes)) orelse return null;
    const file = parse(VersionFile, arena, bytes) orelse return null;
    const version = trimmed(file.latest_version) orelse return null;
    if (!validVersion(version)) return null;
    return try arena.dupe(u8, version);
}

/// `<tool> --version` is the only portable answer for Claude Code (no version
/// file ships with it). A missing or hanging tool is not an error: the caller
/// falls back to a recent constant.
fn versionFromProbe(arena: Allocator, io: std.Io, exe: []const u8) Allocator.Error!?[]const u8 {
    const result = std.process.run(arena, io, .{
        .argv = &.{ exe, "--version" },
        .stdout_limit = .limited(max_probe_bytes),
        .stderr_limit = .limited(max_probe_bytes),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(probe_timeout_s), .clock = .awake } },
    }) catch return null;
    var tokens = std.mem.tokenizeAny(u8, result.stdout, " \t\r\n");
    const first = tokens.next() orelse return null;
    if (!validVersion(first)) return null;
    return try arena.dupe(u8, first);
}

/// The Codex CLI's configured model (`model = "…"` before the first table).
/// Using the user's own choice keeps the default in step with their plan.
fn modelFromCodexConfig(arena: Allocator, io: std.Io, root: []const u8) Allocator.Error!?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ root, "config.toml" });
    const bytes = (try readOptional(arena, io, path, max_config_bytes)) orelse return null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') return null;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), "model")) continue;
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (value.len < 2) return null;
        const quote = value[0];
        if (quote != '"' and quote != '\'') return null;
        const end = std.mem.indexOfScalarPos(u8, value, 1, quote) orelse return null;
        const model = value[1..end];
        if (model.len == 0) return null;
        return try arena.dupe(u8, model);
    }
    return null;
}

/// Claude Code's `model` setting accepts aliases (`opus`, `sonnet`, …) and
/// concrete ids. A concrete id passes through; an alias maps to the current
/// model of that family. A `[1m]` context suffix is a Claude Code UI detail,
/// not part of the API model id.
fn modelFromClaudeSettings(arena: Allocator, io: std.Io, root: []const u8) Allocator.Error!?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ root, "settings.json" });
    const bytes = (try readOptional(arena, io, path, max_settings_bytes)) orelse return null;
    const file = parse(ClaudeSettings, arena, bytes) orelse return null;
    return try claudeModel(arena, trimmed(file.model) orelse return null);
}

fn claudeModel(arena: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    var name = raw;
    if (std.mem.indexOfScalar(u8, name, '[')) |bracket| name = name[0..bracket];
    name = std.mem.trim(u8, name, " \t\r\n");
    if (name.len == 0) return null;
    if (std.mem.startsWith(u8, name, "claude-")) return try arena.dupe(u8, name);
    const mapped = if (std.mem.eql(u8, name, "opus") or std.mem.eql(u8, name, "opusplan"))
        fallback_claude_model
    else if (std.mem.eql(u8, name, "sonnet"))
        claude_sonnet_model
    else if (std.mem.eql(u8, name, "haiku"))
        claude_haiku_model
    else
        return null;
    return try arena.dupe(u8, mapped);
}

/// Expiry of a JWT access token (`exp`, seconds). A token that is not a JWT
/// simply has no known expiry.
fn jwtExpiryMs(arena: Allocator, token: []const u8) ?i64 {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return null;
    const payload = parts.next() orelse return null;
    _ = parts.next() orelse return null;
    if (parts.next() != null) return null;
    const decoded_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(payload) catch return null;
    const decoded = arena.alloc(u8, decoded_len) catch return null;
    std.base64.url_safe_no_pad.Decoder.decode(decoded, payload) catch return null;
    const claims = std.json.parseFromSliceLeaky(std.json.Value, arena, decoded, .{}) catch return null;
    if (claims != .object) return null;
    const exp = claims.object.get("exp") orelse return null;
    return switch (exp) {
        .integer => |seconds| seconds * std.time.ms_per_s,
        .float => |seconds| @intFromFloat(seconds * std.time.ms_per_s),
        else => null,
    };
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

const testing = std.testing;

const FakeEnv = struct {
    entries: []const [2][]const u8,

    fn get(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
        const self: *const FakeEnv = @ptrCast(@alignCast(ctx.?));
        for (self.entries) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
        return null;
    }

    fn env(self: *const FakeEnv) auth.Env {
        return .{ .ctx = @constCast(self), .getFn = get };
    }
};

fn writeFixture(tmp: *std.testing.TmpDir, name: []const u8, data: []const u8) !void {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
}

fn fixturePath(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    var dir_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &dir_path);
    return std.mem.concat(testing.allocator, u8, &.{ dir_path[0..n], "/", name });
}

fn jwtFor(arena: Allocator, claims: []const u8) ![]const u8 {
    var buf: [1024]u8 = undefined;
    const encoded = std.base64.url_safe_no_pad.Encoder.encode(&buf, claims);
    return std.mem.concat(arena, u8, &.{ "header.", encoded, ".signature" });
}

test "Codex auth.json yields a chatgpt credential, model and client version" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const future = nowMs(testing.io) + 3600 * std.time.ms_per_s;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const token = try std.fmt.allocPrint(arena_state.allocator(), "{{\"exp\":{d}}}", .{@divTrunc(future, std.time.ms_per_s)});
    const jwt = try jwtFor(arena_state.allocator(), token);
    const auth_json = try std.fmt.allocPrint(
        arena_state.allocator(),
        "{{\"auth_mode\":\"chatgpt\",\"OPENAI_API_KEY\":null,\"tokens\":{{\"access_token\":\"{s}\",\"refresh_token\":\"r\",\"account_id\":\"acct-1\"}}}}",
        .{jwt},
    );
    try writeFixture(&tmp, "auth.json", auth_json);
    try writeFixture(&tmp, "version.json", "{\"latest_version\":\"0.174.0\"}");
    try writeFixture(&tmp, "config.toml", "approval_policy = \"on-request\"\nmodel = \"gpt-6.2-sol\"\n\n[features]\nhooks = true\n");
    try writeFixture(&tmp, "models_cache.json",
        \\{"models":[{"slug":"pickable","visibility":"list"},{"slug":"internal","visibility":"hide"},{"slug":"other","visibility":"list"}]}
    );
    const root = try fixturePath(&tmp, "");
    defer testing.allocator.free(root);

    const fake: FakeEnv = .{ .entries = &.{.{
        env_codex_home,
        root[0 .. root.len - 1],
    }} };
    var codex = try Codex.load(testing.allocator, testing.io, fake.env());
    defer codex.deinit();
    try testing.expectEqualStrings("acct-1", codex.credential.?.account_id.?);
    try testing.expectEqualStrings("gpt-6.2-sol", codex.default_model.?);
    try testing.expectEqualStrings("0.174.0", codex.client_version.?);
    try testing.expect(codex.credential.?.expires_at_ms.? > nowMs(testing.io));
    try testing.expectEqual(@as(usize, 2), codex.model_count);
    try testing.expectEqualStrings("pickable", codex.models[0]);
    try testing.expectEqualStrings("other", codex.models[1]);
}

test "expired Codex tokens are not offered and missing files fall back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const jwt = try jwtFor(arena_state.allocator(), "{\"exp\":1000}");
    const auth_json = try std.fmt.allocPrint(
        arena_state.allocator(),
        "{{\"tokens\":{{\"access_token\":\"{s}\",\"account_id\":\"a\"}}}}",
        .{jwt},
    );
    try writeFixture(&tmp, "auth.json", auth_json);
    const root = try fixturePath(&tmp, "");
    defer testing.allocator.free(root);

    const fake: FakeEnv = .{
        .entries = &.{
            .{ env_codex_home, root[0 .. root.len - 1] },
            // Keep the test hermetic: no `codex --version` probe.
            .{ env_codex_version, fallback_codex_version },
        },
    };
    var codex = try Codex.load(testing.allocator, testing.io, fake.env());
    defer codex.deinit();
    try testing.expectEqual(@as(?auth.Credential, null), codex.credential);
    // Defaults still exist so the provider is described truthfully.
    try testing.expectEqualStrings(fallback_codex_model, codex.default_model.?);
    try testing.expectEqualStrings(fallback_codex_version, codex.client_version.?);
}

test "Claude Code credentials and model aliases resolve without touching files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const expires = nowMs(testing.io) + 3600 * std.time.ms_per_s;
    const creds = try std.fmt.allocPrint(testing.allocator, "{{\"claudeAiOauth\":{{\"accessToken\":\"sk-ant-oat-x\",\"refreshToken\":\"r\",\"expiresAt\":{d}}}}}", .{expires});
    defer testing.allocator.free(creds);
    try writeFixture(&tmp, ".credentials.json", creds);
    try writeFixture(&tmp, "settings.json", "{\"model\":\"sonnet\"}");
    const root = try fixturePath(&tmp, "");
    defer testing.allocator.free(root);

    const fake: FakeEnv = .{
        .entries = &.{
            .{ env_claude_config, root[0 .. root.len - 1] },
            // Keep the test hermetic: no `claude --version` probe.
            .{ env_claude_version, "2.1.337" },
        },
    };
    var claude = try Claude.load(testing.allocator, testing.io, fake.env());
    defer claude.deinit();
    try testing.expectEqualStrings("sk-ant-oat-x", claude.credential.?.access_token);
    try testing.expectEqualStrings(claude_sonnet_model, claude.default_model.?);
    try testing.expectEqualStrings("2.1.337", claude.client_version.?);
}

test "claudeModel passes concrete ids and strips the context suffix" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("claude-opus-5-5", (try claudeModel(a, "opus")).?);
    try testing.expectEqualStrings("claude-opus-5-5", (try claudeModel(a, "opusplan")).?);
    try testing.expectEqualStrings(claude_sonnet_model, (try claudeModel(a, "sonnet")).?);
    try testing.expectEqualStrings("claude-opus-5-5", (try claudeModel(a, "claude-opus-5-5[1m]")).?);
    try testing.expectEqual(@as(?[]const u8, null), try claudeModel(a, "unknown-alias"));
}
