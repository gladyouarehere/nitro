//! editor/run — interactive view, latency overlay, and durable file sessions.
//!
//! Owns the real window loop: SDL platform -> headless harness -> per-frame
//! arena layout -> quad batch -> Vulkan present, plus the honest latency
//! overlay. File-backed sessions feed immutable rope snapshots to the
//! persistence worker; the frame thread only queues snapshots and drains
//! acknowledgements. Motion is presentation-only: critically damped springs
//! animate document scroll and caret geometry here without entering the
//! deterministic editor core.
//!
//! ---------------------------------------------------------------------------
//! Frame loop
//! ---------------------------------------------------------------------------
//! 1. platform.pump: SDL events -> harness input events (text bytes copied
//!    into `text_buf`; insert events borrow slices of it until applied).
//!    Every appended event is pushed to the harness and applied via
//!    harness.run(). Any input event resets the caret blink timer.
//! 2. Stream/staging driver (only with `RunOptions.stream_demo`, the Phase 2
//!    DoD demo): stage an empty replacement at the cursor and reserve the
//!    known full stream size during setup, then per frame push the next chunk
//!    of scripted text and advance the typewriter reveal. Pushing precedes
//!    revealing AND stays strictly ahead of it — `staging.revealedBytes`,
//!    the single source of the rate rule, catching up to the end of the
//!    accumulated text flips the edit to `.staged` and makes further pushes
//!    fail, so the chunk cadence is a floor and a faster reveal pulls chunks
//!    in early.
//!    `stream_elapsed` accumulates the SAME capped
//!    animation delta the springs use, so no extra clock exists. The edit
//!    commits (one undo step, through the command layer, decision #15) only
//!    once the whole text is pushed, fully revealed and every span is at
//!    rest, which is what makes the commit reflow nothing.
//! 2.1 Ghost completion controller: Ctrl+Space or the 450ms idle debounce
//!    queues a versioned sidecar request; Tab accepts, Escape and ordinary
//!    input cancel. Pipe IO/JSON stay on the AI worker. Fixed SPSC events are
//!    checked against latest request id, command generation, and cursor seam.
//!    Multi-line bytes are composed only in the frame arena and use a
//!    critically damped opacity spring; acceptance is one EditorState insert.
//! 2.2 Live streaming edit controller (Phase 4): Ctrl+E issues one
//!    `requestEdit` for the cursor's current line and arms
//!    `streaming.Controller` over that range. Sidecar chunks append through
//!    the controller; `done` finishes it; failure/death/sidecar exit or stale
//!    generation/range invalidation cancels it. The animated composite remains
//!    visible after settling while maximal non-equal Myers groups freeze into
//!    review hunks. Alt+Up/Down navigates; Alt+Enter accepts; Alt+Backspace
//!    rejects. Unresolved hunks retain diff spans, accepted hunks show proposed
//!    bytes, rejected hunks restore originals. Only the fully decided mixed
//!    result commits, in one transaction; all-rejected/no-op review touches no
//!    history. Compact state controls draw inside the content scissor.
//!    Staged-vs-ghost precedence remains absolute. `--edit`/`--edit-revise`
//!    drive deterministic chunks; `--edit-all --edit-decisions ar...` drives
//!    whole-document review only after at least one presented controls frame.
//! 3. Persistence: after ordinary input and a possible staged commit, compare
//!    the command-history generation once. A changed generation pins one
//!    O(1) content snapshot in memory; nothing touches disk until an
//!    explicit save (Ctrl+S / --save-frame) runs the durability protocol or
//!    a scripted run's batch-driver exit flushes. Staged preview bytes never
//!    enter the journal.
//! 4. Cursor-follow scroll: update the discrete logical `scroll_top`, then
//!    retarget the presentation scroll spring in document pixels. Cursor x/y
//!    targets are likewise derived from the complete logical cursor line.
//!    All three springs step exactly once from one capped monotonic delta,
//!    and so does the span animator.
//! 5. Per-frame arena reset (`.retain_capacity`) -> build quads. THIS arena
//!    is the allocator the zero-alloc frame-path contract (batcher docs,
//!    perf rule #2) refers to: every per-frame allocation — UTF-8 decode,
//!    line layout, staged preview text, batch buffers — comes from it, so
//!    steady-state frames are heap-neutral (capacity is retained across
//!    frames; immutable outline and fixed GPU capacity live outside the
//!    loop). Animated spans live in stack arrays and never allocate.
//! 6. Document text: intersect the animated fractional scroll with the content
//!    viewport, then shape visible lines at document y minus animated scroll.
//!    The line source is the harness display list, except while an edit is
//!    staged, when it is staging's arena-owned byte preview. The preview is
//!    PRESENTATION ONLY: it never enters the harness, editor core, replay
//!    hash, or latency samples — cursor line/col, scroll policy, and every
//!    measurement keep coming from the harness display list. Visible lines
//!    are shaped with `shape.layoutRun` under that line's animated spans, so
//!    an arriving glyph expands from zero width and its neighbours slide
//!    instead of the paragraph reflowing (perf rule #4). A span's scale
//!    doubles as its opacity multiplier: text fades in exactly as fast as it
//!    widens, and revealed-but-uncommitted glyphs draw in `staged_color`.
//!    A content scissor keeps text, caret, and IME geometry below the overlay.
//! 7. Cursor: pixel x target = sum of glyph advances over the codepoints that
//!    START within the first `cursor_col` bytes (a column landing mid-codepoint
//!    counts that codepoint's full advance; outline metrics are allocation-free
//!    because advances are subpixel-bucket independent). The animated x is
//!    offset by the content left inset only while rendering. The 2px solid
//!    caret remains blink-gated.
//! 8. IME: platform.composition.text is drawn from the same animated caret
//!    point; platform.setCaretArea anchors the candidate window every frame
//!    (window coordinates — scaled from drawable pixels for
//!    HIGH_PIXEL_DENSITY), even when the content scissor clips the caret.
//! 9. Latency overlay (risk #4 honesty): rolling 120-frame ring of full
//!    frame times (p50/p99/max) and an input-process->submit window recorded
//!    ONLY on frames whose pump appended >= 1 event. Its start is taken after
//!    the SDL pump and its endpoint is the successful vkQueueSubmit return.
//!    The photon number is pure vblank estimation — 1/vsync_hz minus the
//!    measured acquire wait, floored at 0 — and is labeled "est".
//! 10. Renderer.draw dispatches visible outline preparation on compute, then
//!    renders exact analytic coverage (resize -> explicit recreate; device loss
//!    -> the renderer recovers internally, drops the frame, and re-uploads the
//!    immutable font outlines).
//! 11. Record successful-submit latency and advance the presented-frame count.
//!
//! Exit: max_frames reached or window closed; file sessions without an
//! explicit save flush as batch drivers, then RunStats are printed to stderr.

const std = @import("std");
const platform_mod = @import("../platform/sdl.zig");
const renderer_mod = @import("../gpu/vulkan.zig");
const batcher_mod = @import("../ui/batcher.zig");
const capture_mod = @import("../gpu/capture.zig");
const picker_mod = @import("picker.zig");
const commands_mod = @import("commands.zig");
const modal_mod = @import("modal.zig");
const palette_mod = @import("palette.zig");
const spring_mod = @import("../ui/root.zig").spring;
const outline_mod = @import("../text/outline.zig");
const shape = @import("../text/shape.zig");
const harness_mod = @import("../core/harness.zig");
const anim_mod = @import("../ui/root.zig").anim;
const staging_mod = @import("staging.zig");
const streaming_mod = @import("streaming.zig");
const highlight_mod = @import("highlight.zig");
const rope_mod = @import("../buffer/rope.zig");
const persistence_mod = @import("persistence.zig");
const ghost_mod = @import("ghost.zig");
const state_mod = @import("state.zig");
const ai_client_mod = @import("../ai/client.zig");
const ai_protocol = @import("../ai/protocol.zig");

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
    /// input -> state -> render path (exercises input-process->submit).
    type_demo: ?[]const u8 = null,
    /// Phase 2 DoD demo: stage this text as a streaming AI insert at the
    /// cursor and reveal it with the typewriter + span animation.
    stream_demo: ?[]const u8 = null,
    /// Offline deterministic edit smoke: stream this replacement for the
    /// cursor's current line through the same `streaming.Controller` path
    /// sidecar chunks take (deterministic chunking, no provider needed).
    /// An empty document is seeded with `edit_demo_seed` so the smoke has a
    /// line to replace. Mutually exclusive with `stream_demo`/`ghost_demo`/
    /// `ai_model` (guarded in main.zig).
    edit_demo: ?[]const u8 = null,
    /// Mid-stream adversarial revision for `edit_demo`: issued as ONE
    /// cumulative `Controller.revise` once half of the first snapshot has
    /// streamed, so the GPU-path smoke exercises re-anchoring.
    edit_revise: ?[]const u8 = null,
    /// Review the whole loaded document instead of the cursor's current line.
    /// Valid only with `edit_demo`; intended for exact file-backed GPU smokes.
    edit_all: bool = false,
    /// Offline post-stream hunk decisions, one `a` (accept) or `r` (reject)
    /// per hunk. The first decision is delayed until controls were drawn in at
    /// least one presented review frame.
    edit_decisions: ?[]const u8 = null,
    /// Typewriter reveal rate for `stream_demo`, in codepoints per second.
    stream_chars_per_second: f32 = 60.0,
    /// Bytes handed to `Staging.push` per simulated stream chunk.
    stream_chunk_bytes: usize = 4,
    /// Frames between two simulated stream chunks.
    stream_frames_per_chunk: usize = 2,
    /// Open this file as a durable editor session. Startup recovery is
    /// automatic; persistence is explicit-save: nothing is written between
    /// Ctrl+S / --save-frame saves (scripted runs flush once at exit as
    /// batch drivers). No-file sessions remain memory-only.
    file_path: ?[]const u8 = null,
    /// Trigger the real .save input event on this presented-frame index
    /// (deterministic explicit-save smoke; requires `file_path`).
    save_frame: ?u64 = null,
    /// Offline deterministic completion injected through the same ghost
    /// controller as sidecar chunks. It is display-only unless accepted.
    ghost_demo: ?[]const u8 = null,
    /// Accept `ghost_demo` on this presented-frame index.
    ghost_accept_frame: ?u64 = null,
    /// Optional real sidecar completion configuration. When `ai_model` is
    /// present, Ctrl+Space and the idle debounce issue streamed requests.
    ai_provider: ai_protocol.Provider = .llama_cpp,
    ai_model: ?[]const u8 = null,
    ai_base_url: ?[]const u8 = null,
    sidecar_path: []const u8 = "./zig-out/bin/sidecar",
    /// Process environment handed to the spawned sidecar child (the Io spawn
    /// layer gives a child an empty environment unless one is provided).
    child_environ: ?*const std.process.Environ.Map = null,
    /// Coverage sharpening for analytic text, in [0,1]; 0 is exact area.
    text_sharpen: f32 = renderer_mod.default_text_sharpen,
    /// Start in vim-style modal editing (also toggled from the palette).
    modal: bool = false,
    /// Deterministic scripted input, one action per presented frame. Drives
    /// the real key-binding table, so a smoke exercises what a keyboard does.
    script: ?[]const u8 = null,
    /// Write the presented frame to this path as a PNG (see `capture_frame`).
    capture_path: ?[]const u8 = null,
    /// Which presented frame to capture; defaults to the run's last frame.
    capture_frame: ?u64 = null,
    /// Explicit font. Null means "walk `font_candidates`", which is how a
    /// default install gets a monospace face without hard-coding one path
    /// that may not exist on the machine.
    font_path: ?[]const u8 = null,
    font_px: u32 = 20,
    /// Static outline zoom. Geometry remains fractional; no raster atlas is
    /// regenerated because the GPU evaluates the same immutable curves.
    zoom: f32 = 1.0,
    /// HDR swapchain request. `on` fails loudly when the surface cannot
    /// provide it, so a verification run cannot pass while presenting SDR.
    hdr: renderer_mod.HdrRequest = .off,
    /// Display level for SDR white inside an HDR container (cd/m²).
    sdr_white_nits: f32 = renderer_mod.default_sdr_white_nits,
};

// ---------------------------------------------------------------------------
// LSP diagnostics (Phase 3)
// ---------------------------------------------------------------------------

const lsp_mod = @import("../lsp/root.zig");

/// One server diagnostic reduced to renderable byte offsets over the LSP
/// document mirror.
pub const DiagSpan = struct { start: usize, end: usize, severity: u8 };

/// C-family language id for a path's extension, or null when the file is
/// outside the LSP scope (Phase 3 scope: C-family servers only).
pub fn languageIdForPath(path: []const u8) ?[]const u8 {
    const ext_start = std.mem.lastIndexOfScalar(u8, path, '.') orelse return null;
    const ext = path[ext_start + 1 ..];
    for ([_][]const u8{ "c", "h" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return "c";
    }
    for ([_][]const u8{ "cpp", "cxx", "cc", "c++", "hpp", "hxx", "hh" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return "cpp";
    }
    return null;
}

/// `file://` URI for a path, absolute against the process cwd (the server was
/// spawned with the same cwd, so relative references resolve identically).
/// Caller owns the result.
pub fn fileUriFor(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var cwd_buf: [4096]u8 = undefined;
    // The raw syscall returns the length INCLUDING the NUL terminator, so the
    // slice has to stop one byte short. It did not, and the NUL went into the
    // URI: clangd reported "Failed to find compilation database for
    // /path\x00/file.c" and never built a compiler invocation, which is why
    // diagnostics never appeared for a relatively-named file.
    const raw_len = std.os.linux.getcwd(&cwd_buf, cwd_buf.len);
    const cwd_len = if (raw_len > 0) raw_len - 1 else 0;
    const absolute = path.len > 0 and path[0] == '/';
    if (absolute or cwd_len == 0) return std.fmt.allocPrint(allocator, "file://{s}", .{path});
    return std.fmt.allocPrint(allocator, "file://{s}/{s}", .{ cwd_buf[0..cwd_len], path });
}

/// Underline color for an LSP severity (1=Error 2=Warning 3=Information 4=Hint).
pub fn severityColor(severity: u8) [4]u8 {
    return switch (severity) {
        1 => .{ 0xE0, 0x5C, 0x5C, 255 }, // error: red
        2 => .{ 0xE5, 0xC0, 0x7B, 255 }, // warning: yellow
        else => .{ 0x61, 0xAF, 0xEF, 255 }, // info/hint/unknown: blue
    };
}

/// Index of the FIRST codepoint at-or-after `byte` within one line (a
/// byte inside a multi-byte codepoint snaps forward past it; past-the-end
/// clamps to the codepoint count). End-exclusive span ends therefore map
/// to the correct exclusive codepoint index.
pub fn cpIndexAtByte(line: []const u8, byte: usize) usize {
    var cp: usize = 0;
    var i: usize = 0;
    const clamped = @min(byte, line.len);
    while (i < clamped) {
        i += 1;
        while (i < line.len and (line[i] & 0xC0) == 0x80) i += 1;
        cp += 1;
    }
    return cp;
}

/// Converts server diagnostics to sorted byte spans over `text` (the LSP
/// mirror whose `index` maps the UTF-16 positions). Reversed ranges are
/// normalized; empty ranges are kept as a one-codepoint underline tick.
pub fn diagnosticSpans(
    allocator: std.mem.Allocator,
    text: []const u8,
    index: *const lsp_mod.position.LineIndex,
    items: []const lsp_mod.protocol.Diagnostic,
) ![]DiagSpan {
    const position = lsp_mod.position;
    const spans = try allocator.alloc(DiagSpan, items.len);
    errdefer allocator.free(spans);
    for (items, 0..) |item, i| {
        const start = position.positionToByte(text, index, item.range.start);
        const end = position.positionToByte(text, index, item.range.end);
        spans[i] = .{
            .start = @min(start, end),
            .end = @max(start, end),
            .severity = item.severity orelse 3,
        };
    }
    std.mem.sort(DiagSpan, spans, {}, diagSpanLessThan);
    return spans;
}

fn diagSpanLessThan(_: void, a: DiagSpan, b: DiagSpan) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.end < b.end;
}

pub const RunStats = struct {
    frames: u64,
    frame_p50_ns: u64,
    frame_p99_ns: u64,
    frame_max_ns: u64,
    /// p99 from after the SDL pump on accepted-event frames through the
    /// successful vkQueueSubmit return.
    input_process_to_submit_p99_ns: u64,
    /// Samples currently represented by `input_process_to_submit_p99_ns`.
    input_sample_count: u64,
    /// Display refresh used for the photon estimate.
    vsync_hz: f32,
    /// Completed device-loss recoveries (destroy + re-init) the renderer
    /// performed this session — risk #5 evidence. Zero unless the driver
    /// reset or the fault injector fired.
    device_lost_recoveries: u64 = 0,
    /// `--stream` demo outcome: bytes the typewriter actually revealed and
    /// whether the staged edit reached `Staging.commit`. Both stay at
    /// zero/false when no stream demo ran, which is what keeps the stats
    /// line unchanged for every other invocation.
    stream_revealed_bytes: usize = 0,
    stream_committed: bool = false,
    /// LSP diagnostics evidence (Phase 3): number of diagnostic byte spans
    /// in the render store at exit and the number of frames that drew at
    /// least one underline. Both stay zero when no LSP session ran.
    lsp_diag_spans: usize = 0,
    lsp_diag_frames: u64 = 0,
    lsp_active: bool = false,
    /// Ghost completion evidence. The fields stay zero/false if neither the
    /// offline demo nor a real sidecar proposal became visible.
    ghost_visible_frames: u64 = 0,
    ghost_lines: usize = 0,
    ghost_alpha_first: f32 = 0,
    ghost_alpha_peak: f32 = 0,
    ghost_alpha_last: f32 = 0,
    ghost_accepted: bool = false,
    ghost_stale_drops: u64 = 0,
    ghost_cancellations: u64 = 0,
    ghost_request_drops: u64 = 0,
    ai_active: bool = false,
    /// Live streaming-edit and post-stream review evidence. These stay zero
    /// for non-edit runs, preserving their exact stats line.
    edit_visible_frames: u64 = 0,
    edit_committed: bool = false,
    edit_revisions: u64 = 0,
    edit_stale_drops: u64 = 0,
    /// Explicit-save evidence: Ctrl+S / --save-frame saves performed and the
    /// number of times a close discarded unsaved generations. Both stay zero
    /// unless they happened, preserving every other invocation's stats line.
    explicit_saves: u64 = 0,
    unsaved_close_discards: u64 = 0,
    hunk_total: u64 = 0,
    hunk_accepted: u64 = 0,
    hunk_rejected: u64 = 0,
    hunk_control_draw_frames: u64 = 0,
    hunk_arena_growths: u64 = 0,
    /// Analytic-renderer evidence. `analytic_curves != 0` enables the stats
    /// segment; timestamps may remain unavailable on conforming hardware.
    analytic_curves: usize = 0,
    analytic_zoom: f32 = 0,
    analytic_gpu_compute_ns: u64 = 0,
    analytic_gpu_graphics_ns: u64 = 0,
    analytic_gpu_overlap_ns: u64 = 0,
    analytic_gpu_overlap_frames: u64 = 0,
    analytic_gpu_samples: u64 = 0,
    analytic_independent_queue: bool = false,
    /// Bindless-path evidence. `bindless_push_bytes != 0` enables the segment;
    /// a descriptor set count above zero would mean the frame path bound one.
    bindless_descriptor_sets: u32 = 0,
    bindless_push_bytes: u32 = 0,
    bindless_resources_resolved: u32 = 0,
    bindless_resources_total: u32 = 0,
    /// Presented frame written to `capture_path`, or -1 when none was.
    captured_frame: i64 = -1,
    /// Negotiated swapchain output. Always what the surface actually gave us,
    /// never what was requested: `output_hdr=false` after `--hdr auto` means
    /// the run presented SDR, and the line says so.
    output_hdr: bool = false,
    output_format: u32 = 0,
    output_color_space: u32 = 0,
    output_encoding: renderer_mod.OutputEncoding = .passthrough,
    output_luminance_scale: f32 = 1.0,
    output_sdr_white_nits: f32 = 0,
    output_metadata_set: bool = false,
    output_colorspace_ext: bool = false,
    output_metadata_ext: bool = false,
};

// ---------------------------------------------------------------------------
// Layout constants
// ---------------------------------------------------------------------------

/// Line height = font_px * 1.4 (rounded); baseline sits font_px * 1.1 from
/// the line top. Correct per-font metrics come with proper line metrics.
/// Line height as a multiple of the EM size. `font_px` is the em (see
/// `outline.Font.setPixelHeight`), and the tallest face we ship a default for
/// spans 1.32 em from ascender to descender, so 1.5 leaves real leading
/// instead of letting descenders touch the next line's ascenders.
pub const line_height_scale: f32 = 1.5;
/// Baseline distance from the line top, as a multiple of the EM size. Must
/// clear the ascender (1.02 em for JetBrains Mono) and leave the descender
/// (0.30 em) inside the line box.
pub const baseline_scale: f32 = 1.15;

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
/// Revealed-but-uncommitted (staged) text: a distinct hue is the only signal
/// that these glyphs are a proposal living in the shadow rope, not document
/// content. It becomes `text_color` the instant the edit commits.
pub const staged_color: [4]u8 = .{ 0x7A, 0xB8, 0xF0, 255 };
/// Display-only completion text. Alpha is multiplied by the ghost spring;
/// unlike staged edits, ghost layout uses full advances immediately.
pub const ghost_color: [4]u8 = .{ 0x78, 0x82, 0x91, 255 };
pub const hunk_unresolved_color: [4]u8 = .{ 0x45, 0x57, 0x6A, 245 };
pub const hunk_accepted_color: [4]u8 = .{ 0x2F, 0x68, 0x45, 245 };
pub const hunk_rejected_color: [4]u8 = .{ 0x70, 0x3B, 0x42, 245 };
pub const hunk_selected_color: [4]u8 = .{ 0xD6, 0xB4, 0x62, 255 };
/// Status bar: a panel a shade above the background, muted text, and a
/// deliberately loud modified marker.
/// Visual-mode selection. Opaque and drawn UNDER the glyphs, so selected text
/// keeps its syntax colours instead of being washed out by an overlay.
pub const selection_color: [4]u8 = .{ 0x2D, 0x40, 0x5C, 255 };
pub const status_bar_color: [4]u8 = .{ 0x18, 0x1B, 0x22, 255 };
pub const status_text_color: [4]u8 = .{ 0x9A, 0xA6, 0xB8, 255 };
pub const status_modified_color: [4]u8 = .{ 0xE5, 0xC0, 0x7B, 255 };
/// Overlay picker (Ctrl+P, M-x): a panel floating over the document.
pub const picker_panel_color: [4]u8 = .{ 0x1B, 0x1F, 0x27, 252 };
pub const picker_border_color: [4]u8 = .{ 0x3A, 0x44, 0x55, 255 };
pub const picker_selected_color: [4]u8 = .{ 0x2B, 0x3A, 0x52, 255 };
pub const picker_prompt_color: [4]u8 = .{ 0x7A, 0xB8, 0xF0, 255 };
pub const picker_detail_color: [4]u8 = .{ 0x6A, 0x73, 0x7D, 255 };

/// Fixed syntax palette (Phase 3), indexed by `highlight.TokenKind`. `none`
/// is the default text color; the rest are a small dark-theme set.
pub const token_colors = [8][4]u8{
    text_color, // none
    .{ 0x6A, 0x73, 0x7D, 255 }, // comment: gray
    .{ 0xC7, 0x92, 0xEA, 255 }, // keyword: purple
    .{ 0xE5, 0xC0, 0x7B, 255 }, // type: gold
    .{ 0x89, 0xCA, 0x78, 255 }, // string: green
    .{ 0xF7, 0x8C, 0x6C, 255 }, // number: orange
    .{ 0x61, 0xAF, 0xEF, 255 }, // function: blue
    .{ 0xE0, 0x7B, 0xBE, 255 }, // constant: magenta
};

/// Capture-class color for a token kind.
pub fn tokenColor(kind: highlight_mod.TokenKind) [4]u8 {
    return token_colors[@intFromEnum(kind)];
}

pub const font_read_limit: std.Io.Limit = .limited(64 * 1024 * 1024);

/// Default font search, in order. A code editor wants a MONOSPACE face: every
/// column lines up, and the stems of a face drawn for code are heavier than a
/// UI sans at the same size, which is most of what "crisp" means at 20px.
/// DejaVuSans is last only so a machine with none of the others still opens.
pub const font_candidates = [_][]const u8{
    "/usr/share/fonts/TTF/JetBrainsMonoNerdFont-Regular.ttf",
    "/usr/share/fonts/TTF/JetBrainsMono-Regular.ttf",
    "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
    "/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
    "/usr/share/fonts/TTF/DejaVuSans.ttf",
};

/// First candidate that exists, so every entry point (editor, headless
/// demos) picks the same face. Falls back to the last candidate so the error
/// a caller sees is the honest "that font is not installed".
pub fn resolveFontPath(io: std.Io) []const u8 {
    for (font_candidates) |path| {
        std.Io.Dir.cwd().access(io, path, .{}) catch continue;
        return path;
    }
    return font_candidates[font_candidates.len - 1];
}

/// Reads the configured font, or the resolved default.
fn readFont(allocator: std.mem.Allocator, io: std.Io, configured: ?[]const u8) ![]u8 {
    const path = configured orelse resolveFontPath(io);
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, font_read_limit) catch |err| switch (err) {
        error.FileNotFound => error.FontNotFound,
        else => err,
    };
}
/// Read limit for `--file` seeding.
pub const source_read_limit: std.Io.Limit = .limited(16 * 1024 * 1024);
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

