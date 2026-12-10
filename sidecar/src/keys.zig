//! keys — credential resolution for the sidecar.
//!
//! Sources, highest precedence first:
//! 1. Environment API keys.
//! 2. `NITRO_SIDECAR_CONFIG` API keys.
//! 3. Browser-login credentials in `$XDG_CONFIG_HOME/nitro/auth.json`.
//! 4. The Codex CLI and Claude Code logins already on the machine.
//!
//! Environment/config API keys cleanly override website logins. OAuth access
//! tokens are refreshed before expiry through `auth.zig`; failures make only
//! that provider unavailable. No credential enters protocol output or logs,
//! and resolved bytes are wiped before their allocations are released.
//!
//! The external CLI stores are a fallback, never an override: a Nitro login
//! stays authoritative. `external.zig` reads them without writing, and their
//! installed tool versions drive the headers those backends gate on.
//!
//! `llama_cpp` needs no credential; local servers are unauthenticated.

const std = @import("std");
const Allocator = std.mem.Allocator;
const auth = @import("auth.zig");
const external = @import("external.zig");
const ai = @import("ai");
const Provider = ai.protocol.Provider;

pub const env_openai = "OPENAI_API_KEY";
pub const env_anthropic = "ANTHROPIC_API_KEY";
pub const env_openrouter = "OPENROUTER_API_KEY";
pub const env_config_path = "NITRO_SIDECAR_CONFIG";

/// Upper bound on the config file (64 KiB); larger means it is not a key file.
pub const max_config_bytes: usize = 64 * 1024;

pub const redacted = "<redacted>";

pub const Env = auth.Env;

/// Reads from the real process environment.
pub const processEnv = auth.processEnv;

pub const LoadError = error{
    /// `NITRO_SIDECAR_CONFIG` is set but the file could not be read.
    ConfigUnreadable,
    /// The config file is not a JSON object of string values.
    ConfigMalformed,
    OutOfMemory,
};

