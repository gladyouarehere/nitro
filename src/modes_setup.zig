//! modes_setup — launches the editor or the reverse-engineering surface as a
//! tab in the mode host (`framework/modes.zig`).
//!
//! `main` and `nitro re` reach the same two runners. The first launch keeps
//! its exact CLI options; a tab spawned later starts in the mode's current
//! folder with demo/capture/script inputs cleared, so it is an ordinary
//! interactive program.

const std = @import("std");
const modes = @import("framework/modes.zig");
const editor_run = @import("editor/run.zig");
const reverse_ui = @import("reverse/ui.zig");

const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    child_environ: *const std.process.Environ.Map,
    environ_map: ?*const std.process.Environ.Map,
    editor_options: editor_run.RunOptions,
    reverse_options: reverse_ui.Options,
    editor_initial: bool,
    reverse_initial: bool,
};

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    environ_map: ?*const std.process.Environ.Map,
    initial: modes.Kind,
    editor_options: editor_run.RunOptions,
    reverse_options: reverse_ui.Options,
) !void {
    // Snapshot the environment before SDL/native libraries can replace libc's
    // block: every editor tab spawns children with this same snapshot.
    // A scripted first launch (`--frames`) also bounds tabs spawned from it,
    // so a deterministic smoke terminates. Interactive launches stay null.
    var editor_base = editor_options;
    var reverse_base = reverse_options;
    if (initial == .editor and reverse_base.max_frames == null)
        reverse_base.max_frames = editor_base.max_frames;
    if (initial == .reverse and editor_base.max_frames == null)
        editor_base.max_frames = reverse_base.max_frames;
    var child_environ = try std.process.Environ.createMap(environ, allocator);
    defer child_environ.deinit();
    var context: Context = .{
        .allocator = allocator,
        .io = io,
        .child_environ = &child_environ,
        .environ_map = environ_map,
        .editor_options = editor_base,
        .reverse_options = reverse_base,
        .editor_initial = initial == .editor,
        .reverse_initial = initial == .reverse,
    };
    try modes.run(allocator, io, .{
        .ctx = @ptrCast(&context),
        .editor = editorRunner,
        .reverse = reverseRunner,
    }, initial);
}

fn editorRunner(ctx_ptr: *anyopaque, mode: *const modes.Mode) anyerror!void {
    const ctx: *Context = @ptrCast(@alignCast(ctx_ptr));
    const full = ctx.editor_initial;
    ctx.editor_initial = false;
    var options = ctx.editor_options;
    options.child_environ = ctx.child_environ;
    if (!full) {
        options.file_path = if (mode.open) |path| path else null;
        options.script = null;
        options.type_demo = null;
        options.stream_demo = null;
        options.ghost_demo = null;
        options.ghost_accept_frame = null;
        options.edit_demo = null;
        options.edit_revise = null;
        options.edit_all = false;
        options.edit_decisions = null;
        options.capture_path = null;
        options.capture_frame = null;
        options.save_frame = null;
    }
    _ = try editor_run.run(ctx.allocator, ctx.io, options);
}

fn reverseRunner(ctx_ptr: *anyopaque, mode: *const modes.Mode) anyerror!void {
    const ctx: *Context = @ptrCast(@alignCast(ctx_ptr));
    const full = ctx.reverse_initial;
    ctx.reverse_initial = false;
    var options = ctx.reverse_options;
    options.environ = ctx.environ_map;
    if (full) {
        if (mode.open) |path| options.project = path;
    } else {
        options.project = if (mode.open) |path| path else null;
        options.capture_path = null;
        options.capture_frame = null;
        options.control = false;
    }
    const stats = try reverse_ui.run(ctx.allocator, ctx.io, options);
    var buf: [256]u8 = undefined;
    std.debug.print("{s}\n", .{reverse_ui.formatStatsLine(&buf, stats)});
}
