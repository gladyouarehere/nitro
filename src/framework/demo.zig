//! framework/demo — a complete program on the reusable framework.
//!
//! `nitro demo` animates bouncing quads and a text overlay. It is deliberately
//! small: every line is either framework API or the program's own game state,
//! so it doubles as the reference for other programs (tools, simulations,
//! viewers, games) built on Nitro's GPU/UI stack.

const std = @import("std");
const nitro = @import("root.zig");
const capture_mod = @import("../gpu/capture.zig");

pub const Options = struct {
    max_frames: ?u64 = null,
    capture_path: ?[]const u8 = null,
    capture_frame: ?u64 = null,
    window_size: ?[2]u32 = null,
    font_path: ?[]const u8 = null,
    font_px: u32 = 16,
};

const Ball = struct {
    x: f32,
    y: f32,
    vx: f32,
    vy: f32,
    size: f32,
    color: [4]u8,
};

const balls = [_]Ball{
    .{ .x = 120, .y = 140, .vx = 190, .vy = 150, .size = 54, .color = .{ 0x7A, 0xB8, 0xF0, 255 } },
    .{ .x = 420, .y = 260, .vx = -140, .vy = 210, .size = 72, .color = .{ 0x8A, 0xD8, 0xB4, 255 } },
    .{ .x = 700, .y = 180, .vx = 230, .vy = -170, .size = 44, .color = .{ 0xD6, 0xB4, 0x62, 255 } },
    .{ .x = 880, .y = 420, .vx = -210, .vy = -120, .size = 66, .color = .{ 0xC8, 0x8A, 0xD8, 255 } },
    .{ .x = 260, .y = 480, .vx = 160, .vy = -220, .size = 38, .color = .{ 0xE8, 0x8A, 0x8A, 255 } },
};

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    const font_bytes = try nitro.default_font.read(allocator, io, options.font_path);
    defer allocator.free(font_bytes);
    var app = try nitro.App.init(allocator, .{
        .title = "nitro demo",
        .window_size = options.window_size,
        .font_bytes = font_bytes,
        .font_px = options.font_px,
    });
    defer app.deinit();

    var state = balls;
    var frames: u64 = 0;
    while (options.max_frames == null or frames < options.max_frames.?) {
        const frame = try app.begin();
        if (frame.quit) break;
        for (frame.events) |event| {
            if (event == .key_down and event.key_down.key == nitro.platform.c.SDLK_ESCAPE) {
                return;
            }
        }
        const dt = @min(frame.dt_s, 0.1);
        const arena = app.arena.allocator();
        for (&state) |*ball| {
            ball.x += ball.vx * dt;
            ball.y += ball.vy * dt;
            if (ball.x < 0) {
                ball.x = 0;
                ball.vx = @abs(ball.vx);
            } else if (ball.x + ball.size > frame.width) {
                ball.x = @max(0, frame.width - ball.size);
                ball.vx = -@abs(ball.vx);
            }
            if (ball.y < 0) {
                ball.y = 0;
                ball.vy = @abs(ball.vy);
            } else if (ball.y + ball.size > frame.height) {
                ball.y = @max(0, frame.height - ball.size);
                ball.vy = -@abs(ball.vy);
            }
            app.batcher.quad(.{ .x = ball.x, .y = ball.y, .w = ball.size, .h = ball.size }, ball.color);
        }
        try drawText(arena, &app.batcher, &app.font, "nitro framework", 24, 36, .{ 0xE8, 0xE8, 0xEC, 255 });
        var status: [96]u8 = undefined;
        const label = try std.fmt.bufPrint(&status, "frame {d}  {d}x{d}  {d:.1} fps", .{
            frames,
            @as(u32, @intFromFloat(frame.width)),
            @as(u32, @intFromFloat(frame.height)),
            if (frame.dt_s > 0) 1.0 / frame.dt_s else 0,
        });
        try drawText(arena, &app.batcher, &app.font, label, 24, 60, .{ 0x78, 0x82, 0x91, 255 });

        const capture_this_frame = if (options.capture_path != null)
            frames == (options.capture_frame orelse (options.max_frames orelse 0) -| 1)
        else
            false;
        if (capture_this_frame) try app.rendererPtr().armCapture();
        app.present(null) catch |err| switch (err) {
            error.DeviceLost => continue,
            else => return err,
        };
        if (capture_this_frame) {
            const pixels = try app.rendererPtr().captureFrame(allocator);
            defer allocator.free(pixels);
            const extent = app.rendererPtr().captureExtent();
            const png = try capture_mod.encodePng(allocator, pixels, extent[0], extent[1]);
            defer allocator.free(png);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = options.capture_path.?, .data = png });
        }

        frames += 1;
        app.winPtr().idle_wait_ms = app.pace();
    }
    std.debug.print("demo frames={d}\n", .{frames});
}

fn drawText(
    arena: std.mem.Allocator,
    batcher: *nitro.Batcher,
    font: *nitro.Font,
    text: []const u8,
    x: f32,
    baseline: f32,
    color: [4]u8,
) !void {
    const codepoints = try nitro.shape.decode(arena, text);
    const placed = try nitro.shape.layoutRun(arena, font, codepoints, &.{}, x, baseline);
    for (placed) |p| {
        batcher.glyph(
            .{ .x = p.x, .y = p.y, .w = p.glyph.width, .h = p.glyph.height },
            p.glyph.curve_first,
            p.glyph.curve_count,
            color,
        );
    }
}
