//! editor/run — Phase 1 finale: the editable view (GOAL.md items
//! "Editable view" + "Latency overlay").
//!
//! Owns the real window loop: SDL platform -> headless harness -> per-frame
//! arena layout -> quad batch -> Vulkan present, plus the honest latency
//! overlay. All layout decisions here are v1 simplifications documented
//! in-place (correct per-font line metrics, springs and virtual scrolling
//! arrive in Phase 2).
//!
//! ---------------------------------------------------------------------------
//! Frame loop
//! ---------------------------------------------------------------------------
//! 1. platform.pump: SDL events -> harness input events (text bytes copied
//!    into `text_buf`; insert events borrow slices of it until applied).
//!    Every appended event is pushed to the harness and applied via
//!    harness.run(). Any input event resets the caret blink timer.
//! 2. Cursor-follow scroll (immediate, no springs): if the cursor line fell
//!    outside the visible range, snap `scroll_top` so it sits `scroll_margin`
//!    lines from the crossed edge, clamped to the document.
//! 3. Per-frame arena reset (`.retain_capacity`) -> build quads. THIS arena
//!    is the allocator the zero-alloc frame-path contract (batcher docs,
//!    perf rule #2) refers to: every per-frame allocation — UTF-8 decode,
//!    line layout, batch buffers — comes from it, so steady-state frames are
//!    heap-neutral (capacity is retained across frames; only glyph-cache and
//!    GPU-side growth touch the long-lived allocator).
//! 4. Text: for each visible line, shape.decode -> shape.layoutLine ->
//!    batcher.glyph per placed glyph. Layout metrics are fixed simplifications
//!    (see `lineHeight`/`baselineOffset`): line height = font_px * 1.4,
//!    baseline offset = font_px * 1.1; proper font line metrics land later.
//! 5. Cursor: pixel x = content x0 + sum of glyph advances over the
//!    codepoints that START within the first `cursor_col` bytes (a column
//!    landing mid-codepoint counts that codepoint's full advance; bucket-0
//!    atlas lookups are fine because advances are subpixel-bucket
//!    independent). Drawn as a 2px solid quad of line height, blink-gated.
//! 6. IME: platform.composition.text drawn at the caret in a distinct color;
//!    platform.setCaretArea anchors the candidate window every frame (window
//!    coordinates — scaled from drawable pixels for HIGH_PIXEL_DENSITY).
//! 7. Renderer.draw (resize → explicit recreate; device loss → the renderer
//!    recovers internally, we drop the frame and re-upload the atlas).
//! 8. Latency overlay (risk #4 honesty): rolling 120-frame ring of full
//!    frame times (p50/p99/max) and an input->submit window recorded ONLY on
//!    frames whose pump appended >= 1 event (timestamp at pump, delta after
//!    renderer.draw returns). The photon number is pure vblank estimation —
//!    1/vsync_hz minus the measured acquire wait, floored at 0 — and is
//!    labeled "est" in the overlay.
//!
//! Exit: max_frames reached or window closed; RunStats printed to stderr.

const std = @import("std");
const platform_mod = @import("../platform/sdl.zig");
const renderer_mod = @import("../gpu/vulkan.zig");
const batcher_mod = @import("../ui/batcher.zig");
const atlas_mod = @import("../text/atlas.zig");
const shape = @import("../text/shape.zig");
const harness_mod = @import("../core/harness.zig");

// Version lives in main (the exe root); a file-level import cycle on a
// comptime const is fine in Zig and keeps the version single-sourced.
const version = @import("../main.zig").version;

// ---------------------------------------------------------------------------
// Frozen public contract
// ---------------------------------------------------------------------------

pub const RunOptions = struct {
    /// Self-terminate after N presented frames (CI smoke).
    max_frames: ?u64 = null,
    /// Smoke/demo: inject these characters one per frame through the real
    /// input -> state -> render path (exercises input->submit measurement).
    type_demo: ?[]const u8 = null,
    font_path: []const u8 = "/usr/share/fonts/TTF/DejaVuSans.ttf",
    font_px: u32 = 20,
};

pub const RunStats = struct {
    frames: u64,
    frame_p50_ns: u64,
    frame_p99_ns: u64,
    frame_max_ns: u64,
    /// Measured over frames that processed >= 1 input event (0 if none).
    input_to_submit_p99_ns: u64,
    /// Display refresh used for the photon estimate.
    vsync_hz: f32,
};

// ---------------------------------------------------------------------------
// Layout constants (v1 simplifications, all documented above)
// ---------------------------------------------------------------------------