/// Height of the bottom status bar. One text line plus a little padding.
pub fn statusBarHeightPx(font_px: u32) f32 {
    return lineHeight(font_px) + 4;
}

/// Drawable height available between the static overlay and the status bar.
pub fn contentHeightPx(viewport_h: u32, font_px: u32) f32 {
    const available = @as(f32, @floatFromInt(viewport_h)) -
        contentTopPx(font_px) - statusBarHeightPx(font_px);
    return @max(0.0, available);
}

/// Top edge of the status bar in window pixels.
pub fn statusBarTopPx(viewport_h: u32, font_px: u32) f32 {
    return @max(0.0, @as(f32, @floatFromInt(viewport_h)) - statusBarHeightPx(font_px));
}

/// What the status bar reports. Everything here is a fact about the session,
/// so the bar can be formatted (and tested) without a window.
pub const StatusInfo = struct {
    /// Backing file, or null for a scratch buffer.
    path: ?[]const u8 = null,
    /// Unsaved changes exist. Explicit-save persistence means this is the
    /// only thing standing between the user and losing work, so it gets a
    /// colour of its own rather than a quiet glyph.
    modified: bool = false,
    /// 1-based, the way every editor and compiler counts.
    line: usize = 1,
    column: usize = 1,
    lines: usize = 1,
    font_px: u32 = 20,
    /// Editing mode, e.g. "NORMAL"; empty when modal editing is off.
    mode: []const u8 = "",
};

/// Left half of the status bar: what is being edited, and whether it is safe.
pub fn formatStatusLeft(buf: []u8, info: StatusInfo) []const u8 {
    const name = info.path orelse "[scratch]";
    return std.fmt.bufPrint(buf, "{s}{s}", .{
        name,
        if (info.modified) "  [modified]" else "",
    }) catch buf[0..0];
}

/// Right half: where the cursor is and how the view is configured.
pub fn formatStatusRight(buf: []u8, info: StatusInfo) []const u8 {
    if (info.mode.len == 0) {
        return std.fmt.bufPrint(buf, "Ln {d}, Col {d}  ({d} lines)  {d}px", .{
            info.line,
            info.column,
            info.lines,
            info.font_px,
        }) catch buf[0..0];
    }
    return std.fmt.bufPrint(buf, "{s}  Ln {d}, Col {d}  ({d} lines)  {d}px", .{
        info.mode,
        info.line,
        info.column,
        info.lines,
        info.font_px,
    }) catch buf[0..0];
}

/// Whole logical rows that fit in the content viewport. The logical
/// cursor-follow policy always retains capacity for at least one row.
pub fn linesOnScreen(viewport_h: u32, font_px: u32) usize {
    const lh = lineHeight(font_px);
    if (lh <= 0) return 1;
    const n: usize = @intFromFloat(@floor(contentHeightPx(viewport_h, font_px) / lh));
    return @max(1, n);
}

pub const LineRange = struct { first: usize, count: usize };

/// Document lines whose half-open vertical extents intersect the content
/// viewport at an animated, potentially fractional scroll position.
pub fn visibleLineRange(
    scroll_y_px: f32,
    line_count: usize,
    content_h_px: f32,
    line_h_px: f32,
) LineRange {
    if (line_count == 0 or
        !std.math.isFinite(scroll_y_px) or
        !std.math.isFinite(content_h_px) or
        !std.math.isFinite(line_h_px) or
        content_h_px <= 0 or
        line_h_px <= 0)
    {
        return .{ .first = 0, .count = 0 };
    }

    const visible_start = @max(0.0, scroll_y_px);
    const visible_end = scroll_y_px + content_h_px;
    const document_end = @as(f32, @floatFromInt(line_count)) * line_h_px;
    if (visible_end <= 0) return .{ .first = 0, .count = 0 };
    if (visible_start >= document_end) {
        return .{ .first = line_count, .count = 0 };
    }

    const first: usize = @intFromFloat(@floor(visible_start / line_h_px));
    const end: usize = @min(
        line_count,
        @as(usize, @intFromFloat(@ceil(@min(visible_end, document_end) / line_h_px))),
    );
    return .{ .first = first, .count = end - first };
}

/// Screen top y of a document line under animated scroll.
pub fn lineTopY(line_index: usize, scroll_y_px: f32, font_px: u32) f32 {
    return contentTopPx(font_px) +
        @as(f32, @floatFromInt(line_index)) * lineHeight(font_px) -
        scroll_y_px;
}

/// Elapsed animation time from monotonic timestamps, saturated so stalls do
/// not accumulate catch-up motion. Reversed or repeated timestamps do not
/// advance presentation state.
pub fn animationDeltaSeconds(previous_ns: u64, current_ns: u64) f32 {
    if (current_ns <= previous_ns) return 0;
    const elapsed: f32 = @as(f32, @floatFromInt(current_ns - previous_ns)) /
        @as(f32, @floatFromInt(std.time.ns_per_s));
    return @min(elapsed, spring_mod.Spring.max_dt_seconds);
}

/// Cursor-follow policy for the discrete target row: if `cursor_line` is
/// outside [scroll_top, scroll_top + lines_on_screen), move the target so it
/// sits `margin` lines from the crossed edge; always clamp it to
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

pub const CaretPoint = struct { x: f32, y: f32 };

/// Transform animated document-space cursor coordinates into screen space.
pub fn renderedCaret(
    cursor_x_px: f32,
    cursor_y_px: f32,
    scroll_y_px: f32,
    font_px: u32,
) CaretPoint {
    return .{
        .x = content_left_px + cursor_x_px,
        .y = contentTopPx(font_px) + cursor_y_px - scroll_y_px,
    };
}

/// Caret blink phase: visible for the first half of each 2*period cycle.
pub fn blinkVisible(elapsed_ms: u64) bool {
    return (elapsed_ms / blink_period_ms) % 2 == 0;
}

// ---------------------------------------------------------------------------
// Animated text presentation (pure parts)
// ---------------------------------------------------------------------------

/// A document split into lines: `lines[i]` starts at `starts[i]` bytes. Two
/// parallel slices, because the render loop wants the line texts in exactly
/// the shape the harness display list already has (`[]const []const u8`) and
/// only the staged-window mapping needs the offsets.
pub const Document = struct {
    lines: []const []const u8,
    starts: []const usize,
};

/// Split `bytes` on '\n' exactly the way the harness builds its display list:
/// newline count + 1 lines, so a trailing newline yields a final empty line.
/// The line slices alias `bytes`; `allocator` only holds the two spines.
pub fn splitDocument(allocator: std.mem.Allocator, bytes: []const u8) !Document {
    const count = std.mem.countScalar(u8, bytes, '\n') + 1;
    const lines = try allocator.alloc([]const u8, count);
    const starts = try allocator.alloc(usize, count);
    var offset: usize = 0;
    var i: usize = 0;
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| : (i += 1) {
        lines[i] = line;
        starts[i] = offset;
        offset += line.len + 1; // the consumed '\n'
    }
    std.debug.assert(i == count);
    return .{ .lines = lines, .starts = starts };
}

/// A line index and a codepoint column within that line.
pub const DocPoint = struct { line: usize, col: usize };

/// Line index and codepoint column of byte `offset` in `text`. Used to seed
/// the span walk from the shadow document itself, so an arriving glyph's
/// codepoint index is derived from the bytes that will be shaped rather than
/// assumed. Offsets past the end clamp to the end.
pub fn docPointAt(text: []const u8, offset: usize) DocPoint {
    var point: DocPoint = .{ .line = 0, .col = 0 };
    for (text[0..@min(offset, text.len)]) |b| {
        if (b == '\n') {
            point.line += 1;
            point.col = 0;
        } else if ((b & 0xC0) != 0x80) {
            // Continuation bytes belong to the codepoint already counted.
            point.col += 1;
        }
    }
    return point;
}

/// A codepoint range within one shaped line.
pub const CpRange = struct { first: usize, count: usize };

/// Codepoint indices of `line` (whose first byte sits at document offset
/// `line_start`) that fall inside the document byte window `window`. The
/// window is contiguous, so the result is the contiguous run of codepoints
/// the staged colour applies to; an untouched line yields `count == 0`.
pub fn stagedCodepointRange(line: []const u8, line_start: usize, window: rope_mod.Range) CpRange {
    var first: usize = 0;
    var count: usize = 0;
    var index: usize = 0;
    for (line, 0..) |b, i| {
        if ((b & 0xC0) == 0x80) continue; // mid-codepoint
        const at = line_start + i;
        if (at >= window.start and at < window.end) {
            if (count == 0) first = index;
            count += 1;
        }
        index += 1;
    }
    return .{ .first = first, .count = count };
}

/// `base` with its alpha multiplied by an animated span opacity. A span's
/// scale IS its opacity multiplier (see ui/anim), so a glyph fades in exactly
/// as fast as it widens. Non-finite input degrades to fully opaque rather
/// than poisoning the frame.
pub fn scaledColor(base: [4]u8, alpha: f32) [4]u8 {
    const a = if (std.math.isFinite(alpha)) std.math.clamp(alpha, 0.0, 1.0) else 1.0;
    const scaled = @round(@as(f32, @floatFromInt(base[3])) * a);
    return .{
        base[0],
        base[1],
        base[2],
        @intFromFloat(std.math.clamp(scaled, 0.0, 255.0)),
    };
}

/// Minimum animated outline width worth a quad, in pixels.
pub const min_glyph_px: f32 = 0.25;

/// Whether an animated glyph is worth vertices: a sub-quarter-pixel or
/// fully transparent quad costs bandwidth and shows nothing.
pub fn glyphVisible(scale_x: f32, glyph_width: f32, alpha: f32) bool {
    if (!std.math.isFinite(scale_x) or !std.math.isFinite(glyph_width) or
        !std.math.isFinite(alpha)) return false;
    if (alpha <= 1.0 / 255.0) return false;
    return glyph_width * scale_x >= min_glyph_px;
}

/// Integer layout cadence paired with fractional outline scaling. Baselines
/// remain pixel-crisp while glyph geometry itself keeps the exact zoom.
pub fn zoomedLayoutFontPx(base_px: u32, zoom: f32) u32 {
    if (base_px == 0 or !std.math.isFinite(zoom) or zoom <= 0) return 0;
    const scaled = @as(f32, @floatFromInt(base_px)) * zoom;
    if (scaled >= @as(f32, @floatFromInt(std.math.maxInt(u32))))
        return std.math.maxInt(u32);
    return @max(1, @as(u32, @intFromFloat(@round(scaled))));
}

/// One scripted frame's worth of input (`--script`). Exactly one action is
/// delivered per presented frame, which is what makes a scripted run
/// reproducible: the same key lands on the same frame every time.
pub const ScriptAction = union(enum) {
    /// A key, already translated through the real `mapKey` binding table.
    key: harness_mod.InputEvent,
    /// One codepoint of typed text, borrowed from the script string.
    text: []const u8,
    /// An idle frame — lets animations settle between actions.
    wait,
};

/// Parses a `--script` specification: `|`-separated tokens, where `type:TEXT`
/// types TEXT one codepoint per frame, `wait` idles a frame, `wait:N` idles N,
/// and anything else is a key name (`enter`, `C-s`, `M-x`). Returns actions in
/// order, one per frame. The returned slice borrows `spec`.
pub fn parseScript(allocator: std.mem.Allocator, spec: []const u8) ![]ScriptAction {
    var actions: std.ArrayList(ScriptAction) = .empty;
    errdefer actions.deinit(allocator);
    var tokens = std.mem.splitScalar(u8, spec, '|');
    while (tokens.next()) |token| {
        if (token.len == 0) continue;
        if (std.mem.startsWith(u8, token, "type:")) {
            const text = token["type:".len..];
            var i: usize = 0;
            while (i < text.len) {
                var len: usize = 1;
                while (i + len < text.len and (text[i + len] & 0xC0) == 0x80) len += 1;
                try actions.append(allocator, .{ .text = text[i .. i + len] });
                i += len;
            }
            continue;
        }
        if (std.mem.startsWith(u8, token, "wait:")) {
            const count = std.fmt.parseInt(u32, token["wait:".len..], 10) catch
                return error.InvalidScript;
            for (0..count) |_| try actions.append(allocator, .wait);
            continue;
        }
        if (std.mem.eql(u8, token, "wait")) {
            try actions.append(allocator, .wait);
            continue;
        }
        const event = platform_mod.scriptKey(token) orelse return error.InvalidScript;
        try actions.append(allocator, .{ .key = event });
    }
    return actions.toOwnedSlice(allocator);
}

/// Codepoints before `byte_offset` in `line`: continuation bytes do not start
/// a codepoint, so this is the index a byte offset maps to in a shaped run.
pub fn codepointIndexOf(line: []const u8, byte_offset: usize) usize {
    const limit = @min(byte_offset, line.len);
    var index: usize = 0;
    for (line[0..limit]) |byte| {
        if ((byte & 0xC0) != 0x80) index += 1;
    }
    return index;
}

/// Lays out and emits one run of text, returning its advance width. The
/// glyph-emission loop was written out five times across this file before the
/// status bar and picker needed it twice more.
fn drawText(
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    text: []const u8,
    x: f32,
    baseline: f32,
    color: [4]u8,
) !f32 {
    const codepoints = try shape.decode(arena, text);
    const placed = try shape.layoutLine(arena, font, codepoints, x, baseline);
    for (placed) |p| {
        if (p.glyph.curve_count == 0 or p.glyph.width <= 0 or p.glyph.height <= 0) continue;
        batcher.glyph(
            .{ .x = p.x, .y = p.y, .w = p.glyph.width, .h = p.glyph.height },
            p.glyph.curve_first,
            p.glyph.curve_count,
            color,
        );
    }
    return shape.runWidth(font, codepoints, &.{}) catch 0;
}

/// Session flags a modal effect can set. Passed as pointers because the
/// runner owns them and `:w` / `:q` have to reach the same close and save
/// paths a keyboard shortcut does — a second, parallel quit path is exactly
/// how an editor learns to lose work.
pub const ModalRequests = struct {
    save: *bool,
    quit: *bool,
    confirm_discard: *?u64,
    status_message: *[]const u8,
};