pub const Keys = struct {
    gpa: Allocator,
    openai: ?[]u8 = null,
    anthropic: ?[]u8 = null,
    anthropic_oauth: bool = false,
    openrouter: ?[]u8 = null,
    chatgpt: ?[]u8 = null,
    chatgpt_account_id: ?[]u8 = null,
    /// Provider default models resolved from the installed tool configuration
    /// (Codex `config.toml`, Claude Code `settings.json`) or built-in recent
    /// defaults. The editor may send an empty model; the sidecar fills it.
    openai_default_model: ?[]u8 = null,
    anthropic_default_model: ?[]u8 = null,
    chatgpt_default_model: ?[]u8 = null,
    chatgpt_models: [external.max_codex_model_choices][]const u8 = undefined,
    chatgpt_model_count: usize = 0,
    /// Client versions claimed in provider headers. Both backends reject
    /// models outside the range their own CLI version supports.
    anthropic_client_version: ?[]u8 = null,
    chatgpt_client_version: ?[]u8 = null,

    pub fn deinit(self: *Keys) void {
        for ([_]?[]u8{
            self.openai,
            self.anthropic,
            self.openrouter,
            self.chatgpt,
            self.chatgpt_account_id,
            self.openai_default_model,
            self.anthropic_default_model,
            self.chatgpt_default_model,
            self.anthropic_client_version,
            self.chatgpt_client_version,
        }) |maybe| {
            if (maybe) |key| {
                @memset(key, 0);
                self.gpa.free(key);
            }
        }
        for (self.chatgpt_models[0..self.chatgpt_model_count]) |model| self.gpa.free(model);
        self.* = undefined;
    }

    /// Resolves every credential once, at startup.
    pub fn load(gpa: Allocator, io: std.Io, env: Env) !Keys {
        var self: Keys = .{ .gpa = gpa };
        errdefer self.deinit();

        var store = try auth.Store.load(gpa, io, env);
        defer store.deinit();
        var store_changed = false;
        for ([_]auth.LoginProvider{ .chatgpt, .anthropic }) |provider| {
            if (auth.refreshIfNeeded(gpa, io, &store, provider)) |changed| {
                store_changed = store_changed or changed;
            } else |_| {}
        }
        if (store_changed) try store.save(io);
        if (store.usable(.openrouter)) |credential| try self.set(&self.openrouter, credential.access_token);
        if (store.usable(.anthropic)) |credential| {
            try self.set(&self.anthropic, credential.access_token);
            self.anthropic_oauth = true;
        }
        if (store.usable(.chatgpt)) |credential| {
            try self.set(&self.chatgpt, credential.access_token);
            if (credential.account_id) |account| try self.set(&self.chatgpt_account_id, account);
        }

        // Installed CLI logins are a read-only fallback for providers Nitro
        // itself is not signed in to. Their installed versions decide the
        // headers both backends gate on.
        var codex = try external.Codex.load(gpa, io, env);
        defer codex.deinit();
        var claude = try external.Claude.load(gpa, io, env);
        defer claude.deinit();
        if (self.openai == null) {
            if (codex.api_key) |key| try self.set(&self.openai, key);
        }
        if (self.chatgpt == null) {
            if (codex.credential) |credential| {
                try self.set(&self.chatgpt, credential.access_token);
                if (credential.account_id) |account| try self.set(&self.chatgpt_account_id, account);
            }
        }
        if (self.anthropic == null) {
            if (claude.credential) |credential| {
                try self.set(&self.anthropic, credential.access_token);
                self.anthropic_oauth = true;
            }
        }
        for (codex.models[0..codex.model_count]) |model| {
            self.chatgpt_models[self.chatgpt_model_count] = try gpa.dupe(u8, model);
            self.chatgpt_model_count += 1;
        }
        if (codex.default_model) |model| try self.set(&self.chatgpt_default_model, model);
        if (codex.client_version) |version| try self.set(&self.chatgpt_client_version, version);
        if (claude.default_model) |model| try self.set(&self.anthropic_default_model, model);
        if (claude.client_version) |version| try self.set(&self.anthropic_client_version, version);
        if (env.get(external.env_openai_model)) |raw| {
            const model = std.mem.trim(u8, raw, " \t\r\n");
            if (model.len == 0) {
                try self.set(&self.openai_default_model, external.fallback_openai_model);
            } else {
                try self.set(&self.openai_default_model, model);
            }
        } else if (self.openai_default_model == null) {
            try self.set(&self.openai_default_model, external.fallback_openai_model);
        }

        if (env.get(env_config_path)) |path| try self.loadConfigFile(io, path);

        // Environment overrides both files.
        if (env.get(env_openai)) |value| try self.set(&self.openai, value);
        if (env.get(env_anthropic)) |value| {
            try self.set(&self.anthropic, value);
            self.anthropic_oauth = false;
        }
        if (env.get(env_openrouter)) |value| try self.set(&self.openrouter, value);
        return self;
    }

    fn set(self: *Keys, slot: *?[]u8, value: []const u8) Allocator.Error!void {
        const copy = try self.gpa.dupe(u8, value);
        if (slot.*) |old| {
            @memset(old, 0);
            self.gpa.free(old);
        }
        slot.* = copy;
    }

    fn loadConfigFile(self: *Keys, io: std.Io, path: []const u8) LoadError!void {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, self.gpa, .limited(max_config_bytes)) catch
            return error.ConfigUnreadable;
        defer {
            @memset(bytes, 0);
            self.gpa.free(bytes);
        }

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), bytes, .{}) catch
            return error.ConfigMalformed;
        if (root != .object) return error.ConfigMalformed;

        const fields = [_]struct { name: []const u8, slot: *?[]u8 }{
            .{ .name = "openai_api_key", .slot = &self.openai },
            .{ .name = "anthropic_api_key", .slot = &self.anthropic },
            .{ .name = "openrouter_api_key", .slot = &self.openrouter },
        };
        for (fields) |field| {
            const value = root.object.get(field.name) orelse continue;
            if (value != .string) return error.ConfigMalformed;
            const trimmed = std.mem.trim(u8, value.string, " \t\r\n");
            if (trimmed.len == 0) continue;
            try self.set(field.slot, trimmed);
            if (field.slot == &self.anthropic) self.anthropic_oauth = false;
        }
    }

    /// The credential for `provider`, or null when none resolved.
    pub fn forProvider(self: *const Keys, provider: Provider) ?[]const u8 {
        return switch (provider) {
            .openai => self.openai,
            .anthropic => self.anthropic,
            .openrouter => self.openrouter,
            .chatgpt => self.chatgpt,
            .llama_cpp => null,
        };
    }

    pub fn isOauth(self: *const Keys, provider: Provider) bool {
        return provider == .chatgpt or (provider == .anthropic and self.anthropic_oauth);
    }

    pub fn accountId(self: *const Keys, provider: Provider) ?[]const u8 {
        return if (provider == .chatgpt) self.chatgpt_account_id else null;
    }

    /// Model used when a request leaves `model` empty. The editor does not
    /// need to know provider model names; the sidecar resolves them from the
    /// installed tool configuration first.
    pub fn defaultModel(self: *const Keys, provider: Provider) ?[]const u8 {
        return switch (provider) {
            .openai => self.openai_default_model,
            .anthropic => self.anthropic_default_model,
            .chatgpt => self.chatgpt_default_model,
            // A local server accepts any name; this one is never sent to a
            // provider that could reject it.
            .llama_cpp => "local-model",
            .openrouter => null,
        };
    }

    /// Models offered in the editor's inline model row for `provider`, default
    /// first and deduped. Borrowed from `self`; empty when the provider has no
    /// known model (OpenRouter requires an explicit `--ai-model`).
    pub const model_choices_capacity = 1 + external.max_codex_model_choices;

    pub fn modelChoices(self: *const Keys, provider: Provider, out: *[model_choices_capacity][]const u8) []const []const u8 {
        var candidates: [model_choices_capacity][]const u8 = undefined;
        var count: usize = 0;
        switch (provider) {
            .anthropic => {
                if (self.anthropic_default_model) |model| {
                    candidates[count] = model;
                    count += 1;
                }
                for ([_][]const u8{ external.fallback_claude_model, external.claude_sonnet_model, external.claude_haiku_model }) |model| {
                    candidates[count] = model;
                    count += 1;
                }
            },
            .chatgpt => {
                if (self.defaultModel(.chatgpt)) |model| {
                    candidates[count] = model;
                    count += 1;
                }
                const cached = self.chatgpt_models[0..self.chatgpt_model_count];
                @memcpy(candidates[count..][0..cached.len], cached);
                count += cached.len;
            },
            .openai, .llama_cpp => if (self.defaultModel(provider)) |model| {
                candidates[count] = model;
                count += 1;
            },
            .openrouter => {},
        }
        var n: usize = 0;
        for (candidates[0..count]) |candidate| {
            var duplicate = false;
            for (out[0..n]) |existing| {
                if (std.mem.eql(u8, existing, candidate)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) {
                out[n] = candidate;
                n += 1;
            }
        }
        return out[0..n];
    }

    /// Version claimed in the provider's client headers.
    pub fn clientVersion(self: *const Keys, provider: Provider) ?[]const u8 {
        return switch (provider) {
            .anthropic => self.anthropic_client_version,
            .chatgpt => self.chatgpt_client_version,
            else => null,
        };
    }

    /// Whether `provider` refuses to serve without a credential.
    pub fn required(provider: Provider) bool {
        return provider != .llama_cpp;
    }

    /// Providers with a resolved credential, in enum order. Announced in
    /// `ready` so the editor can grey out what cannot work.
    pub fn authenticated(self: *const Keys, out: *[5]Provider) []const Provider {
        var n: usize = 0;
        for ([_]Provider{ .openai, .anthropic, .openrouter, .chatgpt, .llama_cpp }) |provider| {
            const usable = if (required(provider)) self.forProvider(provider) != null else true;
            if (usable) {
                out[n] = provider;
                n += 1;
            }
        }
        return out[0..n];
    }

    /// Returns `message` with every resolved credential replaced by
    /// `<redacted>`. Caller owns the result. Applied to every error message
    /// built from provider-supplied bytes.
    pub fn redact(self: *const Keys, gpa: Allocator, message: []const u8) Allocator.Error![]u8 {
        var current = try gpa.dupe(u8, message);
        errdefer gpa.free(current);
        for ([_]?[]u8{ self.openai, self.anthropic, self.openrouter, self.chatgpt, self.chatgpt_account_id }) |maybe| {
            const key = maybe orelse continue;
            if (key.len == 0) continue;
            if (std.mem.indexOf(u8, current, key) == null) continue;
            const next = try std.mem.replaceOwned(u8, gpa, current, key, redacted);
            gpa.free(current);
            current = next;
        }
        return current;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testPath(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    var dir_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &dir_path);
    return std.mem.concat(testing.allocator, u8, &.{ dir_path[0..n], "/", name });
}

const FakeEnv = struct {
    entries: []const [2][]const u8,

    fn get(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
        const self: *const FakeEnv = @ptrCast(@alignCast(ctx.?));
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry[0], name)) return entry[1];
        }
        return null;
    }

    fn env(self: *const FakeEnv) Env {
        return .{ .ctx = @constCast(self), .getFn = get };
    }
};