/// Line height = font_px * 1.4 (rounded); baseline sits font_px * 1.1 from
/// the line top. Correct per-font metrics come with proper line metrics.
pub const line_height_scale: f32 = 1.4;
pub const baseline_scale: f32 = 1.1;

pub const top_pad_px: f32 = 8;
pub const content_left_px: f32 = 8;
pub const overlay_row_count: usize = 3;
pub const cursor_width_px: f32 = 2;
pub const scroll_margin_lines: usize = 3;
pub const blink_period_ms: u64 = 530;
pub const latency_window: usize = 120;
pub const default_refresh_hz: f32 = 60.0;

pub const text_color: [4]u8 = .{ 0xD8, 0xD8, 0xDC, 255 };
pub const cursor_color: [4]u8 = .{ 0xE8, 0xE8, 0xEC, 255 };
pub const ime_color: [4]u8 = .{ 0x8A, 0xD8, 0xB4, 255 };

pub const font_read_limit: std.Io.Limit = .limited(64 * 1024 * 1024);
/// After a frame's events are applied, recycle text_buf: keep capacity under
/// this threshold (zero-alloc steady state), free it beyond (a paste-heavy
/// session must not pin megabytes forever).
pub const text_recycle_bytes: usize = 64 * 1024;

pub fn lineHeight(font_px: u32) f32 {
    return @round(@as(f32, @floatFromInt(font_px)) * line_height_scale);
}

pub fn baselineOffset(font_px: u32) f32 {
    return @round(@as(f32, @floatFromInt(font_px)) * baseline_scale);
}

/// Content starts below the overlay strip (3 lines) plus one pad gap.
pub fn contentTopPx(font_px: u32) f32 {
    return 2 * top_pad_px + @as(f32, @floatFromInt(overlay_row_count)) * lineHeight(font_px);
}

/// Screen rows fully visible in a drawable of `viewport_h` pixels.
pub fn linesOnScreen(viewport_h: u32, font_px: u32) usize {
    const lh = lineHeight(font_px);
    if (lh <= 0) return 1;
    const n: usize = @intFromFloat(@floor(@as(f32, @floatFromInt(viewport_h)) / lh));
    return @max(1, n);
}

pub const LineRange = struct { first: usize, count: usize };

/// Visible line slice for the current scroll, clamped to the document.
pub fn visibleLineRange(scroll_top: usize, line_count: usize, lines_on_screen: usize) LineRange {
    if (line_count == 0 or lines_on_screen == 0) return .{ .first = 0, .count = 0 };
    const first = @min(scroll_top, line_count - 1);
    return .{ .first = first, .count = @min(lines_on_screen, line_count - first) };
}

/// Screen top y of document row `row` (relative to the first visible line).
pub fn lineTopY(font_px: u32, row: usize) f32 {
    return contentTopPx(font_px) + @as(f32, @floatFromInt(row)) * lineHeight(font_px);
}

/// Cursor-follow scroll: if `cursor_line` is outside
/// [scroll_top, scroll_top + lines_on_screen), snap so it sits `margin`
/// lines from the crossed edge; always clamped to
/// [0, max(0, line_count - lines_on_screen)].
pub fn clampScroll(
    scroll_top: usize,
    cursor_line: usize,
    lines_on_screen: usize,
    line_count: usize,
    margin: usize,
) usize {
    if (lines_on_screen == 0 or line_count == 0) return 0;
    const max_scroll = line_count - @min(line_count, lines_on_screen);
    const cur = @min(cursor_line, line_count - 1);
    const m = @min(margin, lines_on_screen);
    var s = scroll_top;
    if (cur < s) {
        s = cur -| m;
    } else if (cur > s + lines_on_screen - 1) {
        // cur >= s + lines_on_screen here, so the target is >= margin + 1.
        s = cur + 1 + m - lines_on_screen;
    }
    return @min(s, max_scroll);
}

// ---------------------------------------------------------------------------
// Cursor geometry
// ---------------------------------------------------------------------------

/// One codepoint's byte length and advance, in document order.
pub const ByteAdvance = struct { bytes: usize, advance: f32 };

/// Pixel x of a byte column: sum the advances of the codepoints that START
/// within the first `col_bytes` bytes. A column landing mid-codepoint counts
/// the full advance of the codepoint containing it (v1 caret granularity).
pub fn cursorPixelX(segments: []const ByteAdvance, col_bytes: usize) f32 {
    var x: f32 = 0;
    var consumed: usize = 0;
    for (segments) |seg| {
        if (consumed >= col_bytes) break;
        x += seg.advance;
        consumed += seg.bytes;
    }
    return x;
}

