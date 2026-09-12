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
//!    offset by the content left inset only while rendering. The caret is
//!    blink-gated; it is 2px outside modal insert/command-line modes and
//!    covers the current codepoint's advance (or a space at line end) in
//!    modal normal/visual modes.
//! 8. IME: platform.composition.text is drawn from the same animated caret
//!    point; platform.setCaretArea anchors the candidate window every frame
//!    (window coordinates — scaled from drawable pixels for
//!    HIGH_PIXEL_DENSITY), even when the content scissor clips the caret.
//! 8.1 Non-modal find bar (Ctrl+F): an overlay one-liner above the status
//!    bar, state-owned by `find.zig` in the picker's split (widget here,
//!    bindings/cursor/drawing in the runner). Typing rescans matches (same
//!    literal matcher as the modal search, capped at `find.max_matches`),
//!    jumps the primary cursor to the first match at/after the cursor and
//!    selects it through the ordinary anchor; Enter/Up walk matches with
//!    vim `wrapscan`; Escape or Ctrl+F closes and leaves the match
//!    selected. While open the bar owns the keyboard, one notch below the
//!    picker, and its open/query/count state rides the frame summary.
//!
//! 9. Latency overlay (risk #4 honesty): rolling 120-frame rings of full
//!    frame times (p50/p99/max) and event-bearing input-process->submit
//!    samples. The input start is taken after the SDL pump and its endpoint
//!    is the successful renderer submit return. Photon timing uses the
//!    renderer's DXGI/Vulkan display sample when one is available; otherwise
//!    it is pure vblank estimation — 1/vsync_hz minus measured acquire wait,
//!    floored at 0 — and is labeled "est".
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
const renderer_mod = @import("../gpu/root.zig");
const batcher_mod = @import("../ui/batcher.zig");
const capture_mod = @import("../gpu/capture.zig");
const picker_mod = @import("picker.zig");
const commands_mod = @import("commands.zig");
const modal_mod = @import("modal.zig");
const find_mod = @import("find.zig");
const palette_mod = @import("palette.zig");
const buffers_mod = @import("buffers.zig");
const extensions_mod = @import("extensions.zig");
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
    sidecar_path: []const u8 = if (@import("builtin").os.tag == .windows) "zig-out/bin/sidecar.exe" else "./zig-out/bin/sidecar",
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
pub fn fileUriFor(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var cwd_buf: [4096]u8 = undefined;
    if (@import("builtin").os.tag == .windows) {
        // Windows: resolve the cwd through the Io abstraction (no POSIX
        // getcwd). A `file:///C:/…` URI form is what clangd-type servers
        // expect on this platform.
        const absolute = (path.len >= 3 and path[1] == ':') or
            (path.len > 0 and path[0] == '/');
        if (absolute) return std.fmt.allocPrint(allocator, "file:///{s}", .{path});
        const cwd_len = std.Io.Dir.cwd().realPath(io, &cwd_buf) catch 0;
        if (cwd_len == 0) return std.fmt.allocPrint(allocator, "file:///{s}", .{path});
        return std.fmt.allocPrint(allocator, "file:///{s}/{s}", .{ cwd_buf[0..cwd_len], path });
    }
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
    /// Measured submit→display-sync p99 over the rolling window
    /// (D3D12 GetFrameStatistics) and how many samples it holds. Zero
    /// samples keep the stats line unchanged for hosts without present
    /// statistics.
    photon_sync_p99_ns: u64 = 0,
    photon_sync_samples: u64 = 0,
    /// Presents whose statistics arrived unusable or skipped (no
    /// measurement exists for them).
    photon_sync_misses: u64 = 0,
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
    /// Times the buffer followed a write to the open file made outside this
    /// session. Zero unless it happened, so every other stats line is unchanged.
    external_reloads: u64 = 0,
    /// Loop iterations that drew nothing because the frame would have been
    /// identical to the one already on screen. Only interactive sessions idle,
    /// so this is zero for every scripted and benchmark run.
    idle_frames: u64 = 0,
    /// Loop iterations whose layout+batch build was skipped because the
    /// pre-layout state fingerprint matched the last drawn frame. Always
    /// zero for scripted and benchmark runs, keeping their stats lines
    /// byte-identical; omitted from the report when zero.
    skipped_builds: u64 = 0,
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
pub const font_candidates: []const []const u8 = if (@import("builtin").os.tag == .windows) &.{
    "C:/Windows/Fonts/consola.ttf",
    "C:/Windows/Fonts/CascadiaCode.ttf",
    "C:/Windows/Fonts/CascadiaMono.ttf",
    "C:/Windows/Fonts/CascadiaCodePL.ttf",
    "C:/Windows/Fonts/CascadiaMonoPL.ttf",
    // Last resort only so a machine with none of the others still fails with
    // the honest "font not found" error rather than a confusing index.
    "C:/Windows/Fonts/DejaVuSansMono.ttf",
} else &.{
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
    /// Another nitro session owns this file's lock, so this one cannot save
    /// it. Shown continuously: learning it at save time is too late.
    read_only: bool = false,
};

/// Left half of the status bar: what is being edited, and whether it is safe.
pub fn formatStatusLeft(buf: []u8, info: StatusInfo) []const u8 {
    const name = info.path orelse "[scratch]";
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{
        name,
        if (info.read_only) "  [read-only: open elsewhere]" else "",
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

/// Add one SDL wheel delta to a fractional document-space target. Positive
/// SDL y scrolls toward the document beginning; the three-row tick scale is
/// intentionally independent of the frame rate and the spring does the
/// actual motion between targets.
pub fn wheelScrollTarget(current_px: f32, wheel_y: f32, line_h_px: f32, content_h_px: f32, line_count: usize) f32 {
    if (!std.math.isFinite(current_px) or !std.math.isFinite(wheel_y) or
        !std.math.isFinite(line_h_px) or !std.math.isFinite(content_h_px) or
        line_h_px <= 0 or content_h_px < 0)
    {
        return 0;
    }
    const max_scroll = @max(
        0.0,
        @as(f32, @floatFromInt(line_count)) * line_h_px - content_h_px,
    );
    return std.math.clamp(current_px - wheel_y * line_h_px * 3.0, 0.0, max_scroll);
}

/// Mouse hit-testing counterpart to the renderer's codepoint walk. The
/// returned offset is always a UTF-8 boundary and chooses the nearest side of
/// each glyph advance, so clicking the left half of a character places the
/// caret before it and the right half places it after it.
pub fn byteOffsetAtX(font: *outline_mod.Font, line: []const u8, x: f32) !usize {
    if (!std.math.isFinite(x) or x <= 0) return 0;
    var byte: usize = 0;
    var pen: f32 = 0;
    while (byte < line.len) {
        const width = std.unicode.utf8ByteSequenceLength(line[byte]) catch 1;
        const end = @min(line.len, byte + width);
        const cp = std.unicode.utf8Decode(line[byte..end]) catch 0xFFFD;
        const glyph = try font.glyph(cp);
        if (x < pen + glyph.advance * 0.5) return byte;
        pen += glyph.advance;
        byte = end;
    }
    return line.len;
}

/// Convert drawable-pixel mouse y to a document line. Content chrome and the
/// status bar are deliberately not editor hit targets.
pub fn documentLineAtY(y: f32, scroll_y_px: f32, font_px: u32, line_count: usize, content_h_px: f32) ?usize {
    const top = contentTopPx(font_px);
    if (!std.math.isFinite(y) or y < top or y >= top + content_h_px or line_count == 0) return null;
    const row = @as(usize, @intFromFloat(@floor((y - top + @max(0.0, scroll_y_px)) / lineHeight(font_px))));
    return if (row < line_count) row else line_count - 1;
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
/// Codepoint beginning at (or containing) `col`, or null for line end/invalid UTF-8.
fn caretCodepoint(line: []const u8, col: usize) ?u21 {
    var start = @min(col, line.len);
    if (start >= line.len) return null;
    while (start > 0 and (line[start] & 0xC0) == 0x80) start -= 1;
    const byte_len = std.unicode.utf8ByteSequenceLength(line[start]) catch return null;
    if (start + byte_len > line.len) return null;
    return std.unicode.utf8Decode(line[start .. start + byte_len]) catch null;
}

/// Width of a caret in the requested mode. Modal normal/visual modes cover the
/// character under the cursor; insert and command-line modes use a thin caret.
fn caretWidth(
    font: *const outline_mod.Font,
    line: []const u8,
    col: usize,
    block: bool,
) f32 {
    if (!block) return cursor_width_px;
    const glyph: ?outline_mod.Glyph = if (caretCodepoint(line, col)) |codepoint|
        font.glyph(codepoint) catch null
    else
        font.glyph(' ') catch null;
    if (glyph) |resolved| return resolved.advance;
    return cursor_width_px;
}

/// Vim's cursor remains a block while it is selecting. Only insert and the
/// command line use the thin caret; the modal mode still owns navigation in
/// visual mode even though the selection was started by a mouse drag.
pub fn blockCaretEnabled(enabled: bool, mode: modal_mod.Mode) bool {
    return enabled and mode != .insert and mode != .command_line;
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

/// How long the caret keeps blinking after the last input before settling
/// solid. A blinking caret is the only thing that makes an untouched editor
/// draw at all, and it costs a GPU wakeup twice a second forever — which on a
/// laptop is a periodic current step the regulators can be heard answering.
/// Long enough that it still reads as a blinking caret while you work.
pub const blink_timeout_ms: u64 = 10_000;

/// Caret blink phase: visible for the first half of each 2*period cycle, then
/// solid once the editor has been left alone.
pub fn blinkVisible(elapsed_ms: u64, enabled: bool) bool {
    if (!enabled or elapsed_ms >= blink_timeout_ms) return true;
    return (elapsed_ms / blink_period_ms) % 2 == 0;
}

/// Everything the frame build (layout + batch) consumes, as a flat summary of
/// fixed-size fields plus a handful of small strings. Pointer identity,
/// length, and generation counters stand in for content everywhere a cheap
/// proxy exists (rope, token, diagnostic, scan and staged-edit stores); the
/// strings are the small bounded buffers the status bar and picker format
/// from state each frame. `stateFingerprint` hashes this in microseconds.
/// Bias is deliberately omit-safe: a field missing here costs one extra
/// build, a false match costs a stale screen — so any state the build starts
/// consuming MUST be added here.
pub const FrameStateSummary = struct {
    // Document + display. Rope content identity rides the display and
    // history generation counters (never an O(n) content hash); cursor and
    // selection moves do not bump generations, so they are hashed directly.
    display_generation: u64 = 0,
    history_generation: u64 = 0,
    cursor_line: usize = 0,
    cursor_col: usize = 0,
    cursors: []const harness_mod.DisplayCursor = &.{},
    selection: ?modal_mod.Effect.Range = null,
    line_count: usize = 0,
    // Modal state the build renders (mode name, block caret, `:` line).
    modal_enabled: bool = false,
    modal_mode: modal_mod.Mode = .insert,
    modal_count: usize = 0,
    /// 0 = none, 1 = forward, 2 = backward (`?` vs `/` on the command line).
    modal_search_direction: u2 = 0,
    command_text: []const u8 = "",
    visual_span: ?modal_mod.Effect.Range = null,
    // Presentation geometry and animation the batch is built from.
    window_width: u32 = 0,
    window_height: u32 = 0,
    layout_font_px: u32 = 0,
    zoom_bits: u32 = 0,
    scroll_value_bits: u32 = 0,
    scroll_target_bits: u32 = 0,
    cursor_x_value_bits: u32 = 0,
    cursor_x_target_bits: u32 = 0,
    cursor_y_value_bits: u32 = 0,
    cursor_y_target_bits: u32 = 0,
    blink_visible: bool = true,
    composition: []const u8 = "",
    // Scripted-demo insert/delete spans (public pool, at most max_spans).
    animator_spans: []const anim_mod.Span = &.{},
    // Ghost completion: request identity + generations + accumulated length
    // pin the proposal bytes; the opacity spring value is hashed directly.
    ghost_phase: ghost_mod.Phase = .idle,
    ghost_request_id: i64 = 0,
    ghost_base_generation: u64 = 0,
    ghost_at: usize = 0,
    ghost_len: usize = 0,
    ghost_opacity_bits: u32 = 0,
    // Live streamed edit / staged review. `revisions` bumps on every
    // retype, so text identity never needs a content hash; hunk geometry
    // and decisions drive the review composite and its controls.
    edit_active: bool = false,
    edit_request_id: i64 = 0,
    edit_revisions: u64 = 0,
    edit_in_review: bool = false,
    edit_selected_hunk: usize = 0,
    edit_hunks: []const streaming_mod.Hunk = &.{},
    staged_present: bool = false,
    stream_revealed: usize = 0,
    staging_live: []const staging_mod.StagedEdit = &.{},
    // Syntax tokens and diagnostics: store identity (pointer + length) plus
    // the generations the build gates them on.
    tokens_ptr: usize = 0,
    tokens_len: usize = 0,
    diag_ptr: usize = 0,
    diag_len: usize = 0,
    diag_gen: u64 = 0,
    lsp_snapshot_version: i64 = 0,
    // Picker: open/kind/selection/window inputs, query bytes, and the scan
    // state the panel renders (identity via the scan's own generation).
    picker_open: bool = false,
    picker_kind: picker_mod.Kind = .files,
    picker_selected: usize = 0,
    picker_scroll: usize = 0,
    picker_ranked_len: usize = 0,
    picker_entries_len: usize = 0,
    picker_query: []const u8 = "",
    scan_cache_len: usize = 0,
    scan_cache_generation: u64 = 0,
    scan_failed: bool = false,
    scan_capped: bool = false,
    scan_status: ?[]const u8 = null,
    // Find bar (Ctrl+F): open flag, query bytes, and the match status the
    // bar renders. Offsets never change without the query changing, so
    // identity rides the query hash.
    find_open: bool = false,
    find_query: []const u8 = "",
    find_current: usize = 0,
    find_total: usize = 0,
    // Status bar inputs.
    open_path: []const u8 = "",
    status_message: []const u8 = "",
    unsaved: bool = false,
    read_only: bool = false,
    journal_present: bool = false,
    // External file identity as the session last saw it.
    source_stamp: ?persistence_mod.SourceStamp = null,
};

fn hashStateField(hasher: *std.hash.Wyhash, value: anytype) void {
    hasher.update(std.mem.asBytes(&value));
}

fn hashStateBytes(hasher: *std.hash.Wyhash, bytes: []const u8) void {
    hashStateField(hasher, bytes.len);
    hasher.update(bytes);
}

fn hashStateRange(hasher: *std.hash.Wyhash, range: ?modal_mod.Effect.Range) void {
    if (range) |r| {
        hashStateField(hasher, @as(u64, 1));
        hashStateField(hasher, r.start);
        hashStateField(hasher, r.end);
    } else {
        hashStateField(hasher, @as(u64, 0));
    }
}

/// Hashes the complete build-input summary with the same discipline as
/// `Batcher.fingerprintExcluding` (seed-0 Wyhash over the draw inputs): this
/// is the cheap pre-layout gate; the batch fingerprint stays the oracle for
/// actually presenting a frame.
pub fn stateFingerprint(s: FrameStateSummary) u64 {
    var h = std.hash.Wyhash.init(0);
    hashStateField(&h, s.display_generation);
    hashStateField(&h, s.history_generation);
    hashStateField(&h, s.cursor_line);
    hashStateField(&h, s.cursor_col);
    hashStateField(&h, s.cursors.len);
    for (s.cursors) |cursor| {
        hashStateField(&h, cursor.line);
        hashStateField(&h, cursor.col);
    }
    hashStateRange(&h, s.selection);
    hashStateField(&h, s.line_count);
    hashStateField(&h, s.modal_enabled);
    hashStateField(&h, @intFromEnum(s.modal_mode));
    hashStateField(&h, s.modal_count);
    hashStateField(&h, s.modal_search_direction);
    hashStateBytes(&h, s.command_text);
    hashStateRange(&h, s.visual_span);
    hashStateField(&h, s.window_width);
    hashStateField(&h, s.window_height);
    hashStateField(&h, s.layout_font_px);
    hashStateField(&h, s.zoom_bits);
    hashStateField(&h, s.scroll_value_bits);
    hashStateField(&h, s.scroll_target_bits);
    hashStateField(&h, s.cursor_x_value_bits);
    hashStateField(&h, s.cursor_x_target_bits);
    hashStateField(&h, s.cursor_y_value_bits);
    hashStateField(&h, s.cursor_y_target_bits);
    hashStateField(&h, s.blink_visible);
    hashStateBytes(&h, s.composition);
    hashStateField(&h, s.animator_spans.len);
    for (s.animator_spans) |span| {
        hashStateField(&h, span.id);
        hashStateField(&h, @intFromEnum(span.kind));
        hashStateField(&h, span.line);
        hashStateField(&h, span.first);
        hashStateField(&h, span.count);
        hashStateField(&h, @as(u32, @bitCast(span.scale.value)));
    }
    hashStateField(&h, @intFromEnum(s.ghost_phase));
    hashStateField(&h, s.ghost_request_id);
    hashStateField(&h, s.ghost_base_generation);
    hashStateField(&h, s.ghost_at);
    hashStateField(&h, s.ghost_len);
    hashStateField(&h, s.ghost_opacity_bits);
    hashStateField(&h, s.edit_active);
    hashStateField(&h, s.edit_request_id);
    hashStateField(&h, s.edit_revisions);
    hashStateField(&h, s.edit_in_review);
    hashStateField(&h, s.edit_selected_hunk);
    hashStateField(&h, s.edit_hunks.len);
    for (s.edit_hunks) |hunk| {
        hashStateField(&h, hunk.line);
        hashStateField(&h, hunk.composite_start);
        hashStateField(&h, hunk.composite_end);
        hashStateField(&h, @intFromEnum(hunk.decision));
    }
    hashStateField(&h, s.staged_present);
    hashStateField(&h, s.stream_revealed);
    hashStateField(&h, s.staging_live.len);
    for (s.staging_live) |edit| {
        hashStateField(&h, edit.text.items.len);
        hashStateField(&h, edit.visible);
    }
    hashStateField(&h, s.tokens_ptr);
    hashStateField(&h, s.tokens_len);
    hashStateField(&h, s.diag_ptr);
    hashStateField(&h, s.diag_len);
    hashStateField(&h, s.diag_gen);
    hashStateField(&h, s.lsp_snapshot_version);
    hashStateField(&h, s.picker_open);
    hashStateField(&h, @intFromEnum(s.picker_kind));
    hashStateField(&h, s.picker_selected);
    hashStateField(&h, s.picker_scroll);
    hashStateField(&h, s.picker_ranked_len);
    hashStateField(&h, s.picker_entries_len);
    hashStateBytes(&h, s.picker_query);
    hashStateField(&h, s.scan_cache_len);
    hashStateField(&h, s.scan_cache_generation);
    hashStateField(&h, s.scan_failed);
    hashStateField(&h, s.scan_capped);
    if (s.scan_status) |text| {
        hashStateField(&h, @as(u64, 1));
        hashStateBytes(&h, text);
    } else {
        hashStateField(&h, @as(u64, 0));
    }
    hashStateField(&h, s.find_open);
    hashStateBytes(&h, s.find_query);
    hashStateField(&h, s.find_current);
    hashStateField(&h, s.find_total);
    hashStateBytes(&h, s.open_path);
    hashStateBytes(&h, s.status_message);
    hashStateField(&h, s.unsaved);
    hashStateField(&h, s.read_only);
    hashStateField(&h, s.journal_present);
    if (s.source_stamp) |stamp| {
        hashStateField(&h, @as(u64, 1));
        h.update(std.mem.asBytes(&stamp.inode));
        hashStateField(&h, stamp.size);
        h.update(std.mem.asBytes(&stamp.mtime_ns));
    } else {
        hashStateField(&h, @as(u64, 0));
    }
    return h.final();
}

/// Startup-only feature flag: set to anything other than "0" (or empty)
/// enables. Used for the idle-build audit instrument below.
fn envFlag(name: [:0]const u8) bool {
    const raw = std.c.getenv(name.ptr) orelse return false;
    const value = std.mem.span(raw);
    return value.len != 0 and !std.mem.eql(u8, value, "0");
}

/// The blink toggle the loop still has to wake for, or null once the caret has
/// settled solid and there is nothing periodic left to draw.
pub fn nextBlinkToggleNs(since_input_ns: u64, enabled: bool) ?u64 {
    if (!enabled) return null;
    const blink_ns = blink_period_ms * std.time.ns_per_ms;
    if (since_input_ns >= blink_timeout_ms * std.time.ns_per_ms) return null;
    return blink_ns - (since_input_ns % blink_ns);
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
    /// Window resize to the given point size — the scripted way to drive the
    /// swapchain-rebuild path (SDL queues a size-changed event the next pump
    /// picks up; draw rebuilds the swapchain before rendering).
    resize: [2]u32,
    /// An idle frame — lets animations settle between actions.
    wait,
};

/// Parses a `--script` specification: `|`-separated tokens, where `type:TEXT`
/// types TEXT one codepoint per frame, `wait` idles a frame, `wait:N` idles N,
/// `resize:WxH` resizes the window, and anything else is a key name (`enter`,
/// `C-s`, `M-x`). Returns actions in order, one per frame. The returned slice
/// borrows `spec`.
/// `bindings` are the extension keybinds, consulted first exactly as `pump`
/// does, so a scripted key reaches whatever the user's config bound it to.
pub fn parseScript(allocator: std.mem.Allocator, spec: []const u8, bindings: []const platform_mod.Binding) ![]ScriptAction {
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
        if (std.mem.startsWith(u8, token, "resize:")) {
            const size_spec = token["resize:".len..];
            const sep = std.mem.indexOfScalar(u8, size_spec, 'x') orelse return error.InvalidScript;
            const w = std.fmt.parseInt(u32, size_spec[0..sep], 10) catch return error.InvalidScript;
            const h = std.fmt.parseInt(u32, size_spec[sep + 1 ..], 10) catch return error.InvalidScript;
            if (w == 0 or h == 0) return error.InvalidScript;
            try actions.append(allocator, .{ .resize = .{ w, h } });
            continue;
        }
        if (std.mem.eql(u8, token, "wait")) {
            try actions.append(allocator, .wait);
            continue;
        }
        const chord = platform_mod.scriptChord(token) orelse return error.InvalidScript;
        const event = platform_mod.matchBinding(bindings, chord, "any") orelse
            platform_mod.mapKey(chord.key, chord.modifiers, false, 0) orelse
            return error.InvalidScript;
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
/// Backing store for the status messages `applyModalEffect` formats (a
/// substitution's counts, a failed command line). The run loop is the only
/// caller, single-threaded, and shows the message until the next one
/// replaces it.
var modal_status_buffer: [192]u8 = undefined;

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
        .replace => |replacement| {
            const ops = [_]commands_mod.EditOp{
                .{ .delete = .{ .start = replacement.range.start, .end = replacement.range.end } },
                .{ .insert = .{ .at = replacement.range.start, .text = replacement.text } },
            };
            try editor.applyTransaction(.{ .ops = &ops }, .{ .undo_cursor = editor.cursor, .redo_cursor = replacement.range.start });
            try editor.cursorTo(replacement.range.start);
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
        .command_failed => |message| {
            // Copied out of the engine: the status line outlives the effect,
            // whose buffers the next command line reuses.
            requests.status_message.* = std.fmt.bufPrint(&modal_status_buffer, "{s}", .{message}) catch "command failed";
            return;
        },
        .substitute => |sub| {
            // The engine computed the rewritten lines; this is one
            // transaction, so the whole substitution is one undo step.
            const ops = [_]commands_mod.EditOp{
                .{ .delete = .{ .start = sub.range.start, .end = sub.range.end } },
                .{ .insert = .{ .at = sub.range.start, .text = sub.text } },
            };
            try editor.applyTransaction(
                .{ .ops = &ops },
                .{ .undo_cursor = editor.cursor, .redo_cursor = sub.range.start },
            );
            try editor.cursorTo(sub.cursor);
            requests.status_message.* = std.fmt.bufPrint(
                &modal_status_buffer,
                "{d} substitution{s} on {d} line{s}",
                .{
                    sub.count,
                    if (sub.count == 1) "" else "s",
                    sub.lines,
                    if (sub.lines == 1) "" else "s",
                },
            ) catch "substitution applied";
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
    already_open,
    /// Unreadable, not a regular file, or too large.
    failed,
};

/// Everything switching files touches. Passed as a struct because it is the
/// honest list: a buffer swap is not a small operation.
pub const OpenRequest = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    buffer_index: ?usize = null,
    harness: *harness_mod.Harness,
    highlight: **highlight_mod.Highlighter,
    buffers: *buffers_mod.Buffers,
    extensions: *extensions_mod.Runtime,
    journal: *?*persistence_mod.Journal,
    unsaved: *bool,
    lsp: *?*lsp_mod.client.Client,
    lsp_language: *?[]const u8,
    lsp_phase: *LspPhase,
    read_only: *bool,
    source_stamp: *?persistence_mod.SourceStamp,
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
/// How long the loop may sleep when it drew nothing: until the caret's next
/// blink toggle or the next external-file check, whichever comes first.
///
/// A fixed 16ms timeout wakes the machine 62 times a second to discover that
/// nothing changed. That is not just wasted work — a laptop's regulators hear a
/// load switching on and off at 60Hz, and some of them sing about it. Waking on
/// deadlines instead drops a settled editor to single-digit wakeups a second.
///
/// The exception is the second after input, when a language server, the
/// highlighter or an AI stream is likely to answer: those are polled, because
/// the alternative is a visible delay while the user is still working.
pub fn idleWaitMs(
    now_ns: u64,
    last_input_ns: u64,
    last_check_ns: u64,
    check_period_ns: u64,
    blink_enabled: bool,
) i32 {
    const since_input = now_ns -| last_input_ns;
    const until_check = (last_check_ns +| check_period_ns) -| now_ns;
    // The caret's phase runs from the last input, so waking after a toggle
    // would make the blink visibly irregular. Once it settles solid there is
    // no periodic work left and the loop can sleep out the whole check period.
    var wait_ns = if (nextBlinkToggleNs(since_input, blink_enabled)) |until_toggle|
        @min(until_toggle, until_check)
    else
        until_check;
    if (since_input < settle_ns) wait_ns = @min(wait_ns, poll_wait_ms * std.time.ns_per_ms);
    return @intCast(std.math.clamp(wait_ns / std.time.ns_per_ms, min_idle_wait_ms, max_idle_wait_ms));
}

/// How long after the last input the loop keeps polling for async answers.
pub const settle_ns: u64 = std.time.ns_per_s;
/// The polling interval used during that window.
pub const poll_wait_ms: u64 = 16;
/// Shortest and longest the loop will block when it has nothing to draw.
pub const min_idle_wait_ms: u64 = 8;
pub const max_idle_wait_ms: u64 = 250;

/// Nanoseconds between display refreshes, or 0 when the rate is unusable.
pub fn refreshPeriodNs(vsync_hz: f32) u64 {
    if (!std.math.isFinite(vsync_hz) or vsync_hz <= 1 or vsync_hz > 1000) return 0;
    return @intFromFloat(@as(f64, std.time.ns_per_s) / @as(f64, vsync_hz));
}

/// Advances `target` — the time the next frame should START — by one refresh
/// period and returns how long to wait for it, in milliseconds.
///
/// The wait has to come off a running target rather than off the frame just
/// finished: a frame's duration already CONTAINS the previous wait, so pacing
/// against it would alternate a full period with none and average out at twice
/// the refresh rate. A frame that overran by more than a period gives up on
/// catching up and re-bases, so a slow patch cannot bank a debt of instant
/// frames.
pub fn paceFrame(target: *u64, now_ns: u64, period_ns: u64) i32 {
    if (period_ns == 0) return 0;
    if (target.* + period_ns < now_ns) target.* = now_ns;
    target.* += period_ns;
    if (target.* <= now_ns) return 0;
    return @intCast(@min((target.* - now_ns) / std.time.ns_per_ms, 16));
}

/// What `adoptExternalChange` did this frame.
pub const ReloadOutcome = enum { unchanged, reloaded, failed };

/// The byte range in which `old` and `new` actually differ: the common prefix
/// and common suffix are left alone, so an external tool rewriting one function
/// produces a transaction the size of that function rather than of the file.
/// Both ends are pulled back to UTF-8 boundaries.
pub fn changedRange(old: []const u8, new: []const u8) struct { start: usize, old_end: usize, new_end: usize } {
    const shortest = @min(old.len, new.len);
    var start: usize = 0;
    while (start < shortest and old[start] == new[start]) start += 1;
    while (start > 0 and start < old.len and (old[start] & 0xc0) == 0x80) start -= 1;

    var tail: usize = 0;
    while (tail < shortest - start and
        old[old.len - tail - 1] == new[new.len - tail - 1]) tail += 1;
    var old_end = old.len - tail;
    var new_end = new.len - tail;
    while (old_end < old.len and (old[old_end] & 0xc0) == 0x80) {
        old_end += 1;
        new_end += 1;
    }
    return .{ .start = start, .old_end = old_end, .new_end = new_end };
}

/// Follow the file. Another nitro, an LLM, a formatter or `git checkout` wrote
/// it, and the buffer adopts that content immediately — no prompt, because a
/// prompt in this position is a modal dialog between the user and a tool they
/// asked to run. It goes through the command layer as ONE transaction, so the
/// local text this replaced is one Ctrl+Z away instead of gone.
pub fn adoptExternalChange(
    allocator: std.mem.Allocator,
    io: std.Io,
    h: *harness_mod.Harness,
    highlight: *highlight_mod.Highlighter,
    journal: ?*persistence_mod.Journal,
    path: []const u8,
) ReloadOutcome {
    const disk = persistence_mod.readSource(allocator, io, path, source_read_limit) catch return .failed;
    defer allocator.free(disk);
    const current = h.editor().buffer.bytes(allocator) catch return .failed;
    defer allocator.free(current);
    if (std.mem.eql(u8, current, disk)) return .unchanged;

    const range = changedRange(current, disk);
    var ops: [2]commands_mod.EditOp = undefined;
    var count: usize = 0;
    if (range.old_end > range.start) {
        ops[count] = .{ .delete = .{ .start = range.start, .end = range.old_end } };
        count += 1;
    }
    if (range.new_end > range.start) {
        ops[count] = .{ .insert = .{ .at = range.start, .text = disk[range.start..range.new_end] } };
        count += 1;
    }
    const cursor = h.editor().cursor;
    h.editor().applyTransaction(
        .{ .ops = ops[0..count], .label = "reload from disk" },
        .{ .undo_cursor = cursor, .redo_cursor = @min(cursor, disk.len) },
    ) catch return .failed;
    // The cursor keeps its byte offset where the file still reaches, which for
    // an edit below it means staying exactly where the user left it.
    h.editor().cursorTo(@min(cursor, disk.len)) catch return .failed;
    h.editor().clearSelection();
    h.refreshDisplay() catch return .failed;
    const owned = allocator.dupe(u8, disk) catch return .failed;
    highlight.provideFullSource(owned); // takes ownership
    highlight.schedule(h.editor().history.generation());
    // Later WAL records must recover from what the file holds now.
    if (journal) |j| j.rebase(disk);
    return .reloaded;
}
/// Retakes the foreground buffer's session lock after the owning nitro
/// session died and brings the buffer back onto the file so edits save
/// again. A foreground buffer is not a `buffers.items` member — the runner
/// mirrors its fields in session locals around the harness-owned
/// `EditorState` — so the retake view borrows those; `retakeLock` mutates
/// the state through one transaction (history rebinds itself after every
/// value copy) and the mutated fields are written back here. Returns
/// `recovered` on retake — whether the buffer now holds the dead session's
/// WAL payload — and null when the lock is still held.
fn retakeForeground(
    allocator: std.mem.Allocator,
    io: std.Io,
    h: *harness_mod.Harness,
    highlight: *highlight_mod.Highlighter,
    journal: *?*persistence_mod.Journal,
    journal_noted_gen: *u64,
    unsaved: *bool,
    read_only: *bool,
    source_stamp: *?persistence_mod.SourceStamp,
    path: []const u8,
) !?bool {
    var foreground = buffers_mod.Buffer{
        .path = @constCast(path),
        .state = h.editor_state,
        .highlight = highlight,
        .journal = journal.*,
        .modified = unsaved.*,
        .read_only = read_only.*,
        .stamp = source_stamp.*,
    };
    switch (try foreground.retakeLock(allocator, io, source_read_limit)) {
        .held => return null,
        .retaken => |it| {
            h.editor_state = foreground.state;
            journal.* = foreground.journal;
            read_only.* = foreground.read_only;
            unsaved.* = foreground.modified;
            source_stamp.* = foreground.stamp;
            journal_noted_gen.* = h.editor().history.generation();
            if (unsaved.*) if (journal.*) |j| j.note(&h.editor().buffer, journal_noted_gen.*);
            try h.refreshDisplay();
            return it.recovered;
        },
    }
}

/// Where the language server for the open document stands. `initializing`
/// until its initialize response lands; a reused server is already `ready`.
pub const LspPhase = enum { initializing, ready, failed };

pub fn openFileInSession(request: OpenRequest) !OpenOutcome {
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var cwd_dir = try std.Io.Dir.cwd().openDir(request.io, ".", .{});
    defer cwd_dir.close(request.io);
    const directory_len = try cwd_dir.realPath(request.io, &directory);
    const cwd = directory[0..directory_len];
    const path = try std.fs.path.resolve(request.allocator, &.{ cwd, request.path });
    defer request.allocator.free(path);
    if (request.buffer_index == null) if (request.open_path.*) |current| {
        const canonical = try std.fs.path.resolve(request.allocator, &.{ cwd, current });
        defer request.allocator.free(canonical);
        if (std.mem.eql(u8, canonical, path)) return .already_open;
    };
    // Reserve everything before transferring ownership of the active state.
    try request.buffers.items.ensureUnusedCapacity(request.allocator, 1);
    const old_path = if (request.open_path.*) |name|
        try std.fs.path.resolve(request.allocator, &.{ cwd, name })
    else
        null;
    var transferred = false;
    errdefer if (!transferred) if (old_path) |name| request.allocator.free(name);
    const owned = try request.allocator.dupe(u8, path);
    errdefer if (!transferred) request.allocator.free(owned);
    var next: buffers_mod.Buffer = undefined;
    const existing = request.buffer_index orelse request.buffers.find(path);
    const scratch = if (existing) |index| request.buffers.items.items[index].path == null else false;
    if (existing) |index| {
        next = request.buffers.items.orderedRemove(index);
    } else {
        const loaded = persistence_mod.load(request.allocator, request.io, path, source_read_limit) catch {
            if (old_path) |name| request.allocator.free(name);
            request.allocator.free(owned);
            return .failed;
        };
        defer request.allocator.free(loaded.bytes);
        var state = @import("state.zig").EditorState.init(request.allocator);
        errdefer state.deinit();
        try state.insertText(loaded.bytes);
        try state.cursorTo(0);
        const syntax = try createSyntax(request.allocator, request.io, request.extensions, path);
        errdefer syntax.destroy();
        syntax.provideFullSource(try request.allocator.dupe(u8, loaded.bytes));
        // Another nitro session holding this file is not a reason to refuse it:
        // reading is safe, only the write-ahead protocol needs the lock. Open it
        // without a journal and let the runner disable saving.
        var read_only = false;
        const new_journal = persistence_mod.Journal.create(request.allocator, request.io, path, loaded.base_hash, true) catch |err| blk: {
            if (err != error.AlreadyOpenElsewhere) return err;
            read_only = true;
            break :blk null;
        };
        next = .{
            .path = null,
            .state = state,
            .highlight = syntax,
            .journal = new_journal,
            .modified = loaded.recovered,
            .read_only = read_only,
            .stamp = persistence_mod.sourceStamp(request.io, path),
        };
    }
    request.buffers.items.appendAssumeCapacity(.{
        .path = old_path,
        .state = request.harness.editor_state,
        .highlight = request.highlight.*,
        .journal = request.journal.*,
        .modified = request.unsaved.*,
        .read_only = request.read_only.*,
        .stamp = request.source_stamp.*,
    });
    request.harness.editor_state = next.state;
    transferred = true;
    request.highlight.* = next.highlight;
    request.highlight.*.observe(request.harness.editor());
    request.journal.* = next.journal;
    request.unsaved.* = next.modified;
    request.read_only.* = next.read_only;
    request.source_stamp.* = next.stamp;
    if (next.path) |name| request.allocator.free(name);
    if (request.open_path_owned.*) |previous| request.allocator.free(previous);
    request.open_path_owned.* = if (scratch) null else owned;
    request.open_path.* = if (scratch) null else owned;
    if (scratch) request.allocator.free(owned);
    try request.harness.refreshDisplay();

    // A parked buffer may have been sitting on stale text while an agent or
    // another editor rewrote the file. Adopt it on the way in, for the same
    // reason the foreground buffer does: the file is the shared truth.
    if (!scratch) {
        const current = persistence_mod.sourceStamp(request.io, path);
        const moved = if (current) |now_stamp|
            next.stamp == null or !now_stamp.eql(next.stamp.?)
        else
            false;
        if (moved) {
            _ = adoptExternalChange(
                request.allocator,
                request.io,
                request.harness,
                request.highlight.*,
                request.journal.*,
                path,
            );
            request.source_stamp.* = current;
            request.unsaved.* = false;
        }
    }

    const language = request.extensions.language(path);
    reuse: {
        // Re-point a server that already speaks this file's language instead of
        // paying for a fresh index: switching between two C files should not
        // restart clangd.
        const client = request.lsp.* orelse break :reuse;
        const wanted = language orelse break :reuse;
        if (scratch or !client.server_alive or !serverServes(client, wanted)) break :reuse;
        const new_uri = fileUriFor(request.allocator, request.io, path) catch break :reuse;
        defer request.allocator.free(new_uri);
        // Order matters: the server must be told to forget the old document
        // before it is told about the new one.
        client.closeDocument() catch break :reuse;
        client.setDocument(new_uri, wanted.name) catch break :reuse;
        const text = request.harness.editor().buffer.bytes(request.allocator) catch break :reuse;
        defer request.allocator.free(text);
        client.openDocument(text) catch break :reuse;
        request.lsp_language.* = wanted.name;
        request.lsp_phase.* = .ready;
        return .opened;
    }
    if (request.lsp.*) |client| deinitClient(client, request.allocator);
    request.lsp.* = if (scratch) null else startLanguageServer(request.allocator, request.io, request.extensions, path);
    request.lsp_language.* = if (language) |lang| lang.name else null;
    request.lsp_phase.* = .initializing;

    return .opened;
}

fn createSyntax(allocator: std.mem.Allocator, io: std.Io, extensions: *extensions_mod.Runtime, path: []const u8) !*highlight_mod.Highlighter {
    if (extensions.language(path)) |language| {
        if (language.grammar) |grammar| {
            const builtin = std.mem.eql(u8, grammar, "builtin:c");
            var owned_query: ?[]u8 = null;
            defer if (owned_query) |query| allocator.free(query);
            const query = if (language.query.len != 0)
                language.query
            else if (builtin)
                @embedFile("../extensions/c/highlights.scm")
            else if (language.query_file) |query_path| blk: {
                owned_query = std.Io.Dir.cwd().readFileAlloc(io, query_path, allocator, .limited(1024 * 1024)) catch |err| {
                    std.debug.print("nitro: highlighting query unavailable for {s}: {s}\n", .{ language.name, @errorName(err) });
                    break :blk null;
                };
                break :blk owned_query;
            } else null;
            if (query) |source| {
                return highlight_mod.Highlighter.createGrammar(allocator, true, .{
                    .library = if (builtin) null else grammar,
                    .symbol = language.symbol,
                    .query = source,
                }) catch |err| {
                    std.debug.print("nitro: highlighting unavailable for {s}: {s}\n", .{ language.name, @errorName(err) });
                    return highlight_mod.Highlighter.createGrammar(allocator, true, .{ .query = "" });
                };
            }
        }
    }
    return highlight_mod.Highlighter.createGrammar(allocator, true, .{ .query = "" });
}
/// UCRT `_access` (the POSIX `access` symbol is not exported by the UCRT, so
/// std.c.access does not link under the msvc ABI).
extern "c" fn _access(path: [*:0]const u8, mode: c_int) c_int;

/// Alias so the Windows-only branch reads without shadowing std.c.access.
const crtAccess = _access;

fn startLanguageServer(allocator: std.mem.Allocator, io: std.Io, extensions: *extensions_mod.Runtime, path: []const u8) ?*lsp_mod.client.Client {
    const language = extensions.language(path) orelse return null;
    if (language.server.len == 0) return null;
    const uri = fileUriFor(allocator, io, path) catch return null;
    defer allocator.free(uri);
    const client = allocator.create(lsp_mod.client.Client) catch return null;
    client.* = lsp_mod.client.Client.init(allocator, uri, language.name) catch {
        allocator.destroy(client);
        return null;
    };
    const argv = allocator.dupe([]const u8, language.server) catch {
        deinitClient(client, allocator);
        return null;
    };
    defer allocator.free(argv);
    const managed = std.mem.concatWithSentinel(allocator, u8, &.{ extensions.server_bin, language.server[0] }, 0) catch {
        deinitClient(client, allocator);
        return null;
    };
    defer allocator.free(managed);
    if (@import("builtin").os.tag == .windows) {
        // UCRT exports _access, not the POSIX `access` name (std.c.access
        // therefore does not link on msvc); existence check only.
        if (std.mem.indexOfScalar(u8, language.server[0], '\\') == null and
            std.mem.indexOfScalar(u8, language.server[0], '/') == null)
        {
            if (crtAccess(managed.ptr, 0) == 0) argv[0] = managed;
        }
    } else {
        if (std.mem.indexOfScalar(u8, language.server[0], '/') == null) {
            if (std.c.access(managed, 1) == 0) argv[0] = managed;
        }
    }
    client.spawn(argv) catch |err| {
        std.debug.print("nitro: {s} language server unavailable ({s}); install {s} or configure editor.language\n", .{ language.name, @errorName(err), language.server[0] });
        deinitClient(client, allocator);
        return null;
    };
    client.initialize() catch {
        deinitClient(client, allocator);
        return null;
    };
    client.command = language.server;
    return client;
}

/// True when `client` was started from the very command `language` asks for,
/// so switching to that file is a didClose/didOpen rather than a respawn.
fn serverServes(client: *const lsp_mod.client.Client, language: extensions_mod.Language) bool {
    if (client.command.len != language.server.len) return false;
    for (client.command, language.server) |running, wanted| {
        if (!std.mem.eql(u8, running, wanted)) return false;
    }
    return true;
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

pub fn formatInputLine(
    buf: []u8,
    p99_ns: u64,
    sample_count: u64,
    photon_ms: f32,
    hz: f32,
    measured_photon_ns: u64,
    measured_samples: u64,
) []const u8 {
    // A measured submit→photon (present statistics) outranks the vblank
    // estimate; the estimate exists for hosts that cannot measure and is
    // always labeled est.
    if (measured_samples > 0 and measured_photon_ns > 0) {
        if (sample_count == 0) {
            return std.fmt.bufPrint(
                buf,
                "input-process->submit p99 n/a (n=0) | photon {d:.2}ms (measured, n={d})",
                .{ nsToMs(measured_photon_ns), measured_samples },
            ) catch buf[0..0];
        }
        return std.fmt.bufPrint(
            buf,
            "input-process->submit p99 {d:.2}ms (measured, n={d}) | photon {d:.2}ms (measured, n={d})",
            .{ nsToMs(p99_ns), sample_count, nsToMs(measured_photon_ns), measured_samples },
        ) catch buf[0..0];
    }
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
    if (stats.photon_sync_samples != 0) {
        const tail = std.fmt.bufPrint(
            buf[end..],
            " photon_measured p99={d:.2}ms(n={d})",
            .{ nsToMs(stats.photon_sync_p99_ns), stats.photon_sync_samples },
        ) catch return buf[0..end];
        end += tail.len;
        if (stats.photon_sync_misses != 0) {
            const miss_tail = std.fmt.bufPrint(
                buf[end..],
                " missed={d}",
                .{stats.photon_sync_misses},
            ) catch return buf[0..end];
            end += miss_tail.len;
        }
    }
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
    if (stats.external_reloads != 0) {
        const tail = std.fmt.bufPrint(
            buf[end..],
            " external_reloads={d}",
            .{stats.external_reloads},
        ) catch return buf[0..end];
        end += tail.len;
    }
    if (stats.idle_frames != 0) {
        const tail = std.fmt.bufPrint(
            buf[end..],
            " idle_frames={d}",
            .{stats.idle_frames},
        ) catch return buf[0..end];
        end += tail.len;
    }
    if (stats.skipped_builds != 0) {
        const tail = std.fmt.bufPrint(
            buf[end..],
            " skipped_builds={d}",
            .{stats.skipped_builds},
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
    if (w <= 0) return 1;
    const scale = @as(f32, @floatFromInt(px[0])) / @as(f32, @floatFromInt(w));
    return if (std.math.isFinite(scale) and scale > 0) scale else 1;
}

/// After device loss the renderer rebuilt every device-scoped resource.
/// Re-upload the immutable CPU outline table before the next draw.
fn recoverOutlines(
    renderer: *renderer_mod.Renderer,
    font: *const outline_mod.Font,
) !void {
    try renderer.uploadOutlines(font.curves);
}

/// Turns every `editor.bind` into a chord the platform layer can match, and
/// says out loud why any of them was dropped: a keybind that silently does
/// nothing is the worst way to learn a config has a typo.
pub fn resolveBindings(
    allocator: std.mem.Allocator,
    extensions: *extensions_mod.Runtime,
) !std.ArrayList(platform_mod.Binding) {
    var bindings: std.ArrayList(platform_mod.Binding) = .empty;
    errdefer bindings.deinit(allocator);
    for (extensions.bindings.items) |binding| {
        var parts = std.mem.splitScalar(u8, binding.keys, '+');
        var modifiers: platform_mod.c.SDL_Keymod = 0;
        var key: platform_mod.c.SDL_Keycode = 0;
        while (parts.next()) |part| {
            const name = std.mem.trim(u8, part, " ");
            if (std.ascii.eqlIgnoreCase(name, "ctrl")) {
                modifiers |= platform_mod.c.SDL_KMOD_CTRL;
            } else if (std.ascii.eqlIgnoreCase(name, "alt")) {
                modifiers |= platform_mod.c.SDL_KMOD_ALT;
            } else if (std.ascii.eqlIgnoreCase(name, "shift")) {
                modifiers |= platform_mod.c.SDL_KMOD_SHIFT;
            } else {
                const owned = try allocator.dupeZ(u8, name);
                defer allocator.free(owned);
                key = platform_mod.c.SDL_GetKeyFromName(owned);
            }
        }
        if (key == 0) {
            std.debug.print("nitro: keybind \"{s}\" names no key this system knows\n", .{binding.keys});
            continue;
        }
        // A chord without Ctrl or Alt also arrives as text input, so binding it
        // would make the key both run a command and type itself.
        if (modifiers & (platform_mod.c.SDL_KMOD_CTRL | platform_mod.c.SDL_KMOD_ALT) == 0) {
            std.debug.print("nitro: keybind \"{s}\" needs Ctrl or Alt; plain keys stay text input\n", .{binding.keys});
            continue;
        }
        var event = extensions_mod.action(binding.command);
        for (extensions.names.items, 0..) |name, i| {
            if (std.mem.eql(u8, name, binding.command)) event = .{ .extension_command = i };
        }
        if (event) |input| {
            try bindings.append(allocator, .{ .key = key, .modifiers = modifiers, .event = input, .mode = binding.mode });
        } else {
            std.debug.print("nitro: keybind \"{s}\" runs \"{s}\", which no extension or built-in defines\n", .{ binding.keys, binding.command });
        }
    }
    return bindings;
}

/// Parks the primary cursor on a find match with the selection anchor at
/// the match end, so the ordinary selection highlight (the same field a
/// mouse drag drives) renders the match. No new rendering machinery.
fn showFindMatch(h: *harness_mod.Harness, match: usize, match_len: usize) !void {
    try h.editor().cursorTo(match);
    h.editor().setSelectionAnchor(match + match_len);
    try h.refreshDisplay();
}

/// After a query edit, re-collects matches and jumps like one forward
/// navigation: the first match at or after the cursor (wrapping to the top
/// when every match sits before it), selection through `showFindMatch`. A
/// query with no matches clears the selection and moves nothing — an empty
/// query never moves the cursor.
fn findJumpAfterQueryEdit(
    h: *harness_mod.Harness,
    allocator: std.mem.Allocator,
    find: *find_mod.Find,
) !void {
    // Re-read the document per key exactly like the modal search does: the
    // rescan must see the edited query, and this is the key path, not the
    // per-frame path.
    const text = try h.editor().buffer.bytes(allocator);
    defer allocator.free(text);
    if (try find.rescan(text, @min(h.editor().cursor, text.len))) |match| {
        try showFindMatch(h, match, find.query().len);
    } else {
        h.editor().clearSelection();
        try h.refreshDisplay();
    }
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, requested_options: RunOptions) !RunStats {
    var extensions = try extensions_mod.Runtime.init(allocator);
    defer extensions.deinit();
    var options = requested_options;
    if (extensions.font_size) |size| {
        if (options.font_px == (RunOptions{}).font_px) options.font_px = size;
    }
    if (extensions.text_sharpen) |sharpen| {
        if (options.text_sharpen == (RunOptions{}).text_sharpen) options.text_sharpen = sharpen;
    }
    // -- long-lived setup --------------------------------------------------
    var platform = try platform_mod.Platform.init(allocator);
    defer platform.deinit();
    var bindings = try resolveBindings(allocator, &extensions);
    defer bindings.deinit(allocator);
    platform.bindings = bindings.items;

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
    // Idle-build audit instrument (NITRO_IDLE_AUDIT=1): disables the skip
    // but still computes the pre-layout fingerprint every frame and reports
    // any frame where it would have matched while the batch differed — the
    // signal that the state summary is incomplete. Off by default, zero
    // cost when off.
    const idle_audit = envFlag("NITRO_IDLE_AUDIT");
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
    var buffers = buffers_mod.Buffers.init(allocator);
    defer buffers.deinit();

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
    // Overlay picker (Ctrl+P files, M-x commands). Its directory scan runs
    // on a worker thread for the whole session and streams into the picker
    // through per-frame `poll` chunks, so Ctrl+P never blocks on a tree
    // walk; the scan state doubles as the session's file cache.
    var picker = picker_mod.Picker.init(allocator);
    defer picker.deinit();
    var scan = try picker_mod.FileScan.create(allocator, io, ".", true);
    defer scan.destroy();
    // Non-modal find bar (Ctrl+F). State lives in `find.zig` like the
    // picker's does; the runner owns bindings, cursor jumps and drawing.
    var find = find_mod.Find.init(allocator);
    defer find.deinit();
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
    modal.enabled = options.modal or extensions.vim;
    // What the view highlights. Recomputed after every modal key from the
    // same text the engine saw, so the highlight is byte-for-byte the range
    // an operator would consume — a selection that draws one span and deletes
    // another is worse than none.
    var visual_span: ?modal_mod.Effect.Range = null;
    const script_actions: ?[]const ScriptAction = if (options.script) |spec|
        try parseScript(allocator, spec, bindings.items)
    else
        null;
    defer if (script_actions) |actions| allocator.free(actions);
    var script_cursor: usize = 0;

    // -- per-session state -------------------------------------------------
    const vsync_hz = displayRefreshHz(&platform);
    var scroll_top: usize = 0;
    var scroll_spring = spring_mod.Spring.init(0, .{});
    // Wheel input owns a fractional pixel target. `scroll_top` remains the
    // integer cursor-follow bookkeeping value, while this target lets a
    // trackpad or high-resolution wheel glide through partial rows.
    var scroll_target_px: f32 = 0;
    var follow_cursor = true;
    var mouse_drag_active = false;
    var mouse_drag_moved = false;
    var mouse_anchor_offset: usize = 0;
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
    var highlight = try createSyntax(allocator, io, &extensions, options.file_path orelse "");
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
    // The open file loaded, but another nitro session owns writing it, so this
    // session must not run the write-ahead protocol against the same WAL.
    var read_only = false;
    // Identity of the source as this session last saw it, so a write by anyone
    // else is distinguishable from our own save.
    var source_stamp: ?persistence_mod.SourceStamp = null;
    var last_stamp_check_ns: u64 = 0;
    var external_reloads: u64 = 0;
    // Pixels the renderer last actually presented, and whether the next frame
    // must go through regardless. `idle_frames` is evidence that it works.
    var last_drawn_fingerprint: ?u64 = null;
    // Pre-layout state fingerprints of the last DRAWN frame (the skip gate)
    // and its batch fingerprint (the present gate / audit oracle).
    var last_drawn_state_fingerprint: ?u64 = null;
    var last_drawn_batch_fingerprint: ?u64 = null;
    var force_redraw = true;
    var idle_frames: u64 = 0;
    // Frames whose entire build (layout + batch + fingerprint + finish) was
    // skipped because the pre-layout state fingerprint matched the last
    // drawn frame. Zero for every scripted and benchmark run.
    var skipped_builds: u64 = 0;
    // When the next frame should begin, for display pacing.
    var next_frame_target_ns: u64 = 0;
    // A blinking caret is the only periodic redraw an untouched editor has.
    const caret_blink = extensions.caret_blink;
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

        // A file another nitro already owns still opens; only writing is off.
        journal = persistence_mod.Journal.create(
            allocator,
            io,
            path,
            loaded.base_hash,
            true,
        ) catch |err| blk: {
            if (err != error.AlreadyOpenElsewhere) return err;
            read_only = true;
            std.debug.print(
                "nitro: {s} is open in another nitro session — opened read-only\n",
                .{path},
            );
            break :blk null;
        };
        journal_noted_gen = h.editor().history.generation();
        source_stamp = persistence_mod.sourceStamp(io, path);
        // A recovered buffer differs from the bytes still on disk: pin it so
        // an explicit save can persist it, and mark the session modified so
        // the user is told to save rather than silently depending on exit.
        if (loaded.recovered) {
            if (journal) |j| j.note(&h.editor().buffer, journal_noted_gen);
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
    // How often the open file's identity is re-checked. Fast enough that an
    // agent's write lands while the user is still looking at it, slow enough
    // that the syscall never shows up in a frame budget.
    const external_check_ns: u64 = 250 * std.time.ns_per_ms;
    var lsp_client: ?*lsp_mod.client.Client = null;
    var lsp_language: ?[]const u8 = null;
    var lsp_phase: LspPhase = .initializing;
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
    if (open_path) |path| lsp_client = startLanguageServer(allocator, io, &extensions, path);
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
    // Measured submit→display-sync samples (present statistics) and the
    // newest value the overlay shows. D3D12 feeds this via GetFrameStatistics;
    // a backend without present statistics leaves the ring empty and the
    // overlay on the labeled estimate.
    var photon_ring: LatencyRing = .{};
    var last_photon_ns: u64 = 0;
    var photon_samples_seen: u64 = 0;
    var photon_scratch: [latency_window]u64 = undefined;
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
                    .resize => |size| {
                        _ = platform_mod.c.SDL_SetWindowSize(
                            sdlWindow(&platform),
                            @intCast(size[0]),
                            @intCast(size[1]),
                        );
                    },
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
        platform.bindings_enabled = !picker.open and !find.isOpen() and modal.mode != .command_line;
        platform.binding_mode = if (modal.enabled) @tagName(modal.mode) else "insert";
        const pumped = platform.pump(&events, &text_buf);
        var quit_requested = pumped.quit;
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
        var event_index = pre;
        while (event_index < events.items.len) : (event_index += 1) {
            const event = events.items[event_index];
            // A wheel gesture intentionally releases cursor-follow until the
            // next real editor action. Otherwise a cursor parked at line 0
            // would immediately cancel every downward wheel tick.
            switch (event) {
                .mouse_wheel => {},
                else => follow_cursor = true,
            }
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
                                .files, .buffers => {
                                    if (edit_controller.active() or edit_controller.reviewing() or staging.live().len != 0) {
                                        status_message = "finish or dismiss the proposed edit before switching files";
                                        continue;
                                    }
                                    while (try h.step()) {}
                                    unsaved = unsaved or h.editor().history.generation() != journal_noted_gen;
                                    if (ghost.cancel()) |id| {
                                        if (ai_client) |client| client.cancel(id);
                                    }
                                    const outcome = try openFileInSession(.{
                                        .allocator = allocator,
                                        .io = io,
                                        .path = entry.text,
                                        .buffer_index = if (kind == .buffers) @as(usize, entry.id) else null,
                                        .harness = &h,
                                        .highlight = &highlight,
                                        .buffers = &buffers,
                                        .extensions = &extensions,
                                        .journal = &journal,
                                        .unsaved = &unsaved,
                                        .lsp = &lsp_client,
                                        .lsp_language = &lsp_language,
                                        .lsp_phase = &lsp_phase,
                                        .read_only = &read_only,
                                        .source_stamp = &source_stamp,
                                        .open_path = &open_path,
                                        .open_path_owned = &open_path_owned,
                                    });
                                    switch (outcome) {
                                        .opened => {
                                            files_opened += 1;
                                            lsp_snapshot_version = -1;
                                            try extensions.invoke("file_opened", true, &h, open_path, &events, allocator);
                                            visual_span = null;
                                            _ = modal.escape(.{ .text = "", .cursor = 0 });
                                            h.editor().clearSelection();
                                            close_confirm_gen = null;
                                            scroll_top = 0;
                                            scroll_target_px = 0;
                                            follow_cursor = true;
                                            scroll_spring.snap(0);
                                            journal_noted_gen = h.editor().history.generation();
                                            // The server was just handed the
                                            // new text, so this generation is
                                            // synced; the debounce starts
                                            // clean rather than re-sending it.
                                            lsp_synced_gen = journal_noted_gen;
                                            lsp_dirty_gen = journal_noted_gen;
                                            diag_gen = 0;
                                            if (read_only) {
                                                if (open_path) |watched| {
                                                    if (try retakeForeground(allocator, io, &h, highlight, &journal, &journal_noted_gen, &unsaved, &read_only, &source_stamp, watched)) |recovered| {
                                                        status_message = if (recovered)
                                                            "recovered unsaved work from the file's previous session"
                                                        else
                                                            "lock released — editing enabled";
                                                    } else {
                                                        status_message = "opened read-only — another nitro session owns this file";
                                                    }
                                                }
                                            }
                                        },
                                        .already_open => {},
                                        .failed => status_message = "could not open that file",
                                    }
                                },
                                .commands => {
                                    palette_runs += 1;
                                    if (entry.id >= palette_mod.commands.len) {
                                        const index = entry.id - palette_mod.commands.len;
                                        if (index < extensions.names.items.len) {
                                            try extensions.invoke(extensions.names.items[index], false, &h, open_path, &events, allocator);
                                            status_message = extensions.notification();
                                        }
                                        continue;
                                    }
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
                                        .open_buffers => try events.append(allocator, .picker_buffers),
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
                    .mouse_button_down, .mouse_button_up, .mouse_motion, .mouse_wheel => {},
                    else => {},
                }
                continue;
            }
            // An open find bar owns the keyboard the same way, one notch
            // below the picker (the two are exclusive: opening either
            // closes the other): text edits the query and the document is
            // untouched — typing never inserts into the buffer. Enter walks
            // to the next match and Up to the previous one (Shift+Enter is
            // not distinguishable through the key map, so Up — vim's k —
            // stands in), Escape and Ctrl+F close, and nothing reaches the
            // harness.
            if (find.isOpen()) {
                status_message = "";
                switch (event) {
                    .insert_text => |text| {
                        try find.insertText(text);
                        try findJumpAfterQueryEdit(&h, allocator, &find);
                    },
                    .backspace => {
                        try find.backspace();
                        try findJumpAfterQueryEdit(&h, allocator, &find);
                    },
                    .newline => {
                        if (find.next(h.editor().cursor)) |match| {
                            try showFindMatch(&h, match, find.query().len);
                        }
                    },
                    .cursor_up => {
                        if (find.prev(h.editor().cursor)) |match| {
                            try showFindMatch(&h, match, find.query().len);
                        }
                    },
                    .completion_dismiss, .palette => find.close(),
                    .find_open => find.close(),
                    .mouse_button_down, .mouse_button_up, .mouse_motion, .mouse_wheel => {},
                    else => {},
                }
                continue;
            }
            // Modal editing owns the keyboard in every mode but insert,
            // where only Escape is special. The picker and the find bar
            // above win over both: an open overlay is the innermost thing
            // focused.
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
                            const command = std.mem.trim(u8, modal.commandText(), " \t");
                            if (std.mem.eql(u8, command, "bn") or std.mem.eql(u8, command, "bnext") or std.mem.eql(u8, command, "bp") or std.mem.eql(u8, command, "bprevious")) {
                                const previous = command[1] == 'p';
                                _ = modal.commandSubmit();
                                if (buffers.items.items.len > 0) {
                                    try events.append(allocator, .picker_buffers);
                                    if (previous) for (1..buffers.items.items.len) |_| {
                                        try events.append(allocator, .cursor_down);
                                    };
                                    try events.append(allocator, .newline);
                                }
                                continue;
                            }
                            if (std.mem.eql(u8, command, "buffers") or std.mem.eql(u8, command, "ls")) {
                                _ = modal.commandSubmit();
                                try events.append(allocator, .picker_buffers);
                                continue;
                            }
                            var extension_ran = false;
                            for (extensions.names.items) |name| {
                                if (std.mem.eql(u8, name, command)) {
                                    try extensions.invoke(name, false, &h, open_path, &events, allocator);
                                    status_message = extensions.notification();
                                    extension_ran = true;
                                    break;
                                }
                            }
                            if (extension_ran) {
                                _ = modal.commandSubmit();
                                continue;
                            }
                            const text = try h.editor().buffer.bytes(allocator);
                            defer allocator.free(text);
                            try applyModalEffect(&h, try modal.submit(.{ .text = text, .cursor = h.editor().cursor, .anchor = h.editor().selection_anchor }), requests);
                        } else {
                            try h.push(.cursor_down);
                        }
                    },
                    else => consumed = false,
                }
                if (consumed) continue;
            }
            switch (event) {
                .mouse_button_down => |mouse| {
                    if (mouse.button != platform_mod.c.SDL_BUTTON_LEFT or
                        modal.mode == .command_line or
                        edit_controller.active() or edit_controller.reviewing() or
                        ghost.visible() or staging.live().len != 0) continue;
                    const scale = windowScale(&platform);
                    const px = mouse.x * scale;
                    const py = mouse.y * scale;
                    const current_display = h.display();
                    const current_px = platform.pixelSize();
                    const current_content_h = contentHeightPx(current_px[1], layout_font_px);
                    const line = documentLineAtY(
                        py,
                        scroll_spring.value,
                        layout_font_px,
                        current_display.lines.len,
                        current_content_h,
                    ) orelse continue;
                    const offset = current_display.line_offsets[line] +
                        try byteOffsetAtX(&font, current_display.lines[line], px - content_left_px * scale);
                    try h.editor().cursorTo(offset);
                    h.editor().clearSelection();
                    try h.refreshDisplay();
                    mouse_anchor_offset = offset;
                    mouse_drag_active = true;
                    mouse_drag_moved = false;
                    visual_span = null;
                },
                .mouse_motion => |mouse| {
                    if (!mouse_drag_active) continue;
                    const scale = windowScale(&platform);
                    const px = mouse.x * scale;
                    const py = mouse.y * scale;
                    const current_display = h.display();
                    const current_px = platform.pixelSize();
                    const current_content_h = contentHeightPx(current_px[1], layout_font_px);
                    const line = documentLineAtY(
                        py,
                        scroll_spring.value,
                        layout_font_px,
                        current_display.lines.len,
                        current_content_h,
                    ) orelse continue;
                    const offset = current_display.line_offsets[line] +
                        try byteOffsetAtX(&font, current_display.lines[line], px - content_left_px * scale);
                    if (offset != h.editor().cursor) {
                        if (!mouse_drag_moved) {
                            h.editor().setSelectionAnchor(mouse_anchor_offset);
                            mouse_drag_moved = true;
                            if (modal.enabled) modal.mode = .visual;
                        }
                        try h.editor().cursorTo(offset);
                        try h.refreshDisplay();
                        visual_span = null;
                    }
                },
                .mouse_button_up => |mouse| {
                    if (mouse.button == platform_mod.c.SDL_BUTTON_LEFT) mouse_drag_active = false;
                },
                .mouse_wheel => |wheel| {
                    const current_px = platform.pixelSize();
                    const current_line_h = lineHeight(layout_font_px);
                    const current_content_h = contentHeightPx(current_px[1], layout_font_px);
                    const line_count = h.display().lines.len;
                    // SDL's positive y means away from the user, i.e. scroll
                    // the document toward its beginning. Three rows per wheel
                    // tick matches the established cursor-follow margin.
                    scroll_target_px = wheelScrollTarget(
                        scroll_target_px,
                        wheel.y,
                        current_line_h,
                        current_content_h,
                        line_count,
                    );
                    scroll_top = if (current_line_h > 0)
                        @intFromFloat(@floor(scroll_target_px / current_line_h))
                    else
                        0;
                    follow_cursor = false;
                },
                .palette => {
                    // Overlays are exclusive: the palette replaces the bar.
                    find.close();
                    const entries = try allocator.alloc(picker_mod.Entry, palette_mod.commands.len + extensions.names.items.len);
                    defer allocator.free(entries);
                    for (palette_mod.commands, 0..) |command, i| {
                        entries[i] = .{
                            .text = command.name,
                            .detail = command.binding,
                            .id = @intFromEnum(command.action),
                        };
                    }
                    for (extensions.names.items, palette_mod.commands.len..) |name, i| entries[i] = .{ .text = name, .detail = "extension", .id = @intCast(i) };
                    try picker.show(.commands, entries);
                },
                .extension_command => |index| {
                    if (index < extensions.names.items.len) {
                        try extensions.invoke(extensions.names.items[index], false, &h, open_path, &events, allocator);
                        status_message = extensions.notification();
                    }
                },
                .picker_buffers => {
                    find.close();
                    var entries: std.ArrayList(picker_mod.Entry) = .empty;
                    defer entries.deinit(allocator);
                    for (buffers.items.items, 0..) |buffer, i| {
                        const detail: []const u8 = if (buffer.read_only)
                            (if (buffer.modified) "[+] read-only" else "read-only")
                        else if (buffer.modified) "[+]" else "open";
                        try entries.append(allocator, .{ .text = buffer.path orelse "[untitled]", .detail = detail, .id = @intCast(i) });
                    }
                    try picker.show(.buffers, entries.items);
                },
                .picker_files => {
                    find.close();
                    // A failed scan retries on the next open; a scan in
                    // flight or a completed cache is never restarted — the
                    // old synchronous cache's semantics.
                    scan.retry();
                    if (scan.complete()) {
                        // Temporary: `show` copies what it keeps.
                        const paths = scan.paths();
                        const entries = try allocator.alloc(picker_mod.Entry, paths.len);
                        defer allocator.free(entries);
                        for (paths, 0..) |path, i| entries[i] = .{ .text = path };
                        try picker.show(.files, entries);
                    } else {
                        // Still scanning (or failed): open empty and let the
                        // count slot carry the scan status while `poll`
                        // streams the cache in.
                        try picker.showScanning();
                    }
                },
                .find_open => {
                    // Toggle, like the picker's Ctrl+P: open with a fresh
                    // query, or close and keep the current match selected.
                    if (find.isOpen()) {
                        find.close();
                    } else {
                        find.open();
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

        // -- 2.9 follow the file -------------------------------------------
        // Anyone may write the open file: another nitro, an agent, a formatter,
        // `git checkout`. The buffer follows it rather than asking, because a
        // prompt here interrupts the user for a change they arranged. One stat
        // on a timer, never a read, unless the identity actually moved.
        if (open_path) |watched| {
            if (frame_start -| last_stamp_check_ns >= external_check_ns) {
                last_stamp_check_ns = frame_start;
                const current = persistence_mod.sourceStamp(io, watched);
                const moved = if (current) |now_stamp|
                    source_stamp == null or !now_stamp.eql(source_stamp.?)
                else
                    false;
                // A staged or reviewed AI edit owns the document's presentation;
                // adopting underneath it would rebase hunks onto text they were
                // never computed against. Leave the stamp alone and retry later.
                const busy = edit_controller.active() or edit_controller.reviewing() or staging.live().len != 0;
                if (moved and !busy) {
                    source_stamp = current;
                    if (ghost.cancel()) |id| {
                        if (ai_client) |client| client.cancel(id);
                    }
                    switch (adoptExternalChange(allocator, io, &h, highlight, journal, watched)) {
                        .reloaded => {
                            external_reloads += 1;
                            visual_span = null;
                            close_confirm_gen = null;
                            journal_noted_gen = h.editor().history.generation();
                            // The buffer now IS the file: nothing to save, and
                            // the server needs the new text like any other edit.
                            unsaved = false;
                            status_message = "file changed on disk — reloaded (Ctrl+Z restores your version)";
                        },
                        .unchanged => {},
                        .failed => status_message = "the file changed on disk but could not be re-read",
                    }
                }
                // A file-backed read-only buffer (another session owned the
                // lock at open) retakes the lock on this same tick: whether
                // the lock is free is decided by one cheap attempt — a live
                // owner denies it, a dead one's flock is gone. On retake the
                // buffer is back on the file and editing re-enables; the
                // cleared `read_only` makes the message fire exactly once.
                if (read_only and !busy) {
                    if (try retakeForeground(allocator, io, &h, highlight, &journal, &journal_noted_gen, &unsaved, &read_only, &source_stamp, watched)) |recovered| {
                        visual_span = null;
                        status_message = if (recovered)
                            "recovered unsaved work from the file's previous session"
                        else
                            "lock released — editing enabled";
                    }
                }
            }
        }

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
        quit_requested = quit_requested or quit_command;
        quit_command = false;
        const active_generation = h.editor().history.generation();
        if (active_generation != journal_noted_gen) {
            if (journal) |j| j.note(&h.editor().buffer, active_generation);
            journal_noted_gen = active_generation;
            unsaved = true;
        }
        if (do_save and journal == null) {
            quit_requested = false;
            status_message = if (read_only)
                "another nitro session owns this file — close it there to save here"
            else
                "this buffer has no file path";
        }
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
                    if (open_path) |p| source_stamp = persistence_mod.sourceStamp(io, p);
                    try extensions.invoke("file_saved", true, &h, open_path, &events, allocator);
                } else |err| {
                    quit_requested = false;
                    status_message = "save failed — buffer remains open";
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
                const dirty = unsaved or buffers.modified();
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
            if (options.max_frames != null or closeDecision(unsaved or buffers.modified(), close_confirm_gen, active_generation) != .warn) break;
            close_confirm_gen = active_generation;
            status_message = "unsaved buffers — save them or close again to discard";
        }
        // A save with no journal was already answered above, with the reason
        // that actually applies: no path, or another session owning the file.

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
        const max_scroll_px = @max(
            0.0,
            @as(f32, @floatFromInt(display.lines.len)) * line_h_px - content_h_px,
        );
        scroll_target_px = std.math.clamp(scroll_target_px, 0.0, max_scroll_px);
        const target_top = if (line_h_px > 0)
            @as(usize, @intFromFloat(@floor(scroll_target_px / line_h_px)))
        else
            0;
        if (follow_cursor) {
            const followed_top = clampScroll(
                target_top,
                display.cursor_line,
                visible_rows,
                display.lines.len,
                scroll_margin_lines,
            );
            scroll_top = followed_top;
            if (followed_top != target_top) scroll_target_px = @as(f32, @floatFromInt(followed_top)) * line_h_px;
        } else {
            scroll_top = target_top;
        }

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

        // -- 3.2 background picker scan -------------------------------------
        // Drain whatever the worker merged this frame and append it to the
        // picker (harmless while it is closed: `show` rebuilds the list on
        // open, and an open picker re-ranks around its current query and
        // re-anchored selection). Every frame, so the cache fills while the
        // user works.
        if (try scan.poll()) |fresh| {
            const entries = try arena.alloc(picker_mod.Entry, fresh.len);
            for (fresh, 0..) |path, i| entries[i] = .{ .text = path };
            try picker.appendEntries(entries);
        }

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
        const block_cursor = blockCaretEnabled(modal.enabled, modal.mode);
        const primary_cursor_width = caretWidth(
            &font,
            cursor_line_text,
            display.cursor_col,
            block_cursor,
        );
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
                scroll_target_px = @as(f32, @floatFromInt(scroll_top)) * line_h_px;
            }
        }
        const scroll_y_target = scroll_target_px;

        // -- 5.1 LSP sync + diagnostics --------------------------------------
        // Everything here is non-blocking: poll() drains an SPSC ring,
        // changeDocument only queues a wire copy. The didChange debounce
        // waits for ~300ms of mutation silence after a generation bump so
        // clangd sees settled documents, not every keystroke.
        // A dead server (EOF, broken pipe, failed dispatch reply) stops all
        // syncing and polling for the rest of the run — no respawn attempts.
        if (lsp_client) |c| {
            if (!c.server_alive) {
                // Say it once, on the transition. The server's own stderr is
                // silenced so it cannot scribble over the editor, so name the
                // command that reproduces the failure with that output on.
                if (lsp_phase != .failed and c.command.len != 0) {
                    std.debug.print(
                        "nitro: {s} stopped responding; run `nitro lsp-check {s}` to see why\n",
                        .{ c.command[0], open_path orelse "FILE" },
                    );
                    status_message = "language server stopped — editing continues without it";
                }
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
        // One blink evaluation per frame: the summary below and the caret
        // draw must agree, or the pre-layout fingerprint misses exactly the
        // frames the caret toggles.
        const blink_visible_now = blinkVisible(
            (nowNs(io) -| blink_reset_ns) / std.time.ns_per_ms,
            caret_blink,
        );
        // -- 5.2 pre-layout state fingerprint -------------------------------
        // Complete, microsecond summary of everything the build below
        // consumes. Everything it names was stepped or polled ABOVE this
        // point (input, stream/staging, ghost, file-follow, persistence,
        // highlight feed, picker scan, LSP sync, springs/animator/ghost
        // stepping), so skipping the build still lets external work advance.
        // When it matches the last DRAWN frame the batch would be identical,
        // and the entire build (layout, batch, fingerprintExcluding, finish)
        // is skipped. Bias is omit-safe: a missing field costs one build, a
        // false match costs a stale screen.
        var state_scan_status_buf: [64]u8 = undefined;
        const hl_tokens_snapshot = highlight.tokens() orelse &.{};
        const state_fingerprint = stateFingerprint(.{
            .display_generation = display.generation,
            .history_generation = h.editor().history.generation(),
            .cursor_line = display.cursor_line,
            .cursor_col = display.cursor_col,
            .cursors = display.cursors,
            .selection = if (display.selection) |raw|
                modal_mod.Effect.Range{ .start = raw.start, .end = raw.end }
            else
                null,
            .line_count = display.lines.len,
            .modal_enabled = modal.enabled,
            .modal_mode = modal.mode,
            .modal_count = modal.count,
            .modal_search_direction = if (modal.search_direction) |forward|
                (if (forward) 1 else 2)
            else
                0,
            .command_text = modal.commandText(),
            .visual_span = visual_span,
            .window_width = px_size[0],
            .window_height = px_size[1],
            .layout_font_px = layout_font_px,
            .zoom_bits = @bitCast(options.zoom),
            .scroll_value_bits = @bitCast(scroll_spring.value),
            .scroll_target_bits = @bitCast(scroll_spring.target),
            .cursor_x_value_bits = @bitCast(cursor_x_spring.value),
            .cursor_x_target_bits = @bitCast(cursor_x_spring.target),
            .cursor_y_value_bits = @bitCast(cursor_y_spring.value),
            .cursor_y_target_bits = @bitCast(cursor_y_spring.target),
            .blink_visible = blink_visible_now,
            .composition = platform.composition.text,
            .animator_spans = animator.active(),
            .ghost_phase = ghost.phase,
            .ghost_request_id = ghost.request_id,
            .ghost_base_generation = ghost.base_generation,
            .ghost_at = ghost.at,
            .ghost_len = ghost.text.items.len,
            .ghost_opacity_bits = @bitCast(ghost.opacity.value),
            .edit_active = edit_controller.active(),
            .edit_request_id = edit_controller.request_id,
            .edit_revisions = edit_controller.revisions,
            .edit_in_review = edit_controller.reviewing(),
            .edit_selected_hunk = edit_controller.selected_hunk,
            .edit_hunks = edit_controller.hunks[0..edit_controller.hunkCount()],
            .staged_present = staged_edit != null,
            .stream_revealed = stream_revealed,
            .staging_live = staging.live(),
            .tokens_ptr = @intFromPtr(hl_tokens_snapshot.ptr),
            .tokens_len = hl_tokens_snapshot.len,
            .diag_ptr = @intFromPtr(diag_spans.ptr),
            .diag_len = diag_spans.len,
            .diag_gen = diag_gen,
            .lsp_snapshot_version = lsp_snapshot_version,
            .picker_open = picker.open,
            .picker_kind = picker.kind,
            .picker_selected = picker.selected,
            .picker_scroll = picker.scroll,
            .picker_ranked_len = picker.ranked.items.len,
            .picker_entries_len = picker.entries.items.len,
            .picker_query = picker.query.items,
            .scan_cache_len = scan.paths().len,
            .scan_cache_generation = scan.cache_generation,
            .scan_failed = scan.failed,
            .scan_capped = scan.capped,
            .scan_status = scan.statusText(&state_scan_status_buf),
            .find_open = find.isOpen(),
            .find_query = find.query(),
            .find_current = find.currentIndex() orelse 0,
            .find_total = find.matchCount(),
            .open_path = open_path orelse "",
            .status_message = status_message,
            .unsaved = unsaved,
            .read_only = read_only,
            .journal_present = journal != null,
            .source_stamp = source_stamp,
        });
        // While a streamed edit animates, its per-run scale springs step
        // below the summary's reach; the gate stands down until the
        // controller settles instead of fingerprinting every run.
        const edit_animating = edit_controller.active() and !edit_controller.settled();
        if (!idle_audit and
            options.max_frames == null and
            !pumped.resized and
            !force_redraw and
            !edit_animating and
            last_drawn_state_fingerprint != null and
            last_drawn_state_fingerprint.? == state_fingerprint)
        {
            skipped_builds += 1;
            idle_frames += 1;
            platform.idle_wait_ms = idleWaitMs(
                nowNs(io),
                blink_reset_ns,
                last_stamp_check_ns,
                external_check_ns,
                caret_blink,
            );
            continue;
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

        // Secondary carets are committed-document geometry. A staged,
        // ghost, or review presentation has a different line map, so its
        // byte columns are intentionally not drawn until the presentation
        // returns to the committed display. The primary caret below retains
        // its spring/blink/IME behavior.
        if (display.cursors.len > 1 and staged_window == null and
            ghost_window == null and !edit_controller.reviewing())
        {
            for (display.cursors[1..]) |cursor| {
                if (cursor.line < visible.first or
                    cursor.line >= visible.first + visible.count or
                    cursor.line >= display.lines.len) continue;
                const cursor_line = display.lines[cursor.line];
                var col = @min(cursor.col, cursor_line.len);
                // Cursor-producing APIs promise codepoint alignment. Keep
                // rendering defensive if a malformed display reaches here:
                // never hand a partial UTF-8 sequence to shape.decode.
                while (col > 0 and col < cursor_line.len and
                    (cursor_line[col] & 0xC0) == 0x80) col -= 1;
                const secondary_prefix_cps = try shape.decode(arena, cursor_line[0..col]);
                const x = content_left_px + (try shape.runWidth(&font, secondary_prefix_cps, &.{}));
                const secondary_cursor_width = caretWidth(
                    &font,
                    cursor_line,
                    col,
                    block_cursor,
                );
                batcher.quad(
                    .{
                        .x = x,
                        .y = lineTopY(cursor.line, scroll_spring.value, layout_font_px),
                        .w = secondary_cursor_width,
                        .h = line_h_px,
                    },
                    cursor_color,
                );
            }
        }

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
        if (blink_visible_now) {
            batcher.quad(
                .{ .x = caret.x, .y = caret.y, .w = primary_cursor_width, .h = line_h_px },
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

        // -- 9b. status bar --------------------------------------------------
        // Drawn after the document content so it always wins the bottom strip,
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
                // A read-only buffer has no journal but its edits are still
                // real and still unsaved — more urgent to flag, not less.
                .modified = unsaved and (journal != null or read_only),
                .read_only = read_only,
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
                std.fmt.bufPrint(&command_buf, "{s}{s}", .{ if (modal.search_direction) |forward| (if (forward) "/" else "?") else ":", modal.commandText() }) catch ":"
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
            var scan_status_buf: [64]u8 = undefined;
            // While the file scan is the news — scanning, failed, capped —
            // its status replaces the "{matches}/{entries}" count.
            const scan_status: ?[]const u8 =
                if (picker.kind == .files) scan.statusText(&scan_status_buf) else null;
            const total = if (picker.kind == .files) scan.paths().len else picker.entries.items.len;
            const counts = scan_status orelse (std.fmt.bufPrint(&count_buf, "{d}/{d}", .{
                picker.matchCount(),
                total,
            }) catch "");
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

        // -- 9c-bis. non-modal find bar (Ctrl+F) ----------------------------
        // A one-line bar sitting directly on top of the status bar, styled
        // with the picker's overlay colors and drawn outside the content
        // scissor so a scrolled document cannot clip it. Query on the left
        // under a `/` prompt (the modal search's own glyph), the match
        // status on the right; the caret never blinks, like the picker's.
        if (find.isOpen()) {
            const viewport_w: f32 = @floatFromInt(px_size[0]);
            const bar_height = statusBarHeightPx(layout_font_px);
            const bar_top = statusBarTopPx(px_size[1], layout_font_px) - bar_height;
            const bar_pad: f32 = 10;

            batcher.quad(
                .{ .x = -1, .y = bar_top - 1, .w = viewport_w + 2, .h = bar_height + 2 },
                picker_border_color,
            );
            batcher.quad(
                .{ .x = 0, .y = bar_top, .w = viewport_w, .h = bar_height },
                picker_panel_color,
            );

            const text_x = content_left_px + bar_pad;
            const baseline = bar_top + baselineOffset(layout_font_px);
            const prompt_w = try drawText(arena, &batcher, &font, "/ ", text_x, baseline, picker_prompt_color);
            const query_w = try drawText(arena, &batcher, &font, find.query(), text_x + prompt_w, baseline, text_color);
            batcher.quad(
                .{
                    .x = text_x + prompt_w + query_w + 1,
                    .y = bar_top + 3,
                    .w = cursor_width_px,
                    .h = statusBarHeightPx(layout_font_px) - 6,
                },
                cursor_color,
            );
            var find_status_buf: [48]u8 = undefined;
            const find_status = find.statusText(&find_status_buf);
            if (find_status.len != 0) {
                const status_cps = try shape.decode(arena, find_status);
                const status_w = try shape.runWidth(&font, status_cps, &.{});
                _ = try drawText(
                    arena,
                    &batcher,
                    &font,
                    find_status,
                    @max(text_x + prompt_w + query_w + 4 * cursor_width_px, viewport_w - content_left_px - bar_pad - status_w),
                    baseline,
                    picker_detail_color,
                );
            }
        }

        // -- 9d. latency overlay (drawn LAST) --------------------------------
        // Bracketed so the idle check can ignore it: this readout reports the
        // cost of drawing, so it changes every time it is drawn and would keep
        // the editor awake forever describing its own redraws. Drawing it
        // last also means its digit changes cannot shift the curve-table
        // offsets of any later glyph job — the excluded range is the frame
        // tail, so those shifts stay inside it instead of desyncing the
        // batch fingerprint (and the pre-layout state fingerprint) with
        // changes that alter no visible pixel.
        const overlay_from = batcher.mark();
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
                last_photon_ns,
                @intCast(photon_ring.len),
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

        const overlay_to = batcher.mark();
        // -- 10. analytic compute + submit ----------------------------------
        const fingerprint = batcher.fingerprintExcluding(overlay_from, overlay_to);
        const batch = try batcher.finish();
        // Idle-build audit: the summary matched the last drawn frame yet the
        // batch differs, so the state fingerprint is missing an input the
        // build consumes. Loud, once per offending frame; off by default.
        if (idle_audit and
            last_drawn_state_fingerprint != null and
            last_drawn_state_fingerprint.? == state_fingerprint and
            last_drawn_batch_fingerprint != null and
            last_drawn_batch_fingerprint.? != fingerprint)
        {
            std.debug.print(
                "idle audit: pre-fp match but batch differs — incomplete state fingerprint (frame {d}) ops={d} glyphs={d} verts={d}\n",
                .{ frames, batch.ops.len, batch.glyphs.len, batch.vertices.len },
            );
        }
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
        // An interactive session that would draw exactly what is already on
        // screen draws nothing at all, and blocks in the next pump instead of
        // spinning. A scripted or benchmark run always draws: its frame count
        // and captures are the measurement. A resize or a device-loss recovery
        // forces one through, because then the swapchain images are new even
        // when the batch is not.
        const must_draw = options.max_frames != null or
            pumped.resized or
            force_redraw or
            last_drawn_fingerprint == null or
            last_drawn_fingerprint.? != fingerprint;
        force_redraw = false;
        if (!must_draw) {
            idle_frames += 1;
            platform.idle_wait_ms = idleWaitMs(
                nowNs(io),
                blink_reset_ns,
                last_stamp_check_ns,
                external_check_ns,
                caret_blink,
            );
            continue;
        }
        platform.idle_wait_ms = 0;
        last_drawn_fingerprint = fingerprint;
        last_drawn_state_fingerprint = state_fingerprint;
        last_drawn_batch_fingerprint = fingerprint;
        if (options.capture_path != null) renderer.requestCaptureFrame(options.capture_frame orelse (if (options.max_frames) |max| max - 1 else 0));
        if (renderer.draw(batch, clear_color)) |_| {} else |err| {
            meter.onDrop();
            switch (err) {
                // Device loss was recovered internally; device buffers died
                // with the old device. Drop this frame and restore the
                // immutable outline table before continuing.
                error.DeviceLost => {
                    try recoverOutlines(&renderer, &font);
                    force_redraw = true;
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
        const frame_stats = renderer.stats();
        const submit_end_ns = frame_stats.submit_end_ns;
        const frame_end = nowNs(io);
        frames += 1;
        frame_ring.record(frame_end - frame_start);
        if (meter.onSubmit(submit_end_ns)) |delta| input_ring.record(delta);
        // Fresh measured submit→photon: the renderer keeps the newest value
        // sticky and bumps a cumulative counter; the counter delta is the
        // one-sample-per-measurement record trigger.
        if (frame_stats.present_sync_samples != photon_samples_seen) {
            photon_samples_seen = frame_stats.present_sync_samples;
            if (frame_stats.present_sync_ns != 0) {
                photon_ring.record(frame_stats.present_sync_ns);
                last_photon_ns = frame_stats.present_sync_ns;
            }
        }

        // Pace the next frame to the display. MAILBOX never blocks the
        // presenter, so an animation — a moving caret, a blink, an insert
        // expanding — otherwise renders as fast as the GPU allows: hundreds of
        // frames for every one the monitor can show. Waiting out the rest of
        // the refresh period costs no input latency, because input returns from
        // the wait immediately; it only stops us drawing frames nobody sees.
        platform.idle_wait_ms = if (options.max_frames != null)
            0
        else
            paceFrame(&next_frame_target_ns, frame_end, refreshPeriodNs(vsync_hz));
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
    const photon_p = ringPercentiles(&photon_ring, &photon_scratch);
    const analytic = renderer.analyticStats();
    const bindless = renderer.bindlessStats();
    const output = renderer.outputStats();
    const final_stats = renderer.stats();
    const stats: RunStats = .{
        .frames = frames,
        .frame_p50_ns = frame_p.p50_ns,
        .frame_p99_ns = frame_p.p99_ns,
        .frame_max_ns = frame_p.max_ns,
        .input_process_to_submit_p99_ns = input_p.p99_ns,
        .input_sample_count = @intCast(input_ring.len),
        .vsync_hz = vsync_hz,
        .photon_sync_p99_ns = photon_p.p99_ns,
        .photon_sync_samples = @intCast(photon_ring.len),
        .photon_sync_misses = final_stats.present_sync_misses,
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
        .external_reloads = external_reloads,
        .idle_frames = idle_frames,
        .skipped_builds = skipped_builds,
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

test "mouse document hit testing ignores chrome and clamps lines" {
    try testing.expectEqual(@as(?usize, null), documentLineAtY(100, 0, 20, 10, 660));
    try testing.expectEqual(@as(?usize, 0), documentLineAtY(106, 0, 20, 10, 660));
    try testing.expectEqual(@as(?usize, 2), documentLineAtY(170, 14, 20, 10, 660));
    try testing.expectEqual(@as(?usize, 9), documentLineAtY(700, 0, 20, 10, 660));
}

test "a running server is reused for its own language and replaced otherwise" {
    const a = testing.allocator;
    var runtime = try extensions_mod.Runtime.initWithConfig(a, false);
    defer runtime.deinit();
    var client = try lsp_mod.client.Client.init(a, "file:///tmp/one.c", "c");
    defer client.deinit();
    // Nothing spawned this client, so it claims no command and serves nothing.
    try testing.expect(!serverServes(&client, runtime.language("other.c").?));
    client.command = runtime.language("one.c").?.server;
    try testing.expect(serverServes(&client, runtime.language("other.c").?));
    // clangd covers C++ too, so that switch keeps the same process...
    try testing.expect(serverServes(&client, runtime.language("other.cpp").?));
    // ...while a different server means a restart.
    try testing.expect(!serverServes(&client, runtime.language("other.py").?));
    // A prefix of the same argv is not the same command.
    client.command = runtime.language("other.py").?.server[0..1];
    try testing.expect(!serverServes(&client, runtime.language("other.py").?));
}

test "frame pacing holds one refresh period per frame and never banks a debt" {
    try testing.expectEqual(@as(u64, 8_333_333), refreshPeriodNs(120));
    try testing.expectEqual(@as(u64, 16_666_666), refreshPeriodNs(60));
    // An unusable refresh rate disables pacing rather than inventing one.
    for ([_]f32{ 0, 1, -60, 2000, std.math.nan(f32), std.math.inf(f32) }) |bad| {
        try testing.expectEqual(@as(u64, 0), refreshPeriodNs(bad));
    }

    const period = refreshPeriodNs(120);
    const start: u64 = 1_000_000_000;
    var target: u64 = 0;
    // First frame: nothing to catch up to, so the target is one period out.
    try testing.expectEqual(@as(i32, 8), paceFrame(&target, start, period));
    try testing.expectEqual(start + period, target);

    // On schedule: the frame began at the target and spent 400us working, so
    // the wait is the REST of the period, not another whole one. Pacing off
    // the frame's own duration (which contains the previous wait) is what would
    // double the rate, so this is the case that matters.
    const work: u64 = 400_000;
    var now = target + work;
    try testing.expectEqual(@as(i32, 7), paceFrame(&target, now, period));
    try testing.expectEqual(start + 2 * period, target);

    // A frame that used the whole period waits not at all...
    now = target + period;
    try testing.expectEqual(@as(i32, 0), paceFrame(&target, now, period));
    // ...and one that fell far behind re-bases instead of owing free frames.
    now = target + 10 * period;
    try testing.expectEqual(@as(i32, 8), paceFrame(&target, now, period));
    try testing.expectEqual(now + period, target);

    // A very slow display cannot stall the loop past the idle timeout.
    var slow: u64 = 0;
    try testing.expectEqual(@as(i32, 16), paceFrame(&slow, start, refreshPeriodNs(10)));
    // No usable period means no pacing at all.
    var unused: u64 = 0;
    try testing.expectEqual(@as(i32, 0), paceFrame(&unused, start, 0));
    try testing.expectEqual(@as(u64, 0), unused);
}

test "changedRange narrows to the edit and never splits a codepoint" {
    // A pure append touches only the tail.
    var r = changedRange("abc", "abcdef");
    try testing.expectEqual(@as(usize, 3), r.start);
    try testing.expectEqual(@as(usize, 3), r.old_end);
    try testing.expectEqual(@as(usize, 6), r.new_end);
    // A pure prefix insert touches only the head.
    r = changedRange("abc", "xabc");
    try testing.expectEqual(@as(usize, 0), r.start);
    try testing.expectEqual(@as(usize, 0), r.old_end);
    try testing.expectEqual(@as(usize, 1), r.new_end);
    // One changed word in the middle of a line: neither end moves.
    r = changedRange("return 1\n", "return 2\n");
    try testing.expectEqual(@as(usize, 7), r.start);
    try testing.expectEqual(@as(usize, 8), r.old_end);
    try testing.expectEqual(@as(usize, 8), r.new_end);
    // Deletion to nothing.
    r = changedRange("gone", "");
    try testing.expectEqual(@as(usize, 0), r.start);
    try testing.expectEqual(@as(usize, 4), r.old_end);
    try testing.expectEqual(@as(usize, 0), r.new_end);
    // Identical inputs describe an empty range.
    r = changedRange("same", "same");
    try testing.expectEqual(r.start, r.old_end);
    try testing.expectEqual(r.start, r.new_end);
    // The naive common prefix of "aé" and "aè" stops INSIDE the two-byte
    // codepoint (they share the leading 0xC3); the range must back up to the
    // character start or the rope would be handed a broken codepoint.
    r = changedRange("a\u{e9}", "a\u{e8}");
    try testing.expectEqual(@as(usize, 1), r.start);
    try testing.expectEqual(@as(usize, 3), r.old_end);
    try testing.expectEqual(@as(usize, 3), r.new_end);
}

test "an external write is adopted as one transaction that undo can reverse" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &directory);
    const path = try std.mem.concat(a, u8, &.{ directory[0..len], "/watched.txt" });
    defer a.free(path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "watched.txt", .data = "def hello():\n    return 1\n" });

    var h = harness_mod.Harness.init(a);
    defer h.deinit();
    var syntax = try highlight_mod.Highlighter.create(a, false);
    defer syntax.destroy();
    syntax.observe(h.editor());
    try h.editor().insertText("def hello():\n    return 1\n");
    try h.refreshDisplay();
    // Local, unsaved work: the thing the reload is allowed to replace.
    try h.editor().cursorTo(4);
    try h.editor().insertText("LOCAL ");
    const edited = try h.editor().buffer.bytes(a);
    defer a.free(edited);

    const stamp = persistence_mod.sourceStamp(testing.io, path);
    try testing.expect(stamp != null);

    // Someone else rewrites the file.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "watched.txt", .data = "def hello():\n    return 2\n" });
    try testing.expectEqual(ReloadOutcome.reloaded, adoptExternalChange(a, testing.io, &h, syntax, null, path));
    const adopted = try h.editor().buffer.bytes(a);
    defer a.free(adopted);
    try testing.expectEqualStrings("def hello():\n    return 2\n", adopted);

    // No prompt, but nothing is lost either: one undo is the user's version.
    try testing.expect(try h.editor().undo());
    const restored = try h.editor().buffer.bytes(a);
    defer a.free(restored);
    try testing.expectEqualStrings(edited, restored);

    // Adopting content the buffer already has is not an edit at all.
    try testing.expect(try h.editor().redo());
    try testing.expectEqual(ReloadOutcome.unchanged, adoptExternalChange(a, testing.io, &h, syntax, null, path));
    // A file that disappeared is not an edit to adopt.
    try tmp.dir.deleteFile(testing.io, "watched.txt");
    try testing.expectEqual(ReloadOutcome.failed, adoptExternalChange(a, testing.io, &h, syntax, null, path));
    try testing.expectEqual(@as(?persistence_mod.SourceStamp, null), persistence_mod.sourceStamp(testing.io, path));
}

test "a parked buffer adopts a file rewritten while it was in the background" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &directory);
    const first = try std.mem.concat(a, u8, &.{ directory[0..len], "/first.txt" });
    defer a.free(first);
    const second = try std.mem.concat(a, u8, &.{ directory[0..len], "/second.txt" });
    defer a.free(second);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "first.txt", .data = "first" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "second.txt", .data = "second" });

    var h = harness_mod.Harness.init(a);
    defer h.deinit();
    var buffers = buffers_mod.Buffers.init(a);
    defer buffers.deinit();
    var syntax = try highlight_mod.Highlighter.create(a, false);
    defer syntax.destroy();
    var journal: ?*persistence_mod.Journal = null;
    defer if (journal) |j| j.destroy();
    var runtime = try extensions_mod.Runtime.initWithConfig(a, false);
    defer runtime.deinit();
    var path: ?[]const u8 = null;
    var owned: ?[]u8 = null;
    defer if (owned) |p| a.free(p);
    var dirty = false;
    var lsp: ?*lsp_mod.client.Client = null;
    var language: ?[]const u8 = null;
    var phase: LspPhase = .initializing;
    var read_only = false;
    var stamp: ?persistence_mod.SourceStamp = null;
    var request: OpenRequest = .{ .allocator = a, .io = testing.io, .path = first, .harness = &h, .highlight = &syntax, .buffers = &buffers, .extensions = &runtime, .journal = &journal, .unsaved = &dirty, .lsp = &lsp, .lsp_language = &language, .lsp_phase = &phase, .read_only = &read_only, .source_stamp = &stamp, .open_path = &path, .open_path_owned = &owned };
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    // Unsaved local work, then park the buffer by switching away.
    try h.editor().cursorTo(0);
    try h.editor().insertText("LOCAL ");
    dirty = true;
    const local = try h.editor().buffer.bytes(a);
    defer a.free(local);
    request.path = second;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));

    // An agent rewrites the parked file. Coming back adopts it rather than
    // showing text that no longer matches what any other tool would read.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "first.txt", .data = "first, rewritten" });
    request.path = first;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    const shown = try h.editor().buffer.bytes(a);
    defer a.free(shown);
    try testing.expectEqualStrings("first, rewritten", shown);
    try testing.expect(!dirty);
    // The parked edit is still one undo away, exactly as in the foreground.
    try testing.expect(try h.editor().undo());
    const restored = try h.editor().buffer.bytes(a);
    defer a.free(restored);
    try testing.expectEqualStrings(local, restored);
}

test "a file another session locked opens read-only instead of failing the open" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &directory);
    const own = try std.mem.concat(a, u8, &.{ directory[0..len], "/own.txt" });
    defer a.free(own);
    const taken = try std.mem.concat(a, u8, &.{ directory[0..len], "/taken.txt" });
    defer a.free(taken);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "own.txt", .data = "own" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "taken.txt", .data = "taken" });

    // Stand in for the other nitro process: hold the session lock on one file.
    const loaded = try persistence_mod.load(a, testing.io, taken, source_read_limit);
    defer a.free(loaded.bytes);
    const other_session = try persistence_mod.Journal.create(a, testing.io, taken, loaded.base_hash, false);
    defer other_session.destroy();

    var h = harness_mod.Harness.init(a);
    defer h.deinit();
    var buffers = buffers_mod.Buffers.init(a);
    defer buffers.deinit();
    var syntax = try highlight_mod.Highlighter.create(a, false);
    defer syntax.destroy();
    var journal: ?*persistence_mod.Journal = null;
    defer if (journal) |j| j.destroy();
    var runtime = try extensions_mod.Runtime.initWithConfig(a, false);
    defer runtime.deinit();
    var path: ?[]const u8 = null;
    var owned: ?[]u8 = null;
    defer if (owned) |p| a.free(p);
    var dirty = false;
    var lsp: ?*lsp_mod.client.Client = null;
    var language: ?[]const u8 = null;
    var phase: LspPhase = .initializing;
    var read_only = false;
    var stamp: ?persistence_mod.SourceStamp = null;
    var request: OpenRequest = .{ .allocator = a, .io = testing.io, .path = own, .harness = &h, .highlight = &syntax, .buffers = &buffers, .extensions = &runtime, .journal = &journal, .unsaved = &dirty, .lsp = &lsp, .lsp_language = &language, .lsp_phase = &phase, .read_only = &read_only, .source_stamp = &stamp, .open_path = &path, .open_path_owned = &owned };
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(!read_only);
    try testing.expect(journal != null);

    // The locked file still opens, with its real contents, and only saving is off.
    request.path = taken;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(read_only);
    try testing.expect(journal == null);
    const text = try h.editor().buffer.bytes(a);
    defer a.free(text);
    try testing.expectEqualStrings("taken", text);

    // Switching away parks the flag with its buffer and restores the writable one...
    request.path = own;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(!read_only);
    try testing.expect(journal != null);
    // ...and coming back finds the buffer still marked read-only.
    request.path = taken;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(read_only);
    try testing.expect(journal == null);
}

test "the status bar names a read-only buffer and still flags its edits" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "main.py",
        formatStatusLeft(&buf, .{ .path = "main.py" }),
    );
    try testing.expectEqualStrings(
        "main.py  [read-only: open elsewhere]",
        formatStatusLeft(&buf, .{ .path = "main.py", .read_only = true }),
    );
    // Unsavable edits are more urgent to flag, not less: both markers show.
    try testing.expectEqualStrings(
        "main.py  [read-only: open elsewhere]  [modified]",
        formatStatusLeft(&buf, .{ .path = "main.py", .read_only = true, .modified = true }),
    );
    try testing.expectEqualStrings(
        "[scratch]",
        formatStatusLeft(&buf, .{}),
    );
}

test "state fingerprint is stable across identical summaries and field-sensitive" {
    const base = FrameStateSummary{
        .display_generation = 7,
        .history_generation = 9,
        .cursor_line = 3,
        .cursor_col = 12,
        .selection = .{ .start = 4, .end = 40 },
        .command_text = "wq",
        .layout_font_px = 14,
        .zoom_bits = @bitCast(@as(f32, 1.5)),
        .scroll_target_bits = @bitCast(@as(f32, 42.0)),
        .modal_mode = .visual,
        .ghost_len = 11,
        .ghost_opacity_bits = @bitCast(@as(f32, 0.5)),
        .edit_in_review = true,
        .picker_open = true,
        .picker_selected = 2,
        .picker_query = "mai",
        .find_open = true,
        .find_query = "fn",
        .find_current = 1,
        .find_total = 4,
        .status_message = "saved",
        .open_path = "main.py",
        .unsaved = true,
    };
    // Two identical summaries hash identically: a settled frame must skip.
    try testing.expectEqual(stateFingerprint(base), stateFingerprint(base));

    // Representative fields from every build input group: changing any one
    // of them must change the fingerprint, or a real change could be
    // mistaken for an idle frame and leave a stale screen.
    const variants = [_]FrameStateSummary{
        blk: {
            var s = base;
            s.display_generation = 8; // rope content via generation
            break :blk s;
        },
        blk: {
            var s = base;
            s.cursor_col = 13; // cursor moves do not bump generations
            break :blk s;
        },
        blk: {
            var s = base;
            s.selection = null;
            break :blk s;
        },
        blk: {
            var s = base;
            s.command_text = "w";
            break :blk s;
        },
        blk: {
            var s = base;
            s.zoom_bits = @bitCast(@as(f32, 2.0));
            break :blk s;
        },
        blk: {
            var s = base;
            s.scroll_target_bits = @bitCast(@as(f32, 84.0));
            break :blk s;
        },
        blk: {
            var s = base;
            s.modal_mode = .insert;
            break :blk s;
        },
        blk: {
            var s = base;
            s.ghost_len = 12;
            break :blk s;
        },
        blk: {
            var s = base;
            s.ghost_opacity_bits = @bitCast(@as(f32, 0.75));
            break :blk s;
        },
        blk: {
            var s = base;
            s.edit_in_review = false;
            break :blk s;
        },
        blk: {
            var s = base;
            s.picker_selected = 3;
            break :blk s;
        },
        blk: {
            var s = base;
            s.picker_query = "ma";
            break :blk s;
        },
        blk: {
            var s = base;
            s.find_query = "fu"; // query bytes drive the bar and the jump
            break :blk s;
        },
        blk: {
            var s = base;
            s.find_current = 2; // navigation moves the bar's counter
            break :blk s;
        },
        blk: {
            var s = base;
            s.find_open = false; // closing the bar redraws
            break :blk s;
        },
        blk: {
            var s = base;
            s.status_message = "";
            break :blk s;
        },
        blk: {
            var s = base;
            s.open_path = "other.py";
            break :blk s;
        },
        blk: {
            var s = base;
            s.unsaved = false;
            break :blk s;
        },
    };
    for (variants) |variant| {
        try testing.expect(stateFingerprint(base) != stateFingerprint(variant));
    }
}

test "buffer switching retains dirty text cursor undo history and disk contents" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &directory);
    const first = try std.mem.concat(a, u8, &.{ directory[0..len], "/first.txt" });
    defer a.free(first);
    const second = try std.mem.concat(a, u8, &.{ directory[0..len], "/second.txt" });
    defer a.free(second);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "first.txt", .data = "first" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "second.txt", .data = "second" });
    var h = harness_mod.Harness.init(a);
    defer h.deinit();
    var buffers = buffers_mod.Buffers.init(a);
    defer buffers.deinit();
    var syntax = try highlight_mod.Highlighter.create(a, false);
    defer syntax.destroy();
    var journal: ?*persistence_mod.Journal = null;
    defer if (journal) |j| j.destroy();
    var runtime = try extensions_mod.Runtime.initWithConfig(a, false);
    defer runtime.deinit();
    var path: ?[]const u8 = null;
    var owned: ?[]u8 = null;
    defer if (owned) |p| a.free(p);
    var dirty = false;
    var lsp: ?*lsp_mod.client.Client = null;
    var language: ?[]const u8 = null;
    var phase: LspPhase = .initializing;
    var read_only = false;
    var stamp: ?persistence_mod.SourceStamp = null;
    var request: OpenRequest = .{ .allocator = a, .io = testing.io, .path = first, .harness = &h, .highlight = &syntax, .buffers = &buffers, .extensions = &runtime, .journal = &journal, .unsaved = &dirty, .lsp = &lsp, .lsp_language = &language, .lsp_phase = &phase, .read_only = &read_only, .source_stamp = &stamp, .open_path = &path, .open_path_owned = &owned };
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try h.editor().insertText("edited ");
    dirty = true;
    const cursor = h.editor().cursor;
    request.path = second;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try h.editor().insertText("other ");
    dirty = true;
    request.path = first;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    const text = try h.editor().buffer.bytes(a);
    defer a.free(text);
    try testing.expectEqualStrings("edited first", text);
    try testing.expectEqual(cursor, h.editor().cursor);
    try testing.expect(dirty);
    try testing.expect(try h.editor().undo());
    const undone = try h.editor().buffer.bytes(a);
    defer a.free(undone);
    try testing.expectEqualStrings("first", undone);
    const disk = try tmp.dir.readFileAlloc(testing.io, "first.txt", a, .limited(1024));
    defer a.free(disk);
    try testing.expectEqualStrings("first", disk);
    try testing.expect(buffers.modified());
}