/// Applies one modal effect through the command layer (decision #15).
pub fn applyModalEffect(
    h: *harness_mod.Harness,
    effect: modal_mod.Effect,
    requests: ModalRequests,
) !void {
    const editor = h.editor();
    switch (effect) {
        .none, .passthrough => return,
        .move => |target| try editor.cursorTo(target),
        .delete, .change => |range| {
            if (range.end > range.start) {
                try editor.applyTransaction(
                    .{ .ops = &.{.{ .delete = .{ .start = range.start, .end = range.end } }} },
                    .{ .undo_cursor = range.end, .redo_cursor = range.start },
                );
            }
            try editor.cursorTo(range.start);
        },
        .insert, .open => |ins| {
            if (ins.text.len != 0) {
                try editor.applyTransaction(
                    .{ .ops = &.{.{ .insert = .{ .at = ins.at, .text = ins.text } }} },
                    .{ .undo_cursor = ins.at, .redo_cursor = ins.at + ins.text.len },
                );
            }
            try editor.cursorTo(ins.at + ins.text.len);
        },
        .undo => _ = try editor.undo(),
        .redo => _ = try editor.redo(),
        .save => requests.save.* = true,
        .quit => requests.quit.* = true,
        .save_and_quit => {
            requests.save.* = true;
            requests.quit.* = true;
        },
        .quit_discard => {
            // Reuses the existing close decision: arming the confirmation at
            // the current generation makes the very next close discard.
            requests.confirm_discard.* = editor.history.generation();
            requests.quit.* = true;
        },
        .unknown_command => {
            requests.status_message.* = "not an editor command";
            return;
        },
        // The selection lives in EditorState, so the engine only says when
        // to start and stop one.
        .select_anchor => {
            editor.setSelectionAnchor(editor.cursor);
            return;
        },
        .select_clear => {
            editor.clearSelection();
            return;
        },
    }
    try h.refreshDisplay();
}

/// Result of switching the session to another file.
pub const OpenOutcome = enum {
    opened,
    /// Unsaved work would have been discarded. Explicit-save persistence
    /// means silently dropping it is the one thing an editor must never do,
    /// so the switch is refused and the user is told.
    refused_modified,
    /// Unreadable, not a regular file, or too large.
    failed,
};

/// Everything switching files touches. Passed as a struct because it is the
/// honest list: a buffer swap is not a small operation.
pub const OpenRequest = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    harness: *harness_mod.Harness,
    highlight: *highlight_mod.Highlighter,
    journal: *?*persistence_mod.Journal,
    unsaved: *bool,
    lsp: *?*lsp_mod.client.Client,
    lsp_language: *?[]const u8,
    open_path: *?[]const u8,
    open_path_owned: *?[]u8,
};

/// Replaces the buffer with `path`, rebinds persistence, and re-points the
/// language server at the new document.
///
/// The server follows the file: `didClose` for the old document, a new URI and
/// language id, then `didOpen` with the new text. Switching to a file the
/// running server does not handle (a .zig file under clangd) closes the
/// document and leaves the client idle rather than feeding it text it will
/// only be confused by; switching back to a C-family file re-opens it.
pub fn openFileInSession(request: OpenRequest) !OpenOutcome {
    if (request.unsaved.*) return .refused_modified;
    const loaded = persistence_mod.load(
        request.allocator,
        request.io,
        request.path,
        source_read_limit,
    ) catch return .failed;
    errdefer request.allocator.free(loaded.bytes);

    const editor = request.harness.editor();
    // One transaction through the command layer, like every other mutation
    // (decision #15): the swap is undoable and the generation moves once.
    const length = editor.buffer.length();
    var ops: [2]commands_mod.EditOp = undefined;
    var op_count: usize = 0;
    if (length != 0) {
        ops[op_count] = .{ .delete = .{ .start = 0, .end = length } };
        op_count += 1;
    }
    if (loaded.bytes.len != 0) {
        ops[op_count] = .{ .insert = .{ .at = 0, .text = loaded.bytes } };
        op_count += 1;
    }
    if (op_count != 0) {
        try editor.applyTransaction(
            .{ .ops = ops[0..op_count], .label = "open file" },
            .{ .undo_cursor = 0, .redo_cursor = 0 },
        );
    }
    try editor.cursorTo(0);
    try request.harness.refreshDisplay();
    request.highlight.provideFullSource(loaded.bytes); // takes ownership

    if (request.journal.*) |old| {
        old.destroy();
        request.journal.* = null;
    }
    request.journal.* = persistence_mod.Journal.create(
        request.allocator,
        request.io,
        request.path,
        loaded.base_hash,
        true,
    ) catch null;
    request.unsaved.* = loaded.recovered;

    if (request.lsp.*) |client| {
        // Order matters: the server must be told to forget the old document
        // before it is told about the new one.
        client.closeDocument() catch {};
        if (languageIdForPath(request.path)) |language| {
            if (fileUriFor(request.allocator, request.path)) |new_uri| {
                defer request.allocator.free(new_uri);
                client.setDocument(new_uri, language) catch {};
                const text = request.harness.editor().buffer.bytes(request.allocator) catch null;
                if (text) |bytes| {
                    defer request.allocator.free(bytes);
                    client.openDocument(bytes) catch {};
                }
                request.lsp_language.* = language;
            } else |_| {}
        } else {
            // Nothing this server can say about the new file is worth
            // hearing; the client stays alive for the next C-family switch.
            request.lsp_language.* = null;
        }
    }

    const owned = try request.allocator.dupe(u8, request.path);
    if (request.open_path_owned.*) |previous| request.allocator.free(previous);
    request.open_path_owned.* = owned;
    request.open_path.* = owned;
    return .opened;
}

/// Legible bounds for interactive font scaling (Ctrl+= / Ctrl+-).
pub const min_font_px: f32 = 8;
pub const max_font_px: f32 = 96;

/// One font-size step. Geometric, so a step feels the same at 10px and at
/// 40px, and forced to move by at least one pixel so a keypress is never a
/// no-op that rounds back onto itself. Clamped to a range that stays legible
/// and keeps the layout arithmetic sane.
pub fn steppedFontPx(current: f32, direction: i32) f32 {
    if (direction == 0 or !std.math.isFinite(current)) return current;
    const factor: f32 = if (direction > 0) 1.125 else 1.0 / 1.125;
    var next = @round(current * factor);
    if (next == @round(current)) next = @round(current) + (if (direction > 0) @as(f32, 1) else -1);
    return std.math.clamp(next, min_font_px, max_font_px);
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

/// input-process->submit windowing: a frame measures one window when its SDL
/// pump appended one or more accepted editor events. The start is taken after
/// the pump and the endpoint is the successful vkQueueSubmit return.
pub const InputProcessSubmitMeter = struct {
    pending_start_ns: ?u64 = null,

    pub fn onInputProcessed(self: *InputProcessSubmitMeter, events_appended: usize, now_ns: u64) void {
        if (events_appended > 0) self.pending_start_ns = now_ns;
    }

    /// Returns the window for this successful submit, or null when the frame
    /// consumed no input.
    pub fn onSubmit(self: *InputProcessSubmitMeter, submit_end_ns: u64) ?u64 {
        const start = self.pending_start_ns orelse return null;
        self.pending_start_ns = null;
        return submit_end_ns -| start;
    }

    /// A failed frame must not attach its input start to a later submit.
    pub fn onDrop(self: *InputProcessSubmitMeter) void {
        self.pending_start_ns = null;
    }
};

// ---------------------------------------------------------------------------
// Overlay text formatting
// ---------------------------------------------------------------------------
/// `dirty_suffix` is appended verbatim while a file session has unsaved
/// changes (" [modified]", or the close-confirm variant); empty otherwise, so
/// clean and memory-only sessions render the title byte-identical to before.
pub fn formatTitleLine(buf: []u8, ver: []const u8, dirty_suffix: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "nitro {s}{s}", .{ ver, dirty_suffix }) catch buf[0..0];
}

pub fn nsToMs(ns: u64) f32 {
    return @as(f32, @floatFromInt(ns)) / 1_000_000.0;
}

pub fn formatFrameLine(buf: []u8, p50_ns: u64, p99_ns: u64, max_ns: u64) []const u8 {
    return std.fmt.bufPrint(buf, "frame p50 {d:.2}ms p99 {d:.2}ms max {d:.2}ms", .{
        nsToMs(p50_ns), nsToMs(p99_ns), nsToMs(max_ns),
    }) catch buf[0..0];
}

pub fn formatInputLine(buf: []u8, p99_ns: u64, sample_count: u64, photon_ms: f32, hz: f32) []const u8 {
    if (sample_count == 0) {
        return std.fmt.bufPrint(buf, "input-process->submit p99 n/a (n=0) | photon ~{d:.2}ms (est @ {d:.0}Hz)", .{
            photon_ms, hz,
        }) catch buf[0..0];
    }
    return std.fmt.bufPrint(buf, "input-process->submit p99 {d:.2}ms (measured, n={d}) | photon ~{d:.2}ms (est @ {d:.0}Hz)", .{
        nsToMs(p99_ns), sample_count, photon_ms, hz,
    }) catch buf[0..0];
}

pub fn formatRunStatsLine(buf: []u8, stats: RunStats) []const u8 {
    const head = if (stats.input_sample_count == 0) std.fmt.bufPrint(
        buf,
        "nitro: frames={d} frame p50={d:.2}ms p99={d:.2}ms max={d:.2}ms input-process->submit p99=n/a input_samples=0 vsync={d:.0}Hz device_lost_recoveries={d}",
        .{
            stats.frames,
            nsToMs(stats.frame_p50_ns),
            nsToMs(stats.frame_p99_ns),
            nsToMs(stats.frame_max_ns),
            stats.vsync_hz,
            stats.device_lost_recoveries,
        },
    ) catch return buf[0..0] else std.fmt.bufPrint(
        buf,
        "nitro: frames={d} frame p50={d:.2}ms p99={d:.2}ms max={d:.2}ms input-process->submit p99={d:.2}ms input_samples={d} vsync={d:.0}Hz device_lost_recoveries={d}",
        .{
            stats.frames,
            nsToMs(stats.frame_p50_ns),
            nsToMs(stats.frame_p99_ns),
            nsToMs(stats.frame_max_ns),
            nsToMs(stats.input_process_to_submit_p99_ns),
            stats.input_sample_count,
            stats.vsync_hz,
            stats.device_lost_recoveries,
        },
    ) catch return buf[0..0];

    // The stream segment appears only for a `--stream` run, so every other
    // invocation's line is byte-identical to what it was before staging
    // existed. A truncated tail keeps the head rather than losing the line.
    var end = head.len;
    if (stats.analytic_curves != 0) {
        const compute_avg = if (stats.analytic_gpu_samples == 0)
            0
        else
            stats.analytic_gpu_compute_ns / stats.analytic_gpu_samples;
        const graphics_avg = if (stats.analytic_gpu_samples == 0)
            0
        else
            stats.analytic_gpu_graphics_ns / stats.analytic_gpu_samples;
        const tail = std.fmt.bufPrint(
            buf[end..],
            " analytic_curves={d} zoom={d:.3} gpu_compute_avg={d:.3}ms gpu_graphics_avg={d:.3}ms gpu_overlap={d:.3}ms overlap_frames={d}/{d} independent_compute={}",
            .{
                stats.analytic_curves,
                stats.analytic_zoom,
                nsToMs(compute_avg),
                nsToMs(graphics_avg),
                nsToMs(stats.analytic_gpu_overlap_ns),
                stats.analytic_gpu_overlap_frames,
                stats.analytic_gpu_samples,
                stats.analytic_independent_queue,
            },
        ) catch return buf[0..end];
        end += tail.len;
    }
    if (stats.bindless_push_bytes != 0) {
        const tail = std.fmt.bufPrint(
            buf[end..],
            " bindless=bda descriptor_sets={d} push_bytes={d} resources={d}/{d}",
            .{
                stats.bindless_descriptor_sets,
                stats.bindless_push_bytes,
                stats.bindless_resources_resolved,
                stats.bindless_resources_total,
            },
        ) catch return buf[0..end];
        end += tail.len;
    }
    if (stats.output_format != 0) {
        const tail = std.fmt.bufPrint(
            buf[end..],
            " output={s} format={d} colorspace={d} encode={s} sdr_white={d:.0}nits lum_scale={d:.4} hdr_metadata={s}",
            .{
                if (stats.output_hdr) "hdr-scrgb" else "sdr",
                stats.output_format,
                stats.output_color_space,
                @tagName(stats.output_encoding),
                stats.output_sdr_white_nits,
                stats.output_luminance_scale,
                // Three different facts: SDR has no mastering volume to
                // declare at all, an HDR swapchain either declared one or
                // could not because the device lacks the extension.
                if (!stats.output_hdr)
                    "n/a"
                else if (stats.output_metadata_set)
                    "set"
                else
                    "unavailable",
            },
        ) catch return buf[0..end];
        end += tail.len;
    }
    if (stats.stream_revealed_bytes != 0 or stats.stream_committed) {
        const tail = std.fmt.bufPrint(buf[end..], " stream_revealed={d}B stream_committed={}", .{
            stats.stream_revealed_bytes,
            stats.stream_committed,
        }) catch return buf[0..end];
        end += tail.len;
    }
    // The LSP segment appears only for sessions with a server attached.
    if (stats.lsp_active) {
        const tail = std.fmt.bufPrint(buf[end..], " lsp_diag_spans={d} lsp_diag_frames={d}", .{
            stats.lsp_diag_spans,
            stats.lsp_diag_frames,
        }) catch return buf[0..end];
        end += tail.len;
    }
    if (stats.ai_active or stats.ghost_visible_frames != 0 or stats.ghost_accepted or
        stats.ghost_stale_drops != 0 or stats.ghost_cancellations != 0 or
        stats.ghost_request_drops != 0)
    {
        const tail = std.fmt.bufPrint(
            buf[end..],
            " ghost_frames={d} ghost_lines={d} ghost_alpha={d:.3}->{d:.3} peak={d:.3} ghost_accepted={} ghost_stale={d} ghost_cancelled={d} ghost_request_drops={d}",
            .{
                stats.ghost_visible_frames,
                stats.ghost_lines,
                stats.ghost_alpha_first,
                stats.ghost_alpha_last,
                stats.ghost_alpha_peak,
                stats.ghost_accepted,
                stats.ghost_stale_drops,
                stats.ghost_cancellations,
                stats.ghost_request_drops,
            },
        ) catch return buf[0..end];
        end += tail.len;
    }
    // The live streaming-edit segment appears only when the controller ran,
    // so every other invocation's line stays byte-identical.
    if (stats.edit_visible_frames != 0 or stats.edit_committed or
        stats.edit_revisions != 0 or stats.edit_stale_drops != 0 or
        stats.hunk_total != 0 or stats.hunk_control_draw_frames != 0)
    {
        const tail = std.fmt.bufPrint(
            buf[end..],
            " edit_visible_frames={d} edit_committed={} edit_revisions={d} edit_stale_drops={d} hunks={d} accepted={d} rejected={d} control_draw_frames={d} arena_growths={d}",
            .{
                stats.edit_visible_frames,
                stats.edit_committed,
                stats.edit_revisions,
                stats.edit_stale_drops,
                stats.hunk_total,
                stats.hunk_accepted,
                stats.hunk_rejected,
                stats.hunk_control_draw_frames,
                stats.hunk_arena_growths,
            },
        ) catch return buf[0..end];
        end += tail.len;
    }
    // The explicit-save segment appears only when a save was performed or
    // unsaved work was discarded at close, so every other invocation's line
    // stays byte-identical.
    if (stats.explicit_saves != 0 or stats.unsaved_close_discards != 0) {
        const tail = std.fmt.bufPrint(
            buf[end..],
            " explicit_saves={d} unsaved_close_discards={d}",
            .{ stats.explicit_saves, stats.unsaved_close_discards },
        ) catch return buf[0..end];
        end += tail.len;
    }
    return buf[0..end];
}

/// Interactive close protocol for a file session with a journal (pure so the
/// matrix is unit-testable): a clean close exits; a first close with unsaved
/// changes — or any edit since the last warning — warns and stays open; a
/// second close at the same generation discards. Scripted runs never use it.
pub const CloseDecision = enum { exit, warn, discard };

pub fn closeDecision(dirty: bool, armed_generation: ?u64, generation: u64) CloseDecision {
    if (!dirty) return .exit;
    if (armed_generation == null or armed_generation.? != generation) return .warn;
    return .discard;
}

/// Estimated input->photon latency (risk #4 honesty): pure vblank math —
/// real value is not observable from the CPU; the overlay labels it "est".
/// 1/vsync_hz minus this frame's measured acquire wait, floored at 0. The
pub fn photonEstimateMs(vsync_hz: f32, acquire_wait_ns: u64) f32 {
    if (!std.math.isFinite(vsync_hz) or vsync_hz <= 0) return 0;
    return @max(0.0, 1000.0 / vsync_hz - nsToMs(acquire_wait_ns));
}

/// Deinitializes and frees a heap-allocated LSP client (Client.deinit
/// assumes value semantics and does not free the struct itself).
fn deinitClient(c: *lsp_mod.client.Client, allocator: std.mem.Allocator) void {
    c.deinit();
    allocator.destroy(c);
}

fn deinitAiClient(c: *ai_client_mod.Client, allocator: std.mem.Allocator) void {
    c.deinit();
    allocator.destroy(c);
}

fn issueCompletion(
    allocator: std.mem.Allocator,
    client: *ai_client_mod.Client,
    ghost: *ghost_mod.Ghost,
    editor: *state_mod.EditorState,
    options: RunOptions,
) !i64 {
    const document = try editor.buffer.bytes(allocator);
    defer allocator.free(document);
    const id = try client.requestCompletion(
        options.ai_provider,
        options.ai_model.?,
        options.ai_base_url,
        document,
        editor.cursor,
    );
    if (ghost.begin(id, editor.history.generation(), editor.cursor)) |old| client.cancel(old);
    return id;
}

/// Byte range of the line the cursor sits on: from the byte after the
/// previous '\n' (or 0) to the '\n' itself (or the end). The trailing
/// newline is NOT part of the replacement target, so a line replacement
/// keeps the document's line structure. Empty documents yield [0, 0).
pub const ByteRange = struct { start: usize, end: usize };

pub fn currentLineRange(text: []const u8, cursor: usize) ByteRange {
    const at = @min(cursor, text.len);
    const start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |nl| nl + 1 else 0;
    const end = if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |nl| nl else text.len;
    return .{ .start = start, .end = end };
}

/// Deterministic smoke document for `--edit` when the session starts empty:
/// three complete lines, with the cursor parked on the middle one so the
/// streamed replacement has real doomed bytes to collapse.
pub const edit_demo_seed = "fn main() void {\n    const doomed = compute(left, right);\n    return doomed;\n}\n";

/// Byte offset of `edit_demo_seed`'s middle line (the cursor position the
/// smoke stages at).
pub const edit_demo_cursor: usize = std.mem.indexOf(u8, edit_demo_seed, "    const doomed").?;

/// Issues one live AI edit request for the cursor's current line and arms
/// `controller` for its stream: requestEdit -> controller.begin, then the
/// ghost proposal is cancelled so a staged edit and a ghost never render
/// together. The document copy is the documented request-assembly exception
/// (same v1 posture as issueCompletion / LSP didChange).
fn issueEdit(
    allocator: std.mem.Allocator,
    client: *ai_client_mod.Client,
    controller: *streaming_mod.Controller,
    ghost: *ghost_mod.Ghost,
    editor: *state_mod.EditorState,
    options: RunOptions,
) !void {
    const document = try editor.buffer.bytes(allocator);
    defer allocator.free(document);
    const range = currentLineRange(document, editor.cursor);
    const id = try client.requestEdit(
        options.ai_provider,
        options.ai_model.?,
        options.ai_base_url,
        document,
        range.start,
        range.end,
    );
    errdefer client.cancel(id);
    try controller.begin(id, range.start, range.end);
    if (ghost.cancel()) |ghost_id| client.cancel(ghost_id);
}