test "environment keys resolve, blank and whitespace-only are absent" {
    const fake: FakeEnv = .{ .entries = &.{
        .{ env_openai, "  sk-openai\n" },
        .{ env_anthropic, "" },
        .{ env_openrouter, "   " },
    } };
    var keys = try Keys.load(testing.allocator, testing.io, fake.env());
    defer keys.deinit();
    try testing.expectEqualStrings("sk-openai", keys.forProvider(.openai).?);
    try testing.expectEqual(@as(?[]const u8, null), keys.forProvider(.anthropic));
    try testing.expectEqual(@as(?[]const u8, null), keys.forProvider(.openrouter));
    // Local llama.cpp is usable with no credential at all.
    try testing.expectEqual(false, Keys.required(.llama_cpp));

    var buf: [5]Provider = undefined;
    try testing.expectEqualSlices(Provider, &.{ .openai, .llama_cpp }, keys.authenticated(&buf));
}

test "config file supplies keys and the environment overrides it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const config_path = try testPath(&tmp, "keys.json");
    defer testing.allocator.free(config_path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = config_path,
        .data =
        \\{"openai_api_key":"file-openai","anthropic_api_key":"file-anthropic"}
        ,
    });

    const fake: FakeEnv = .{ .entries = &.{
        .{ env_config_path, config_path },
        .{ env_openai, "env-openai" },
    } };
    var keys = try Keys.load(testing.allocator, testing.io, fake.env());
    defer keys.deinit();
    try testing.expectEqualStrings("env-openai", keys.forProvider(.openai).?);
    try testing.expectEqualStrings("file-anthropic", keys.forProvider(.anthropic).?);
}