/// Caret blink phase: visible for the first half of each 2*period cycle.
pub fn blinkVisible(elapsed_ms: u64) bool {
    return (elapsed_ms / blink_period_ms) % 2 == 0;
}

// ---------------------------------------------------------------------------
// Latency measurement (pure parts)
// ---------------------------------------------------------------------------

/// Rolling ring of the last `latency_window` samples.
pub const LatencyRing = struct {
    buf: [latency_window]u64 = @splat(0),
    len: usize = 0,
    head: usize = 0, // next write slot

    pub fn record(self: *LatencyRing, ns: u64) void {
        self.buf[self.head] = ns;
        self.head = (self.head + 1) % latency_window;
        if (self.len < latency_window) self.len += 1;
    }

    pub fn empty(self: *const LatencyRing) bool {
        return self.len == 0;
    }

    /// Copies the samples oldest-to-newest into `out`; returns how many.
    pub fn copy(self: *const LatencyRing, out: []u64) usize {
        const n = @min(self.len, out.len);
        const start = if (self.len < latency_window) 0 else self.head;
        for (0..n) |i| out[i] = self.buf[(start + i) % latency_window];
        return n;
    }
};

pub const Percentiles = struct { p50_ns: u64, p99_ns: u64, max_ns: u64 };

/// Nearest-rank percentile over ascending-sorted samples (ceil(p*n/100)).
pub fn nearestRank(sorted: []const u64, percent: u32) u64 {
    if (sorted.len == 0) return 0;
    const rank = (percent * sorted.len + 99) / 100;
    return sorted[@min(rank, sorted.len) - 1];
}

/// p50/p99/max over the ring's window. `scratch` must be at least
/// `latency_window` long and is used as sort workspace (content destroyed).
pub fn ringPercentiles(ring: *const LatencyRing, scratch: *[latency_window]u64) Percentiles {
    const n = ring.copy(scratch);
    if (n == 0) return .{ .p50_ns = 0, .p99_ns = 0, .max_ns = 0 };
    const sorted = scratch[0..n];
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
    return .{
        .p50_ns = nearestRank(sorted, 50),
        .p99_ns = nearestRank(sorted, 99),
        .max_ns = sorted[n - 1],
    };
}

/// input->submit windowing: a frame measures a window only when its pump
/// appended >= 1 event. The start timestamp is taken at pump time; the
/// delta is taken after renderer.draw returns (onSubmit).
pub const InputSubmitMeter = struct {
    pending_start_ns: ?u64 = null,

    pub fn onInput(self: *InputSubmitMeter, events_appended: usize, now_ns: u64) void {
        if (events_appended > 0) self.pending_start_ns = now_ns;
    }

    /// Returns the window for this frame and arms for the next one, or null
    /// when the frame consumed no input.
    pub fn onSubmit(self: *InputSubmitMeter, draw_end_ns: u64) ?u64 {
        const start = self.pending_start_ns orelse return null;
        self.pending_start_ns = null;
        return draw_end_ns -| start;
    }
};

// ---------------------------------------------------------------------------
// Overlay text formatting
// ---------------------------------------------------------------------------

pub fn nsToMs(ns: u64) f32 {
    return @as(f32, @floatFromInt(ns)) / 1_000_000.0;
}

pub fn formatTitleLine(buf: []u8, ver: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "nitro {s}", .{ver}) catch buf[0..0];
}

pub fn formatFrameLine(buf: []u8, p50_ns: u64, p99_ns: u64, max_ns: u64) []const u8 {
    return std.fmt.bufPrint(buf, "frame p50 {d:.2}ms p99 {d:.2}ms max {d:.2}ms", .{
        nsToMs(p50_ns), nsToMs(p99_ns), nsToMs(max_ns),
    }) catch buf[0..0];
}

pub fn formatInputLine(buf: []u8, p99_ns: u64, photon_ms: f32, hz: f32) []const u8 {
    return std.fmt.bufPrint(buf, "input->submit p99 {d:.2}ms (measured) | photon ~{d:.2}ms (est @ {d:.0}Hz)", .{
        nsToMs(p99_ns), photon_ms, hz,
    }) catch buf[0..0];
}

/// Estimated input->photon latency (risk #4 honesty): pure vblank math —
/// 1/vsync_hz minus this frame's measured acquire wait, floored at 0. The
/// real value is not observable from the CPU; the overlay labels it "est".
pub fn photonEstimateMs(vsync_hz: f32, acquire_wait_ns: u64) f32 {
    if (!std.math.isFinite(vsync_hz) or vsync_hz <= 0) return 0;
    return @max(0.0, 1000.0 / vsync_hz - nsToMs(acquire_wait_ns));
}