/// Degrade-not-die for the live edit path: one stderr line per session,
/// mirroring the ghost completion warning.
fn editWarn(warned: *bool, err: anyerror) void {
    if (!warned.*) {
        std.debug.print("nitro: streaming edit failed ({s}); falling back to the plain document this session\n", .{@errorName(err)});
        warned.* = true;
    }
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

/// After device loss the renderer rebuilt every device-scoped resource.
/// Re-upload the immutable CPU outline table before the next draw.
fn recoverOutlines(
    renderer: *renderer_mod.Renderer,
    font: *const outline_mod.Font,
) !void {
    try renderer.uploadOutlines(font.curves);
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: RunOptions) !RunStats {
    // -- long-lived setup --------------------------------------------------
    var platform = try platform_mod.Platform.init(allocator);
    defer platform.deinit();

    // Renderer init failure (headless/no display) surfaces as-is: this
    // binary IS the interactive product; CI exercises the headless replay.
    var renderer = try renderer_mod.Renderer.init(allocator, platform.window(), .{
        .hdr = options.hdr,
        .sdr_white_nits = options.sdr_white_nits,
        .text_sharpen = options.text_sharpen,
    });
    defer renderer.deinit();

    const font_bytes = try readFont(allocator, io, options.font_path);
    defer allocator.free(font_bytes);

    if (!std.math.isFinite(options.zoom) or options.zoom < 0.1 or options.zoom > 32.0)
        return error.InvalidZoom;
    var layout_font_px = zoomedLayoutFontPx(options.font_px, options.zoom);
    if (layout_font_px == 0) return error.InvalidFont;
    var font = try outline_mod.Font.init(allocator, font_bytes, options.font_px);
    defer font.deinit();
    // The exact (possibly fractional) size the outlines are scaled to;
    // `layout_font_px` is its rounded twin, which the line-height and caret
    // arithmetic uses so rows stay on whole pixels. Ctrl+= / Ctrl+- move both.
    const initial_font_px = @as(f32, @floatFromInt(options.font_px)) * options.zoom;
    var view_font_px = initial_font_px;
    font.setPixelHeight(view_font_px);
    try renderer.uploadOutlines(font.curves);

    var h = harness_mod.Harness.init(allocator);
    defer h.deinit();

    var events: std.ArrayList(harness_mod.InputEvent) = .empty;
    defer events.deinit(allocator);
    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(allocator);

    // The per-frame arena: reset with .retain_capacity every frame. This is
    // the arena the zero-alloc frame-path contract refers to — all decode,
    // layout and batch allocations come from it, so steady-state frames are
    // heap-neutral; immutable outline and GPU capacity was allocated above.
    var frame_arena = std.heap.ArenaAllocator.init(allocator);
    defer frame_arena.deinit();
    var batcher = batcher_mod.Batcher.init(frame_arena.allocator());
    defer batcher.deinit();
    var captured_frame: i64 = -1;
    // Overlay picker (Ctrl+P files, M-x commands) and its file list. The scan
    // is cached for the session: walking the tree on every keystroke would be
    // the one slow thing in an otherwise instant interaction.
    var picker = picker_mod.Picker.init(allocator);
    defer picker.deinit();
    var file_entries: ?[][]const u8 = null;
    defer if (file_entries) |paths| {
        for (paths) |path| allocator.free(path);
        allocator.free(paths);
    };
    // Transient one-line message shown in the status bar (a refused switch, a
    // command that did something invisible). Cleared by the next keystroke.
    var status_message: []const u8 = "";
    // Path of the document actually in the buffer. Starts as the session's
    // --file and follows a picker-opened file, so the status bar never names
    // a file the buffer no longer holds. Owned when it differs from options.
    var open_path: ?[]const u8 = options.file_path;
    var open_path_owned: ?[]u8 = null;
    defer if (open_path_owned) |owned| allocator.free(owned);
    var picker_accepts: u64 = 0;
    var palette_runs: u64 = 0;
    var files_opened: u64 = 0;
    var quit_command = false;
    var modal = modal_mod.Modal.init(allocator);
    defer modal.deinit();
    modal.enabled = options.modal;
    // What the view highlights. Recomputed after every modal key from the
    // same text the engine saw, so the highlight is byte-for-byte the range
    // an operator would consume — a selection that draws one span and deletes
    // another is worse than none.
    var visual_span: ?modal_mod.Effect.Range = null;
    const script_actions: ?[]const ScriptAction = if (options.script) |spec|
        try parseScript(allocator, spec)
    else
        null;
    defer if (script_actions) |actions| allocator.free(actions);
    var script_cursor: usize = 0;

    // -- per-session state -------------------------------------------------
    const vsync_hz = displayRefreshHz(&platform);
    var scroll_top: usize = 0;
    var scroll_spring = spring_mod.Spring.init(0, .{});
    var cursor_x_spring = spring_mod.Spring.init(0, .{});
    var cursor_y_spring = spring_mod.Spring.init(0, .{});
    // Staging borrows `h`'s editor (a stable pointer into the Harness local),
    // so it must be declared AFTER `h`: reverse-order defers then run
    // `staging.deinit()` before `h.deinit()`, never the other way round.
    var staging = staging_mod.Staging.init(allocator, h.editor());
    defer staging.deinit();
    // The live streaming-edit controller (Phase 4): the production consumer
    // of sidecar edit streams. It stages into the SAME pool as the scripted
    // demo, so it must be declared after `staging` (reverse-order defers
    // reject its edits before the pool dies). Reveal rate 0 means received
    // bytes become visible immediately — the typewriter cadence is the
    // network's, not a clock's.
    var edit_controller = streaming_mod.Controller.init(allocator, &staging, 0);
    defer edit_controller.deinit();
    // Ghost storage is fully reserved before the loop. Its spring and preview
    // are presentation-only; acceptance calls EditorState.insertText.
    var ghost = try ghost_mod.Ghost.init(allocator);
    defer ghost.deinit();
    // Syntax highlighter (Phase 3): owns the tree-sitter parser + worker
    // thread. The frame thread only observes mutations, feeds the request
    // ring, and drains token results — it never parses (decision #12).
    var highlight = try highlight_mod.Highlighter.create(allocator, true);
    defer highlight.destroy();
    highlight.observe(h.editor());

    // A journal pins immutable rope roots for its worker. Declare its teardown
    // after the highlighter and before the editor-owner defers: destroy joins
    // the persistence worker and releases every pin on this frame thread while
    // `h` is still alive, including on errors after work was submitted. It
    // writes NOTHING (explicit-save model), so an error exit can never
    // persist work the user did not save.
    var journal: ?*persistence_mod.Journal = null;
    defer if (journal) |j| j.destroy();
    var journal_noted_gen = h.editor().history.generation();
    // Unsaved work exists in memory: set by any generation change and by a
    // WAL recovery (whose bytes differ from the source on disk), cleared by a
    // successful explicit save. This — not a generation comparison — is the
    // dirty signal, so a recovered session is correctly marked modified.
    var unsaved = false;
    var close_confirm_gen: ?u64 = null;
    var save_requested = false;
    var explicit_saves: u64 = 0;
    var unsaved_close_discards: u64 = 0;
    var save_warning_reported = false;

    if (options.file_path) |path| {
        const loaded = persistence_mod.load(
            allocator,
            io,
            path,
            source_read_limit,
        ) catch |err| switch (err) {
            error.FileNotFound => return error.SourceNotFound,
            else => return err,
        };
        // One transaction through the command layer seeds either source or
        // recovered WAL content (decision #15). Until ownership transfers to
        // the highlighter below, every failing path releases the loaded bytes.
        h.editor().insertText(loaded.bytes) catch |err| {
            allocator.free(loaded.bytes);
            return err;
        };
        // A freshly opened file starts at the top, not after the bytes the
        // seed insert just added. (`insertText` leaves the cursor past what it
        // inserted, which is right for typing and wrong for opening.)
        h.editor().cursorTo(0) catch |err| {
            allocator.free(loaded.bytes);
            return err;
        };
        // The direct seed insert bypassed the harness event loop: rebuild the
        // display list before any renderer, highlighter, or LSP consumer sees
        // the document.
        h.refreshDisplay() catch |err| {
            allocator.free(loaded.bytes);
            return err;
        };
        // Transfers the one owned allocation exactly once. The rope already
        // holds its command-layer copy.
        highlight.provideFullSource(loaded.bytes);

        journal = try persistence_mod.Journal.create(
            allocator,
            io,
            path,
            loaded.base_hash,
            true,
        );
        journal_noted_gen = h.editor().history.generation();
        // A recovered buffer differs from the bytes still on disk: pin it so
        // an explicit save can persist it, and mark the session modified so
        // the user is told to save rather than silently depending on exit.
        if (loaded.recovered) {
            journal.?.note(
                &h.editor().buffer,
                journal_noted_gen,
            );
            unsaved = true;
        }
    } else {
        highlight.provideFullSource(try h.editor().buffer.bytes(allocator));
    }
    highlight.schedule(h.editor().history.generation());
    // No teardown errdefer: pinning a generation for teardown would buy
    // nothing now that `destroy` never writes. An error exit intentionally
    // leaves the file at its last explicit save.
    var animator = anim_mod.Animator.init(.{});
    // Live `stream_demo` edit, pre-staged at the user's current cursor so all
    // staging-buffer growth happens before the frame loop.

    // LSP client (Phase 3): attached only for C-family files when a server
    // binary can be spawned. Everything below runs through the client's
    // non-blocking API; the frame thread never waits on the server.
    const lsp_debounce_ns: u64 = 300 * std.time.ns_per_ms;
    var lsp_client: ?*lsp_mod.client.Client = null;
    var lsp_language: ?[]const u8 = null;
    var lsp_phase: enum { initializing, ready, failed } = .initializing;
    // Editor generation of the last sync issued to the server; the view
    // renders diagnostics only when their snapshot generation matches the
    // current display generation (risk #6, view side).
    var lsp_synced_gen: u64 = 0;
    var lsp_dirty_since_ns: u64 = 0;
    var lsp_dirty_gen: u64 = 0;
    var lsp_snapshot_version: i64 = -1;
    var diag_spans: []DiagSpan = &.{};
    var diag_gen: u64 = 0;
    var lsp_diag_frames: u64 = 0;
    defer allocator.free(diag_spans);
    defer if (lsp_client) |c| deinitClient(c, allocator);
    lsp_setup: {
        const lang = languageIdForPath(options.file_path orelse break :lsp_setup) orelse
            break :lsp_setup;
        lsp_language = lang;
        const c = allocator.create(lsp_mod.client.Client) catch break :lsp_setup;
        errdefer allocator.destroy(c);
        const uri = fileUriFor(allocator, options.file_path.?) catch {
            allocator.destroy(c);
            break :lsp_setup;
        };
        // `Client.init` DUPLICATES the uri, so this one is ours to release on
        // every path out of here. It was not released on the success path,
        // which is the DebugAllocator leak that has been reported at exit on
        // every `run --file` session since the LSP client landed.
        defer allocator.free(uri);
        c.* = lsp_mod.client.Client.init(allocator, uri, lang) catch {
            allocator.destroy(c);
            break :lsp_setup;
        };
        // Same spawn candidates as before the lsp-module fixes; the client's
        // own spawn path builds the PipeTransport, wires the worker thread,
        // and owns child + Io.Threaded for teardown.
        const candidates = [_][]const []const u8{
            &.{"clangd"},
            &.{"/usr/bin/clangd"},
            &.{"/usr/local/bin/clangd"},
        };
        var spawned = false;
        for (candidates) |argv| {
            c.spawn(argv) catch continue;
            spawned = true;
            break;
        }
        if (!spawned) {
            deinitClient(c, allocator);
            break :lsp_setup;
        }
        c.initialize() catch {
            deinitClient(c, allocator);
            break :lsp_setup;
        };
        lsp_client = c;
    }
    // AI sidecar (Phase 4): explicit configuration enables real requests.
    // The child pipes are owned by a worker; the frame thread touches only
    // fixed SPSC events. A dead sidecar disables completion for this session.
    var ai_client: ?*ai_client_mod.Client = null;
    defer if (ai_client) |c| deinitAiClient(c, allocator);
    if (options.ai_model != null) {
        const client = try allocator.create(ai_client_mod.Client);
        errdefer allocator.destroy(client);
        client.* = ai_client_mod.Client.init(allocator);
        errdefer client.deinit();
        client.child_environ = options.child_environ;
        try client.spawn(&.{options.sidecar_path});
        ai_client = client;
    }

    var staged_edit: ?staging_mod.Id = null;
    if (options.stream_demo) |stream_text| {
        const at = h.editor().cursor;
        const id = try staging.stage(at, at, "");
        try staging.reserve(id, stream_text.len);
        staged_edit = id;
    }
    // Offline smoke injection follows the same request/chunk/terminal API as
    // the sidecar consumer and therefore exercises the actual render/accept
    // path without provider credentials or network access.
    if (options.ghost_demo) |text| {
        _ = ghost.begin(1, h.editor().history.generation(), h.editor().cursor);
        _ = try ghost.append(1, 0, text, h.editor().history.generation(), h.editor().cursor);
        _ = ghost.finish(1, h.editor().history.generation(), h.editor().cursor);
    }
    // `--edit` offline smoke: seed a deterministic document when the session
    // starts empty, then arm the same controller used by Ctrl+E. `--edit-all`
    // expands the target to the complete loaded document for file-backed,
    // byte-exact review smokes; the default remains current-line replacement.
    if (options.edit_demo != null) {
        if (h.editor().buffer.length() == 0 and !options.edit_all) {
            try h.editor().insertText(edit_demo_seed);
            try h.editor().cursorTo(edit_demo_cursor);
            try h.refreshDisplay();
        }
        const document = try h.editor().buffer.bytes(allocator);
        defer allocator.free(document);
        const range: ByteRange = if (options.edit_all)
            .{ .start = 0, .end = document.len }
        else
            currentLineRange(document, h.editor().cursor);
        try edit_controller.begin(1, range.start, range.end);
    }
    // Reveal clock for the staged edit: the sum of the same capped animation
    // deltas the springs consume. Never a wall clock.
    var stream_elapsed: f32 = 0;
    // --edit smoke driver: bytes of the first snapshot already appended, the
    // deterministic chunk cadence counter, and the one-shot revise/finish
    // latches. The revise replaces the remaining snapshot mid-stream, so
    // once it is sent the original chunks are dropped.
    var edit_demo_pushed: usize = 0;
    var edit_demo_frames: usize = 0;
    var edit_demo_revise_sent = false;
    var edit_demo_finished = false;
    // Live-edit evidence and degrade-not-die latch (one stderr line per
    // session, mirroring the ghost completion warning).
    var edit_visible_frames: u64 = 0;
    var edit_committed = false;
    var hunk_control_draw_frames: u64 = 0;
    var edit_decisions_applied: usize = 0;
    var hunk_arena_growths: u64 = 0;
    var edit_warning_reported = false;
    var edit_requested = false;
    // Post-command currencies of the active streamed edit (risk #6): the
    // 2.2 comparison cancels the edit when either moves. Captured after the
    // --edit setup so the smoke's seeded document is its own baseline.
    var edit_observed_generation = h.editor().history.generation();
    var edit_observed_cursor = h.editor().cursor;
    // Bytes already revealed, i.e. already given an animated span.
    var stream_revealed: usize = 0;
    // Bytes of `stream_demo` already handed to `Staging.push`.
    var stream_pushed: usize = 0;
    var stream_line: usize = 0;
    var stream_col: usize = 0;
    // Frames since the stream started, for the chunk cadence.
    var stream_frames: usize = 0;
    // The demo has committed (or been dropped); never stage a second time.
    var stream_done = false;
    // Set only by a real `Staging.commit`, never by the stale-drop path, so
    // the smoke line distinguishes "landed" from "abandoned".
    var stream_committed = false;
    var demo_frames: usize = 0;
    var frames: u64 = 0;
    var blink_reset_ns: u64 = nowNs(io);
    var previous_animation_ns = blink_reset_ns;
    var frame_ring: LatencyRing = .{};
    var input_ring: LatencyRing = .{};
    var meter: InputProcessSubmitMeter = .{};
    var scratch: [latency_window]u64 = undefined;
    var persistence_warning_reported = false;
    const completion_idle_ns: u64 = 450 * std.time.ns_per_ms;
    var completion_dirty_ns = previous_animation_ns;
    var completion_observed_generation = h.editor().history.generation();
    var completion_requested_generation: u64 = std.math.maxInt(u64);
    var completion_requested_cursor: usize = std.math.maxInt(usize);
    var completion_observed_cursor = h.editor().cursor;
    var completion_warning_reported = false;
    var ghost_visible_frames: u64 = 0;
    var ghost_lines: usize = 0;
    var ghost_alpha_first: f32 = 0;
    var ghost_alpha_peak: f32 = 0;
    var ghost_alpha_last: f32 = 0;
    var ghost_accepted = false;

    while (true) {
        if (options.max_frames) |cap| {
            if (frames >= cap) break;
        }
        const frame_start = nowNs(io);
        const animation_dt = animationDeltaSeconds(previous_animation_ns, frame_start);
        previous_animation_ns = frame_start;
        const pre = events.items.len;
        // Deterministic offline review actions travel through the same input
        // dispatch as real keys, and only after a review control was actually
        // drawn in a prior presented frame.
        if (options.edit_decisions) |decisions| {
            if (hunk_control_draw_frames > 0 and edit_controller.reviewing() and
                edit_decisions_applied < decisions.len)
            {
                const event: harness_mod.InputEvent = switch (decisions[edit_decisions_applied]) {
                    'a' => .hunk_accept,
                    'r' => .hunk_reject,
                    else => unreachable,
                };
                try events.append(allocator, event);
                edit_decisions_applied += 1;
            }
        }
        // Deterministic explicit-save injection travels through the same .save
        // input event path as a real Ctrl+S.
        if (options.save_frame) |frame| {
            if (frames == frame) try events.append(allocator, .save);
        }
        if (script_actions) |actions| {
            if (script_cursor < actions.len) {
                switch (actions[script_cursor]) {
                    .key => |event| try events.append(allocator, event),
                    .text => |text| try events.append(
                        allocator,
                        try platform_mod.insertTextEvent(allocator, &text_buf, text),
                    ),
                    .wait => {},
                }
                script_cursor += 1;
            }
        }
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
        const quit_requested = pumped.quit or quit_command;
        const appended = events.items.len - pre;
        if (appended > 0) {
            // Start the latency window immediately after the completed SDL
            // pump, before applying any accepted editor event.
            const input_process_start_ns = renderer_mod.monotonicNowNs();
            // Any input resets the blink phase: the caret stays visible
            // for one full on-half after typing.
            blink_reset_ns = nowNs(io);
            meter.onInputProcessed(appended, input_process_start_ns);
        }
        var manual_completion = false;
        for (events.items[pre..]) |event| {
            // An open picker owns the keyboard: text edits the query, the
            // document is untouched, and nothing reaches the harness.
            if (picker.open) {
                status_message = "";
                switch (event) {
                    .insert_text => |text| try picker.insertText(text),
                    .backspace => try picker.backspace(),
                    .cursor_up, .picker_files => picker.move(-1),
                    .cursor_down, .picker_next => picker.move(1),
                    .completion_dismiss, .palette => picker.hide(),
                    .newline => {
                        const chosen = picker.selectedEntry();
                        const kind = picker.kind;
                        picker.hide();
                        if (chosen) |entry| {
                            picker_accepts += 1;
                            switch (kind) {
                                .files => {
                                    const outcome = try openFileInSession(.{
                                        .allocator = allocator,
                                        .io = io,
                                        .path = entry.text,
                                        .harness = &h,
                                        .highlight = highlight,
                                        .journal = &journal,
                                        .unsaved = &unsaved,
                                        .lsp = &lsp_client,
                                        .lsp_language = &lsp_language,
                                        .open_path = &open_path,
                                        .open_path_owned = &open_path_owned,
                                    });
                                    switch (outcome) {
                                        .opened => {
                                            files_opened += 1;
                                            scroll_top = 0;
                                            scroll_spring.snap(0);
                                            journal_noted_gen = h.editor().history.generation();
                                            // The server was just handed the
                                            // new text, so this generation is
                                            // synced; the debounce starts
                                            // clean rather than re-sending it.
                                            lsp_synced_gen = journal_noted_gen;
                                            lsp_dirty_gen = journal_noted_gen;
                                            diag_gen = 0;
                                        },
                                        .refused_modified => status_message = "unsaved changes — save first (Ctrl+S)",
                                        .failed => status_message = "could not open that file",
                                    }
                                },
                                .commands => {
                                    palette_runs += 1;
                                    const action: palette_mod.Action = @enumFromInt(entry.id);
                                    switch (action) {
                                        .save => save_requested = true,
                                        .quit => quit_command = true,
                                        .undo => try h.push(.undo),
                                        .redo => try h.push(.redo),
                                        .completion_request => manual_completion = true,
                                        .ai_edit => edit_requested = true,
                                        .font_increase => try events.append(allocator, .font_increase),
                                        .font_decrease => try events.append(allocator, .font_decrease),
                                        .font_reset => try events.append(allocator, .font_reset),
                                        .open_file => try events.append(allocator, .picker_files),
                                        .toggle_modal => {
                                            modal.enabled = !modal.enabled;
                                            modal.mode = .normal;
                                            status_message = if (modal.enabled)
                                                "modal editing on — Escape for normal mode"
                                            else
                                                "modal editing off";
                                        },
                                    }
                                },
                            }
                        }
                    },
                    else => {},
                }
                continue;
            }
            // Modal editing owns the keyboard in every mode but insert,
            // where only Escape is special. The picker above wins over both:
            // an open overlay is the innermost thing focused.
            if (modal.enabled and (modal.mode != .insert or event == .completion_dismiss)) {
                const requests: ModalRequests = .{
                    .save = &save_requested,
                    .quit = &quit_command,
                    .confirm_discard = &close_confirm_gen,
                    .status_message = &status_message,
                };
                var consumed = true;
                switch (event) {
                    .insert_text => |bytes| {
                        // Re-read the document per key: a motion does not
                        // change it, but an operator does, and the next key
                        // must see the result.
                        for (bytes) |ch| {
                            const text = try h.editor().buffer.bytes(allocator);
                            defer allocator.free(text);
                            const effect = try modal.key(
                                .{
                                    .text = text,
                                    .cursor = h.editor().cursor,
                                    .anchor = h.editor().selection_anchor,
                                },
                                ch,
                            );
                            try applyModalEffect(&h, effect, requests);
                            visual_span = modal.highlightRange(.{
                                .text = text,
                                .cursor = h.editor().cursor,
                                .anchor = h.editor().selection_anchor,
                            });
                        }
                    },
                    .completion_dismiss => {
                        const text = try h.editor().buffer.bytes(allocator);
                        defer allocator.free(text);
                        const effect = modal.escape(.{
                            .text = text,
                            .cursor = h.editor().cursor,
                            .anchor = h.editor().selection_anchor,
                        });
                        try applyModalEffect(&h, effect, requests);
                        visual_span = null;
                    },
                    .backspace => {
                        if (!modal.commandBackspace()) {
                            // Normal-mode backspace is `h`, as in vim.
                            try h.push(.cursor_left);
                        }
                    },
                    .newline => {
                        if (modal.mode == .command_line) {
                            try applyModalEffect(&h, modal.commandSubmit(), requests);
                        } else {
                            try h.push(.cursor_down);
                        }
                    },
                    else => consumed = false,
                }
                if (consumed) continue;
            }
            switch (event) {
                .palette => {
                    var entries: [palette_mod.commands.len]picker_mod.Entry = undefined;
                    for (palette_mod.commands, 0..) |command, i| {
                        entries[i] = .{
                            .text = command.name,
                            .detail = command.binding,
                            .id = @intFromEnum(command.action),
                        };
                    }
                    try picker.show(.commands, &entries);
                },
                .picker_files => {
                    if (file_entries == null)
                        file_entries = picker_mod.scanFiles(allocator, io, ".") catch null;
                    if (file_entries) |paths| {
                        // Temporary: `show` copies what it keeps.
                        const entries = try allocator.alloc(picker_mod.Entry, paths.len);
                        defer allocator.free(entries);
                        for (paths, 0..) |path, i| entries[i] = .{ .text = path };
                        try picker.show(.files, entries);
                    } else {
                        status_message = "could not scan this directory";
                    }
                },
                .picker_next => {},
                .completion_request => manual_completion = true,
                .completion_accept => {
                    const request = ghost.activeRequest();
                    if (try ghost.accept(h.editor())) {
                        ghost_accepted = true;
                        if (request) |id| if (ai_client) |client| client.cancel(id);
                        try h.refreshDisplay();
                    }
                },
                .completion_dismiss => {
                    if (ghost.cancel()) |id| {
                        if (ai_client) |client| client.cancel(id);
                    }
                    // Escape also dismisses a live streamed edit.
                    if (edit_controller.active()) {
                        if (ai_client) |client| client.cancel(edit_controller.request_id);
                        edit_controller.cancel();
                    }
                },
                .edit_request => edit_requested = true,
                .save => save_requested = true,
                // View-level zoom. The analytic path scales exact outlines on
                // the GPU, so this is a scale change and nothing else: no
                // atlas rebake, no re-upload, no glyph cache to invalidate.
                .font_increase, .font_decrease, .font_reset => {
                    view_font_px = switch (event) {
                        .font_increase => steppedFontPx(view_font_px, 1),
                        .font_decrease => steppedFontPx(view_font_px, -1),
                        else => initial_font_px,
                    };
                    font.setPixelHeight(view_font_px);
                    layout_font_px = @max(1, @as(u32, @intFromFloat(@round(view_font_px))));
                },
                .hunk_previous => edit_controller.navigate(-1),
                .hunk_next => edit_controller.navigate(1),
                .hunk_accept, .hunk_reject => {
                    if (edit_controller.reviewing()) {
                        const decision: streaming_mod.Decision =
                            if (event == .hunk_accept) .accepted else .rejected;
                        const resolution = try edit_controller.decideSelected(decision);
                        switch (resolution) {
                            .committed => {
                                edit_committed = true;
                                try h.refreshDisplay();
                            },
                            .unchanged => try h.refreshDisplay(),
                            .pending, .discarded => {},
                        }
                    }
                },
                else => {
                    // Any ordinary edit or cursor command supersedes a proposal
                    // immediately; the post-apply generation/cursor comparison
                    // remains the second guard.
                    if (ghost.cancel()) |id| {
                        if (ai_client) |client| client.cancel(id);
                    }
                    try h.push(event);
                },
            }
        }
        _ = try h.run();
        // Insert events borrow text_buf bytes only until applied; the queue
        // is drained now, so the buffer can be recycled.
        events.clearRetainingCapacity();
        if (text_buf.items.len > text_recycle_bytes) {
            text_buf.clearAndFree(allocator);
        } else {
            text_buf.clearRetainingCapacity();
        }

        // -- 2. stream/staging driver ---------------------------------------
        // The scripted AI insert lives outside the document until it commits
        // through the command layer (decision #15). Reveal work touches
        // neither harness/history nor a clock: it uses the same capped
        // `animation_dt` the springs consume.
        if (options.stream_demo) |stream_text| stream: {
            if (stream_done) break :stream;
            const id = staged_edit orelse break :stream;
            // A document edit under the staged range moves the offsets the
            // edit was built against. Compare, never assume (risk #6): drop
            // the demo instead of committing a stale transaction.
            if (staging.isStale(id)) {
                staging.reject(id);
                animator.clear();
                staged_edit = null;
                stream_done = true;
                break :stream;
            }
            const edit = staging.get(id).?;
            if (stream_pushed == stream_text.len and
                edit.visible == edit.text.items.len and
                animator.atRest())
            {
                // Fully streamed, fully revealed, every span settled: the
                // commit is a relayout of text that is already at scale 1,
                // so it moves nothing on screen (perf rule #4).
                try staging.commit(id);
                try h.refreshDisplay();
                staged_edit = null;
                stream_done = true;
                stream_committed = true;
                break :stream;
            }
            // Push before revealing, and keep the feed strictly ahead of the
            // reveal: when `staging.revealedBytes` — the single source of the
            // rate rule — would catch up to the end of the ACCUMULATED text,
            // it flips the edit to `.staged`, after which `push` returns
            // error.NotStreaming. The cadence below is therefore a floor —
            // one chunk every `stream_frames_per_chunk` frames — and a reveal
            // faster than that cadence pulls the next chunks in early.
            const chunk_frames = @max(1, options.stream_frames_per_chunk);
            const chunk_bytes = @max(1, options.stream_chunk_bytes);
            const next_elapsed = stream_elapsed + animation_dt;
            var due = stream_frames % chunk_frames == 0;
            while (stream_pushed < stream_text.len and
                (due or staging_mod.revealedBytes(
                    edit.text.items,
                    next_elapsed,
                    options.stream_chars_per_second,
                ) >= edit.text.items.len))
            {
                const end = @min(stream_text.len, stream_pushed + chunk_bytes);
                try staging.push(id, stream_text[stream_pushed..end]);
                stream_pushed = end;
                due = false;
            }
            if (stream_pushed == stream_text.len and !staging.get(id).?.terminal_received) {
                try staging.finish(id);
            }
            stream_frames += 1;
            stream_elapsed = next_elapsed;
            _ = staging.reveal(id, stream_elapsed, options.stream_chars_per_second);
        }

        // -- 2.1 ghost completion controller -------------------------------
        // First invalidate against the post-command currencies, then drain
        // fixed SPSC events. Chunk/terminal draining is allocation-free; the
        // documented exception is request assembly below: issueCompletion
        // copies the document and allocPrints the prompt once per issued
        // request — the same v1 posture as the LSP didChange full-text copy.
        const completion_generation = h.editor().history.generation();
        const completion_cursor = h.editor().cursor;
        if (completion_generation != completion_observed_generation or
            completion_cursor != completion_observed_cursor)
        {
            completion_observed_generation = completion_generation;
            completion_observed_cursor = completion_cursor;
            completion_dirty_ns = frame_start;
        }
        if (ghost.invalidate(completion_generation, completion_cursor)) |id| {
            if (ai_client) |client| client.cancel(id);
        }
        // -- 2.2 live streaming edit controller -----------------------------
        // Same currency guards as ghost: any ordinary edit (generation bump)
        // or cursor move invalidates the active streamed edit and cancels the
        // upstream request — compare, never assume (risk #6).
        if (edit_controller.active() and
            (edit_observed_generation != completion_generation or
                edit_observed_cursor != completion_cursor))
        {
            if (ai_client) |client| client.cancel(edit_controller.request_id);
            edit_controller.cancel();
        }
        edit_observed_generation = completion_generation;
        edit_observed_cursor = completion_cursor;

        // Ctrl+E trigger: one live AI edit for the cursor's current line.
        // Needs a configured, ready sidecar; the scripted --stream demo and
        // the offline --edit smoke own the pipeline exclusively, and issuing
        // cancels any ghost so staged text and ghost never render together.
        if (edit_requested) {
            edit_requested = false;
            if (ai_client) |client| {
                if (client.ready and client.server_alive and
                    options.stream_demo == null and options.edit_demo == null and
                    !edit_controller.active())
                {
                    if (issueEdit(allocator, client, &edit_controller, &ghost, h.editor(), options)) |_| {
                        // The issue frame's currencies are the fresh edit's
                        // baseline; do not let this frame's comparison cancel it.
                        edit_observed_generation = h.editor().history.generation();
                        edit_observed_cursor = h.editor().cursor;
                    } else |err| {
                        editWarn(&edit_warning_reported, err);
                    }
                }
            }
        }

        if (ai_client) |client| {
            while (client.nextEvent()) |event| {
                switch (event) {
                    .ready => {},
                    .chunk => |chunk| {
                        // Route by request id: an active streamed edit owns
                        // its request's chunks; everything else is ghost's.
                        if (edit_controller.active() and chunk.id == edit_controller.request_id) {
                            const kept = edit_controller.append(chunk.id, chunk.text()) catch false;
                            if (!kept) {
                                client.cancel(chunk.id);
                                edit_controller.cancel();
                            }
                        } else {
                            const kept = ghost.append(
                                chunk.id,
                                chunk.seq,
                                chunk.text(),
                                completion_generation,
                                completion_cursor,
                            ) catch false;
                            if (!kept) client.cancel(chunk.id);
                        }
                    },
                    .done => |done| {
                        if (edit_controller.active() and done.id == edit_controller.request_id) {
                            if (done.finish_reason == .cancelled) {
                                edit_controller.cancel();
                            } else {
                                _ = edit_controller.finish(done.id) catch {
                                    edit_controller.cancel();
                                };
                            }
                        } else if (done.finish_reason == .cancelled) {
                            _ = ghost.cancel();
                        } else {
                            _ = ghost.finish(done.id, completion_generation, completion_cursor);
                        }
                    },
                    .failure, .sidecar_exited => {
                        if (edit_controller.active()) edit_controller.cancel();
                        _ = ghost.cancel();
                    },
                }
            }
            const may_request = options.stream_demo == null and
                !edit_controller.active() and client.ready and client.server_alive;
            const idle_due = frame_start -| completion_dirty_ns >= completion_idle_ns and
                (completion_requested_generation != completion_generation or
                    completion_requested_cursor != completion_cursor);
            if (may_request and (manual_completion or (!ghost.active() and idle_due))) {
                if (issueCompletion(allocator, client, &ghost, h.editor(), options)) |_| {
                    completion_requested_generation = completion_generation;
                    completion_requested_cursor = completion_cursor;
                } else |err| {
                    // Degrade, never die: a completion request is optional,
                    // recoverable functionality. One stderr line per session.
                    if (!completion_warning_reported) {
                        std.debug.print(
                            "nitro: completion request failed ({s}); ghost disabled this session\n",
                            .{@errorName(err)},
                        );
                        completion_warning_reported = true;
                    }
                    // Mark requested anyway so a persistent failure cannot
                    // retry-spin every frame; Ctrl+Space still retries.
                    completion_requested_generation = completion_generation;
                    completion_requested_cursor = completion_cursor;
                }
            }
        }
        if (options.ghost_accept_frame) |accept_frame| {
            if (frames == accept_frame and try ghost.accept(h.editor())) {
                ghost_accepted = true;
                try h.refreshDisplay();
            }
        }

        // -- 2.3 --edit offline smoke driver -------------------------------
        // Deterministic chunk feed through the SAME controller.append path
        // sidecar chunks take. At the midpoint the optional adversarial
        // revision replaces the candidate in ONE cumulative snapshot (the
        // remaining first-snapshot chunks are then dropped); afterwards the
        // terminal is issued exactly once, mirroring done{finish_reason}.
        if (options.edit_demo) |text| edit_smoke: {
            if (edit_demo_finished or !edit_controller.active()) break :edit_smoke;
            const chunk_frames = @max(1, options.stream_frames_per_chunk);
            const chunk_bytes = @max(1, options.stream_chunk_bytes);
            if (edit_demo_frames % chunk_frames == 0 and
                edit_demo_pushed < text.len and !edit_demo_revise_sent)
            {
                const end = @min(text.len, edit_demo_pushed + chunk_bytes);
                const kept = edit_controller.append(1, text[edit_demo_pushed..end]) catch false;
                if (!kept) {
                    editWarn(&edit_warning_reported, error.StreamCapacityExceeded);
                    edit_controller.cancel();
                    break :edit_smoke;
                }
                edit_demo_pushed = end;
            }
            if (options.edit_revise) |rev| {
                if (!edit_demo_revise_sent and edit_demo_pushed >= text.len / 2 and text.len > 0) {
                    _ = edit_controller.revise(1, rev) catch |err| {
                        editWarn(&edit_warning_reported, err);
                        edit_controller.cancel();
                        break :edit_smoke;
                    };
                    edit_demo_revise_sent = true;
                }
            }
            if (edit_demo_pushed == text.len or edit_demo_revise_sent) {
                _ = edit_controller.finish(1) catch |err| {
                    editWarn(&edit_warning_reported, err);
                    edit_controller.cancel();
                    break :edit_smoke;
                };
                edit_demo_finished = true;
            }
            edit_demo_frames += 1;
        }

        // Step reveal + springs. The terminal/rest condition freezes review
        // hunks on the next preview frame; only explicit hunk decisions can
        // commit the eventual mixed transaction.
        edit_controller.step(animation_dt) catch |err| {
            if (ai_client) |client| client.cancel(edit_controller.request_id);
            edit_controller.cancel();
            editWarn(&edit_warning_reported, err);
        };

        // -- 3. explicit-save persistence ----------------------------------
        // Compare once after both ordinary command input and the only staged
        // operation that can mutate the document. `note` pins an O(1)
        // immutable content root in memory; `poll` only drains worker
        // acknowledgements. Nothing touches disk until an explicit save
        // (Ctrl+S / --save-frame) runs the full durability protocol, or a
        // scripted run's batch-driver exit flushes. Preview/reveal frames
        // keep the same generation and never enter the journal.
        const do_save = save_requested;
        save_requested = false;
        if (journal) |j| {
            const generation = h.editor().history.generation();
            if (generation != journal_noted_gen) {
                j.note(&h.editor().buffer, generation);
                journal_noted_gen = generation;
                unsaved = true;
            }
            if (do_save) {
                // Memory-only sessions never reach this: the save is a
                // silent no-op without a journal.
                if (j.flush()) |_| {
                    unsaved = false;
                    explicit_saves += 1;
                } else |err| {
                    if (!save_warning_reported) {
                        std.debug.print("nitro: save failed ({s}); the file was not written\n", .{@errorName(err)});
                        save_warning_reported = true;
                    }
                }
            }
            j.poll() catch |err| {
                if (!persistence_warning_reported) {
                    std.debug.print(
                        "nitro: asynchronous persistence failed ({s}); retrying\n",
                        .{@errorName(err)},
                    );
                    persistence_warning_reported = true;
                }
            };
            if (quit_requested) {
                const dirty = unsaved;
                if (options.max_frames == null) {
                    switch (closeDecision(dirty, close_confirm_gen, generation)) {
                        .exit => break,
                        .warn => {
                            // First close with unsaved changes (or any edit
                            // since the last warning): stay open, say so.
                            close_confirm_gen = generation;
                            std.debug.print("nitro: unsaved changes - Ctrl+S saves, closing again discards them\n", .{});
                        },
                        .discard => {
                            j.destroy();
                            journal = null;
                            unsaved_close_discards += 1;
                            break;
                        },
                    }
                } else if (explicit_saves == 0) {
                    // Batch-driver close: persist the newest generation; a
                    // failed flush keeps the run alive.
                    if (j.flush()) |_| {
                        break;
                    } else |err| {
                        std.debug.print(
                            "nitro: close ignored because persistence flush failed ({s}); editor remains open\n",
                            .{@errorName(err)},
                        );
                    }
                } else if (dirty) {
                    // The script already saved explicitly: unsaved tail work
                    // is discarded, never auto-persisted.
                    j.destroy();
                    journal = null;
                    unsaved_close_discards += 1;
                    break;
                } else {
                    break;
                }
            }
        } else if (quit_requested) {
            // Unsaved sessions have no durability barrier and need no final
            // render after their close request has been processed.
            break;
        }

        // Schedule persistence before any later platform/render failure can
        // abort this frame after an accepted editor mutation.
        if (pumped.resized) {
            renderer.recreate() catch |err| switch (err) {
                error.DeviceLost => try recoverOutlines(&renderer, &font),
                else => return err,
            };
        }

        // -- 3.1 highlight worker feed ---------------------------------------
        // Mutations this frame (queued events and any stream commit) were
        // observed by the highlighter; ship them to the parse worker. The
        // full-source path is the rare repair/overflow fallback (one
        // allocation on an input frame, never steady state).
        if (highlight.needsFullSource()) {
            highlight.provideFullSource(try h.editor().buffer.bytes(allocator));
        }
        highlight.schedule(h.editor().history.generation());
        highlight.collect(h.display().generation);

        // -- 4. cursor-follow targets ---------------------------------------
        const display = h.display();
        const px_size = platform.pixelSize();
        const content_h_px = contentHeightPx(px_size[1], layout_font_px);
        const line_h_px = lineHeight(layout_font_px);
        const visible_rows = linesOnScreen(px_size[1], layout_font_px);
        scroll_top = clampScroll(
            scroll_top,
            display.cursor_line,
            visible_rows,
            display.lines.len,
            scroll_margin_lines,
        );

        // -- 5. arena reset -> build the frame ------------------------------
        // Captured every frame, before the reset: the retained-capacity
        // watermark the arena enters this frame with. Comparing against it
        // after `batcher.finish()` attributes any growth to THIS frame —
        // including the first review/control frame, which a baseline seeded
        // only on control-draw frames could never observe.
        const frame_arena_capacity_before = frame_arena.queryCapacity();
        _ = frame_arena.reset(.retain_capacity);
        const arena = frame_arena.allocator();
        batcher.reset();

        // Cursor targets are computed from the complete logical cursor line
        // before visible-line culling. X excludes the static content inset;
        // y and scroll remain in document pixel coordinates.
        const cursor_line_text = display.lines[display.cursor_line];
        const prefix = cursor_line_text[0..@min(display.cursor_col, cursor_line_text.len)];
        var cursor_x_target: f32 = 0;
        const prefix_cps = try shape.decode(arena, prefix);
        for (prefix_cps) |cp| cursor_x_target += (try font.glyph(cp)).advance;
        const cursor_y_target =
            @as(f32, @floatFromInt(display.cursor_line)) * line_h_px;

        // Document source: while an edit is staged the frame renders its
        // arena-owned preview instead of the harness display list. The
        // preview is PRESENTATION ONLY — the cursor targets above and every
        // latency sample keep coming from `display`, and the only scroll
        // deviation is the presentation-only review follow below, so nothing
        // here can reach editor history or replay hashes.
        var doc_lines: []const []const u8 = display.lines;
        var doc_starts: []const usize = &.{};
        var staged_window: ?rope_mod.Range = null;
        var ghost_window: ?rope_mod.Range = null;
        if (edit_controller.active()) edit: {
            // The controller's composite drives the visible lines: doomed
            // bytes stay inside the preview under collapse spans until
            // commit, arriving bytes expand beside them. Any frame-path
            // failure degrades to the plain display list — one stderr line
            // per session — never killing the editor (ghost warning pattern).
            const preview = edit_controller.preview(arena) catch |err| {
                if (ai_client) |client| client.cancel(edit_controller.request_id);
                edit_controller.cancel();
                editWarn(&edit_warning_reported, err);
                break :edit;
            };
            const doc = try splitDocument(arena, preview.bytes);
            doc_lines = doc.lines;
            doc_starts = doc.starts;
            // The whole composite range is the staged proposal: staged_color
            // covers doomed and arriving bytes alike, exactly as the scripted
            // demo colors its staged window. It also suppresses highlighting
            // and diagnostics, whose tokens describe the committed document.
            staged_window = preview.range;
            edit_visible_frames += 1;
        } else if (staging.live().len > 0) {
            const preview_bytes = try staging.previewBytes(arena);
            const doc = try splitDocument(arena, preview_bytes);
            doc_lines = doc.lines;
            doc_starts = doc.starts;
            if (staged_edit) |id| {
                if (staging.shadowRange(id)) |range| {
                    staged_window = range;
                    // Nothing revealed yet: (re)seed the span walk from the
                    // shadow itself, so an arriving glyph's codepoint index is
                    // derived from the bytes about to be shaped, never guessed.
                    if (stream_revealed == 0) {
                        const seed = docPointAt(preview_bytes, range.start);
                        stream_line = seed.line;
                        stream_col = seed.col;
                    }
                    // One insert span per codepoint the reveal just exposed:
                    // every arriving character expands from zero width while
                    // its neighbours slide by exactly that advance.
                    var at = @min(range.start + stream_revealed, range.end);
                    while (at < range.end) : (at += 1) {
                        const b = preview_bytes[at];
                        if ((b & 0xC0) == 0x80) continue; // mid-codepoint
                        if (b == '\n') {
                            stream_line += 1;
                            stream_col = 0;
                        } else {
                            _ = animator.begin(.insert, stream_line, stream_col, 1);
                            stream_col += 1;
                        }
                    }
                    stream_revealed = range.end - range.start;
                }
            }
        } else if (ghost.visible()) {
            const preview_bytes = try ghost.previewBytes(arena, h.editor());
            const doc = try splitDocument(arena, preview_bytes);
            doc_lines = doc.lines;
            doc_starts = doc.starts;
            ghost_window = ghost.range();
        }

        // -- 5.0 review scroll-follow ----------------------------------------
        // While review is active the selected hunk's inline controls must be
        // reachable: retarget the PRESENTATION scroll to the selected hunk's
        // composite line with the same margin policy as cursor-follow.
        // `scroll_top` feeds only `scroll_y_target` and the scroll spring, so
        // the cursor, editor history, display list and replay hashes stay
        // untouched; non-review frames keep the exact cursor-follow target
        // from step 4.
        if (edit_controller.reviewing()) {
            if (edit_controller.hunkAt(edit_controller.selected_hunk)) |hunk| {
                scroll_top = clampScroll(
                    scroll_top,
                    hunk.line,
                    visible_rows,
                    doc_lines.len,
                    scroll_margin_lines,
                );
            }
        }
        const scroll_y_target = @as(f32, @floatFromInt(scroll_top)) * line_h_px;

        // -- 5.1 LSP sync + diagnostics --------------------------------------
        // Everything here is non-blocking: poll() drains an SPSC ring,
        // changeDocument only queues a wire copy. The didChange debounce
        // waits for ~300ms of mutation silence after a generation bump so
        // clangd sees settled documents, not every keystroke.
        // A dead server (EOF, broken pipe, failed dispatch reply) stops all
        // syncing and polling for the rest of the run — no respawn attempts.
        if (lsp_client) |c| {
            if (!c.server_alive) {
                lsp_phase = .failed;
            } else {
                const gen = h.editor().history.generation();
                if (gen != lsp_synced_gen and gen != lsp_dirty_gen) {
                    lsp_dirty_gen = gen;
                    lsp_dirty_since_ns = frame_start;
                }
                if (lsp_phase == .ready and
                    gen != lsp_synced_gen and
                    frame_start -| lsp_dirty_since_ns >= lsp_debounce_ns)
                {
                    const text = try h.editor().buffer.bytes(allocator);
                    defer allocator.free(text);
                    try c.changeDocument(text);
                    lsp_synced_gen = gen;
                }
                try c.poll();
                while (c.nextResponse()) |resp_const| {
                    var resp = resp_const;
                    defer resp.deinit(allocator);
                    if (lsp_phase == .initializing and resp.kind == .initialize) {
                        // Handshake complete (poll already queued `initialized`):
                        // open the document, version = client doc_version.
                        const text = try h.editor().buffer.bytes(allocator);
                        defer allocator.free(text);
                        try c.openDocument(text);
                        lsp_synced_gen = gen;
                        lsp_phase = .ready;
                    }
                }
                while (c.nextFailure()) |failure_const| {
                    var failure = failure_const;
                    defer failure.deinit(allocator);
                    if (failure.kind == .initialize) lsp_phase = .failed;
                }
                // Snapshot new diagnostics into render-ready byte spans over the
                // client's document mirror. Only versions the client itself
                // accepted (== its doc_version) reach the store; the view drops
                // them again unless their generation still matches the document.
                if (c.latestDiagnostics()) |d| {
                    if (d.version != null and
                        d.version.? == c.doc_version and
                        d.version.? != lsp_snapshot_version)
                    {
                        const spans = try diagnosticSpans(allocator, c.doc, &c.index, d.items);
                        allocator.free(diag_spans);
                        diag_spans = spans;
                        diag_gen = lsp_synced_gen;
                        lsp_snapshot_version = d.version.?;
                    }
                }
            } // server_alive
        }

        scroll_spring.retarget(scroll_y_target);
        cursor_x_spring.retarget(cursor_x_target);
        cursor_y_spring.retarget(cursor_y_target);
        scroll_spring.step(animation_dt);
        cursor_x_spring.step(animation_dt);
        cursor_y_spring.step(animation_dt);
        animator.step(animation_dt);
        ghost.step(animation_dt);
        if (ghost.visible()) {
            const alpha = ghost.opacity.value;
            if (ghost_visible_frames == 0) ghost_alpha_first = alpha;
            ghost_visible_frames += 1;
            ghost_alpha_last = alpha;
            ghost_alpha_peak = @max(ghost_alpha_peak, alpha);
            ghost_lines = @max(ghost_lines, std.mem.countScalar(u8, ghost.text.items, '\n') + 1);
        }

        const visible = visibleLineRange(
            scroll_spring.value,
            doc_lines.len,
            content_h_px,
            line_h_px,
        );
        batcher.pushScissor(.{
            .x = 0,
            .y = contentTopPx(layout_font_px),
            .w = @floatFromInt(px_size[0]),
            .h = content_h_px,
        });

        // Animated spans are read into stack arrays, so animation adds no
        // allocation at all to the frame path (perf rule #2). With no live
        // span every line passes an empty slice, which `layoutRun` shapes
        // exactly like the static `layoutLine` path.
        //
        // Syntax tokens come from the highlight worker; they are valid for
        // the committed document, so while a staged preview renders (its
        // bytes are NOT what the worker parsed) the text stays unpainted.
        const hl_tokens: []const highlight_mod.TokenSpan =
            if (staged_window == null and ghost_window == null) (highlight.tokens() orelse &.{}) else &.{};
        // Byte offset of the first visible line (display lines are
        // consecutive; each line's text excludes its '\n').
        var doc_line_start: usize = 0;
        for (doc_lines[0..visible.first]) |l| doc_line_start += l.len + 1;
        var drew_diag = false;
        var line_spans: [anim_mod.max_spans]anim_mod.Span = undefined;
        var shaped_spans: [anim_mod.max_spans]shape.Span = undefined;
        for (doc_lines[visible.first..][0..visible.count], visible.first..) |line, line_index| {
            const line_start = doc_line_start;
            doc_line_start += line.len + 1;
            const baseline = lineTopY(
                line_index,
                scroll_spring.value,
                layout_font_px,
            ) + baselineOffset(layout_font_px);
            const cps = try shape.decode(arena, line);
            // Per-codepoint syntax kinds for this line (frame-arena owned).
            const kinds = try highlight_mod.lineKinds(arena, hl_tokens, line, line_start);
            // Animated spans come from the live controller while its edit
            // renders (keyed springs, one per revealed codepoint plus one per
            // doomed run); otherwise from the scripted-demo animator.
            const span_count = if (edit_controller.active())
                edit_controller.lineSpans(line_index, &line_spans)
            else
                animator.lineSpans(line_index, &line_spans);
            for (line_spans[0..span_count], 0..) |s, i| {
                // A span's scale doubles as its opacity multiplier, so a
                // glyph fades in exactly as fast as it widens.
                shaped_spans[i] = .{
                    .first = s.first,
                    .count = s.count,
                    .scale = s.scale.value,
                    .alpha = s.scale.value,
                };
            }
            const placed = try shape.layoutRun(
                arena,
                &font,
                cps,
                shaped_spans[0..span_count],
                content_left_px,
                baseline,
            );
            // Selection highlight, drawn before this line's glyphs so the
            // text keeps its own colours on top of it. The selection is a
            // byte range over the whole document; this is its intersection
            // with the line, in pen coordinates.
            // The modal engine's range when one is live, otherwise the raw
            // anchor↔cursor span the editor holds.
            const active_selection: ?modal_mod.Effect.Range = visual_span orelse
                (if (display.selection) |raw|
                    modal_mod.Effect.Range{ .start = raw.start, .end = raw.end }
                else
                    null);
            if (active_selection) |selection| {
                const line_end_byte = line_start + line.len;
                const from = @max(selection.start, line_start);
                // A selection reaching past the last byte covers the newline;
                // showing that as a sliver past the text is how the user sees
                // that the line break is included.
                const to = @min(selection.end, line_end_byte + 1);
                if (to > from) {
                    const first_cp = codepointIndexOf(line, from - line_start);
                    const last_cp = codepointIndexOf(line, to - line_start);
                    const x0 = content_left_px + (shape.runWidth(&font, cps[0..first_cp], &.{}) catch 0);
                    var x1 = content_left_px + (shape.runWidth(&font, cps[0..last_cp], &.{}) catch 0);
                    if (selection.end > line_end_byte) {
                        if (font.glyph(' ')) |space| {
                            x1 += space.advance;
                        } else |_| {}
                    }
                    if (x1 > x0) batcher.quad(
                        .{
                            .x = x0,
                            .y = lineTopY(line_index, scroll_spring.value, layout_font_px),
                            .w = x1 - x0,
                            .h = line_h_px,
                        },
                        selection_color,
                    );
                }
            }

            // Revealed-but-uncommitted glyphs are the staged window of this
            // line, mapped from shadow bytes to codepoint indices.
            const staged_cps: CpRange = if (staged_window) |window|
                stagedCodepointRange(line, doc_starts[line_index], window)
            else
                .{ .first = 0, .count = 0 };
            const ghost_cps: CpRange = if (ghost_window) |window|
                stagedCodepointRange(line, doc_starts[line_index], window)
            else
                .{ .first = 0, .count = 0 };
            var line_byte: usize = 0;
            for (placed, 0..) |p, i| {
                const absolute_byte = line_start + line_byte;
                const byte_len = if (line_byte < line.len)
                    (std.unicode.utf8ByteSequenceLength(line[line_byte]) catch 1)
                else
                    1;
                line_byte += byte_len;
                if (p.glyph.curve_count == 0 or p.glyph.width <= 0 or p.glyph.height <= 0) continue;
                const review_decision = edit_controller.decisionAt(absolute_byte);
                const is_staged = !edit_controller.reviewing() and
                    i >= staged_cps.first and i - staged_cps.first < staged_cps.count;
                const is_ghost = i >= ghost_cps.first and
                    i - ghost_cps.first < ghost_cps.count;
                const effective_alpha = p.alpha * (if (is_ghost) ghost.opacity.value else 1.0);
                if (!glyphVisible(p.scale_x, p.glyph.width, effective_alpha)) continue;
                const base_color: [4]u8 = if (review_decision) |decision|
                    switch (decision) {
                        .unresolved => staged_color,
                        .accepted => .{ 0x89, 0xCA, 0x78, 255 },
                        .rejected => text_color,
                    }
                else if (is_staged)
                    staged_color
                else if (is_ghost)
                    ghost_color
                else if (i < kinds.len)
                    tokenColor(kinds[i])
                else
                    text_color;
                batcher.glyph(
                    .{
                        .x = p.x,
                        .y = p.y,
                        .w = p.glyph.width * p.scale_x,
                        .h = p.glyph.height,
                    },
                    p.glyph.curve_first,
                    p.glyph.curve_count,
                    scaledColor(base_color, effective_alpha),
                );
            }
            // Diagnostic underlines: severity-colored 2px strips under the
            // covered text of this line, drawn only while the snapshot's
            // generation still matches the document (risk #6, view side).
            if (staged_window == null and ghost_window == null and diag_gen == display.generation) {
                for (diag_spans) |span| {
                    if (span.end <= line_start or span.start >= line_start + line.len) continue;
                    const local_start = if (span.start > line_start) span.start - line_start else 0;
                    const local_end = @min(span.end -| line_start, line.len);
                    const cp0 = cpIndexAtByte(line, local_start);
                    const cp1 = cpIndexAtByte(line, local_end);
                    if (cp0 >= placed.len) continue;
                    const last = @min(@max(cp1, cp0 + 1), placed.len);
                    const x0 = placed[cp0].x;
                    const end_glyph = placed[last - 1];
                    const x1 = end_glyph.x + end_glyph.glyph.advance * end_glyph.scale_x;
                    batcher.quad(
                        .{
                            .x = x0,
                            .y = lineTopY(line_index, scroll_spring.value, layout_font_px) + line_h_px - 3,
                            .w = @max(cursor_width_px, x1 - x0),
                            .h = 2,
                        },
                        severityColor(span.severity),
                    );
                    drew_diag = true;
                }
            }
        }
        if (drew_diag) lsp_diag_frames += 1;

        // Post-stream review controls are content-surface quads/text, aligned
        // to each hunk's first composite line. No widget tree or long-lived
        // frame state: labels/layout live in the retained frame arena.
        var drew_hunk_control = false;
        if (edit_controller.reviewing()) {
            var control_line: ?usize = null;
            var control_right = @as(f32, @floatFromInt(px_size[0])) - 8;
            var hunk_index: usize = 0;
            while (hunk_index < edit_controller.hunkCount()) : (hunk_index += 1) {
                const hunk = edit_controller.hunkAt(hunk_index).?;
                if (hunk.line < visible.first or hunk.line >= visible.first + visible.count) continue;
                const selected = hunk_index == edit_controller.selected_hunk;
                const state_text: []const u8 = switch (hunk.decision) {
                    .unresolved => "?",
                    .accepted => "A",
                    .rejected => "R",
                };
                var label_buf: [48]u8 = undefined;
                const label = std.fmt.bufPrint(
                    &label_buf,
                    "{s} H{d}/{d} [{s}] A/R",
                    .{
                        if (selected) ">" else " ",
                        hunk_index + 1,
                        edit_controller.hunkCount(),
                        state_text,
                    },
                ) catch continue;
                const label_cps = try shape.decode(arena, label);
                const label_width = try shape.runWidth(&font, label_cps, &.{});
                if (control_line == null or control_line.? != hunk.line) {
                    control_line = hunk.line;
                    control_right = @as(f32, @floatFromInt(px_size[0])) - 8;
                }
                const x = @max(content_left_px, control_right - label_width);
                control_right = x - 10;
                const y = lineTopY(hunk.line, scroll_spring.value, layout_font_px);
                const background: [4]u8 = switch (hunk.decision) {
                    .unresolved => hunk_unresolved_color,
                    .accepted => hunk_accepted_color,
                    .rejected => hunk_rejected_color,
                };
                if (selected) {
                    batcher.quad(
                        .{ .x = x - 5, .y = y + 1, .w = label_width + 10, .h = line_h_px - 2 },
                        hunk_selected_color,
                    );
                }
                batcher.quad(
                    .{
                        .x = x - 3,
                        .y = y + 3,
                        .w = label_width + 6,
                        .h = @max(1, line_h_px - 6),
                    },
                    background,
                );
                const controls = try shape.layoutLine(
                    arena,
                    &font,
                    label_cps,
                    x,
                    y + baselineOffset(layout_font_px),
                );
                for (controls) |p| {
                    if (p.glyph.curve_count == 0 or p.glyph.width <= 0 or p.glyph.height <= 0) continue;
                    batcher.glyph(
                        .{
                            .x = p.x,
                            .y = p.y,
                            .w = p.glyph.width,
                            .h = p.glyph.height,
                        },
                        p.glyph.curve_first,
                        p.glyph.curve_count,
                        text_color,
                    );
                }
                drew_hunk_control = true;
            }
        }

        // -- 7. caret --------------------------------------------------------
        const caret = renderedCaret(
            cursor_x_spring.value,
            cursor_y_spring.value,
            scroll_spring.value,
            layout_font_px,
        );
        const elapsed_ms = (nowNs(io) -| blink_reset_ns) / std.time.ns_per_ms;
        if (blinkVisible(elapsed_ms)) {
            batcher.quad(
                .{ .x = caret.x, .y = caret.y, .w = cursor_width_px, .h = line_h_px },
                cursor_color,
            );
        }

        // -- 8. IME composition --------------------------------------------
        if (platform.composition.text.len > 0) {
            const comp_cps = try shape.decode(arena, platform.composition.text);
            const comp_placed = try shape.layoutLine(
                arena,
                &font,
                comp_cps,
                caret.x,
                caret.y + baselineOffset(layout_font_px),
            );
            for (comp_placed) |p| {
                if (p.glyph.curve_count == 0 or p.glyph.width <= 0 or p.glyph.height <= 0) continue;
                batcher.glyph(
                    .{
                        .x = p.x,
                        .y = p.y,
                        .w = p.glyph.width,
                        .h = p.glyph.height,
                    },
                    p.glyph.curve_first,
                    p.glyph.curve_count,
                    ime_color,
                );
            }
        }
        const scale = windowScale(&platform);
        platform.setCaretArea(
            @intFromFloat(caret.x * scale),
            @intFromFloat(caret.y * scale),
            @intFromFloat(line_h_px * scale),
        );
        batcher.popScissor();

        // -- 9. latency overlay ---------------------------------------------
        const last_stats = renderer.stats();
        const frame_p = ringPercentiles(&frame_ring, &scratch);
        const input_p = ringPercentiles(&input_ring, &scratch);
        var title_buf: [64]u8 = undefined;
        var frame_buf: [96]u8 = undefined;
        var input_buf: [128]u8 = undefined;
        const overlay_generation = h.editor().history.generation();
        const overlay_dirty = journal != null and unsaved;
        const title_suffix: []const u8 = if (overlay_dirty and close_confirm_gen != null and close_confirm_gen.? == overlay_generation)
            " [modified - close again discards]"
        else if (overlay_dirty)
            " [modified]"
        else
            "";
        const overlay_lines = [3][]const u8{
            try arena.dupe(u8, formatTitleLine(&title_buf, version, title_suffix)),
            try arena.dupe(u8, formatFrameLine(&frame_buf, frame_p.p50_ns, frame_p.p99_ns, frame_p.max_ns)),
            try arena.dupe(u8, formatInputLine(
                &input_buf,
                input_p.p99_ns,
                @intCast(input_ring.len),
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
                top_pad_px + @as(f32, @floatFromInt(i)) * lineHeight(layout_font_px) +
                    baselineOffset(layout_font_px),
            );
            for (placed) |p| {
                if (p.glyph.curve_count == 0 or p.glyph.width <= 0 or p.glyph.height <= 0) continue;
                batcher.glyph(
                    .{
                        .x = p.x,
                        .y = p.y,
                        .w = p.glyph.width,
                        .h = p.glyph.height,
                    },
                    p.glyph.curve_first,
                    p.glyph.curve_count,
                    text_color,
                );
            }
        }

        // -- 9b. status bar --------------------------------------------------
        // Drawn last of the 2D content so it always wins the bottom strip,
        // and outside the content scissor so a scrolled document cannot clip
        // it. The modified marker is the one thing here that is not
        // decoration: explicit-save persistence means it is the only warning
        // that unsaved work exists.
        {
            const bar_top = statusBarTopPx(px_size[1], layout_font_px);
            const bar_height = statusBarHeightPx(layout_font_px);
            batcher.quad(
                .{
                    .x = 0,
                    .y = bar_top,
                    .w = @floatFromInt(px_size[0]),
                    .h = bar_height,
                },
                status_bar_color,
            );
            const status: StatusInfo = .{
                .path = open_path,
                .modified = journal != null and unsaved,
                .line = display.cursor_line + 1,
                .column = display.cursor_col + 1,
                .lines = display.lines.len,
                .font_px = layout_font_px,
                .mode = modal.modeName(),
            };
            var left_buf: [512]u8 = undefined;
            var right_buf: [128]u8 = undefined;
            const left = formatStatusLeft(&left_buf, status);
            const right = formatStatusRight(&right_buf, status);
            const baseline = bar_top + 2 + baselineOffset(layout_font_px);
            // Precedence on the left: a `:` line being typed, then a
            // transient message, then the file name. Each is more urgent than
            // the one after it.
            var command_buf: [256]u8 = undefined;
            const command_line: []const u8 = if (modal.mode == .command_line)
                std.fmt.bufPrint(&command_buf, ":{s}", .{modal.commandText()}) catch ":"
            else
                "";
            const left_text = if (command_line.len != 0)
                command_line
            else if (status_message.len != 0)
                status_message
            else
                left;
            _ = try drawText(
                arena,
                &batcher,
                &font,
                left_text,
                content_left_px,
                baseline,
                if (command_line.len != 0)
                    cursor_color
                else if (status_message.len != 0 or status.modified)
                    status_modified_color
                else
                    status_text_color,
            );
            const right_cps = try shape.decode(arena, right);
            const right_width = try shape.runWidth(&font, right_cps, &.{});
            const right_x = @max(
                content_left_px,
                @as(f32, @floatFromInt(px_size[0])) - content_left_px - right_width,
            );
            _ = try drawText(arena, &batcher, &font, right, right_x, baseline, status_text_color);
        }

        // -- 9c. overlay picker (Ctrl+P files, M-x commands) -----------------
        if (picker.open) {
            const viewport_w: f32 = @floatFromInt(px_size[0]);
            const viewport_h: f32 = @floatFromInt(px_size[1]);
            const panel_w = @min(viewport_w - 2 * content_left_px, @max(520.0, viewport_w * 0.62));
            const panel_x = @round((viewport_w - panel_w) * 0.5);
            const panel_y = @round(viewport_h * 0.10);
            const pad: f32 = 10;
            const view = picker.window();
            const rows: f32 = @floatFromInt(view.count);
            const panel_h = 2 * pad + line_h_px * (1 + rows);

            batcher.quad(
                .{ .x = panel_x - 1, .y = panel_y - 1, .w = panel_w + 2, .h = panel_h + 2 },
                picker_border_color,
            );
            batcher.quad(
                .{ .x = panel_x, .y = panel_y, .w = panel_w, .h = panel_h },
                picker_panel_color,
            );

            const text_x = panel_x + pad;
            const query_baseline = panel_y + pad + baselineOffset(layout_font_px);
            const prompt: []const u8 = if (picker.kind == .commands) "M-x " else "> ";
            const prompt_w = try drawText(
                arena,
                &batcher,
                &font,
                prompt,
                text_x,
                query_baseline,
                picker_prompt_color,
            );
            const query_w = try drawText(
                arena,
                &batcher,
                &font,
                picker.query.items,
                text_x + prompt_w,
                query_baseline,
                text_color,
            );
            // A caret in the query, so an empty picker still looks alive.
            batcher.quad(
                .{
                    .x = text_x + prompt_w + query_w + 1,
                    .y = panel_y + pad + 3,
                    .w = cursor_width_px,
                    .h = line_h_px - 6,
                },
                cursor_color,
            );
            var count_buf: [48]u8 = undefined;
            const counts = std.fmt.bufPrint(&count_buf, "{d}/{d}", .{
                picker.matchCount(),
                picker.entries.items.len,
            }) catch "";
            const count_cps = try shape.decode(arena, counts);
            const count_w = try shape.runWidth(&font, count_cps, &.{});
            _ = try drawText(
                arena,
                &batcher,
                &font,
                counts,
                panel_x + panel_w - pad - count_w,
                query_baseline,
                picker_detail_color,
            );

            for (0..view.count) |row| {
                const ranked = picker.ranked.items[view.first + row];
                const entry = picker.entries.items[ranked.index];
                const row_y = panel_y + pad + line_h_px * (1 + @as(f32, @floatFromInt(row)));
                const selected = view.first + row == picker.selected;
                if (selected) {
                    batcher.quad(
                        .{ .x = panel_x + 2, .y = row_y, .w = panel_w - 4, .h = line_h_px },
                        picker_selected_color,
                    );
                }
                const row_baseline = row_y + baselineOffset(layout_font_px);
                _ = try drawText(
                    arena,
                    &batcher,
                    &font,
                    entry.text,
                    text_x,
                    row_baseline,
                    if (selected) cursor_color else text_color,
                );
                if (entry.detail.len != 0) {
                    const detail_cps = try shape.decode(arena, entry.detail);
                    const detail_w = try shape.runWidth(&font, detail_cps, &.{});
                    _ = try drawText(
                        arena,
                        &batcher,
                        &font,
                        entry.detail,
                        panel_x + panel_w - pad - detail_w,
                        row_baseline,
                        picker_detail_color,
                    );
                }
            }
        }

        // -- 10. analytic compute + submit ----------------------------------

        const batch = try batcher.finish();
        // Honest review-arena evidence: compare the post-finish capacity
        // against the watermark captured before this frame's reset, so
        // growth caused by the FIRST review/control frame counts too (the
        // previous baseline, seeded only after a control frame, missed it).
        if (edit_controller.reviewing() or drew_hunk_control) {
            if (frame_arena.queryCapacity() > frame_arena_capacity_before) {
                hunk_arena_growths += 1;
            }
        }
        const clear_color = [4]f32{ 0.07, 0.07, 0.09, 1.0 };
        if (renderer.draw(batch, clear_color)) |_| {} else |err| {
            meter.onDrop();
            switch (err) {
                // Device loss was recovered internally; device buffers died
                // with the old device. Drop this frame and restore the
                // immutable outline table before continuing.
                error.DeviceLost => {
                    try recoverOutlines(&renderer, &font);
                    continue;
                },
                else => return err,
            }
        }
        if (drew_hunk_control) hunk_control_draw_frames += 1;

        // Framebuffer capture: the pixels the GPU produced, not a compositor
        // screenshot, so it works for a window nobody is looking at.
        if (options.capture_path) |path| {
            const target = options.capture_frame orelse
                (if (options.max_frames) |max| max - 1 else 0);
            if (frames == target) {
                const pixels = try renderer.captureFrame(allocator);
                defer allocator.free(pixels);
                const extent = renderer.captureExtent();
                const png = try capture_mod.encodePng(allocator, pixels, extent[0], extent[1]);
                defer allocator.free(png);
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
                captured_frame = @intCast(frames);
            }
        }

        // -- 11. measure ----------------------------------------------------
        const submit_end_ns = renderer.stats().submit_end_ns;
        const frame_end = nowNs(io);
        frames += 1;
        frame_ring.record(frame_end - frame_start);
        if (meter.onSubmit(submit_end_ns)) |delta| input_ring.record(delta);
    }

    // Clean shutdown persistence (documented batch-driver semantics): only a
    // SCRIPTED run (`--frames N`) with no explicit save flushes the newest
    // generation — checkpoint the source and remove the durable WAL — exactly
    // like the pre-explicit-save close. An interactive session never writes
    // here: it either exited clean or already discarded. Unsaved tail work is
    // dropped, never auto-persisted.
    if (journal) |j| {
        if (options.max_frames != null and explicit_saves == 0) {
            try j.flush();
        } else if (unsaved) {
            j.destroy();
            journal = null;
            unsaved_close_discards += 1;
        }
    }

    const frame_p = ringPercentiles(&frame_ring, &scratch);
    const input_p = ringPercentiles(&input_ring, &scratch);
    const analytic = renderer.analyticStats();
    const bindless = renderer.bindlessStats();
    const output = renderer.outputStats();
    const stats: RunStats = .{
        .frames = frames,
        .frame_p50_ns = frame_p.p50_ns,
        .frame_p99_ns = frame_p.p99_ns,
        .frame_max_ns = frame_p.max_ns,
        .input_process_to_submit_p99_ns = input_p.p99_ns,
        .input_sample_count = @intCast(input_ring.len),
        .vsync_hz = vsync_hz,
        .device_lost_recoveries = renderer.device_lost_recoveries,
        .captured_frame = captured_frame,
        .stream_revealed_bytes = stream_revealed,
        .stream_committed = stream_committed,
        .lsp_diag_spans = diag_spans.len,
        .lsp_diag_frames = lsp_diag_frames,
        .lsp_active = lsp_client != null,
        .ghost_visible_frames = ghost_visible_frames,
        .ghost_lines = ghost_lines,
        .ghost_alpha_first = ghost_alpha_first,
        .ghost_alpha_peak = ghost_alpha_peak,
        .ghost_alpha_last = ghost_alpha_last,
        .ghost_accepted = ghost_accepted,
        .ghost_stale_drops = ghost.stale_drops,
        .ghost_cancellations = ghost.cancellations,
        .ghost_request_drops = ghost.request_drops +
            (if (ai_client) |client| client.stale_events_dropped else 0),
        .ai_active = ai_client != null,
        .edit_visible_frames = edit_visible_frames,
        .edit_committed = edit_committed,
        .edit_revisions = edit_controller.revisions,
        .edit_stale_drops = edit_controller.stale_drops,
        .hunk_total = edit_controller.hunk_total,
        .hunk_accepted = edit_controller.hunk_accepted,
        .hunk_rejected = edit_controller.hunk_rejected,
        .hunk_control_draw_frames = hunk_control_draw_frames,
        .hunk_arena_growths = hunk_arena_growths,
        .explicit_saves = explicit_saves,
        .unsaved_close_discards = unsaved_close_discards,
        .analytic_curves = font.curves.len,
        .analytic_zoom = options.zoom,
        .analytic_gpu_compute_ns = analytic.compute_ns,
        .analytic_gpu_graphics_ns = analytic.graphics_ns,
        .analytic_gpu_overlap_ns = analytic.overlap_ns,
        .analytic_gpu_overlap_frames = analytic.overlap_frames,
        .analytic_gpu_samples = analytic.samples,
        .analytic_independent_queue = analytic.independent_queue,
        .bindless_descriptor_sets = bindless.descriptor_sets,
        .bindless_push_bytes = bindless.push_constant_bytes,
        .bindless_resources_resolved = bindless.resources_resolved,
        .bindless_resources_total = bindless.resources_total,
        .output_hdr = output.hdr,
        .output_format = output.format,
        .output_color_space = output.color_space,
        .output_encoding = output.encoding,
        .output_luminance_scale = output.luminance_scale,
        .output_sdr_white_nits = output.sdr_white_nits,
        .output_metadata_set = output.metadata_set,
        .output_colorspace_ext = output.colorspace_ext,
        .output_metadata_ext = output.metadata_ext,
    };
    var stats_buf: [1536]u8 = undefined;
    std.debug.print("{s}\n", .{formatRunStatsLine(&stats_buf, stats)});
    return stats;
}

// ---------------------------------------------------------------------------
// Tests (no window / no GPU — everything below is pure)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "fractional outline zoom keeps a pixel-crisp layout cadence" {
    try testing.expectEqual(@as(u32, 20), zoomedLayoutFontPx(20, 1.0));
    try testing.expectEqual(@as(u32, 27), zoomedLayoutFontPx(20, 1.333));
    try testing.expectEqual(@as(u32, 55), zoomedLayoutFontPx(20, 2.75));
    try testing.expectEqual(@as(u32, 2), zoomedLayoutFontPx(20, 0.1));
    try testing.expectEqual(@as(u32, 0), zoomedLayoutFontPx(0, 1.0));
    try testing.expectEqual(@as(u32, 0), zoomedLayoutFontPx(20, std.math.nan(f32)));
}

test "font size steps geometrically, always moves, and stays legible" {
    // A step must change the size: at 8px, 8 * 1.125 rounds back to 9, but at
    // small sizes a rounding that lands back on the same integer would make
    // the keypress do nothing at all.
    try testing.expect(steppedFontPx(20, 1) > 20);
    try testing.expect(steppedFontPx(20, -1) < 20);
    try testing.expectEqual(@as(f32, 20), steppedFontPx(20, 0));
    var px: f32 = 10;
    for (0..6) |_| {
        const next = steppedFontPx(px, 1);
        try testing.expect(next > px);
        px = next;
    }
    // Geometric: the same keypress moves more at a larger size.
    try testing.expect(steppedFontPx(60, 1) - 60 > steppedFontPx(12, 1) - 12);
    // Clamped at both ends, and a step at the clamp is a no-op rather than a
    // slow drift out of the legible range.
    try testing.expectEqual(min_font_px, steppedFontPx(min_font_px, -1));
    try testing.expectEqual(max_font_px, steppedFontPx(max_font_px, 1));
    try testing.expectEqual(max_font_px, steppedFontPx(1000, 1));
    // Non-finite input cannot poison the layout.
    try testing.expect(std.math.isNan(steppedFontPx(std.math.nan(f32), 1)));
}

test "content geometry reserves the overlay and floors row capacity" {
    try testing.expectEqual(@as(f32, 30.0), lineHeight(20));
    try testing.expectEqual(@as(f32, 23.0), baselineOffset(20));
    // The line box has to contain the face: ascender above the baseline and
    // descender below it, for the default monospace face (1.02 / 0.30 em).
    try testing.expect(baselineOffset(20) >= 20 * 1.02);
    try testing.expect(lineHeight(20) - baselineOffset(20) >= 20 * 0.30);
    // 2 * top_pad + overlay_row_count * lineHeight(20) = 16 + 3 * 30.
    try testing.expectEqual(@as(f32, 106.0), contentTopPx(20));
    // 800 - contentTopPx(106) - statusBarHeightPx(34).
    try testing.expectEqual(@as(f32, 34.0), statusBarHeightPx(20));
    try testing.expectEqual(@as(f32, 660.0), contentHeightPx(800, 20));
    try testing.expectEqual(@as(f32, 766.0), statusBarTopPx(800, 20));
    try testing.expectEqual(@as(f32, 0.0), contentHeightPx(99, 20));
    try testing.expectEqual(@as(usize, 22), linesOnScreen(800, 20));
    try testing.expectEqual(@as(usize, 1), linesOnScreen(127, 20));
    try testing.expectEqual(@as(usize, 1), linesOnScreen(0, 20));
}

test "visibleLineRange intersects animated scroll with the content viewport" {
    const lh: f32 = 28;
    // Integral alignment includes exactly the two intersecting rows.
    try testing.expectEqual(
        LineRange{ .first = 10, .count = 2 },
        visibleLineRange(280, 100, 56, lh),
    );
    // Fractional scroll exposes a partial row at both edges.
    try testing.expectEqual(
        LineRange{ .first = 10, .count = 3 },
        visibleLineRange(280.5, 100, 56, lh),
    );
    // Negative spring positions are clipped against document y=0.
    try testing.expectEqual(
        LineRange{ .first = 0, .count = 2 },
        visibleLineRange(-14, 100, 56, lh),
    );
    // A line beginning exactly at the viewport end does not intersect it.
    try testing.expectEqual(
        LineRange{ .first = 0, .count = 2 },
        visibleLineRange(14, 100, 42, lh),
    );
    // At and beyond the document end, there is no visible document slice.
    try testing.expectEqual(
        LineRange{ .first = 100, .count = 0 },
        visibleLineRange(2800, 100, 56, lh),
    );
    try testing.expectEqual(
        LineRange{ .first = 100, .count = 0 },
        visibleLineRange(3000, 100, 56, lh),
    );
}

test "lineTopY transforms document lines through fractional scroll" {
    try testing.expectEqual(@as(f32, 106), lineTopY(0, 0, 20));
    // Two lines down (2 * 30) minus 14px of animated scroll.
    try testing.expectEqual(@as(f32, 152), lineTopY(2, 14, 20));
}

test "animationDeltaSeconds rejects reversed time and caps stalls" {
    try testing.expectEqual(@as(f32, 0), animationDeltaSeconds(200, 100));
    try testing.expectEqual(@as(f32, 0), animationDeltaSeconds(200, 200));
    try testing.expectApproxEqAbs(
        @as(f32, 0.01),
        animationDeltaSeconds(1_000_000_000, 1_010_000_000),
        0.000001,
    );
    try testing.expectEqual(
        spring_mod.Spring.max_dt_seconds,
        animationDeltaSeconds(1_000_000_000, 10_000_000_000),
    );
}

test "renderedCaret adds content origin and subtracts animated scroll" {
    try testing.expectEqual(
        CaretPoint{ .x = 20.5, .y = 175.5 },
        renderedCaret(12.5, 84, 14.5, 20),
    );
}

test "clampScroll chooses a bounded target row with margin" {
    const los: usize = 28;
    // Cursor above the view: choose a target with the requested top margin.
    try testing.expectEqual(@as(usize, 0), clampScroll(10, 2, los, 100, scroll_margin_lines));
    // Cursor below the view (line 40, view ends at 10+28-1=37): choose the
    // target with the cursor margin lines above the bottom edge.
    try testing.expectEqual(@as(usize, 40 + 1 + scroll_margin_lines - los), clampScroll(10, 40, los, 100, scroll_margin_lines));
    // Cursor comfortably inside: scroll unchanged.
    try testing.expectEqual(@as(usize, 10), clampScroll(10, 20, los, 100, scroll_margin_lines));
    // Scroll clamped to the bottom of the document.
    try testing.expectEqual(@as(usize, 100 - los), clampScroll(10, 99, los, 100, scroll_margin_lines));
    // Degenerate viewport.
    try testing.expectEqual(@as(usize, 0), clampScroll(10, 40, 0, 100, scroll_margin_lines));
    // One-line viewport: margin collapses to 1 row, so the cursor ends up at
    // the first row of the target view.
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

test "InputProcessSubmitMeter records one sample per successful input frame and drops failures" {
    var meter: InputProcessSubmitMeter = .{};
    // No accepted input means no measurement.
    try testing.expectEqual(@as(?u64, null), meter.onSubmit(1_000));
    // Multiple accepted events in one frame still produce one sample.
    meter.onInputProcessed(2, 500);
    try testing.expectEqual(@as(?u64, 700), meter.onSubmit(1_200));
    try testing.expectEqual(@as(?u64, null), meter.onSubmit(2_000));
    // A dropped frame cannot leak its start into a later successful submit.
    meter.onInputProcessed(1, 3_000);
    meter.onDrop();
    try testing.expectEqual(@as(?u64, null), meter.onSubmit(4_000));
    // The meter remains usable after a drop.
    meter.onInputProcessed(1, 4_500);
    try testing.expectEqual(@as(?u64, 500), meter.onSubmit(5_000));
    // Zero appended events do not arm the meter.
    meter.onInputProcessed(0, 6_000);
    try testing.expectEqual(@as(?u64, null), meter.onSubmit(7_000));
}

test "overlay lines render exact expected substrings" {
    var title_buf: [64]u8 = undefined;
    const title = formatTitleLine(&title_buf, version, "");
    try testing.expect(std.mem.startsWith(u8, title, "nitro "));
    try testing.expect(std.mem.endsWith(u8, title, version));
    // The dirty suffixes are appended verbatim and fit the overlay buffer.
    const modified = formatTitleLine(&title_buf, version, " [modified]");
    try testing.expect(std.mem.endsWith(u8, modified, " [modified]"));
    const confirm = formatTitleLine(&title_buf, version, " [modified - close again discards]");
    try testing.expectEqualStrings("nitro 0.0.0 [modified - close again discards]", confirm);

    var frame_buf: [96]u8 = undefined;
    const frame_line = formatFrameLine(&frame_buf, 1_500_000, 9_990_000, 20_000_000);
    try testing.expectEqualStrings("frame p50 1.50ms p99 9.99ms max 20.00ms", frame_line);

    var input_buf: [128]u8 = undefined;
    const input_line = formatInputLine(&input_buf, 1_000_000, 7, photonEstimateMs(200.0, 0), 200.0);
    try testing.expectEqualStrings(
        "input-process->submit p99 1.00ms (measured, n=7) | photon ~5.00ms (est @ 200Hz)",
        input_line,
    );
    const empty_input_line = formatInputLine(&input_buf, 99_000_000, 0, photonEstimateMs(200.0, 0), 200.0);
    try testing.expectEqualStrings(
        "input-process->submit p99 n/a (n=0) | photon ~5.00ms (est @ 200Hz)",
        empty_input_line,
    );
}

test "close protocol exits clean, warns once per generation, discards on repeat" {
    try testing.expectEqual(.exit, closeDecision(false, null, 7));
    try testing.expectEqual(.warn, closeDecision(true, null, 7));
    try testing.expectEqual(.discard, closeDecision(true, 7, 7));
    // Any edit bumps the generation and re-arms the warning.
    try testing.expectEqual(.warn, closeDecision(true, 7, 8));
    try testing.expectEqual(.exit, closeDecision(false, 7, 8));
}

test "the stats line grows the explicit-save segment only for save evidence" {
    var stats: RunStats = .{
        .frames = 360,
        .frame_p50_ns = 500_000,
        .frame_p99_ns = 1_190_000,
        .frame_max_ns = 2_000_000,
        .input_process_to_submit_p99_ns = 650_000,
        .input_sample_count = 120,
        .vsync_hz = 200.0,
    };
    var buf: [256]u8 = undefined;
    const without = formatRunStatsLine(&buf, stats);
    try testing.expect(std.mem.indexOf(u8, without, "explicit_saves") == null);

    stats.explicit_saves = 1;
    stats.unsaved_close_discards = 1;
    try testing.expectEqualStrings(
        "nitro: frames=360 frame p50=0.50ms p99=1.19ms max=2.00ms input-process->submit p99=0.65ms input_samples=120 vsync=200Hz device_lost_recoveries=0 explicit_saves=1 unsaved_close_discards=1",
        formatRunStatsLine(&buf, stats),
    );
}

test "the stats line exposes analytic GPU samples and observed queue overlap" {
    const stats: RunStats = .{
        .frames = 360,
        .frame_p50_ns = 500_000,
        .frame_p99_ns = 1_190_000,
        .frame_max_ns = 2_000_000,
        .input_process_to_submit_p99_ns = 650_000,
        .input_sample_count = 120,
        .vsync_hz = 200.0,
        .analytic_curves = 123_456,
        .analytic_zoom = 2.75,
        .analytic_gpu_compute_ns = 900_000,
        .analytic_gpu_graphics_ns = 2_100_000,
        .analytic_gpu_overlap_ns = 450_000,
        .analytic_gpu_overlap_frames = 2,
        .analytic_gpu_samples = 3,
        .analytic_independent_queue = true,
    };
    var buf: [512]u8 = undefined;
    const line = formatRunStatsLine(&buf, stats);
    try testing.expect(std.mem.indexOf(
        u8,
        line,
        "analytic_curves=123456 zoom=2.750 gpu_compute_avg=0.300ms gpu_graphics_avg=0.700ms",
    ) != null);
    try testing.expect(std.mem.endsWith(
        u8,
        line,
        "gpu_overlap=0.450ms overlap_frames=2/3 independent_compute=true",
    ));
}

test "the stats line reports the bindless layout and resolved address table" {
    const stats: RunStats = .{
        .frames = 360,
        .frame_p50_ns = 500_000,
        .frame_p99_ns = 1_190_000,
        .frame_max_ns = 2_000_000,
        .input_process_to_submit_p99_ns = 650_000,
        .input_sample_count = 120,
        .vsync_hz = 200.0,
        .bindless_descriptor_sets = 0,
        .bindless_push_bytes = 56,
        .bindless_resources_resolved = 3,
        .bindless_resources_total = 3,
    };
    var buf: [512]u8 = undefined;
    const line = formatRunStatsLine(&buf, stats);
    try testing.expect(std.mem.endsWith(
        u8,
        line,
        "bindless=bda descriptor_sets=0 push_bytes=56 resources=3/3",
    ));
    // A run without a renderer (headless paths) prints no bindless segment
    // rather than a row of zeroes that would read as "no resources resolved".
    var headless = stats;
    headless.bindless_push_bytes = 0;
    var buf2: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, formatRunStatsLine(&buf2, headless), "bindless=") == null);
}