test "wheel target preserves fractional motion and clamps document bounds" {
    try testing.expectEqual(@as(f32, 45), wheelScrollTarget(0, -0.5, 30, 660, 100));
    try testing.expectEqual(@as(f32, 0), wheelScrollTarget(12, 1, 30, 660, 10));
    try testing.expectEqual(@as(f32, 2340), wheelScrollTarget(2390, -1, 30, 660, 100));
}

test "Vim visual modes keep the block caret outside insert and command line" {
    try testing.expect(blockCaretEnabled(true, .normal));
    try testing.expect(blockCaretEnabled(true, .visual));
    try testing.expect(blockCaretEnabled(true, .visual_line));
    try testing.expect(!blockCaretEnabled(true, .insert));
    try testing.expect(!blockCaretEnabled(true, .command_line));
    try testing.expect(!blockCaretEnabled(false, .normal));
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

test "caretCodepoint resolves codepoints at and inside UTF-8 sequences" {
    const text = "Aé";
    const invalid = [_]u8{0xFF};
    try testing.expectEqual(@as(?u21, 0x41), caretCodepoint(text, 0));
    try testing.expectEqual(@as(?u21, 0xE9), caretCodepoint(text, 1));
    try testing.expectEqual(@as(?u21, 0xE9), caretCodepoint(text, 2));
    try testing.expectEqual(@as(?u21, null), caretCodepoint(text, text.len));
    try testing.expectEqual(@as(?u21, null), caretCodepoint(&invalid, 0));
}

test "blinkVisible toggles at the 530ms period boundary" {
    try testing.expect(blinkVisible(0, true));
    try testing.expect(blinkVisible(529, true));
    try testing.expect(!blinkVisible(530, true));
    try testing.expect(!blinkVisible(1059, true));
    try testing.expect(blinkVisible(1060, true));
    // Left alone, the caret settles solid: an untouched editor stops drawing
    // entirely, and the loop stops waking for a toggle that will not come.
    try testing.expect(blinkVisible(blink_timeout_ms, true));
    try testing.expect(blinkVisible(blink_timeout_ms + blink_period_ms, true));
    try testing.expect(nextBlinkToggleNs(std.time.ns_per_s, true) != null);
    try testing.expectEqual(@as(?u64, null), nextBlinkToggleNs(blink_timeout_ms * std.time.ns_per_ms, true));
    // Turned off in the config, it never blinks and never schedules a wakeup.
    try testing.expect(blinkVisible(600, false));
    try testing.expectEqual(@as(?u64, null), nextBlinkToggleNs(0, false));
    // Reset semantics: elapsed 0 right after input is always visible.
    try testing.expect(blinkVisible(0, true));
}

test "idle wait follows the nearest real deadline" {
    const ms = std.time.ns_per_ms;
    const check_period = 250 * ms;

    // While async responses are likely, poll at 16ms even when every visible
    // deadline is farther away.
    try testing.expectEqual(@as(i32, 16), idleWaitMs(500 * ms, 0, 400 * ms, check_period, true));
    // Once settled, an enabled blink wakes exactly at its next phase boundary.
    try testing.expectEqual(@as(i32, 120), idleWaitMs(2_000 * ms, 0, 1_900 * ms, check_period, true));
    // A solid caret has no phase deadline; only the file check remains.
    try testing.expectEqual(@as(i32, 150), idleWaitMs(2_000 * ms, 0, 1_900 * ms, check_period, false));
    try testing.expectEqual(@as(i32, 150), idleWaitMs(blink_timeout_ms * ms, 0, 9_900 * ms, check_period, true));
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
    const input_line = formatInputLine(&input_buf, 1_000_000, 7, photonEstimateMs(200.0, 0), 200.0, 0, 0);
    try testing.expectEqualStrings(
        "input-process->submit p99 1.00ms (measured, n=7) | photon ~5.00ms (est @ 200Hz)",
        input_line,
    );
    const empty_input_line = formatInputLine(&input_buf, 99_000_000, 0, photonEstimateMs(200.0, 0), 200.0, 0, 0);
    try testing.expectEqualStrings(
        "input-process->submit p99 n/a (n=0) | photon ~5.00ms (est @ 200Hz)",
        empty_input_line,
    );
}
test "the overlay shows a measured photon when present statistics feed it" {
    var input_buf: [128]u8 = undefined;
    const line = formatInputLine(&input_buf, 1_000_000, 7, photonEstimateMs(200.0, 0), 200.0, 4_020_000, 113);
    try testing.expectEqualStrings(
        "input-process->submit p99 1.00ms (measured, n=7) | photon 4.02ms (measured, n=113)",
        line,
    );
    // Measured photon with no input samples still reports the photon half.
    const idle = formatInputLine(&input_buf, 0, 0, photonEstimateMs(200.0, 0), 200.0, 4_020_000, 113);
    try testing.expectEqualStrings(
        "input-process->submit p99 n/a (n=0) | photon 4.02ms (measured, n=113)",
        idle,
    );
    // A zero newest value (never measured) keeps the estimate labeled est.
    const est = formatInputLine(&input_buf, 1_000_000, 7, photonEstimateMs(200.0, 0), 200.0, 0, 5);
    try testing.expectEqualStrings(
        "input-process->submit p99 1.00ms (measured, n=7) | photon ~5.00ms (est @ 200Hz)",
        est,
    );
}

test "the stats line grows the photon segment only for measured presents" {
    var stats: RunStats = .{
        .frames = 360,
        .frame_p50_ns = 500_000,
        .frame_p99_ns = 1_190_000,
        .frame_max_ns = 2_000_000,
        .input_process_to_submit_p99_ns = 650_000,
        .input_sample_count = 120,
        .vsync_hz = 200,
        .photon_sync_p99_ns = 4_020_000,
        .photon_sync_samples = 113,
        .analytic_curves = 100,
        .analytic_zoom = 1.0,
        .analytic_gpu_compute_ns = 1,
        .analytic_gpu_graphics_ns = 1,
        .analytic_gpu_samples = 1,
    };
    var buf: [512]u8 = undefined;
    const line = formatRunStatsLine(&buf, stats);
    try testing.expect(std.mem.indexOf(u8, line, " photon_measured p99=4.02ms(n=113)") != null);
    // The segment sits between the head and the analytic segment.
    try testing.expect(std.mem.indexOf(u8, line, "photon_measured").? <
        std.mem.indexOf(u8, line, "analytic_curves").?);
    stats.photon_sync_misses = 7;
    const missed = formatRunStatsLine(&buf, stats);
    try testing.expect(std.mem.indexOf(u8, missed, " photon_measured p99=4.02ms(n=113) missed=7") != null);
    const none: RunStats = .{
        .frames = 360,
        .frame_p50_ns = 500_000,
        .frame_p99_ns = 1_190_000,
        .frame_max_ns = 2_000_000,
        .input_process_to_submit_p99_ns = 650_000,
        .input_sample_count = 120,
        .vsync_hz = 200,
    };
    const plain = formatRunStatsLine(&buf, none);
    try testing.expect(std.mem.indexOf(u8, plain, "photon_measured") == null);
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
test "parseScript expands wait counts and rejects malformed resize" {
    // A wait count expands to that many idle frames; resize parses width and
    // height independently and rejects missing, zero, or non-numeric values.
    const actions = try parseScript(testing.allocator, "wait:3|resize:900x600", &.{});
    defer testing.allocator.free(actions);
    try testing.expectEqual(@as(usize, 4), actions.len);
    try testing.expectEqual(@as(u32, 900), actions[3].resize[0]);
    try testing.expectEqual(@as(u32, 600), actions[3].resize[1]);
    for (actions[0..3]) |action| try testing.expect(std.meta.activeTag(action) == .wait);
    try testing.expectError(error.InvalidScript, parseScript(testing.allocator, "resize:900", &.{}));
    try testing.expectError(error.InvalidScript, parseScript(testing.allocator, "resize:0x600", &.{}));
    try testing.expectError(error.InvalidScript, parseScript(testing.allocator, "resize:axb", &.{}));
}