// ---------------------------------------------------------------------------
// The run loop
// ---------------------------------------------------------------------------

/// Monotonic nanoseconds via the process Io (CLOCK_MONOTONIC equivalent).
fn nowNs(io: std.Io) u64 {
    const t = std.Io.Timestamp.now(io, .awake);
    return @intCast(t.nanoseconds);
}

fn sdlWindow(p: *const platform_mod.Platform) *platform_mod.c.SDL_Window {
    return @ptrCast(@alignCast(p.window()));
}

/// Display refresh for the photon estimate; falls back to 60 Hz when the
/// display mode is unavailable or reports 0.
fn displayRefreshHz(p: *const platform_mod.Platform) f32 {
    const win = sdlWindow(p);
    const display_id = platform_mod.c.SDL_GetDisplayForWindow(win);
    const mode = platform_mod.c.SDL_GetCurrentDisplayMode(display_id) orelse
        return default_refresh_hz;
    if (mode.*.refresh_rate > 0) return mode.*.refresh_rate;
    return default_refresh_hz;
}

/// Window coordinates per drawable pixel: SDL_SetTextInputArea takes window
/// coordinates while our layout is in drawable pixels (HIGH_PIXEL_DENSITY).
fn windowScale(p: *const platform_mod.Platform) f32 {
    const px = p.pixelSize();
    if (px[0] == 0) return 1;
    const win = sdlWindow(p);
    var w: c_int = 0;
    var h: c_int = 0;
    _ = platform_mod.c.SDL_GetWindowSize(win, &w, &h);
    return @as(f32, @floatFromInt(@max(w, 0))) / @as(f32, @floatFromInt(px[0]));
}

