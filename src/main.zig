//! nitro — entry point and CLI dispatch.
//!
//! - `nitro` (no args): launches the reverse-engineering project menu.
//!   `nitro run` keeps the ordinary editor launch.
//! - `nitro re ...`: reverse-engineering surface and its external-agent CLI.
//! - `nitro PATH`: opens a directory, or opens a file with its parent as the
//!   startup workspace. Relative paths are interpreted from the caller's cwd.
//! - `nitro run [--frames N] [--type TEXT] [--file PATH] [--stream TEXT]
//!   [--ghost TEXT] [--edit TEXT] [--edit-revise TEXT] [--edit-all]
//!   [--edit-decisions ar...] [--ghost-accept-frame N] [--save-frame N]`:
//!   launches the real editor. `--type` injects
//!   text through input; `--stream` drives the Phase 2 edit animation;
//!   `--ghost` injects an offline completion and `--ghost-accept-frame N`
//!   accepts it deterministically. `--edit` streams an offline AI replacement
//!   for the cursor's current line; `--edit-all` targets the whole document
//!   and `--edit-decisions` drives post-stream hunk review after a rendered
//!   controls frame. Real sidecar completions use `--ai-provider`,
//!   `--ai-model`, `--ai-base-url`, and `--sidecar`: Ctrl+Space requests a
//!   ghost, Ctrl+E requests a streamed line edit, Tab accepts a ghost, Escape
//!   dismisses, and Alt+Up/Down/Enter/Backspace operate hunk review.
//!   `--hdr auto|on` requests an scRGB HDR swapchain (`on` fails rather than
//!   silently presenting SDR) and `--sdr-white NITS` sets where SDR white
//!   lands inside that HDR container.
//! - `nitro stream [--frames N] [--cps F] [--at N] [--text TEXT]`: the
//!   headless deterministic Phase 2 insert-expand plus deletion-collapse demo
//!   (no window, fixed frame deltas); prints one statistics line for each.
//! - `nitro ghost`: deterministic offline ghost lifecycle smoke (multiline
//!   preview, spring fade, replacement, staleness, cancellation, acceptance).
//! - `nitro graph [--frames N] [--dir PATH] [--font PATH] [--no-labels]`: the
//!   3D codebase-graph view — the scanned source tree as depth-tested
//!   geometry with 2D labels composed over it. Deterministic scan and layout,
//!   so the same tree always renders the same shape.
//! - `nitro morph`: deterministic offline adversarial-streaming-edit demo
//!   (model revising earlier text mid-stream → re-anchor tail only); prints
//!   one statistics line.
//! - `nitro replay [seed] [events]`: deterministic headless replay through
//!   core/harness, prints the ReplayResult fields.
//! - `nitro --version` / `nitro version`: prints `nitro {version}`.
//! Unknown arguments print the usage line.

const std = @import("std");
const harness_mod = @import("core/harness.zig");
const ai_protocol = @import("ai/protocol.zig");

/// Semantic version of the nitro editor (keep in sync with build.zig.zon).
pub const version = "0.0.0";

fn printUsage() void {
    std.debug.print(
        "usage: nitro\n" ++
            "       nitro PATH [editor options]\n" ++
            "       nitro [run [--frames N] [--type TEXT] [--file PATH] [--stream TEXT] [--cps F] [--chunk N] [--chunk-frames N]\n" ++
            "                  [--zoom FLOAT] [--window WxH] [--no-session] [--hdr off|auto|on] [--sdr-white NITS]\n" ++
            "                  [--font PATH] [--ui-state PATH] [--no-ui-state]\n" ++
            "                  [--ghost TEXT] [--ghost-accept-frame N] [--save-frame N]\n" ++
            "                  [--edit TEXT] [--edit-revise TEXT] [--edit-all] [--edit-decisions ar...]\n" ++
            "                  [--ai-provider NAME] [--ai-model NAME] [--ai-base-url URL] [--sidecar PATH]\n" ++
            "             | stream [--frames N] [--cps F] [--at N] [--text TEXT]\n" ++
            "             | graph [--frames N] [--dir PATH] [--font PATH] [--no-labels]\n" ++
            "             | ghost\n" ++
            "             | morph\n" ++
            "             | demo [--frames N] [--window WxH] [--capture FILE] [--font PATH]\n" ++
            "             | replay [seed] [events]\n" ++
            "             | login openrouter|chatgpt|claude\n" ++
            "             | logout openrouter|chatgpt|claude\n" ++
            "             | auth\n" ++
            "             | extensions\n" ++
            "             | re [--project PATH] [--frames N] [--capture FILE] [--window WxH] [--control PATH]\n" ++
            "             | re projects|open PATH|status|symbols [FILTER]|goto SYMBOL\n" ++
            "                  decompile [SYMBOL]|disassembly [SYMBOL]|rename SYMBOL NAME|rename-var SYMBOL OLD NEW|ctl JSON\n" ++
            "             | lsp-check PATH [diagnostics|hover]\n" ++
            "             | notebook convert INPUT.ipynb OUTPUT.py\n" ++
            "             | notebook convert INPUT.py OUTPUT.ipynb\n" ++
            "             | version]\n",
        .{},
    );
}

