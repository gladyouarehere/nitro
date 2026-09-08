//! keys — credential resolution for the sidecar.
//!
//! Sources, highest precedence first:
//! 1. Environment API keys.
//! 2. `NITRO_SIDECAR_CONFIG` API keys.
//! 3. Browser-login credentials in `$XDG_CONFIG_HOME/nitro/auth.json`.
//!
//! Environment/config API keys cleanly override website logins. OAuth access
//! tokens are refreshed before expiry through `auth.zig`; failures make only
//! that provider unavailable. No credential enters protocol output or logs,
//! and resolved bytes are wiped before their allocations are released.
//!
//! `llama_cpp` needs no credential; local servers are unauthenticated.

const std = @import("std");
const Allocator = std.mem.Allocator;
const auth = @import("auth.zig");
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

    pub fn deinit(self: *Keys) void {
        for ([_]?[]u8{ self.openai, self.anthropic, self.openrouter, self.chatgpt, self.chatgpt_account_id }) |maybe| {
            if (maybe) |key| {
                @memset(key, 0);
                self.gpa.free(key);
            }
        }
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