/// After device loss the renderer rebuilt the device and its texture list is
/// empty — re-upload the atlas and adopt the fresh texture id.
fn recoverAtlas(
    renderer: *renderer_mod.Renderer,
    texture: *renderer_mod.Texture,
    font: *const atlas_mod.Atlas,
) !void {
    texture.* = try renderer.uploadTexture(font.pixels(), font.width(), font.height());
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: RunOptions) !RunStats {
    // -- long-lived setup --------------------------------------------------
    var platform = try platform_mod.Platform.init(allocator);
    defer platform.deinit();

    // Renderer init failure (headless/no display) surfaces as-is: this
    // binary IS the interactive product; CI exercises the headless replay.
    var renderer = try renderer_mod.Renderer.init(allocator, platform.window());
    defer renderer.deinit();

    const font_bytes = std.Io.Dir.cwd().readFileAlloc(
        io,
        options.font_path,
        allocator,
        font_read_limit,
    ) catch |err| switch (err) {
        error.FileNotFound => return error.FontNotFound,
        else => return err,
    };
    defer allocator.free(font_bytes);

    var font = try atlas_mod.Atlas.init(allocator, font_bytes, options.font_px);
    defer font.deinit();

    var atlas_texture = try renderer.uploadTexture(font.pixels(), font.width(), font.height());

    var h = harness_mod.Harness.init(allocator);
    defer h.deinit();

    var events: std.ArrayList(harness_mod.InputEvent) = .empty;
    defer events.deinit(allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(allocator);

    // The per-frame arena: reset with .retain_capacity every frame. This is
    // the arena the zero-alloc frame-path contract refers to — all decode,
    // layout and batch allocations come from it, so steady-state frames are
    // heap-neutral; only glyph-cache/GPU growth touches `allocator`.
    var frame_arena = std.heap.ArenaAllocator.init(allocator);
    defer frame_arena.deinit();
    var batcher = batcher_mod.Batcher.init(frame_arena.allocator());
    defer batcher.deinit();

    // -- per-session state -------------------------------------------------
    const vsync_hz = displayRefreshHz(&platform);
    var scroll_top: usize = 0;
    var demo_frames: usize = 0;
    var frames: u64 = 0;
    var blink_reset_ns: u64 = nowNs(io);
    var frame_ring: LatencyRing = .{};
    var input_ring: LatencyRing = .{};
    var meter: InputSubmitMeter = .{};
    var scratch: [latency_window]u64 = undefined;

    while (true) {
        if (options.max_frames) |cap| {
            if (frames >= cap) break;
        }
        const frame_start = nowNs(io);

        // -- 1. input ------------------------------------------------------
        const pre = events.items.len;
        if (options.type_demo) |demo| {
            if (demo_frames < demo.len) {
                // Advance one UTF-8 codepoint per frame (byte-slicing would
                // split multi-byte characters and trip the UTF-8 guard).
                var len: usize = 1;
                while (demo_frames + len < demo.len and (demo[demo_frames + len] & 0xC0) == 0x80) len += 1;
                const ev = try platform_mod.insertTextEvent(allocator, &text_buf, demo[demo_frames .. demo_frames + len]);
                try events.append(allocator, ev);
                demo_frames += len;
            }
        }
        const pumped = platform.pump(&events, &text_buf);
        if (pumped.quit) break;
        const appended = events.items.len - pre;
        if (appended > 0) {
            // Any input resets the blink phase: the caret stays visible
            // for one full on-half after typing.
            blink_reset_ns = nowNs(io);
            meter.onInput(appended, blink_reset_ns);
        }
        for (events.items[pre..]) |event| try h.push(event);
        _ = try h.run();
        // Insert events borrow text_buf bytes only until applied; the queue
        // is drained now, so the buffer can be recycled.
        events.clearRetainingCapacity();
        if (text_buf.items.len > text_recycle_bytes) {
            text_buf.clearAndFree(allocator);
        } else {
            text_buf.clearRetainingCapacity();
        }

        if (pumped.resized) {
            renderer.recreate() catch |err| switch (err) {
                error.DeviceLost => try recoverAtlas(&renderer, &atlas_texture, &font),
                else => return err,
            };
        }

        // -- 2. cursor-follow scroll ---------------------------------------
        const display = h.display();
        const px_size = platform.pixelSize();
        const visible_rows = linesOnScreen(px_size[1], options.font_px);
        scroll_top = clampScroll(
            scroll_top,
            display.cursor_line,
            visible_rows,
            display.lines.len,
            scroll_margin_lines,
        );

        // -- 3. arena reset -> build the frame ------------------------------
        _ = frame_arena.reset(.retain_capacity);
        const arena = frame_arena.allocator();
        batcher.reset();

        const visible = visibleLineRange(scroll_top, display.lines.len, visible_rows);
        for (display.lines[visible.first..][0..visible.count], 0..) |line, row| {
            const baseline = lineTopY(options.font_px, row) + baselineOffset(options.font_px);
            const cps = try shape.decode(arena, line);
            const placed = try shape.layoutLine(arena, &font, cps, content_left_px, baseline);
            for (placed) |p| {
                if (p.glyph.sprite.w == 0 or p.glyph.sprite.h == 0) continue;
                batcher.glyph(
                    .{
                        .x = p.x,
                        .y = p.y,
                        .w = @floatFromInt(p.glyph.sprite.w),
                        .h = @floatFromInt(p.glyph.sprite.h),
                    },
                    .{
                        .u0 = @floatFromInt(p.glyph.sprite.x),
                        .v0 = @floatFromInt(p.glyph.sprite.y),
                        .u1 = @floatFromInt(p.glyph.sprite.x + p.glyph.sprite.w),
                        .v1 = @floatFromInt(p.glyph.sprite.y + p.glyph.sprite.h),
                    },
                    text_color,
                );
            }
        }

        // -- 4. caret --------------------------------------------------------
        // cursor_col counts BYTES; the caret x is the sum of advances over
        // the codepoints starting within those bytes (bucket-0 lookups are
        // fine — advances are subpixel-bucket-independent).
        const cursor_row = display.cursor_line - visible.first;
        if (cursor_row < visible.count) {
            const cursor_line_text = display.lines[display.cursor_line];
            const prefix = cursor_line_text[0..@min(display.cursor_col, cursor_line_text.len)];
            var caret_x = content_left_px;
            const prefix_cps = try shape.decode(arena, prefix);
            for (prefix_cps) |cp| caret_x += (try font.glyph(cp, 0.0)).advance;
            const caret_top = lineTopY(options.font_px, cursor_row);

            const elapsed_ms = (nowNs(io) -| blink_reset_ns) / std.time.ns_per_ms;
            if (blinkVisible(elapsed_ms)) {
                batcher.quad(
                    .{ .x = caret_x, .y = caret_top, .w = cursor_width_px, .h = lineHeight(options.font_px) },
                    cursor_color,
                );
            }

            // -- 5. IME composition ----------------------------------------
            if (platform.composition.text.len > 0) {
                const comp_cps = try shape.decode(arena, platform.composition.text);
                const comp_placed = try shape.layoutLine(
                    arena,
                    &font,
                    comp_cps,
                    caret_x,
                    caret_top + baselineOffset(options.font_px),
                );
                for (comp_placed) |p| {
                    if (p.glyph.sprite.w == 0 or p.glyph.sprite.h == 0) continue;
                    batcher.glyph(
                        .{
                            .x = p.x,
                            .y = p.y,
                            .w = @floatFromInt(p.glyph.sprite.w),
                            .h = @floatFromInt(p.glyph.sprite.h),
                        },
                        .{
                            .u0 = @floatFromInt(p.glyph.sprite.x),
                            .v0 = @floatFromInt(p.glyph.sprite.y),
                            .u1 = @floatFromInt(p.glyph.sprite.x + p.glyph.sprite.w),
                            .v1 = @floatFromInt(p.glyph.sprite.y + p.glyph.sprite.h),
                        },
                        ime_color,
                    );
                }
            }
            const scale = windowScale(&platform);
            platform.setCaretArea(
                @intFromFloat(caret_x * scale),
                @intFromFloat(caret_top * scale),
                @intFromFloat(lineHeight(options.font_px) * scale),
            );
        }

        // -- 7. latency overlay ---------------------------------------------
        const last_stats = renderer.stats();
        const frame_p = ringPercentiles(&frame_ring, &scratch);
        const input_p = ringPercentiles(&input_ring, &scratch);
        var title_buf: [64]u8 = undefined;
        var frame_buf: [96]u8 = undefined;
        var input_buf: [128]u8 = undefined;
        const overlay_lines = [3][]const u8{
            try arena.dupe(u8, formatTitleLine(&title_buf, version)),
            try arena.dupe(u8, formatFrameLine(&frame_buf, frame_p.p50_ns, frame_p.p99_ns, frame_p.max_ns)),
            try arena.dupe(u8, formatInputLine(
                &input_buf,
                input_p.p99_ns,
                photonEstimateMs(vsync_hz, last_stats.acquire_wait_ns),
                vsync_hz,
            )),
        };
        for (overlay_lines, 0..) |line, i| {
            const cps = try shape.decode(arena, line);
            const placed = try shape.layoutLine(
                arena,
                &font,
                cps,
                content_left_px,
                top_pad_px + @as(f32, @floatFromInt(i)) * lineHeight(options.font_px) +
                    baselineOffset(options.font_px),
            );
            for (placed) |p| {
                if (p.glyph.sprite.w == 0 or p.glyph.sprite.h == 0) continue;
                batcher.glyph(
                    .{
                        .x = p.x,
                        .y = p.y,
                        .w = @floatFromInt(p.glyph.sprite.w),
                        .h = @floatFromInt(p.glyph.sprite.h),
                    },
                    .{
                        .u0 = @floatFromInt(p.glyph.sprite.x),
                        .v0 = @floatFromInt(p.glyph.sprite.y),
                        .u1 = @floatFromInt(p.glyph.sprite.x + p.glyph.sprite.w),
                        .v1 = @floatFromInt(p.glyph.sprite.y + p.glyph.sprite.h),
                    },
                    text_color,
                );
            }
        }

        // -- 6. submit -------------------------------------------------------
        const batch = try batcher.finish();
        const clear_color = [4]f32{ 0.07, 0.07, 0.09, 1.0 };
        if (renderer.draw(batch, atlas_texture, clear_color)) |_| {} else |err| switch (err) {
            // Device loss was recovered internally; texture ids died with the
            // old device. Drop this frame, re-upload, continue.
            error.DeviceLost => {
                try recoverAtlas(&renderer, &atlas_texture, &font);
                continue;
            },
            else => return err,
        }

        // -- 8. measure ------------------------------------------------------
        const frame_end = nowNs(io);
        frames += 1;
        frame_ring.record(frame_end - frame_start);
        if (meter.onSubmit(frame_end)) |delta| input_ring.record(delta);
    }

    const frame_p = ringPercentiles(&frame_ring, &scratch);
    const input_p = ringPercentiles(&input_ring, &scratch);
    const stats: RunStats = .{
        .frames = frames,
        .frame_p50_ns = frame_p.p50_ns,
        .frame_p99_ns = frame_p.p99_ns,
        .frame_max_ns = frame_p.max_ns,
        .input_to_submit_p99_ns = input_p.p99_ns,
        .vsync_hz = vsync_hz,
    };
    std.debug.print(
        "nitro: frames={d} frame p50={d:.2}ms p99={d:.2}ms max={d:.2}ms input->submit p99={d:.2}ms vsync={d:.0}Hz\n",
        .{
            stats.frames,
            nsToMs(stats.frame_p50_ns),
            nsToMs(stats.frame_p99_ns),
            nsToMs(stats.frame_max_ns),
            nsToMs(stats.input_to_submit_p99_ns),
            stats.vsync_hz,
        },
    );
    return stats;
}

// ---------------------------------------------------------------------------
// Tests (no window / no GPU — everything below is pure)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "lineHeight and baselineOffset follow the documented scales" {
    try testing.expectEqual(@as(f32, 28.0), lineHeight(20));
    try testing.expectEqual(@as(f32, 22.0), baselineOffset(20));
    try testing.expectEqual(@as(f32, 2 * top_pad_px + 3 * 28.0), contentTopPx(20));
    // Line index <-> y: row 0 sits at contentTop, rows advance by line height.
    try testing.expectEqual(contentTopPx(20), lineTopY(20, 0));
    try testing.expectEqual(contentTopPx(20) + 2 * 28.0, lineTopY(20, 2));
}