fn isLoginProvider(name: []const u8) bool {
    return std.mem.eql(u8, name, "openrouter") or
        std.mem.eql(u8, name, "chatgpt") or
        std.mem.eql(u8, name, "claude");
}

fn isEditorPathArgument(arg: []const u8) bool {
    if (std.mem.startsWith(u8, arg, "-")) return false;
    for ([_][]const u8{ "run", "stream", "ghost", "morph", "replay", "graph", "demo", "login", "logout", "auth", "extensions", "lsp-check", "notebook", "version", "re" }) |command| {
        if (std.mem.eql(u8, arg, command)) return false;
    }
    return true;
}

const LaunchTarget = struct {
    directory: []u8,
    file_path: ?[]u8,

    fn init(allocator: std.mem.Allocator, io: std.Io, base: std.Io.Dir, path: []const u8) !LaunchTarget {
        if (path.len == 0) return error.FileNotFound;
        const kind = if (base.statFile(io, path, .{})) |stat| stat.kind else |err| switch (err) {
            // Like --file, a new filename is allowed if its parent exists.
            error.FileNotFound => if (std.fs.path.isSep(path[path.len - 1])) return err else std.Io.File.Kind.file,
            else => return err,
        };
        if (kind != .directory and kind != .file) return error.UnsupportedFileType;
        const directory_path = if (kind == .directory) path else std.fs.path.dirname(path) orelse ".";
        var directory = try base.openDir(io, directory_path, .{});
        defer directory.close(io);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try directory.realPath(io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..len]);
        errdefer allocator.free(root);
        return .{
            .directory = root,
            .file_path = if (kind == .file) try std.fs.path.join(allocator, &.{ root, std.fs.path.basename(path) }) else null,
        };
    }

    fn deinit(self: LaunchTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.directory);
        if (self.file_path) |path| allocator.free(path);
    }
};

fn absoluteArgumentPath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    return std.fs.path.resolve(allocator, &.{ cwd, path });
}

fn runEditor(init: std.process.Init, options: editor.run.RunOptions) !void {
    // Snapshot before SDL/native libraries can mutate libc's environment block.
    // Zig's startup environment is borrowed; later child spawning must never
    // dereference that potentially replaced block, including a bare launch.
    var child_environ = try std.process.Environ.createMap(init.minimal.environ, init.gpa);
    defer child_environ.deinit();
    var configured = options;
    configured.child_environ = &child_environ;
    _ = try editor.run.run(init.gpa, init.io, configured);
}