test "stderr stats expose the input ring sample count and render empty as n/a" {
    var stats: RunStats = .{
        .frames = 360,
        .frame_p50_ns = 500_000,
        .frame_p99_ns = 1_190_000,
        .frame_max_ns = 2_000_000,
        .input_process_to_submit_p99_ns = 650_000,
        .input_sample_count = 120,
        .vsync_hz = 200,
    };
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "nitro: frames=360 frame p50=0.50ms p99=1.19ms max=2.00ms input-process->submit p99=0.65ms input_samples=120 vsync=200Hz device_lost_recoveries=0",
        formatRunStatsLine(&buf, stats),
    );

    stats.input_process_to_submit_p99_ns = 99_000_000;
    stats.input_sample_count = 0;
    try testing.expectEqualStrings(
        "nitro: frames=360 frame p50=0.50ms p99=1.19ms max=2.00ms input-process->submit p99=n/a input_samples=0 vsync=200Hz device_lost_recoveries=0",
        formatRunStatsLine(&buf, stats),
    );
}

// A recovered device loss must be visible in the smoke line — that counter
// is the only proof a run survived one (risk #5).
test "the stats line reports recovered device losses in both head variants" {
    var stats: RunStats = .{
        .frames = 360,
        .frame_p50_ns = 500_000,
        .frame_p99_ns = 1_190_000,
        .frame_max_ns = 2_000_000,
        .input_process_to_submit_p99_ns = 650_000,
        .input_sample_count = 120,
        .vsync_hz = 200,
        .device_lost_recoveries = 3,
    };
    var buf: [320]u8 = undefined;
    try testing.expect(std.mem.endsWith(
        u8,
        formatRunStatsLine(&buf, stats),
        "vsync=200Hz device_lost_recoveries=3",
    ));

    stats.input_sample_count = 0;
    try testing.expect(std.mem.endsWith(
        u8,
        formatRunStatsLine(&buf, stats),
        "input_samples=0 vsync=200Hz device_lost_recoveries=3",
    ));

    // The counter belongs to the always-present head, so an optional tail
    // never displaces it.
    stats.stream_revealed_bytes = 41;
    stats.stream_committed = true;
    try testing.expect(std.mem.indexOf(
        u8,
        formatRunStatsLine(&buf, stats),
        "device_lost_recoveries=3 stream_revealed=41B",
    ) != null);
}