test "linesOnScreen floors visible rows and never yields zero" {
    try testing.expectEqual(@as(usize, 28), linesOnScreen(800, 20));
    try testing.expectEqual(@as(usize, 1), linesOnScreen(10, 20));
    try testing.expectEqual(@as(usize, 1), linesOnScreen(0, 20));
}

test "visibleLineRange clamps to the document" {
    // 100 lines, 28 rows on screen, scroll 10 -> rows 10..37.
    try testing.expectEqual(LineRange{ .first = 10, .count = 28 }, visibleLineRange(10, 100, 28));
    // Scroll past the end clamps the first visible line.
    try testing.expectEqual(LineRange{ .first = 99, .count = 1 }, visibleLineRange(150, 100, 28));
    // Short document.
    try testing.expectEqual(LineRange{ .first = 0, .count = 3 }, visibleLineRange(0, 3, 28));
    try testing.expectEqual(LineRange{ .first = 0, .count = 0 }, visibleLineRange(0, 0, 28));
}

test "clampScroll snaps with margin when the cursor crosses an edge" {
    const los: usize = 28;
    // Cursor scrolled above the view: snap so it sits margin lines down.
    try testing.expectEqual(@as(usize, 0), clampScroll(10, 2, los, 100, scroll_margin_lines));
    // Cursor below the view (line 40, view ends at 10+28-1=37): snap so the
    // cursor sits margin lines above the bottom edge.
    try testing.expectEqual(@as(usize, 40 + 1 + scroll_margin_lines - los), clampScroll(10, 40, los, 100, scroll_margin_lines));
    // Cursor comfortably inside: scroll unchanged.
    try testing.expectEqual(@as(usize, 10), clampScroll(10, 20, los, 100, scroll_margin_lines));
    // Scroll clamped to the bottom of the document.
    try testing.expectEqual(@as(usize, 100 - los), clampScroll(10, 99, los, 100, scroll_margin_lines));
    // Degenerate viewport.
    try testing.expectEqual(@as(usize, 0), clampScroll(10, 40, 0, 100, scroll_margin_lines));
    // One-line viewport: margin collapses to 1 row, so the cursor ends up
    // at the first row of the snapped view.
    try testing.expectEqual(@as(usize, 8), clampScroll(0, 7, 1, 100, scroll_margin_lines));
}