fn runAuthSidecar(init: std.process.Init, command: []const u8, provider: ?[]const u8) !void {
    const sidecar_path = try @import("ai/client.zig").bundledSidecarPath(init.gpa, init.io);
    defer init.gpa.free(sidecar_path);

    const argv: []const []const u8 = if (provider) |name|
        &.{ sidecar_path, command, name }
    else
        &.{ sidecar_path, command };
    var child_environ = std.process.Environ.Map.init(init.gpa);
    defer child_environ.deinit();
    var spawn_options: std.process.SpawnOptions = .{ .argv = argv };
    if (@import("builtin").os.tag == .windows) {
        // A child with no environ_map inherits the parent environment, which
        // is what the POSIX path below reproduces via the raw block.
    } else {
        try child_environ.putPosixBlock(init.minimal.environ.block.view());
        spawn_options.environ_map = &child_environ;
    }
    var child = try std.process.spawn(init.io, spawn_options);
    const term = try child.wait(init.io);
    switch (term) {
        .exited => |code| if (code != 0) std.process.exit(code),
        else => std.process.exit(1),
    }
}

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next(); // program name
    const sub = args.next() orelse {
        // Branch prototype default: a bare launch is the reverse-engineering
        // surface. `nitro run` (without arguments) remains the editor.
        if (comptime modes.available) {
            try modes_setup.run(init.gpa, init.io, init.minimal.environ, init.environ_map, .reverse, .{}, .{});
        } else {
            reverse.runWindow(init.gpa, init.io, init.environ_map, .{}) catch |err| return err;
        }
        return;
    };
    if (std.mem.eql(u8, sub, "re")) {
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(init.gpa);
        while (args.next()) |arg| try list.append(init.gpa, arg);
        if (comptime modes.available) {
            switch (reverse.parseArgs(list.items) catch .help) {
                .window => |options| {
                    try modes_setup.run(init.gpa, init.io, init.minimal.environ, init.environ_map, .reverse, .{}, options);
                    return;
                },
                else => {},
            }
        }
        try reverse.handleArgs(init.gpa, init.io, init.environ_map, list.items);
        return;
    }
    if (std.mem.eql(u8, sub, "notebook")) {
        const action = args.next() orelse return error.ExpectedNotebookAction;
        if (!std.mem.eql(u8, action, "convert")) return error.UnknownNotebookAction;
        const input = args.next() orelse return error.ExpectedInputPath;
        const output = args.next() orelse return error.ExpectedOutputPath;
        if (args.next() != null) return error.UnexpectedArgument;
        try @import("editor/notebook_cli.zig").convert(init.gpa, init.io, input, output);
        return;
    }
    if (std.mem.eql(u8, sub, "auth")) {
        if (args.next() != null) {
            printUsage();
            return;
        }
        try runAuthSidecar(init, "status", null);
        return;
    }
    if (std.mem.eql(u8, sub, "login") or std.mem.eql(u8, sub, "logout")) {
        const provider = args.next() orelse {
            printUsage();
            return;
        };
        if (args.next() != null) {
            printUsage();
            return;
        }
        if (!isLoginProvider(provider)) {
            std.debug.print("nitro: unknown login provider `{s}`\n", .{provider});
            printUsage();
            return;
        }
        try runAuthSidecar(init, sub, provider);
        return;
    }
    if (std.mem.eql(u8, sub, "extensions")) {
        // What the editor would actually load, so a config can be checked
        // without opening a window and guessing.
        var runtime = try editor.extensions.Runtime.init(init.gpa);
        defer runtime.deinit();
        std.debug.print("settings: vim={} caret_blink={}", .{ runtime.vim, runtime.caret_blink });
        if (runtime.font_size) |size| std.debug.print(" font_size={d}", .{size});
        if (runtime.font_path) |path| std.debug.print(" font_path={s}", .{path});
        if (runtime.text_sharpen) |sharpen| std.debug.print(" text_sharpen={d:.2}", .{sharpen});
        std.debug.print("\ncommands ({d}):\n", .{runtime.names.items.len});
        for (runtime.names.items) |name| std.debug.print("  {s}\n", .{name});
        // Resolved the same way the editor resolves them, so a keybind this
        // listing shows is one that will actually fire.
        var bindings = try editor.run.resolveBindings(init.gpa, &runtime);
        defer bindings.deinit(init.gpa);
        std.debug.print("keys ({d} usable of {d} declared; any rejected ones are named above):\n", .{ bindings.items.len, runtime.bindings.items.len });
        for (runtime.bindings.items) |binding| {
            std.debug.print("  {s} -> {s} (vim={s}, language={s})\n", .{ binding.keys, binding.command, binding.vim_mode, binding.language });
        }
        std.debug.print("languages ({d}):\n", .{runtime.languages.items.len});
        for (runtime.languages.items) |language| {
            std.debug.print("  {s}:", .{language.name});
            for (language.extensions) |suffix| std.debug.print(" {s}", .{suffix});
            if (language.server.len != 0) std.debug.print(" -> {s}", .{language.server[0]});
            std.debug.print("\n", .{});
        }
        if (runtime.notification().len != 0) std.debug.print("last error: {s}\n", .{runtime.notification()});
        return;
    }
    if (std.mem.eql(u8, sub, "demo")) {
        var options: @import("framework/demo.zig").Options = .{};
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--frames")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                options.max_frames = std.fmt.parseInt(u64, v, 10) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--capture")) {
                options.capture_path = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--capture-frame")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                options.capture_frame = std.fmt.parseInt(u64, v, 10) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--window")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                const x_index = std.mem.indexOfScalar(u8, v, 'x') orelse {
                    printUsage();
                    return;
                };
                const w = std.fmt.parseInt(u32, v[0..x_index], 10) catch {
                    printUsage();
                    return;
                };
                const h = std.fmt.parseInt(u32, v[x_index + 1 ..], 10) catch {
                    printUsage();
                    return;
                };
                if (w < 320 or h < 240 or w > 16384 or h > 16384) {
                    std.debug.print("--window must be 320x240..16384x16384 logical pixels\n", .{});
                    printUsage();
                    return;
                }
                options.window_size = .{ w, h };
            } else if (std.mem.eql(u8, arg, "--font")) {
                options.font_path = args.next() orelse {
                    printUsage();
                    return;
                };
            } else {
                std.debug.print("nitro demo: unknown option `{s}`\n", .{arg});
                printUsage();
                return;
            }
        }
        try @import("framework/demo.zig").run(init.gpa, init.io, options);
        return;
    }
    if (std.mem.eql(u8, sub, "lsp-check")) {
        const path = args.next() orelse return error.ExpectedFixturePath;
        const feature = args.next() orelse "diagnostics";
        try @import("lsp/check.zig").run(init.gpa, init.io, path, !std.mem.eql(u8, feature, "hover"));
        return;
    }
    if (std.mem.eql(u8, sub, "run") or std.mem.eql(u8, sub, "--") or isEditorPathArgument(sub)) {
        var options: editor.run.RunOptions = .{};
        var positional_only = std.mem.eql(u8, sub, "--");
        var launch_path: ?[]const u8 = if (positional_only) args.next() else if (std.mem.eql(u8, sub, "run")) null else sub;
        if (positional_only and launch_path == null) {
            printUsage();
            return;
        }
        var type_demo: ?[]const u8 = null;
        var stream_demo: ?[]const u8 = null;
        var ghost_demo: ?[]const u8 = null;
        var edit_demo: ?[]const u8 = null;
        var edit_revise: ?[]const u8 = null;
        while (args.next()) |arg| {
            if (positional_only) {
                if (launch_path != null) {
                    std.debug.print("nitro: specify one file or directory\n", .{});
                    return;
                }
                launch_path = arg;
                continue;
            }
            if (std.mem.eql(u8, arg, "--")) {
                positional_only = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--frames")) {
                const n = args.next() orelse {
                    printUsage();
                    return;
                };
                options.max_frames = std.fmt.parseInt(u64, n, 10) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--file")) {
                options.file_path = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--text-sharpen")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                options.text_sharpen = std.fmt.parseFloat(f32, v) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--vim")) {
                options.modal = true;
                options.modal_explicit = true;
            } else if (std.mem.eql(u8, arg, "--no-ui-state")) {
                options.persist_ui = false;
            } else if (std.mem.eql(u8, arg, "--ui-state")) {
                options.ui_state_path = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--font")) {
                options.font_path = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--no-session")) {
                options.session = false;
            } else if (std.mem.eql(u8, arg, "--script")) {
                options.script = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--capture")) {
                options.capture_path = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--capture-frame")) {
                const n = args.next() orelse {
                    printUsage();
                    return;
                };
                options.capture_frame = std.fmt.parseInt(u64, n, 10) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--window")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                const x_index = std.mem.indexOfScalar(u8, v, 'x') orelse {
                    std.debug.print("--window must be WxH logical pixels, e.g. --window 1600x1000\n", .{});
                    printUsage();
                    return;
                };
                const w = std.fmt.parseInt(u32, v[0..x_index], 10) catch 0;
                const h = std.fmt.parseInt(u32, v[x_index + 1 ..], 10) catch 0;
                if (w < 320 or h < 240 or w > 16384 or h > 16384) {
                    std.debug.print("--window must be 320x240..16384x16384 logical pixels\n", .{});
                    printUsage();
                    return;
                }
                options.window_size = .{ w, h };
            } else if (std.mem.eql(u8, arg, "--type")) {
                type_demo = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--zoom")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                const z = std.fmt.parseFloat(f32, v) catch {
                    printUsage();
                    return;
                };
                if (z < 0.1 or z > 32.0 or !std.math.isFinite(z)) {
                    std.debug.print("--zoom FLOAT must be between 0.1 and 32.0\n", .{});
                    printUsage();
                    return;
                }
                options.zoom = z;
                options.zoom_explicit = true;
            } else if (std.mem.eql(u8, arg, "--hdr")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                options.hdr = if (std.mem.eql(u8, v, "off"))
                    .off
                else if (std.mem.eql(u8, v, "auto"))
                    .auto
                else if (std.mem.eql(u8, v, "on"))
                    .on
                else {
                    std.debug.print("--hdr must be off, auto or on\n", .{});
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--sdr-white")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                const nits = std.fmt.parseFloat(f32, v) catch {
                    printUsage();
                    return;
                };
                if (!std.math.isFinite(nits) or nits < 1.0 or nits > 10000.0) {
                    std.debug.print("--sdr-white NITS must be between 1 and 10000\n", .{});
                    printUsage();
                    return;
                }
                options.sdr_white_nits = nits;
            } else if (std.mem.eql(u8, arg, "--stream")) {
                stream_demo = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--ghost")) {
                ghost_demo = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--edit")) {
                edit_demo = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--edit-revise")) {
                edit_revise = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--edit-all")) {
                options.edit_all = true;
            } else if (std.mem.eql(u8, arg, "--edit-decisions")) {
                options.edit_decisions = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--ghost-accept-frame")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                options.ghost_accept_frame = std.fmt.parseInt(u64, v, 10) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--save-frame")) {
                const v = args.next() orelse {
                    printUsage();
                    return;
                };
                options.save_frame = std.fmt.parseInt(u64, v, 10) catch {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--ai-provider")) {
                const name = args.next() orelse {
                    printUsage();
                    return;
                };
                options.ai_provider = ai_protocol.Provider.fromWire(name) orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--ai-model")) {
                options.ai_model = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--ai-base-url")) {
                options.ai_base_url = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--sidecar")) {
                options.sidecar_path = args.next() orelse {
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
            } else if (!std.mem.startsWith(u8, arg, "-") and launch_path == null) {
                launch_path = arg;
            } else {
                printUsage();
                return;
            }
        }
        var launch_target: ?LaunchTarget = null;
        defer if (launch_target) |target| target.deinit(init.gpa);
        if (launch_path) |path| {
            if (options.file_path != null) {
                std.debug.print("nitro: specify a path or --file, not both\n", .{});
                return;
            }
            launch_target = LaunchTarget.init(init.gpa, init.io, .cwd(), path) catch |err| {
                std.debug.print("nitro: cannot open `{s}` ({s})\n", .{ path, @errorName(err) });
                std.process.exit(1);
            };
            options.file_path = launch_target.?.file_path;
        }
        options.type_demo = type_demo;
        options.stream_demo = stream_demo;
        options.ghost_demo = ghost_demo;
        options.edit_demo = edit_demo;
        options.edit_revise = edit_revise;
        // Invalid UTF-8 argv would surface later as error.InvalidUtf8 escaping
        // run(); reject it here with a usage message instead.
        if (stream_demo) |text| {
            if (!std.unicode.utf8ValidateSlice(text)) {
                std.debug.print("--stream TEXT must be valid UTF-8\n", .{});
                printUsage();
                return;
            }
        }
        if (ghost_demo) |text| {
            if (!std.unicode.utf8ValidateSlice(text)) {
                std.debug.print("--ghost TEXT must be valid UTF-8\n", .{});
                printUsage();
                return;
            }
        }
        if (edit_demo) |text| {
            if (!std.unicode.utf8ValidateSlice(text)) {
                std.debug.print("--edit TEXT must be valid UTF-8\n", .{});
                printUsage();
                return;
            }
        }
        if (edit_revise) |text| {
            if (!std.unicode.utf8ValidateSlice(text)) {
                std.debug.print("--edit-revise TEXT must be valid UTF-8\n", .{});
                printUsage();
                return;
            }
        }
        if (options.edit_decisions) |decisions| {
            for (decisions) |decision| {
                if (decision != 'a' and decision != 'r') {
                    std.debug.print("--edit-decisions accepts only 'a' and 'r'\n", .{});
                    printUsage();
                    return;
                }
            }
        }
        if (stream_demo != null and ghost_demo != null) {
            std.debug.print("--stream and --ghost are mutually exclusive\n", .{});
            printUsage();
            return;
        }
        // The scripted --stream demo drives staging's shadow directly; the
        // live controller path (--edit, or Ctrl+E with a sidecar) owns the
        // same pool. Only one staged-edit pipeline may run per session.
        if (stream_demo != null and edit_demo != null) {
            std.debug.print("--stream and --edit are mutually exclusive\n", .{});
            printUsage();
            return;
        }
        if (ghost_demo != null and edit_demo != null) {
            std.debug.print("--ghost and --edit are mutually exclusive: a live staged edit suppresses ghost proposals\n", .{});
            printUsage();
            return;
        }
        if (options.ghost_accept_frame != null and ghost_demo == null) {
            std.debug.print("--ghost-accept-frame requires --ghost\n", .{});
            printUsage();
            return;
        }
        if (edit_revise != null and edit_demo == null) {
            std.debug.print("--edit-revise requires --edit\n", .{});
            printUsage();
            return;
        }
        if (options.edit_all and edit_demo == null) {
            std.debug.print("--edit-all requires --edit\n", .{});
            printUsage();
            return;
        }
        if (options.edit_decisions != null and edit_demo == null) {
            std.debug.print("--edit-decisions requires --edit\n", .{});
            printUsage();
            return;
        }
        if (options.save_frame != null and options.file_path == null) {
            std.debug.print("--save-frame requires --file\n", .{});
            printUsage();
            return;
        }
        if (ghost_demo != null and options.ai_model != null) {
            std.debug.print("--ghost and --ai-model are mutually exclusive: --ghost drives the deterministic offline demo, which --ai-model's idle debounce would replace\n", .{});
            printUsage();
            return;
        }
        if (edit_demo != null and options.ai_model != null) {
            std.debug.print("--edit and --ai-model are mutually exclusive: --edit drives the deterministic offline demo through the controller the live Ctrl+E path would drive\n", .{});
            printUsage();
            return;
        }
        if (launch_target) |target| {
            // Resolve auxiliary CLI paths before changing the startup cwd.
            // The editor and all its workers then begin in the chosen folder.
            // Arena-owned argument paths live until the CLI session exits.
            if (options.capture_path) |path| options.capture_path = try absoluteArgumentPath(init.arena.allocator(), init.io, path);
            if (options.sidecar_path) |path| options.sidecar_path = try absoluteArgumentPath(init.arena.allocator(), init.io, path);
            if (options.font_path) |path| options.font_path = try absoluteArgumentPath(init.arena.allocator(), init.io, path);
            if (options.ui_state_path) |path| options.ui_state_path = try absoluteArgumentPath(init.arena.allocator(), init.io, path);
            try std.process.setCurrentPath(init.io, target.directory);
        }
        if (comptime modes.available) {
            try modes_setup.run(init.gpa, init.io, init.minimal.environ, init.environ_map, .editor, options, .{});
        } else {
            try runEditor(init, options);
        }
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
        // Use the same bundled face as the interactive editor.
        const font_path: ?[]const u8 = null;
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
    if (std.mem.eql(u8, sub, "ghost")) {
        if (args.next() != null) {
            printUsage();
            return;
        }
        const stats = try editor.ghost.runDemo(init.gpa);
        var buf: [256]u8 = undefined;
        std.debug.print("{s}\n", .{editor.ghost.formatDemoStats(&buf, stats)});
        return;
    }
    if (std.mem.eql(u8, sub, "morph")) {
        if (args.next() != null) {
            printUsage();
            return;
        }
        // Deterministic adversarial-stream demo: a patience-anchored prefix
        // survives the model revising its earlier output mid-stream; only
        // the active tail is re-diffed and re-anchored, and the final target
        // commits as one undoable morph.
        const stats = try editor.streaming.runAdversarial(init.gpa);
        var buf: [256]u8 = undefined;
        std.debug.print("{s}\n", .{editor.streaming.formatDemoStats(&buf, stats)});
        return;
    }

    if (std.mem.eql(u8, sub, "graph")) {
        var options: editor.graph.Options = .{};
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
            } else if (std.mem.eql(u8, arg, "--dir")) {
                options.dir = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--font")) {
                options.font_path = args.next() orelse {
                    printUsage();
                    return;
                };
            } else if (std.mem.eql(u8, arg, "--no-labels")) {
                options.labels = false;
            } else {
                printUsage();
                return;
            }
        }
        const stats = try editor.graph.run(init.gpa, init.io, options);
        var buf: [512]u8 = undefined;
        std.debug.print("{s}\n", .{editor.graph.formatStatsLine(&buf, stats)});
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
const reverse = @import("reverse/cli.zig");
const modes = @import("framework/modes.zig");
const modes_setup = @import("modes_setup.zig");

