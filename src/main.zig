//! nitro — entry point and CLI dispatch.
//!
//! - `nitro` (no args): launches the interactive editor (editor/run).
//! - `nitro run [--frames N] [--type TEXT] [--stream TEXT] [--cps F]
//!   [--chunk N] [--chunk-frames N]`: same, self-terminating after N
//!   presented frames (CI smoke); prints RunStats on exit. `--type` injects
//!   TEXT one codepoint per frame through the real input path; `--stream`
//!   stages TEXT at the cursor as a streaming AI insert and reveals it with
//!   the typewriter + span animation (`--cps` reveal rate, `--chunk` bytes
//!   per simulated stream chunk, `--chunk-frames` frames between chunks).
//! - `nitro stream [--frames N] [--cps F] [--at N] [--text TEXT]`: the
//!   headless deterministic Phase 2 insert-expand plus deletion-collapse demo
//!   (no window, fixed frame deltas); prints one statistics line for each.
//! - `nitro replay [seed] [events]`: deterministic headless replay through
//!   core/harness, prints the ReplayResult fields.
//! - `nitro --version` / `nitro version`: prints `nitro {version}`.
//! Unknown arguments print the usage line.

const std = @import("std");
const harness_mod = @import("core/harness.zig");

/// Semantic version of the nitro editor (keep in sync with build.zig.zon).
pub const version = "0.0.0";

fn printUsage() void {
    std.debug.print(
        "usage: nitro [run [--frames N] [--type TEXT] [--stream TEXT] [--cps F] [--chunk N] [--chunk-frames N]\n" ++
            "             | stream [--frames N] [--cps F] [--at N] [--text TEXT]  (insert-expand + deletion-collapse)\n" ++
            "             | replay [seed] [events]\n" ++
            "             | version]\n",
        .{},
    );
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
        var stream_demo: ?[]const u8 = null;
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
            } else if (std.mem.eql(u8, arg, "--stream")) {
                stream_demo = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--cps")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                options.stream_chars_per_second = std.fmt.parseFloat(f32, v) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--chunk")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                options.stream_chunk_bytes = std.fmt.parseInt(usize, v, 10) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--chunk-frames")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                options.stream_frames_per_chunk = std.fmt.parseInt(usize, v, 10) catch {
                    printUsage();
                    return;
                };
            } else {
                printUsage();
                return;
            }
        }
        options.type_demo = type_demo;
        options.stream_demo = stream_demo;
        // Invalid UTF-8 argv would surface later as error.InvalidUtf8 escaping
        // run(); reject it here with a usage message instead.
        if (stream_demo) |text| {
            if (!std.unicode.utf8ValidateSlice(text)) {
                std.debug.print("--stream TEXT must be valid UTF-8\n", .{});
                printUsage();
                return;
            }
        }
        // RunStats are printed by run() itself on exit.
        _ = try editor.run.run(init.gpa, init.io, options);
        return;
    }
    if (std.mem.eql(u8, sub, "stream")) {
        // Headless Phase 2 DoD demos: a flagged streaming insert followed by
        // the default deletion collapse, both driven by fixed frame deltas.
        var stream_options: editor.stream.Options = .{};
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--frames")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                stream_options.max_frames = std.fmt.parseInt(usize, v, 10) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--cps")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                stream_options.chars_per_second = std.fmt.parseFloat(f32, v) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--at")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                stream_options.at = std.fmt.parseInt(usize, v, 10) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--text")) {
                stream_options.text = args.next() orelse {
                    printUsage();
                    return;
                };
            } else {
                printUsage();
                return;
            }
        }
        // `--at` must land on a codepoint boundary within the demo's default
        // base: an offset inside a multi-byte sequence would stage a torn
        // UTF-8 replacement.
        const base = (editor.stream.Options{}).base;
        if (stream_options.at > base.len or
            (stream_options.at < base.len and (base[stream_options.at] & 0xC0) == 0x80))
        {
            printUsage();
            return;
        }
        // Single-source the font path with the interactive runner.
        const font_path = (editor.run.RunOptions{}).font_path;
        const stats = try editor.stream.runWithFont(
            init.gpa,
            init.io,
            font_path,
            stream_options,
        );
        var insert_buf: [256]u8 = undefined;
        std.debug.print("{s}\n", .{editor.stream.formatStatsLine(&insert_buf, stats)});

        const collapse_stats = try editor.stream.runCollapseWithFont(
            init.gpa,
            init.io,
            font_path,
            .{},
        );
        var collapse_buf: [256]u8 = undefined;
        std.debug.print(
            "{s}\n",
            .{editor.stream.formatCollapseStatsLine(&collapse_buf, collapse_stats)},
        );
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