test "cursorPixelX sums advances of codepoints starting within the column" {
    const segments = [_]ByteAdvance{
        .{ .bytes = 2, .advance = 8 }, // é
        .{ .bytes = 4, .advance = 12 }, // 🚀
        .{ .bytes = 1, .advance = 6 }, // a
    };
    try testing.expectEqual(@as(f32, 0), cursorPixelX(&segments, 0));
    try testing.expectEqual(@as(f32, 8), cursorPixelX(&segments, 1)); // mid-codepoint: full advance
    try testing.expectEqual(@as(f32, 8), cursorPixelX(&segments, 2));
    try testing.expectEqual(@as(f32, 20), cursorPixelX(&segments, 3));
    try testing.expectEqual(@as(f32, 26), cursorPixelX(&segments, 7)); // end of line
    try testing.expectEqual(@as(f32, 26), cursorPixelX(&segments, 99)); // clamped
}

test "blinkVisible toggles at the 530ms period boundary" {
    try testing.expect(blinkVisible(0));
    try testing.expect(blinkVisible(529));
    try testing.expect(!blinkVisible(530));
    try testing.expect(!blinkVisible(1059));
    try testing.expect(blinkVisible(1060));
    // Reset semantics: elapsed 0 right after input is always visible.
    try testing.expect(blinkVisible(0));
}