test "the stats line grows a stream segment only for a stream run" {
    var stats: RunStats = .{
        .frames = 360,
        .frame_p50_ns = 500_000,
        .frame_p99_ns = 1_190_000,
        .frame_max_ns = 2_000_000,
        .input_process_to_submit_p99_ns = 650_000,
        .input_sample_count = 120,
        .vsync_hz = 200,
    };
    var buf: [256]u8 = undefined;
    const without = formatRunStatsLine(&buf, stats);
    try testing.expect(std.mem.indexOf(u8, without, "stream_") == null);

    stats.stream_revealed_bytes = 41;
    stats.stream_committed = true;
    try testing.expectEqualStrings(
        "nitro: frames=360 frame p50=0.50ms p99=1.19ms max=2.00ms input-process->submit p99=0.65ms input_samples=120 vsync=200Hz device_lost_recoveries=0 stream_revealed=41B stream_committed=true",
        formatRunStatsLine(&buf, stats),
    );

    // An abandoned stream is reported as revealed-but-uncommitted, never as
    // absent: a stale drop must not look like a run that never streamed.
    stats.stream_committed = false;
    try testing.expect(std.mem.endsWith(
        u8,
        formatRunStatsLine(&buf, stats),
        "stream_revealed=41B stream_committed=false",
    ));

    // No room for the tail: the head survives instead of the line vanishing.
    var tight: [160]u8 = undefined;
    stats.stream_committed = true;
    const clipped = formatRunStatsLine(&tight, stats);
    try testing.expect(std.mem.startsWith(u8, clipped, "nitro: frames=360"));
    try testing.expect(std.mem.indexOf(u8, clipped, "stream_") == null);
}