test "a config path that cannot be read or parsed is an explicit startup failure" {
    const missing: FakeEnv = .{ .entries = &.{.{ env_config_path, "/nonexistent/nitro/keys.json" }} };
    try testing.expectError(error.ConfigUnreadable, Keys.load(testing.allocator, testing.io, missing.env()));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const config_path = try testPath(&tmp, "bad.json");
    defer testing.allocator.free(config_path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = config_path, .data = "[\"not an object\"]" });
    const bad: FakeEnv = .{ .entries = &.{.{ env_config_path, config_path }} };
    try testing.expectError(error.ConfigMalformed, Keys.load(testing.allocator, testing.io, bad.env()));
}

test "provider defaults and client versions are exposed to requests" {
    const fake: FakeEnv = .{ .entries = &.{} };
    var keys = try Keys.load(testing.allocator, testing.io, fake.env());
    defer keys.deinit();
    try testing.expectEqualStrings(external.fallback_openai_model, keys.defaultModel(.openai).?);
    try testing.expectEqualStrings(external.fallback_claude_model, keys.defaultModel(.anthropic).?);
    try testing.expectEqualStrings(external.fallback_codex_model, keys.defaultModel(.chatgpt).?);
    // A local server accepts any name; nothing here reaches a real provider.
    try testing.expectEqualStrings("local-model", keys.defaultModel(.llama_cpp).?);
    // OpenRouter model names are provider-owned; an explicit --ai-model is
    // required rather than guessing a slug the account may not have.
    try testing.expectEqual(@as(?[]const u8, null), keys.defaultModel(.openrouter));
    try testing.expectEqualStrings(external.fallback_codex_version, keys.clientVersion(.chatgpt).?);
    try testing.expectEqualStrings(external.fallback_claude_version, keys.clientVersion(.anthropic).?);
    try testing.expectEqual(@as(?[]const u8, null), keys.clientVersion(.openai));
}

