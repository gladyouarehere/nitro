//! nitro — entry point and CLI dispatch (Phase 1).
//!
//! - `nitro` (no args): launches the interactive editor (editor/run).
//! - `nitro run [--frames N]`: same, self-terminating after N presented
//!   frames (CI smoke); prints RunStats on exit.
//! - `nitro replay [seed] [events]`: deterministic headless replay through
//!   core/harness, prints the ReplayResult fields.
//! - `nitro --version` / `nitro version`: prints `nitro {version}`.
//! Unknown arguments print the usage line.

const std = @import("std");
const harness_mod = @import("core/harness.zig");

/// Semantic version of the nitro editor (keep in sync with build.zig.zon).
pub const version = "0.0.0";

fn printUsage() void {
    std.debug.print("usage: nitro [run [--frames N] | replay [seed] [events] | version]\n", .{});
}

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next(); // program name
    const sub = args.next() orelse {
        _ = try editor.run.run(init.gpa, init.io, .{});
        return;
    };
    if (std.mem.eql(u8, sub, "run")) {
        var options: editor.run.RunOptions = .{};
        var type_demo: ?[]const u8 = null;
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--frames")) {
                const n = args.next() orelse {
                    printUsage();
                    return;
                };
                options.max_frames = std.fmt.parseInt(u64, n, 10) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--type")) {
                type_demo = args.next() orelse {
                    printUsage();
                    return;
                };
            } else {
                printUsage();
                return;
            }
        }
        options.type_demo = type_demo;
        // RunStats are printed by run() itself on exit.
        _ = try editor.run.run(init.gpa, init.io, options);
        return;
    }
    if (std.mem.eql(u8, sub, "--version") or std.mem.eql(u8, sub, "version")) {
        std.debug.print("nitro {s}\n", .{version});
        return;
    }
    if (!std.mem.eql(u8, sub, "replay")) {
        printUsage();
        return;
    }

    // Defaults: seed 7, 500 events (matches runScript's deterministic oracle).
    var seed: u64 = 7;
    var events: usize = 500;
    if (args.next()) |arg| {
        seed = std.fmt.parseInt(u64, arg, 10) catch {
            printUsage();
            return;
        };
    }
    if (args.next()) |arg| {
        events = std.fmt.parseInt(usize, arg, 10) catch {
            printUsage();
            return;
        };
    }
    if (args.next() != null) {
        printUsage();
        return;
    }

    const result = try harness_mod.runScript(init.gpa, seed, events);
    std.debug.print(
        "seed={d} events={d} final_bytes={d} content_hash={d} display_hash={d} generation={d}\n",
        .{ result.seed, result.events, result.final_bytes, result.content_hash, result.display_hash, result.generation },
    );
}

const editor = @import("editor/root.zig");

test "version is non-empty semver (MAJOR.MINOR.PATCH)" {
    try std.testing.expect(version.len > 0);
    var components: usize = 0;
    var it = std.mem.splitScalar(u8, version, '.');
    while (it.next()) |part| {
        components += 1;
        _ = std.fmt.parseInt(u32, part, 10) catch {
            std.debug.print("non-numeric version component: '{s}'\n", .{part});
            return error.InvalidVersion;
        };
    }
    try std.testing.expectEqual(@as(usize, 3), components);
}