test "positional nested file opens in its parent and directory paths open without a file" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "myproject/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "myproject/src/main.c", .data = "int main(void) { return 0; }\n" });

    var file_target = try LaunchTarget.init(a, io, tmp.dir, "myproject/src/main.c");
    defer file_target.deinit(a);
    var directory_target = try LaunchTarget.init(a, io, tmp.dir, "myproject/src/");
    defer directory_target.deinit(a);
    try std.testing.expectEqualStrings(directory_target.directory, file_target.directory);
    try std.testing.expect(directory_target.file_path == null);
    try std.testing.expect(std.fs.path.isAbsolute(file_target.file_path.?));
    try std.testing.expectEqualStrings("main.c", std.fs.path.basename(file_target.file_path.?));
    const opened = try std.Io.Dir.cwd().readFileAlloc(io, file_target.file_path.?, a, .limited(1024));
    defer a.free(opened);
    try std.testing.expectEqualStrings("int main(void) { return 0; }\n", opened);

    var absolute_target = try LaunchTarget.init(a, io, .cwd(), file_target.file_path.?);
    defer absolute_target.deinit(a);
    try std.testing.expectEqualStrings(file_target.directory, absolute_target.directory);
    try std.testing.expectEqualStrings(file_target.file_path.?, absolute_target.file_path.?);
}

test "dot and spaced filenames resolve while missing parents fail" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "main file.c", .data = "hello" });
    var dot = try LaunchTarget.init(a, io, tmp.dir, ".");
    defer dot.deinit(a);
    try std.testing.expect(dot.file_path == null);
    var spaced = try LaunchTarget.init(a, io, tmp.dir, "main file.c");
    defer spaced.deinit(a);
    try std.testing.expectEqualStrings(dot.directory, spaced.directory);
    var new_file = try LaunchTarget.init(a, io, tmp.dir, "new.c");
    defer new_file.deinit(a);
    try std.testing.expectEqualStrings(dot.directory, new_file.directory);
    try std.testing.expectEqualStrings("new.c", std.fs.path.basename(new_file.file_path.?));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "new.c", .{}));
    try std.testing.expectError(error.FileNotFound, LaunchTarget.init(a, io, tmp.dir, "missing/src/main.c"));
    try std.testing.expectError(error.FileNotFound, LaunchTarget.init(a, io, tmp.dir, "missing/"));
}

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