test "LatencyRing keeps the last window in oldest-first order" {
    var ring: LatencyRing = .{};
    for (0..latency_window + 30) |i| ring.record(i);
    try testing.expectEqual(@as(usize, latency_window), ring.len);
    var out: [latency_window]u64 = undefined;
    const n = ring.copy(&out);
    try testing.expectEqual(latency_window, n);
    try testing.expectEqual(@as(u64, 30), out[0]); // oldest survivor
    try testing.expectEqual(@as(u64, 30 + latency_window - 1), out[latency_window - 1]);
}

test "ring percentiles match a naive sort of the same window" {
    var ring: LatencyRing = .{};
    var naive: [250]u64 = undefined;
    var lcg: u32 = 0x1234abcd;
    for (0..250) |i| {
        lcg = lcg *% 1664525 +% 1013904223;
        const ns: u64 = @as(u64, lcg % 5_000_000) + 100_000;
        ring.record(ns);
        naive[i] = ns;
    }
    var naive_sorted: [latency_window]u64 = undefined;
    @memcpy(naive_sorted[0..], naive[250 - latency_window ..][0..latency_window]);
    std.mem.sort(u64, &naive_sorted, {}, std.sort.asc(u64));

    var scratch: [latency_window]u64 = undefined;
    const got = ringPercentiles(&ring, &scratch);
    try testing.expectEqual(nearestRank(&naive_sorted, 50), got.p50_ns);
    try testing.expectEqual(nearestRank(&naive_sorted, 99), got.p99_ns);
    try testing.expectEqual(naive_sorted[latency_window - 1], got.max_ns);
}

test "nearestRank is the ceil(p*n/100)-th smallest sample" {
    const samples = [_]u64{ 10, 20, 30, 40, 50, 60, 70, 80, 90, 100 };
    try testing.expectEqual(@as(u64, 50), nearestRank(&samples, 50));
    try testing.expectEqual(@as(u64, 100), nearestRank(&samples, 99));
    try testing.expectEqual(@as(u64, 100), nearestRank(&samples, 100));
    try testing.expectEqual(@as(u64, 10), nearestRank(&samples, 1));
    try testing.expectEqual(@as(u64, 0), nearestRank(&[_]u64{}, 50));
}

test "InputSubmitMeter windows only frames that consumed input" {
    var meter: InputSubmitMeter = .{};
    // Frame 1: no input -> no measurement, no state carry-over.
    try testing.expectEqual(@as(?u64, null), meter.onSubmit(1_000));
    // Frame 2: pump appended 2 events at t=500.
    meter.onInput(2, 500);
    try testing.expectEqual(@as(?u64, 700), meter.onSubmit(1_200));
    // Consumed: frame 3 (no input) measures nothing again.
    try testing.expectEqual(@as(?u64, null), meter.onSubmit(2_000));
    // Zero appended events do not arm the meter.
    meter.onInput(0, 3_000);
    try testing.expectEqual(@as(?u64, null), meter.onSubmit(4_000));
}

test "overlay lines render exact expected substrings" {
    var title_buf: [64]u8 = undefined;
    const title = formatTitleLine(&title_buf, version);
    try testing.expect(std.mem.startsWith(u8, title, "nitro "));
    try testing.expect(std.mem.endsWith(u8, title, version));

    var frame_buf: [96]u8 = undefined;
    const frame_line = formatFrameLine(&frame_buf, 1_500_000, 9_990_000, 20_000_000);
    try testing.expectEqualStrings("frame p50 1.50ms p99 9.99ms max 20.00ms", frame_line);

    var input_buf: [128]u8 = undefined;
    const input_line = formatInputLine(&input_buf, 1_000_000, photonEstimateMs(200.0, 0), 200.0);
    try testing.expectEqualStrings(
        "input->submit p99 1.00ms (measured) | photon ~5.00ms (est @ 200Hz)",
        input_line,
    );
}

test "photonEstimateMs is vblank math floored at zero" {
    try testing.expectApproxEqAbs(@as(f32, 5.0), photonEstimateMs(200.0, 0), 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 3.0), photonEstimateMs(200.0, 2_000_000), 0.0001);
    try testing.expectEqual(@as(f32, 0), photonEstimateMs(200.0, 10_000_000)); // floor
    try testing.expectEqual(@as(f32, 0), photonEstimateMs(0, 0));
    try testing.expectEqual(@as(f32, 0), photonEstimateMs(std.math.nan(f32), 0));
}