test "photonEstimateMs is vblank math floored at zero" {
    try testing.expectApproxEqAbs(@as(f32, 5.0), photonEstimateMs(200.0, 0), 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 3.0), photonEstimateMs(200.0, 2_000_000), 0.0001);
    try testing.expectEqual(@as(f32, 0), photonEstimateMs(200.0, 10_000_000)); // floor
    try testing.expectEqual(@as(f32, 0), photonEstimateMs(0, 0));
    try testing.expectEqual(@as(f32, 0), photonEstimateMs(std.math.nan(f32), 0));
}

test "splitDocument matches the harness display split and records byte offsets" {
    const doc = try splitDocument(testing.allocator, "fn main() {\n    x\n}\n");
    defer testing.allocator.free(doc.lines);
    defer testing.allocator.free(doc.starts);

    // A trailing newline yields a final empty line, exactly like the harness.
    try testing.expectEqual(@as(usize, 4), doc.lines.len);
    try testing.expectEqualStrings("fn main() {", doc.lines[0]);
    try testing.expectEqualStrings("    x", doc.lines[1]);
    try testing.expectEqualStrings("}", doc.lines[2]);
    try testing.expectEqualStrings("", doc.lines[3]);
    try testing.expectEqualSlices(usize, &.{ 0, 12, 18, 20 }, doc.starts);

    const empty = try splitDocument(testing.allocator, "");
    defer testing.allocator.free(empty.lines);
    defer testing.allocator.free(empty.starts);
    try testing.expectEqual(@as(usize, 1), empty.lines.len);
    try testing.expectEqual(@as(usize, 0), empty.starts[0]);
}