test "installed Codex and Claude Code logins become credentials" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &dir_buf);
    const home = dir_buf[0..dir_len];
    try tmp.dir.createDirPath(testing.io, ".codex");
    try tmp.dir.createDirPath(testing.io, ".claude");

    var claims_buf: [64]u8 = undefined;
    const now_s = @divTrunc(std.Io.Timestamp.now(testing.io, .real).nanoseconds, std.time.ns_per_s);
    const claims = try std.fmt.bufPrint(&claims_buf, "{{\"exp\":{d}}}", .{now_s + 3600});
    var encoded_buf: [256]u8 = undefined;
    const encoded = std.base64.url_safe_no_pad.Encoder.encode(&encoded_buf, claims);
    const codex_auth = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"tokens\":{{\"access_token\":\"header.{s}.sig\",\"refresh_token\":\"r\",\"account_id\":\"acct-external\"}}}}",
        .{encoded},
    );
    defer testing.allocator.free(codex_auth);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".codex/auth.json", .data = codex_auth });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".codex/version.json", .data = "{\"latest_version\":\"9.9.9\"}" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".codex/config.toml", .data = "model = \"gpt-external\"\n" });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".claude/.credentials.json",
        .data = "{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-oat-ext\",\"expiresAt\":9999999999999}}",
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".claude/settings.json", .data = "{\"model\":\"sonnet\"}" });

    const fake: FakeEnv = .{ .entries = &.{
        .{ "HOME", home },
        .{ external.env_claude_version, "2.1.337" },
    } };
    var keys = try Keys.load(testing.allocator, testing.io, fake.env());
    defer keys.deinit();
    try testing.expectEqualStrings("sk-ant-oat-ext", keys.forProvider(.anthropic).?);
    try testing.expect(keys.isOauth(.anthropic));
    try testing.expectEqualStrings("acct-external", keys.accountId(.chatgpt).?);
    try testing.expectEqualStrings("gpt-external", keys.defaultModel(.chatgpt).?);
    try testing.expectEqualStrings("9.9.9", keys.clientVersion(.chatgpt).?);
    try testing.expectEqualStrings(external.claude_sonnet_model, keys.defaultModel(.anthropic).?);
    try testing.expectEqualStrings("2.1.337", keys.clientVersion(.anthropic).?);

    var buf: [5]Provider = undefined;
    const authed = keys.authenticated(&buf);
    try testing.expect(providerListed(authed, .chatgpt));
    try testing.expect(providerListed(authed, .anthropic));
    try testing.expect(providerListed(authed, .llama_cpp));
    try testing.expect(!providerListed(authed, .openai));
}

fn providerListed(list: []const Provider, wanted: Provider) bool {
    for (list) |provider| if (provider == wanted) return true;
    return false;
}

test "model choices announce defaults first and dedupe" {
    var keys: Keys = .{ .gpa = testing.allocator };
    defer keys.deinit();
    var out: [Keys.model_choices_capacity][]const u8 = undefined;

    // No known model for OpenRouter: the editor keeps the sidecar default.
    try testing.expectEqual(@as(usize, 0), keys.modelChoices(.openrouter, &out).len);
    try testing.expectEqualStrings("local-model", keys.modelChoices(.llama_cpp, &out)[0]);

    // Anthropic offers its whole supported family, default first.
    var choices = keys.modelChoices(.anthropic, &out);
    try testing.expectEqualSlices([]const u8, &.{
        external.fallback_claude_model,
        external.claude_sonnet_model,
        external.claude_haiku_model,
    }, choices);
    // A configured default that is already in the family moves to the front
    // instead of appearing twice.
    try keys.set(&keys.anthropic_default_model, external.claude_sonnet_model);
    choices = keys.modelChoices(.anthropic, &out);
    try testing.expectEqual(@as(usize, 3), choices.len);
    try testing.expectEqualStrings(external.claude_sonnet_model, choices[0]);
    try testing.expectEqualStrings(external.fallback_claude_model, choices[1]);

    try keys.set(&keys.chatgpt_default_model, "gpt-configured");
    try testing.expectEqualStrings("gpt-configured", keys.modelChoices(.chatgpt, &out)[0]);
}

test "redaction removes credentials from provider-supplied text" {
    const fake: FakeEnv = .{ .entries = &.{
        .{ env_openai, "sk-secret-openai" },
        .{ env_anthropic, "sk-secret-anthropic" },
    } };
    var keys = try Keys.load(testing.allocator, testing.io, fake.env());
    defer keys.deinit();

    const leaky = "401: bad key sk-secret-openai (sent as Bearer sk-secret-openai); also sk-secret-anthropic";
    const clean = try keys.redact(testing.allocator, leaky);
    defer testing.allocator.free(clean);
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, clean, "sk-secret-openai"));
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, clean, "sk-secret-anthropic"));
    try testing.expect(std.mem.indexOf(u8, clean, redacted) != null);

    // Text with no credential is returned unchanged.
    const plain = try keys.redact(testing.allocator, "429 Too Many Requests");
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("429 Too Many Requests", plain);
}
