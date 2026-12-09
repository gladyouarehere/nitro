//! nitro sidecar — AI daemon: provider HTTPS/SSE streaming → JSON-lines over
//! stdio (Phase 4, Core Decision #9).
//!
//! Process conventions:
//! - stdin is the client→sidecar JSON-lines channel, stdout is protocol-only
//!   (flushed per message; all logging goes to stderr or nowhere), keys come
//!   from the environment or `NITRO_SIDECAR_CONFIG` and never appear in any
//!   output (keys.redact).
//! - A version mismatch is an explicit terminal `error` message followed by a
//!   non-zero exit — never a silent misparse. Startup credential failures
//!   also exit non-zero with a message on stderr.
//! - stdin EOF (the editor is gone) cancels in-flight requests, lets every
//!   worker emit its single terminal message, and exits 0.

const std = @import("std");
const auth_mod = @import("auth.zig");
const keys_mod = @import("keys.zig");
const session_mod = @import("session.zig");

/// Windows: the raw environment block has no byte view, so build a Map copy.
fn processEnvFor(environ: *const std.process.Environ, gpa: std.mem.Allocator) !auth_mod.Env {
    if (@import("builtin").os.tag == .windows)
        return auth_mod.processEnvOwned(environ, gpa);
    return auth_mod.processEnv(environ);
}
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    if (args.next()) |command| {
        const env = try processEnvFor(&init.minimal.environ, gpa);
        if (std.mem.eql(u8, command, "status")) {
            if (args.next() != null) return error.UnexpectedArgument;
            try auth_mod.status(gpa, io, env);
            return;
        }
        const name = args.next() orelse return error.ExpectedProvider;
        if (args.next() != null) return error.UnexpectedArgument;
        const provider = auth_mod.LoginProvider.parse(name) orelse return error.UnknownProvider;
        if (std.mem.eql(u8, command, "logout")) {
            try auth_mod.logout(gpa, io, env, provider);
            return;
        }
        if (!std.mem.eql(u8, command, "login")) return error.UnknownCommand;

        var child_environ = if (@import("builtin").os.tag == .windows)
            try std.process.Environ.createMap(init.minimal.environ, gpa)
        else
            std.process.Environ.Map.init(gpa);
        defer child_environ.deinit();
        if (@import("builtin").os.tag != .windows) {
            try child_environ.putPosixBlock(init.minimal.environ.block.view());
        }
        auth_mod.login(gpa, io, env, &child_environ, provider) catch |err| {
            std.debug.print("sidecar: {s} login failed: {s}\n", .{ provider.displayName(), @errorName(err) });
            std.process.exit(1);
        };
        return;
    }
    var keys = keys_mod.Keys.load(gpa, io, try processEnvFor(&init.minimal.environ, gpa)) catch |err| {
        std.debug.print("sidecar: credential setup failed: {t} — refusing to start\n", .{err});
        std.process.exit(1);
    };
    defer keys.deinit();
    var out = session_mod.Out{ .gpa = gpa, .io = io };
    var session = session_mod.Session.init(gpa, io, &keys, &out);
    defer session.deinit();

    var stdin_buf: [16384]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &stdin_buf);
    session.run(&stdin_reader.interface) catch |err| switch (err) {
        error.VersionMismatch => std.process.exit(1), // terminal error already emitted
        error.OutOfMemory => {
            std.debug.print("sidecar: out of memory\n", .{});
            std.process.exit(1);
        },
    };
}

test {
    _ = @import("session.zig");
    _ = @import("provider.zig");
    _ = @import("sse.zig");
    _ = @import("keys.zig");
    _ = @import("auth.zig");
    _ = @import("external.zig");
}