test "docPointAt counts lines and codepoint columns, not bytes" {
    const text = "aé🚀\nxy";
    try testing.expectEqual(DocPoint{ .line = 0, .col = 0 }, docPointAt(text, 0));
    try testing.expectEqual(DocPoint{ .line = 0, .col = 1 }, docPointAt(text, 1));
    // Inside the 2-byte 'é': its continuation byte adds no column.
    try testing.expectEqual(DocPoint{ .line = 0, .col = 2 }, docPointAt(text, 2));
    try testing.expectEqual(DocPoint{ .line = 0, .col = 2 }, docPointAt(text, 3));
    // End of line 0: 3 codepoints.
    try testing.expectEqual(DocPoint{ .line = 0, .col = 3 }, docPointAt(text, 7));
    // Past the newline the column restarts.
    try testing.expectEqual(DocPoint{ .line = 1, .col = 0 }, docPointAt(text, 8));
    try testing.expectEqual(DocPoint{ .line = 1, .col = 2 }, docPointAt(text, 10));
    // Offsets past the end clamp instead of reading out of bounds.
    try testing.expectEqual(DocPoint{ .line = 1, .col = 2 }, docPointAt(text, 999));
}

test "stagedCodepointRange maps a document byte window to line codepoints" {
    // Document: "ab\ncdéf\n" — line 1 starts at byte 3 and holds 4 codepoints.
    const line = "cdéf";
    // Window covering "dé" (bytes 4..7).
    try testing.expectEqual(
        CpRange{ .first = 1, .count = 2 },
        stagedCodepointRange(line, 3, .{ .start = 4, .end = 7 }),
    );
    // A window ending mid-codepoint still stages the codepoint it starts in.
    try testing.expectEqual(
        CpRange{ .first = 2, .count = 1 },
        stagedCodepointRange(line, 3, .{ .start = 5, .end = 6 }),
    );
    // Whole line.
    try testing.expectEqual(
        CpRange{ .first = 0, .count = 4 },
        stagedCodepointRange(line, 3, .{ .start = 0, .end = 99 }),
    );
    // Untouched line: no staged run at all.
    try testing.expectEqual(
        CpRange{ .first = 0, .count = 0 },
        stagedCodepointRange(line, 3, .{ .start = 0, .end = 3 }),
    );
    // Empty window.
    try testing.expectEqual(
        CpRange{ .first = 0, .count = 0 },
        stagedCodepointRange(line, 3, .{ .start = 5, .end = 5 }),
    );
}

test "scaledColor multiplies alpha only and is identity at full opacity" {
    try testing.expectEqual(text_color, scaledColor(text_color, 1.0));
    try testing.expectEqual(
        [4]u8{ 0xD8, 0xD8, 0xDC, 128 },
        scaledColor(text_color, 0.5),
    );
    try testing.expectEqual(
        [4]u8{ 0x7A, 0xB8, 0xF0, 0 },
        scaledColor(staged_color, 0.0),
    );
    // Out-of-range and non-finite factors clamp instead of wrapping.
    try testing.expectEqual(text_color, scaledColor(text_color, 4.0));
    try testing.expectEqual(
        [4]u8{ 0xD8, 0xD8, 0xDC, 0 },
        scaledColor(text_color, -1.0),
    );
    try testing.expectEqual(text_color, scaledColor(text_color, std.math.nan(f32)));
}

test "glyphVisible drops sub-quarter-pixel and fully transparent outlines" {
    try testing.expect(glyphVisible(1.0, 12, 1.0));
    // A span at 3% of a 12px outline is still a quarter pixel wide.
    try testing.expect(glyphVisible(0.03, 12, 1.0));
    try testing.expect(!glyphVisible(0.01, 12, 1.0));
    try testing.expect(!glyphVisible(0.0, 12, 1.0));
    try testing.expect(!glyphVisible(1.0, 12, 0.0));
    try testing.expect(!glyphVisible(std.math.nan(f32), 12, 1.0));
    try testing.expect(!glyphVisible(1.0, std.math.nan(f32), 1.0));
    try testing.expect(!glyphVisible(1.0, 12, std.math.nan(f32)));
}

test "tokenColor maps every kind to a distinct opaque palette entry" {
    const kinds = [_]highlight_mod.TokenKind{
        .none, .comment, .keyword, .type, .string, .number, .function, .constant,
    };
    try testing.expectEqual(text_color, tokenColor(.none));
    for (kinds) |a| {
        // Palette rows exist for every kind and are fully opaque.
        const ca = tokenColor(a);
        try testing.expectEqual(@as(u8, 255), ca[3]);
        for (kinds) |b| {
            if (a == b) continue;
            const cb = tokenColor(b);
            try testing.expect(!std.meta.eql(ca, cb)); // distinct hues
        }
    }
}

test "languageIdForPath maps C-family extensions only" {
    try testing.expectEqual(@as(?[]const u8, "c"), languageIdForPath("/tmp/a.c"));
    try testing.expectEqual(@as(?[]const u8, "c"), languageIdForPath("foo.H"));
    try testing.expectEqual(@as(?[]const u8, "cpp"), languageIdForPath("x.cpp"));
    try testing.expectEqual(@as(?[]const u8, "cpp"), languageIdForPath("x.CPP"));
    try testing.expectEqual(@as(?[]const u8, "cpp"), languageIdForPath("x.hpp"));
    try testing.expectEqual(@as(?[]const u8, null), languageIdForPath("x.zig"));
    try testing.expectEqual(@as(?[]const u8, null), languageIdForPath("noext"));
}

test "severityColor distinguishes error, warning and info" {
    try testing.expect(!std.meta.eql(severityColor(1), severityColor(2)));
    try testing.expect(!std.meta.eql(severityColor(1), severityColor(3)));
    // Unknown and hint severities fall back to the info color.
    try testing.expect(std.meta.eql(severityColor(3), severityColor(4)));
    try testing.expect(std.meta.eql(severityColor(3), severityColor(9)));
}

test "cpIndexAtByte counts codepoints, clamps past the end" {
    const line = "abé🚀c"; // a(0) b(1) é(2..3) 🚀(4..7) c(8)
    try testing.expectEqual(@as(usize, 0), cpIndexAtByte(line, 0));
    try testing.expectEqual(@as(usize, 2), cpIndexAtByte(line, 2));
    try testing.expectEqual(@as(usize, 3), cpIndexAtByte(line, 3)); // snaps forward out of é
    try testing.expectEqual(@as(usize, 3), cpIndexAtByte(line, 4));
    try testing.expectEqual(@as(usize, 4), cpIndexAtByte(line, 8));
    try testing.expectEqual(@as(usize, 5), cpIndexAtByte(line, 99));
}

test "diagnosticSpans maps UTF-16 ranges to sorted byte spans" {
    const text = "int x;\nconst char *s = \"héé\";\n";
    var index = try lsp_mod.position.LineIndex.init(testing.allocator, text);
    defer index.deinit();
    const items = [_]lsp_mod.protocol.Diagnostic{
        // warning on line 1, columns 12..14 (UTF-16): covers the first é.
        .{ .range = .{ .start = .{ .line = 1, .character = 12 }, .end = .{ .line = 1, .character = 14 } }, .severity = 2, .message = "" },
        // error on line 0, columns 4..5: the 'x'.
        .{ .range = .{ .start = .{ .line = 0, .character = 4 }, .end = .{ .line = 0, .character = 5 } }, .severity = 1, .message = "" },
    };
    const spans = try diagnosticSpans(testing.allocator, text, &index, &items);
    defer testing.allocator.free(spans);
    try testing.expectEqual(@as(usize, 2), spans.len);
    // Sorted by start byte; UTF-16 columns map to bytes (line 1 col 12:
    // 'const char *s' is 13 bytes... char 12 lands inside the quote area).
    try testing.expectEqual(@as(usize, 5), spans[0].end);
    try testing.expectEqual(@as(u8, 1), spans[0].severity);
    try testing.expect(spans[1].start >= 7 + 12);
    try testing.expectEqual(@as(u8, 2), spans[1].severity);
}

test "currentLineRange targets the cursor's line, excluding its newline" {
    const text = "alpha\nbeta gamma\ndelta";
    // Cursor anywhere on line 0.
    try testing.expectEqual(ByteRange{ .start = 0, .end = 5 }, currentLineRange(text, 0));
    try testing.expectEqual(ByteRange{ .start = 0, .end = 5 }, currentLineRange(text, 4));
    // Middle line: between the newlines, newline excluded.
    try testing.expectEqual(ByteRange{ .start = 6, .end = 16 }, currentLineRange(text, 6));
    try testing.expectEqual(ByteRange{ .start = 6, .end = 16 }, currentLineRange(text, 14));
    // Last line has no trailing newline; the document end closes it.
    try testing.expectEqual(ByteRange{ .start = 17, .end = text.len }, currentLineRange(text, 21));
    // Past-the-end cursor clamps to the last line.
    try testing.expectEqual(ByteRange{ .start = 17, .end = text.len }, currentLineRange(text, text.len + 5));
    // Empty documents stage a pure insertion at 0.
    try testing.expectEqual(ByteRange{ .start = 0, .end = 0 }, currentLineRange("", 0));
    // A cursor sitting exactly on a newline belongs to the line it ends.
    try testing.expectEqual(ByteRange{ .start = 0, .end = 2 }, currentLineRange("ab\ncd", 2));
}
