//! reverse/ui — the reverse-engineering surface and its project menu.
//!
//! This is intentionally a separate view loop, not a mode bolted into the
//! editor's 17k-line runner: it reuses the same platform, renderer, picker
//! model, outline font and batcher, and leaves ordinary editing untouched.
//! The symbol sidebar, assembly pane and C pane declare resizable splits in
//! `PaneLayout`; `REVERSE_ENGINEERING.md` records what a real pane tree merge
//! would need.
const std = @import("std");
const platform_mod = @import("../platform/sdl.zig");
const batcher_mod = @import("../ui/batcher.zig");
const split_mod = @import("../ui/split.zig");
const capture_mod = @import("../gpu/capture.zig");
const outline_mod = @import("../text/outline.zig");
const shape = @import("../text/shape.zig");
const harness_mod = @import("../core/harness.zig");
const framework_mod = @import("../framework/root.zig");
const modes_mod = @import("../framework/modes.zig");
const input_mod = @import("../editor/input.zig");
const picker_mod = @import("../editor/picker.zig");
const model = @import("model.zig");
const analysis = @import("analysis.zig");
const projects = @import("projects.zig");
const preferences = @import("preferences.zig");
const control = @import("control.zig");
const callgraph = @import("callgraph.zig");
const callview = @import("callview.zig");
const mirror = @import("mirror.zig");

pub const Options = struct {
    max_frames: ?u64 = null,
    capture_path: ?[]const u8 = null,
    capture_frame: ?u64 = null,
    /// Binary to open immediately; null shows the default project menu.
    project: ?[]const u8 = null,
    font_path: ?[]const u8 = null,
    font_px: u32 = 16,
    window_size: ?[2]u32 = null,
    /// Overrides `NITRO_RE_SOCKET` / the XDG runtime default.
    control_path: ?[]const u8 = null,
    /// Extra tabs leave the single control socket to the first window.
    control: bool = true,
    /// Parent environment; r2 needs SLEIGHHOME/R2_LIBR_PLUGINS even when the
    /// plugin is installed outside the compiled-in prefix.
    environ: ?*const std.process.Environ.Map = null,
};

pub const Stats = struct {
    frames: u64 = 0,
    symbols: usize = 0,
    libraries: usize = 0,
    captured_frame: i64 = -1,
    project: bool = false,
};

pub fn formatStatsLine(buf: []u8, stats: Stats) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "nitro re: mode={s} symbols={d} libraries={d} frames={d} captured_frame={d}",
        .{ if (stats.project) "project" else "menu", stats.symbols, stats.libraries, stats.frames, stats.captured_frame },
    ) catch buf[0..0];
}

const background: [4]u8 = .{ 0x10, 0x13, 0x19, 255 };
const sidebar_color: [4]u8 = .{ 0x14, 0x18, 0x20, 255 };
const panel_color: [4]u8 = .{ 0x17, 0x1c, 0x25, 255 };
const border_color: [4]u8 = .{ 0x2b, 0x34, 0x42, 255 };
const text_color: [4]u8 = .{ 0xd8, 0xde, 0xe8, 255 };
const muted_color: [4]u8 = .{ 0x7d, 0x88, 0x96, 255 };
const accent_color: [4]u8 = .{ 0x7a, 0xb8, 0xf0, 255 };
const selected_color: [4]u8 = .{ 0x25, 0x33, 0x49, 255 };
const hover_color: [4]u8 = .{ 0x1d, 0x24, 0x2f, 255 };
const error_color: [4]u8 = .{ 0xf0, 0x7a, 0x7a, 255 };
const address_color: [4]u8 = .{ 0x8f, 0xad, 0x7a, 255 };
const library_color: [4]u8 = .{ 0xd8, 0xb0, 0x78, 255 };
/// Neighbouring functions around the selected one stay readable but recede.
const context_color: [4]u8 = .{ 0x9c, 0xa6, 0xb4, 255 };
const bound_color: [4]u8 = .{ 0x7a, 0xb8, 0xf0, 0xa0 };
/// Source-line hover in C tints the matching instructions; deliberately
/// softer than `selected_color` and `bound_color`.
const linked_asm_color: [4]u8 = .{ 0x22, 0x36, 0x4c, 0xd8 };
const linked_text_color: [4]u8 = .{ 0xe8, 0xee, 0xf8, 255 };
const text_selection_color: [4]u8 = .{ 0x33, 0x4f, 0x73, 0xc8 };
/// `h` word marks, one per palette slot; the settled hover word gets the
/// quieter neutral tint.
const mark_colors = [model.highlight_colors][4]u8{
    .{ 0xb0, 0x84, 0x2c, 0x78 }, // amber
    .{ 0x4e, 0x9a, 0x4a, 0x78 }, // green
    .{ 0xb0, 0x4a, 0x7c, 0x78 }, // pink
    .{ 0x2c, 0x8c, 0xa0, 0x78 }, // cyan
    .{ 0x7a, 0x5a, 0xc0, 0x78 }, // violet
    .{ 0xc0, 0x60, 0x30, 0x78 }, // orange
};
const hover_word_color: [4]u8 = .{ 0x6a, 0x76, 0x8a, 0x60 };
/// The exact clicked occurrence `h` acts on: a faint box with an underline.
const clicked_word_color: [4]u8 = .{ 0x8a, 0xb4, 0xf8, 0x2c };
const clicked_word_line_color: [4]u8 = .{ 0x8a, 0xb4, 0xf8, 0xd0 };
/// Outline of the pane keyboard commands act on.
const focus_ring_color: [4]u8 = .{ 0x7a, 0xb8, 0xf0, 0x90 };
/// Same rest delay as the editor's hover highlight.
const hover_delay_s: f32 = 0.35;
/// Decompiler C syntax colors. Identifiers keep their semantic annotation
/// colors; these cover the plain text between annotations.
const keyword_color: [4]u8 = .{ 0xc7, 0x92, 0xea, 255 };
const type_color: [4]u8 = .{ 0x82, 0xcf, 0xd9, 255 };
const number_color: [4]u8 = .{ 0xe5, 0xc0, 0x7b, 255 };
const string_color: [4]u8 = .{ 0x9c, 0xd4, 0x8e, 255 };
const line_height_scale: f32 = 1.45;
const baseline_scale: f32 = 1.12;

fn lineHeight(font_px: u32) f32 {
    return @round(@as(f32, @floatFromInt(font_px)) * line_height_scale);
}
fn baselineOffset(font_px: u32) f32 {
    return @round(@as(f32, @floatFromInt(font_px)) * baseline_scale);
}

const min_font_px: u32 = 8;
const max_font_px: u32 = 96;

/// Same 1.125 cadence as the editor's pane zoom, in whole pixels.
fn steppedFontPx(current: u32, direction: i32) u32 {
    if (direction == 0) return current;
    const factor: f32 = if (direction > 0) 1.125 else 1.0 / 1.125;
    var next: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(current)) * factor));
    if (next == current) next = if (direction > 0) current + 1 else current -| 1;
    return std.math.clamp(next, min_font_px, max_font_px);
}

/// The global RE preferences store a scale over the CLI base size, so the same
/// value survives changing DPI or `--font-px`.
fn scaledFontPx(base_font_px: u32, scale: f32) u32 {
    const scaled = std.math.clamp(
        @as(f32, @floatFromInt(base_font_px)) * scale,
        @as(f32, @floatFromInt(min_font_px)),
        @as(f32, @floatFromInt(max_font_px)),
    );
    return @intFromFloat(@round(scaled));
}
fn fontScale(font_px: u32, base_font_px: u32) f32 {
    if (base_font_px == 0) return 1;
    return @as(f32, @floatFromInt(font_px)) / @as(f32, @floatFromInt(base_font_px));
}

/// Applies a zoom chord to the live font size; false for every other event.
fn applyZoom(options: *Options, base_font_px: u32, event: harness_mod.InputEvent) bool {
    const direction: i32 = switch (event) {
        .font_increase, .font_increase_all => 1,
        .font_decrease, .font_decrease_all => -1,
        .font_reset, .font_reset_all => 0,
        else => return false,
    };
    options.font_px = if (direction == 0) base_font_px else steppedFontPx(options.font_px, direction);
    return true;
}

const Mode = enum { menu, project };
const PickerMode = enum { none, project, file, xrefs };
const SidebarTab = enum { symbols, strings };
const RowKind = enum { app_symbol, libraries_header, library, library_symbol, string_entry };
const Row = struct {
    kind: RowKind,
    name: []const u8,
    address: u64 = 0,
    library: ?usize = null,
    expanded: bool = false,
    /// Tree depth for every nested row group (libraries today, any future
    /// syntax/search tree tomorrow). Indentation is drawn from this alone.
    depth: u8 = 0,

    /// Disclosure controls never inherit content-selection styling.
    fn selectable(self: Row) bool {
        return switch (self.kind) {
            .app_symbol, .library_symbol, .string_entry => true,
            else => false,
        };
    }
};

fn rowIndentX(depth: u8, font_px: u32) f32 {
    return 16 + @as(f32, @floatFromInt(depth)) * (@as(f32, @floatFromInt(font_px)) * 1.15);
}
fn rowLabelX(row: Row, font_px: u32) f32 {
    return rowIndentX(row.depth, font_px) + 18;
}

/// Which pane owns keyboard input. Clicking a pane moves it here; the sidebar
/// owns the filter field, the C pane owns its x/d commands, and the assembly
/// pane deliberately consumes no text.
const Focus = enum { sidebar, assembly, decompilation, calls };
const SelectedToken = struct { line: usize, annotation: usize };
const RenameKind = enum { symbol, address, variable, type };
const RenameState = struct {
    kind: RenameKind,
    /// Target symbol / decompiler address being renamed.
    address: u64,
    /// Enclosing decompiled function, for variable keys.
    function_address: u64 = 0,
    library: ?usize = null,
    /// Original identifier shown fully selected until the first keystroke.
    original: []u8,
    text: std.ArrayList(u8) = .empty,
    edited: bool = false,

    fn deinit(self: *RenameState, allocator: std.mem.Allocator) void {
        allocator.free(self.original);
        self.text.deinit(allocator);
    }

    fn title(self: RenameState) []const u8 {
        return switch (self.kind) {
            .type => "Change type",
            .variable => "Rename variable",
            .symbol => "Rename function",
            .address => "Rename symbol",
        };
    }
};

/// A document position in one rendered text pane. Columns are byte offsets
/// into the line as drawn (after renames), so copy and highlight agree.
const TextPoint = struct { line: usize = 0, column: usize = 0 };
const TextRange = struct { start: usize, end: usize };
const TextPane = enum { assembly, decompilation };
const TextSelection = struct {
    pane: TextPane,
    anchor: TextPoint,
    cursor: TextPoint,

    fn ordered(self: TextSelection) struct { start: TextPoint, end: TextPoint } {
        const anchor_before = self.anchor.line < self.cursor.line or
            (self.anchor.line == self.cursor.line and self.anchor.column <= self.cursor.column);
        return if (anchor_before)
            .{ .start = self.anchor, .end = self.cursor }
        else
            .{ .start = self.cursor, .end = self.anchor };
    }
};

const ContextAction = enum { rename, change_type, copy, copy_relative_address, copy_absolute_address, call_chain, trace, open_node, recenter_node };
const ContextMenu = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    actions: [6]ContextAction = undefined,
    labels: [6][]const u8 = undefined,
    /// Address shown right-aligned on the row; null for text actions.
    addresses: [6]?u64 = @splat(null),
    count: u8 = 0,
    /// Annotation index for `.rename`; also fingers the token for Copy.
    annotation: ?usize = null,
    /// Original type spelling for `.change_type`.
    type_name: ?[]u8 = null,
    /// Function `.call_chain` opens; borrowed from the project while open.
    chain_target: ?model.Target = null,
    /// What `.trace` traces; owned by the menu.
    trace_target: ?TraceTarget = null,
    /// Call-view card `.open_node` / `.recenter_node` act on.
    graph_node: ?u32 = null,
};

/// A value trace the user pointed at: the worker seed and the tab title.
const TraceTarget = struct {
    /// `seed.name` is owned.
    seed: analysis.TraceSeed,
    title: []u8,

    fn init(allocator: std.mem.Allocator, seed: analysis.TraceSeed, title: []const u8) ?TraceTarget {
        const name = allocator.dupe(u8, seed.name) catch return null;
        const owned_title = allocator.dupe(u8, title) catch {
            allocator.free(name);
            return null;
        };
        var owned = seed;
        owned.name = name;
        return .{ .seed = owned, .title = owned_title };
    }

    fn deinit(self: *TraceTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.seed.name);
        allocator.free(self.title);
    }

    fn menuLabel(self: TraceTarget) []const u8 {
        return switch (self.seed.kind) {
            .memory => "Trace data",
            .param => "Trace parameter",
            .result => "Trace return value",
            .constant => "Trace constant",
            .local => "Trace variable",
        };
    }
};

/// "Call chain for <name>?" / "Trace <name>?" with Yes preselected, so a
/// stray key never replaces the view by itself.
const Confirm = struct {
    location: model.CodeLocation,
    raw_name: []u8,
    display: []u8,
    yes: bool = true,
    /// Set for a value trace instead of a call chain; owned.
    trace: ?TraceTarget = null,

    fn deinit(self: *Confirm, allocator: std.mem.Allocator) void {
        allocator.free(self.raw_name);
        allocator.free(self.display);
        if (self.trace) |*trace| trace.deinit(allocator);
    }
};

/// One call-chain or value-trace tab. `view` waits for its graph; a call
/// chain's center is kept by location so a rename never retargets it.
const CallTab = struct {
    location: model.CodeLocation,
    /// Center symbol of a call chain; the title of a trace.
    raw_name: []u8,
    view: ?callview.Tab = null,
    /// The center is an import no indexed library exports.
    missing: bool = false,
    /// Set for a value trace: the `Session.traces` entry it shows.
    trace_key: ?u64 = null,

    fn deinit(self: *CallTab, allocator: std.mem.Allocator) void {
        allocator.free(self.raw_name);
        if (self.view) |*view| view.deinit(allocator);
    }
};

/// One requested value trace; `graph` arrives from the worker.
const TraceEntry = struct {
    key: u64,
    token: u64,
    graph: ?callview.Graph = null,
    err: ?[]u8 = null,

    fn deinit(self: *TraceEntry, allocator: std.mem.Allocator) void {
        if (self.graph) |*graph| graph.deinit(allocator);
        if (self.err) |message| allocator.free(message);
    }
};

const max_traces: usize = 8;

const CanvasDrag = struct { x: f32, y: f32, moved: bool = false };

const LineSpan = struct { annotation: usize, start: usize, end: usize };

/// A word in the assembly or C pane. `function` is the function it belongs
/// to; null on the assembly context lines around the selected function.
const PaneWord = struct {
    bytes: [128]u8 = undefined,
    len: u8 = 0,
    function: ?u64 = null,
    /// Where it was taken: pane, line index and byte start in the rendered line.
    pane: ?TextPane = null,
    line: usize = 0,
    start: usize = 0,

    fn text(self: *const PaneWord) []const u8 {
        return self.bytes[0..self.len];
    }
};

const max_status_bytes: usize = 512;
const picker_action_id: u32 = std.math.maxInt(u32);

/// One `h`/`H` change: the words it added (`added`) or removed, with colors.
const MarkEdit = struct {
    /// `history.index` when it was made.
    jump: usize,
    function: u64,
    library: ?usize,
    added: bool,
    words: []model.Project.Mark,

    fn deinit(self: *MarkEdit, allocator: std.mem.Allocator) void {
        for (self.words) |mark| allocator.free(mark.word);
        allocator.free(self.words);
    }
};

const Session = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    /// Ctrl+0 returns to this size; `options.font_px` is the live size.
    base_font_px: u32 = 16,
    mode: Mode = .menu,
    cwd: [:0]u8,
    entries: []projects.Entry = &.{},
    menu_selected: usize = 0,
    menu_scroll: usize = 0,
    picker: picker_mod.Picker,
    picker_mode: PickerMode = .none,
    file_scan: ?*picker_mod.FileScan = null,
    project: ?model.Project = null,
    meta_path: ?[]u8 = null,
    /// Hidden overlay beside the binary, shared with the project.
    local_meta_path: ?[]u8 = null,
    analysis: *analysis.Worker,
    generation: u64 = 0,
    analyzing: bool = false,
    disasm_token: u64 = 0,
    disassembling: bool = false,
    rows: std.ArrayList(Row) = .empty,
    row_scroll: usize = 0,
    cursor_row: usize = 0,
    sidebar_visible: usize = 20,
    menu_visible: usize = 12,
    sidebar_tab: SidebarTab = .symbols,
    /// Live sidebar filter. Typing always edits it while a project is open.
    filter: std.ArrayList(u8) = .empty,
    libraries_open: bool = true,
    asm_scroll: usize = 0,
    history: model.History,
    /// `h`/`H` changes, undone by C-o and redone by C-u while the jump
    /// history sits where they were made; `mark_applied` edits are live.
    mark_edits: std.ArrayList(MarkEdit) = .empty,
    mark_applied: usize = 0,
    status: [max_status_bytes]u8 = undefined,
    status_len: usize = 0,
    status_error: bool = false,
    control: ?*control.Server = null,
    quit: bool = false,
    pointer: [2]f32 = .{ 0, 0 },
    /// Pane geometry and the draggable splits that own it.
    layout: PaneLayout = .{},
    hovered_divider: ?Divider = null,
    dragging_divider: ?Divider = null,
    hover: Hover = .{},
    wheel_rows: f32 = 0,
    selection_address: u64 = 0,
    selection_library: ?usize = null,
    /// Selected function's extent inside `project.assembly` (which also holds
    /// context instructions on both sides).
    asm_end: u64 = 0,
    asm_first: ?usize = null,
    asm_last: ?usize = null,
    focus: Focus = .sidebar,
    decomp_token: u64 = 0,
    decompiling: bool = false,
    decomp_error: ?[]u8 = null,
    decomp_scroll: usize = 0,
    decomp_cursor_line: ?usize = null,
    decomp_selected: ?SelectedToken = null,
    /// Line/token a history jump should restore once its decompilation lands.
    pending_decomp_line: ?usize = null,
    pending_decomp_annotation: ?usize = null,
    /// Instructions behind the selected C line, tinted on both sides so the
    /// mapping survives pointer motion.
    linked_asm_addresses: std.ArrayList(u64) = .empty,
    /// Cross references to the last queried identifier, and the file they
    /// were found in (needed to turn an instruction address back into a
    /// function).
    xrefs: []model.Xref = &.{},
    xref_token: u64 = 0,
    xref_library: ?usize = null,
    /// Instruction a cross-reference jump must reveal once its function's
    /// disassembly arrives.
    asm_focus_address: ?u64 = null,
    renaming: ?RenameState = null,
    /// Mouse-drag text selection in the assembly or C pane.
    selection: ?TextSelection = null,
    selecting: bool = false,
    /// Right-click menu for rename/type change/copy.
    context_menu: ?ContextMenu = null,
    context_hover: ?usize = null,
    /// Main-area tabs: 0 is the assembly pane, n shows `call_tabs[n - 1]`
    /// in its place. The C pane stays beside both as the preview.
    call_tabs: std.ArrayList(CallTab) = .empty,
    active_tab: usize = 0,
    /// Whole-binary call graph, built on the first call-chain request.
    call_graph: ?callview.Graph = null,
    call_graph_token: u64 = 0,
    call_graph_building: bool = false,
    call_graph_error: ?[]u8 = null,
    /// Value traces, newest last; bounded by `max_traces` (open tabs pin theirs).
    traces: std.ArrayList(TraceEntry) = .empty,
    trace_token: u64 = 0,
    ui_time: f32 = 0,
    /// Function on screen when a call tab took over; leaving the call view
    /// without opening a card brings it back.
    call_home: ?model.CodeLocation = null,
    confirm: ?Confirm = null,
    /// Seconds until the selected card is previewed; keyboard walks debounce
    /// so arrowing through cards does not start a Ghidra run per card.
    preview_delay: ?f32 = null,
    /// A click previews at once; only keyboard walks wait.
    preview_now: bool = false,
    /// Call instruction the preview should land the C cursor on.
    pending_call_site: ?u64 = null,
    canvas_drag: ?CanvasDrag = null,
    /// Last clicked instruction, for `c` on a call line.
    asm_cursor_address: ?u64 = null,
    /// Drawable size of the last frame, for keyboard actions that need the
    /// canvas geometry.
    frame_width: f32 = 1280,
    frame_height: f32 = 800,
    /// Agent mirror directory (`mirror.zig`); null when it cannot be named.
    mirror_dir: ?[]u8 = null,
    /// Names or the graph changed: rewrite the mirror on the next tick.
    mirror_dirty: bool = false,
    mirror_clock: f32 = 0,
    mirror_view_hash: u64 = 0,
    names_stamp: analysis.FileStamp = .{},
    names_token: u64 = 0,
    names_pending: bool = false,
    /// Our own names.tsv write may not have landed yet; reading the file
    /// before then would undo a rename just made in the window.
    names_quiet_until: f32 = 0,
    /// Word under the pointer and when it settled there; its occurrences
    /// light up after `hover_delay_s`.
    hover_word: PaneWord = .{},
    hover_since: f32 = 0,
    /// Word under the last click in either pane: `h` marks it when the
    /// pointer is elsewhere.
    click_word: PaneWord = .{},

    const Hover = struct {
        menu_row: ?usize = null,
        picker_row: ?usize = null,
        sidebar_row: ?usize = null,
        over_sidebar: bool = false,
    };

    fn init(allocator: std.mem.Allocator, io: std.Io, options: Options) !Session {
        const cwd = try std.process.currentPathAlloc(io, allocator);
        var picker = picker_mod.Picker.init(allocator);
        const worker = analysis.Worker.create(allocator, io, options.environ) catch |err| {
            picker.deinit();
            allocator.free(cwd);
            return err;
        };
        var session = Session{
            .allocator = allocator,
            .io = io,
            .options = options,
            .base_font_px = options.font_px,
            .cwd = cwd,
            .picker = picker,
            .analysis = worker,
            .history = model.History.init(allocator),
        };
        errdefer session.deinit();
        session.reloadProjects() catch {};
        if (options.control) {
            const socket_path = if (options.control_path) |path|
                try allocator.dupe(u8, path)
            else
                try projects.defaultSocketPath(allocator);
            defer allocator.free(socket_path);
            session.control = control.Server.create(allocator, io, socket_path) catch |err| blk: {
                session.setStatusFmt(true, "control socket unavailable: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        return session;
    }

    fn deinit(self: *Session) void {
        if (self.file_scan) |scan| scan.destroy();
        self.picker.deinit();
        projects.freeEntries(self.allocator, self.entries);
        self.rows.deinit(self.allocator);
        self.filter.deinit(self.allocator);
        self.linked_asm_addresses.deinit(self.allocator);
        self.freeXrefs();
        if (self.decomp_error) |message| self.allocator.free(message);
        if (self.renaming) |*rename| rename.deinit(self.allocator);
        self.closeContextMenu();
        self.resetCallState();
        self.call_tabs.deinit(self.allocator);
        self.traces.deinit(self.allocator);
        if (self.mirror_dir) |dir| self.allocator.free(dir);
        self.history.deinit();
        self.dropMarkEdits(0);
        self.mark_edits.deinit(self.allocator);
        if (self.project) |*project| project.deinit();
        if (self.meta_path) |path| self.allocator.free(path);
        if (self.local_meta_path) |path| self.allocator.free(path);
        if (self.control) |server| server.destroy();
        self.analysis.destroy();
        self.allocator.free(self.cwd);
    }

    /// Drops every call tab, the graph and any pending confirmation: they
    /// index the current binary's symbols.
    fn resetCallState(self: *Session) void {
        for (self.call_tabs.items) |*tab| tab.deinit(self.allocator);
        self.call_tabs.clearRetainingCapacity();
        self.active_tab = 0;
        if (self.call_graph) |*graph| graph.deinit(self.allocator);
        self.call_graph = null;
        self.call_graph_token +%= 1;
        self.call_graph_building = false;
        if (self.call_graph_error) |message| self.allocator.free(message);
        self.call_graph_error = null;
        for (self.traces.items) |*entry| entry.deinit(self.allocator);
        self.traces.clearRetainingCapacity();
        self.trace_token +%= 1;
        if (self.confirm) |*confirm| confirm.deinit(self.allocator);
        self.confirm = null;
        self.call_home = null;
        self.preview_delay = null;
        self.pending_call_site = null;
        self.canvas_drag = null;
        if (self.focus == .calls) self.focus = .assembly;
    }

    fn reloadProjects(self: *Session) !void {
        const next = projects.list(self.allocator, self.io) catch |err| {
            self.setStatusFmt(true, "could not read projects: {s}", .{@errorName(err)});
            return;
        };
        projects.freeEntries(self.allocator, self.entries);
        self.entries = next;
        if (self.menu_selected > self.entries.len) self.menu_selected = self.entries.len;
        self.menu_scroll = @min(self.menu_scroll, self.entries.len);
    }

    fn setStatus(self: *Session, is_error: bool, text: []const u8) void {
        var len = @min(text.len, self.status.len);
        while (len > 0 and len < text.len and (text[len] & 0xc0) == 0x80) len -= 1;
        @memcpy(self.status[0..len], text[0..len]);
        self.status_len = len;
        self.status_error = is_error;
    }

    fn setStatusFmt(self: *Session, is_error: bool, comptime fmt: []const u8, args: anytype) void {
        var buf: [max_status_bytes]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
        self.setStatus(is_error, text);
    }

    fn statusText(self: *const Session) []const u8 {
        return self.status[0..self.status_len];
    }

    fn openBinary(self: *Session, raw_path: []const u8) !void {
        if (raw_path.len == 0) return error.EmptyPath;
        const absolute = try std.fs.path.resolve(self.allocator, &.{ self.cwd, raw_path });
        defer self.allocator.free(absolute);
        const stat = std.Io.Dir.cwd().statFile(self.io, absolute, .{}) catch |err| {
            self.setStatusFmt(true, "cannot open {s}: {s}", .{ raw_path, @errorName(err) });
            return err;
        };
        if (stat.kind != .file) {
            self.setStatus(true, "choose a file, not a directory");
            return error.NotAFile;
        }
        self.cancelRename();
        if (self.project) |*old| old.deinit();
        self.project = null;
        if (self.meta_path) |path| {
            self.allocator.free(path);
            self.meta_path = null;
        }
        if (self.local_meta_path) |path| {
            self.allocator.free(path);
            self.local_meta_path = null;
        }
        self.rows.clearRetainingCapacity();
        self.row_scroll = 0;
        self.cursor_row = 0;
        self.focus = .sidebar;
        self.asm_scroll = 0;
        self.asm_end = 0;
        self.asm_first = null;
        self.asm_last = null;
        self.selection_address = 0;
        self.selection_library = null;
        self.decompiling = false;
        if (self.decomp_error) |message| self.allocator.free(message);
        self.decomp_error = null;
        self.disassembling = false;
        self.decomp_scroll = 0;
        self.decomp_cursor_line = null;
        self.decomp_selected = null;
        self.pending_decomp_line = null;
        self.pending_decomp_annotation = null;
        self.linked_asm_addresses.clearRetainingCapacity();
        self.freeXrefs();
        self.xref_token +%= 1;
        self.xref_library = null;
        self.asm_focus_address = null;
        self.history.clear();
        self.dropMarkEdits(0);
        self.selection = null;
        self.selecting = false;
        self.closeContextMenu();
        self.resetCallState();
        self.asm_cursor_address = null;
        self.disasm_token +%= 1;
        self.decomp_token +%= 1;
        self.analyzing = false;

        var project = try model.Project.init(self.allocator, absolute);
        errdefer project.deinit();
        var matched_entry: ?usize = null;
        for (self.entries, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.binary, absolute)) {
                matched_entry = index;
                break;
            }
        }
        var meta_path: ?[]u8 = if (matched_entry) |index|
            try self.allocator.dupe(u8, self.entries[index].json_path)
        else
            try projects.jsonPathFor(self.allocator, absolute);
        errdefer if (meta_path) |path| self.allocator.free(path);
        var local_meta_path: ?[]u8 = try projects.localPath(self.allocator, absolute);
        errdefer if (local_meta_path) |path| self.allocator.free(path);
        // Registry first, then the shared file so it wins for keys present in
        // both. A file that exists but cannot be read is never overwritten:
        // a merge conflict in a committed overlay must not be replaced by
        // whatever this session happens to hold.
        var unreadable: ?anyerror = null;
        projects.load(self.allocator, self.io, &project, meta_path.?, false) catch |err| {
            std.log.warn("RE project metadata {s} unreadable: {s}", .{ meta_path.?, @errorName(err) });
            unreadable = err;
            self.allocator.free(meta_path.?);
            meta_path = null;
        };
        projects.load(self.allocator, self.io, &project, local_meta_path.?, true) catch |err| {
            std.log.warn("RE project metadata {s} unreadable: {s}", .{ local_meta_path.?, @errorName(err) });
            unreadable = err;
            self.allocator.free(local_meta_path.?);
            local_meta_path = null;
        };
        self.generation +%= 1;
        try self.analysis.analyze(self.generation, absolute);
        self.meta_path = meta_path;
        if (self.mirror_dir) |dir| self.allocator.free(dir);
        self.mirror_dir = mirror.dirFor(self.allocator, absolute) catch null;
        self.mirror_dirty = false;
        self.mirror_view_hash = 0;
        self.names_stamp = .{};
        self.names_token +%= 1;
        self.names_pending = false;
        self.local_meta_path = local_meta_path;
        self.project = project;
        self.mode = .project;
        self.analyzing = true;
        modes_mod.setCwd(std.fs.path.dirname(absolute) orelse absolute);
        self.closePicker();
        if (unreadable) |err| {
            self.setStatusFmt(true, "project metadata unreadable ({s}); it will not be overwritten", .{@errorName(err)});
            return;
        }
        self.setStatusFmt(false, "analyzing {s}…", .{std.fs.path.basename(absolute)});
        if (matched_entry == null) self.persistMeta() catch self.setStatus(true, "Project save failed; changes remain in memory");
    }

    fn persistMeta(self: *Session) !void {
        const project = if (self.project) |*value| value else return;
        // Every rename passes through here; the agent mirror follows. Until
        // the rewritten names.tsv lands, an in-flight or new read of the old
        // file must not count as an edit (it would undo this rename).
        self.mirror_dirty = true;
        self.names_quiet_until = self.ui_time + 1.5;
        self.names_token +%= 1;
        self.names_pending = false;
        var snapshot = try projects.Snapshot.init(self.allocator, project);
        defer snapshot.deinit(self.allocator);
        if (self.meta_path) |path| {
            const bytes = try snapshot.toJson(self.allocator, project.display_name, project.binary_path);
            defer self.allocator.free(bytes);
            try self.analysis.save(path, bytes);
        }
        // Merely opening a system binary must not create files next to it.
        if (self.local_meta_path) |path| if (!snapshot.isEmpty()) {
            const bytes = try snapshot.toJson(self.allocator, project.display_name, "");
            defer self.allocator.free(bytes);
            try self.analysis.save(path, bytes);
        };
    }

    /// Marks the requested function's rows inside the neighbouring context
    /// and applies a pending cross-reference focus. Shared by a worker result
    /// and a cache hit so both land identically.
    fn applyAssemblyExtent(self: *Session, address: u64, size: u64) usize {
        const project = if (self.project) |*value| value else return 0;
        self.asm_end = address +| model.instructionExtent(size);
        self.asm_first = null;
        self.asm_last = null;
        for (project.assembly, 0..) |line, index| {
            if (line.address < address or line.address >= self.asm_end) continue;
            if (self.asm_first == null) self.asm_first = index;
            self.asm_last = index;
        }
        self.asm_scroll = if (self.asm_first) |first| first -| 1 else 0;
        _ = self.applyPendingAsmFocus();
        return if (self.asm_first != null and self.asm_last != null)
            self.asm_last.? - self.asm_first.? + 1
        else
            0;
    }

    /// Scrolls to `address` immediately when its disassembly is already on
    /// screen (a cache hit or the same function); otherwise leaves the focus
    /// for the worker result to apply. Consuming it always clears the field.
    fn applyPendingAsmFocus(self: *Session) bool {
        const focus = self.asm_focus_address orelse return false;
        self.asm_focus_address = null;
        const project = if (self.project) |*value| value else return false;
        for (project.assembly, 0..) |line, index| {
            if (line.address != focus) continue;
            self.asm_scroll = index -| 2;
            return true;
        }
        return false;
    }

    fn focusAssembly(self: *Session, address: u64) void {
        self.asm_focus_address = address;
        const project = if (self.project) |*value| value else return;
        if (project.assembly_address != self.selection_address) return;
        _ = self.applyPendingAsmFocus();
    }

    fn pollAnalysis(self: *Session) void {
        while (self.analysis.poll()) |event| switch (event) {
            .analysis => |value| {
                var result = value;
                if (result.generation != self.generation) {
                    result.deinit(self.allocator);
                    continue;
                }
                self.analyzing = false;
                if (result.err) |message| {
                    self.setStatus(true, message);
                    result.deinit(self.allocator);
                    continue;
                }
                if (self.project) |*project| {
                    if (result.app_symbols.len == 0 and result.libraries.len == 0 and result.strings.len == 0) {
                        result.deinit(self.allocator);
                        self.setStatus(true, "no symbols or strings found (stripped binary?)");
                        continue;
                    }
                    project.image_base = result.image_base;
                    project.adopt(result.app_symbols, result.libraries);
                    result.app_symbols = &.{};
                    result.libraries = &.{};
                    project.adoptStrings(result.strings);
                    result.strings = &.{};
                    self.rebuildRows();
                    self.selectInitialSymbol();
                    self.setStatusFmt(false, "{d} functions, {d} linked libraries, {d} strings", .{ project.app_symbols.len, project.libraries.len, project.strings.len });
                    if (mirror.readme(self.allocator, project)) |bytes| {
                        defer self.allocator.free(bytes);
                        self.mirrorWrite("README.md", bytes);
                    } else |_| {}
                    self.mirror_dirty = true;
                }
                result.deinit(self.allocator);
            },
            .disassembly => |value| {
                var result = value;
                if (result.token != self.disasm_token) {
                    result.deinit(self.allocator);
                    continue;
                }
                self.disassembling = false;
                if (result.err) |message| {
                    self.setStatus(true, message);
                    result.deinit(self.allocator);
                    continue;
                }
                if (self.project) |*project| {
                    project.setAssembly(result.label, result.address, result.lines) catch {
                        result.deinit(self.allocator);
                        continue;
                    };
                    result.lines = &.{};
                    // The worker also returns neighbouring instructions; mark
                    // which of them belong to the function that was requested.
                    const own = self.applyAssemblyExtent(result.address, result.size);
                    self.setStatusFmt(false, "{s}  {d} instructions", .{ result.label, own });
                }
                result.deinit(self.allocator);
            },
            .decompilation => |value| {
                var result = value;
                if (result.token != self.decomp_token) {
                    result.deinit(self.allocator);
                    continue;
                }
                self.decompiling = false;
                if (self.decomp_error) |message| self.allocator.free(message);
                self.decomp_error = null;
                if (result.err) |message| {
                    result.err = null;
                    self.decomp_error = message;
                    self.pending_decomp_line = null;
                    self.pending_decomp_annotation = null;
                    self.setStatus(true, message);
                    result.deinit(self.allocator);
                    continue;
                }
                if (self.project) |*project| {
                    project.setDecompilation(result.address, result.decompilation);
                    result.decompilation = .{};
                    self.decompilationArrived();
                    self.applyCallSiteHighlight();
                    self.mirrorDecompilation();
                    self.setStatusFmt(false, "{s} decompiled", .{result.label});
                }
                result.deinit(self.allocator);
            },
            .xrefs => |value| {
                var result = value;
                if (result.token != self.xref_token) {
                    result.deinit(self.allocator);
                    continue;
                }
                self.freeXrefs();
                if (result.err) |message| {
                    result.err = null;
                    self.setStatus(true, message);
                    result.deinit(self.allocator);
                    continue;
                }
                self.xrefs = result.entries;
                result.entries = &.{};
                const address = result.address;
                result.deinit(self.allocator);
                if (self.xrefs.len == 0) {
                    self.setStatusFmt(false, "no references to 0x{x}", .{address});
                } else if (self.xrefs.len == 1) {
                    self.jumpToXref(&self.xrefs[0]);
                } else {
                    self.openXrefPicker() catch {
                        self.setStatus(true, "could not open the reference picker");
                    };
                }
            },
            .callgraph => |value| {
                var result = value;
                if (result.token != self.call_graph_token) {
                    result.deinit(self.allocator);
                    continue;
                }
                self.call_graph_building = false;
                if (result.err) |message| {
                    result.err = null;
                    if (self.call_graph_error) |old| self.allocator.free(old);
                    self.call_graph_error = message;
                    self.setStatus(true, message);
                    result.deinit(self.allocator);
                    continue;
                }
                const graph = callview.Graph.init(self.allocator, result.graph) catch {
                    result.deinit(self.allocator);
                    self.setStatus(true, "out of memory building the call view");
                    continue;
                };
                result.graph = .{};
                result.deinit(self.allocator);
                self.call_graph = graph;
                self.mirror_dirty = true;
                for (self.call_tabs.items) |*tab| self.attachCallView(tab);
                const data = &self.call_graph.?.data;
                self.setStatusFmt(false, "call graph: {d} functions, {d} imports, {d} calls{s}", .{
                    data.function_count,
                    data.externals.len,
                    data.out.len,
                    if (data.truncated) " (truncated)" else "",
                });
            },
            .trace => |value| {
                var result = value;
                const entry = for (self.traces.items) |*item| {
                    if (item.token == result.token) break item;
                } else {
                    result.deinit(self.allocator);
                    continue;
                };
                if (result.err) |message| {
                    result.err = null;
                    entry.err = message;
                    self.setStatus(true, message);
                    result.deinit(self.allocator);
                    continue;
                }
                entry.graph = callview.Graph.initTrace(self.allocator, result.trace) catch {
                    result.deinit(self.allocator);
                    entry.err = self.allocator.dupe(u8, "out of memory building the trace view") catch null;
                    continue;
                };
                result.trace = .{};
                result.deinit(self.allocator);
                for (self.call_tabs.items) |*tab| if (tab.trace_key == entry.key) self.attachCallView(tab);
                const flow = entry.graph.?.flow.?;
                self.setStatusFmt(false, "trace: {d} flows through {d} analysed functions{s}", .{
                    entry.graph.?.data.out.len,
                    flow.analyzed,
                    if (flow.truncated) " (truncated)" else "",
                });
            },
            .file => |value| {
                var result = value;
                defer result.deinit(self.allocator);
                if (result.token != self.names_token) continue;
                self.names_pending = false;
                // A read issued before our own write landed holds stale names.
                if (self.ui_time < self.names_quiet_until) continue;
                self.names_stamp = result.stamp;
                if (result.bytes) |bytes| self.applyNamesFile(bytes);
            },
        };
        if (self.analysis.takeSaveError())
            self.setStatus(true, "Project save failed; changes remain in memory");
    }

    // ---- agent mirror ----------------------------------------------------

    fn mirrorWrite(self: *Session, name: []const u8, bytes: []const u8) void {
        const dir = self.mirror_dir orelse return;
        const path = std.fs.path.join(self.allocator, &.{ dir, name }) catch return;
        defer self.allocator.free(path);
        self.analysis.save(path, bytes) catch {};
    }

    fn mirrorDecompilation(self: *Session) void {
        if (self.mirror_dir == null) return;
        const project = if (self.project) |*value| value else return;
        if (project.decompilation == null) return;
        const bytes = mirror.decompiled(self.allocator, project, self.selection_library) catch return;
        defer self.allocator.free(bytes);
        var name_buf: [160]u8 = undefined;
        const name = if (project.libraryIdentity(self.selection_library)) |library|
            std.fmt.bufPrint(&name_buf, "c/{s}-0x{x}.c", .{ library, project.decompilation_address }) catch return
        else
            std.fmt.bufPrint(&name_buf, "c/0x{x}.c", .{project.decompilation_address}) catch return;
        self.mirrorWrite(name, bytes);
    }

    /// Names, functions and the call graph after a rename or new data.
    fn writeMirror(self: *Session) void {
        self.mirror_dirty = false;
        if (self.mirror_dir == null or self.analyzing) return;
        const project = if (self.project) |*value| value else return;
        if (mirror.names(self.allocator, project)) |bytes| {
            defer self.allocator.free(bytes);
            self.mirrorWrite("names.tsv", bytes);
            self.names_quiet_until = self.ui_time + 1.0;
        } else |_| {}
        const graph: ?*callview.Graph = if (self.call_graph) |*value| value else null;
        if (mirror.functions(self.allocator, project, graph)) |bytes| {
            defer self.allocator.free(bytes);
            self.mirrorWrite("functions.tsv", bytes);
        } else |_| {}
        if (graph) |g| if (mirror.callgraphText(self.allocator, project, g)) |bytes| {
            defer self.allocator.free(bytes);
            self.mirrorWrite("callgraph.txt", bytes);
        } else |_| {};
        self.mirrorDecompilation();
    }

    /// Twice a second: pending mirror writes, `view.txt` when the screen
    /// changed, and a stamp check of the editable `names.tsv`.
    fn tickMirror(self: *Session, dt: f32) void {
        if (self.mirror_dir == null or self.project == null) return;
        self.mirror_clock += dt;
        if (self.mirror_clock < 0.5) return;
        self.mirror_clock = 0;
        if (self.mirror_dirty) self.writeMirror();
        if (self.analyzing) return;
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        self.writeViewText(&out.writer) catch return;
        const hash = std.hash.Wyhash.hash(0, out.written());
        if (hash != self.mirror_view_hash) {
            self.mirror_view_hash = hash;
            self.mirrorWrite("view.txt", out.written());
        }
        if (!self.names_pending and self.ui_time >= self.names_quiet_until) {
            const path = std.fs.path.join(self.allocator, &.{ self.mirror_dir.?, "names.tsv" }) catch return;
            defer self.allocator.free(path);
            self.names_token +%= 1;
            self.analysis.readFile(self.names_token, path, self.names_stamp, mirror.max_names_bytes) catch return;
            self.names_pending = true;
        }
    }

    /// An agent (or a person) edited names.tsv: apply what changed.
    fn applyNamesFile(self: *Session, bytes: []const u8) void {
        const project = if (self.project) |*value| value else return;
        const edits = mirror.changedNames(self.allocator, project, bytes) catch return;
        defer self.allocator.free(edits);
        if (edits.len == 0) return;
        var applied: usize = 0;
        for (edits) |edit| {
            project.putAddressRename(edit.address, edit.name, null) catch continue;
            applied += 1;
        }
        if (applied == 0) return;
        self.rebuildRows();
        if (project.assembly_label.len != 0 and self.selection_library == null) {
            if (project.targetByLocation(project.assembly_address, null)) |current|
                project.relabelAssembly(current.display_name) catch {};
        }
        self.persistMeta() catch {
            self.setStatus(true, "Project save failed; changes remain in memory");
            return;
        };
        self.setStatusFmt(false, "names.tsv: renamed {d} function{s}", .{ applied, if (applied == 1) "" else "s" });
    }

    /// `view.txt`: the screen in words, same facts as the `view` command.
    fn writeViewText(self: *Session, w: *std.Io.Writer) !void {
        const project = if (self.project) |*value| value else return;
        try w.print("tab: {s}\n", .{if (self.active_tab == 0) "assembly" else "calls"});
        if (project.targetByLocation(self.selection_address, self.selection_library)) |target| {
            try w.print("function: {s}  0x{x}", .{ target.display_name, target.address });
            if (project.libraryIdentity(target.library_index)) |library| try w.print("  [{s}]", .{library});
            try w.writeByte('\n');
        }
        if (self.decomp_cursor_line) |line| {
            var rendered: std.ArrayList(u8) = .empty;
            defer rendered.deinit(self.allocator);
            var spans: std.ArrayList(LineSpan) = .empty;
            defer spans.deinit(self.allocator);
            try self.renderDecompLine(self.allocator, line, &rendered, &spans);
            try w.print("c line {d}: {s}\n", .{ line + 1, std.mem.trim(u8, rendered.items, " \t") });
        }
        const tab = self.activeCallTab() orelse return;
        const view = if (tab.view) |*value| value else return;
        const graph = self.tabGraph(tab) orelse return;
        try w.writeAll("\n");
        try view.writeText(w, graph, project);
    }

    fn decompilationArrived(self: *Session) void {
        const assembly_address: ?u64 = if (self.focus == .assembly and self.decomp_cursor_line == null and self.linked_asm_addresses.items.len == 1)
            self.linked_asm_addresses.items[0]
        else
            null;
        self.decomp_scroll = 0;
        self.decomp_cursor_line = null;
        self.decomp_selected = null;
        self.applyPendingDecompPosition();
        if (assembly_address) |address| {
            if (self.decomp_cursor_line == null) {
                const project = self.project orelse return;
                const decompilation = project.decompilation orelse return;
                const line = decompilation.lineForAddress(address) orelse return;
                self.decomp_cursor_line = line;
                self.decomp_scroll = line -| 2;
            }
        }
        self.refreshLinkedAsmAddresses();
    }

    // ---- call chains -----------------------------------------------------

    fn requestCallGraph(self: *Session) void {
        if (self.call_graph != null or self.call_graph_building) return;
        const project = if (self.project) |*value| value else return;
        if (project.app_symbols.len == 0) return;
        const spans = self.allocator.alloc(callgraph.Span, project.app_symbols.len) catch {
            self.setStatus(true, "out of memory requesting the call graph");
            return;
        };
        for (project.app_symbols, spans) |symbol, *span| span.* = .{ .address = symbol.address, .size = symbol.size };
        if (self.call_graph_error) |message| self.allocator.free(message);
        self.call_graph_error = null;
        self.call_graph_token +%= 1;
        self.call_graph_building = true;
        self.analysis.callGraph(self.call_graph_token, project.binary_path, spans) catch {
            self.call_graph_building = false;
            self.setStatus(true, "could not queue the call graph");
        };
    }

    fn attachCallView(self: *Session, tab: *CallTab) void {
        if (tab.view != null) return;
        if (tab.trace_key != null) {
            const graph = self.tabGraph(tab) orelse return;
            tab.view = callview.Tab.init(graph.flow.?.center);
            return;
        }
        const graph = if (self.call_graph) |*value| value else return;
        const project = if (self.project) |*value| value else return;
        const node = graph.nodeFor(project, tab.location, tab.raw_name) orelse {
            tab.missing = true;
            return;
        };
        tab.view = callview.Tab.init(node);
    }

    fn activeCallTab(self: *Session) ?*CallTab {
        if (self.active_tab == 0 or self.active_tab > self.call_tabs.items.len) return null;
        return &self.call_tabs.items[self.active_tab - 1];
    }

    /// The graph a tab draws: its value trace, or the session call graph.
    fn tabGraph(self: *Session, tab: *const CallTab) ?*callview.Graph {
        const key = tab.trace_key orelse return if (self.call_graph) |*graph| graph else null;
        const entry = self.traceEntry(key) orelse return null;
        return if (entry.graph) |*graph| graph else null;
    }

    fn traceEntry(self: *Session, key: u64) ?*TraceEntry {
        for (self.traces.items) |*entry| if (entry.key == key) return entry;
        return null;
    }

    fn traceInUse(self: *const Session, key: u64) bool {
        for (self.call_tabs.items) |tab| if (tab.trace_key == key) return true;
        return false;
    }

    /// Queues a trace unless it is cached or running; a failed one retries.
    /// Returns its key, or null when it could not be queued.
    fn requestTrace(self: *Session, seed: analysis.TraceSeed) ?u64 {
        const key = seed.key();
        if (self.traceEntry(key)) |entry| {
            if (entry.err == null) return key;
            self.dropTrace(key);
        }
        const project = if (self.project) |*value| value else return null;
        if (project.app_symbols.len == 0) {
            self.setStatus(true, "no functions to trace through");
            return null;
        }
        // Bounded cache: drop the oldest finished trace no tab shows.
        while (self.traces.items.len >= max_traces) {
            const victim = for (self.traces.items) |entry| {
                if ((entry.graph != null or entry.err != null) and !self.traceInUse(entry.key)) break entry.key;
            } else break;
            self.dropTrace(victim);
        }
        const spans = self.allocator.alloc(callgraph.Span, project.app_symbols.len) catch {
            self.setStatus(true, "out of memory requesting the trace");
            return null;
        };
        for (project.app_symbols, spans) |symbol, *span| span.* = .{ .address = symbol.address, .size = symbol.size };
        self.trace_token +%= 1;
        self.traces.append(self.allocator, .{ .key = key, .token = self.trace_token }) catch {
            self.allocator.free(spans);
            self.setStatus(true, "out of memory requesting the trace");
            return null;
        };
        self.analysis.trace(self.trace_token, project.binary_path, spans, seed) catch {
            _ = self.traces.pop();
            self.setStatus(true, "could not queue the trace");
            return null;
        };
        return key;
    }

    fn dropTrace(self: *Session, key: u64) void {
        for (self.traces.items, 0..) |*entry, index| {
            if (entry.key != key) continue;
            entry.deinit(self.allocator);
            _ = self.traces.orderedRemove(index);
            return;
        }
    }

    /// Takes ownership of `target`. A tab already showing the trace is reused.
    fn openTraceTab(self: *Session, target: TraceTarget) void {
        const owned = target;
        defer self.allocator.free(owned.seed.name);
        const key = self.requestTrace(owned.seed) orelse {
            self.allocator.free(owned.title);
            return;
        };
        for (self.call_tabs.items, 0..) |tab, index| {
            if (tab.trace_key != key) continue;
            self.allocator.free(owned.title);
            self.selectTab(index + 1);
            return;
        }
        const location: model.CodeLocation = .{ .address = owned.seed.value, .library = null };
        self.call_tabs.append(self.allocator, .{ .location = location, .raw_name = owned.title, .trace_key = key }) catch {
            self.allocator.free(owned.title);
            self.setStatus(true, "could not open a trace tab");
            return;
        };
        self.attachCallView(&self.call_tabs.items[self.call_tabs.items.len - 1]);
        self.selectTab(self.call_tabs.items.len);
    }

    /// Takes ownership of `target`; starts the trace while the question is
    /// on screen.
    fn askTrace(self: *Session, target: TraceTarget) void {
        var owned = target;
        if (self.confirm) |*old| old.deinit(self.allocator);
        self.confirm = null;
        const raw = self.allocator.alloc(u8, 0) catch {
            owned.deinit(self.allocator);
            return;
        };
        const display = self.allocator.dupe(u8, owned.title) catch {
            self.allocator.free(raw);
            owned.deinit(self.allocator);
            return;
        };
        self.confirm = .{ .location = .{ .address = 0, .library = null }, .raw_name = raw, .display = display, .trace = owned };
        _ = self.requestTrace(owned.seed);
    }

    fn activeCallView(self: *Session) ?*callview.Tab {
        const tab = self.activeCallTab() orelse return null;
        return if (tab.view) |*view| view else null;
    }

    /// Where `c` points: the call on the clicked instruction or C line (or
    /// the clicked function name), else the function being read.
    fn callChainTarget(self: *Session) ?model.Target {
        const project = if (self.project) |*value| value else return null;
        switch (self.focus) {
            .assembly => if (self.asm_cursor_address) |address| {
                for (project.assembly) |line| {
                    if (line.address != address) continue;
                    if (callgraph.parseInstruction(address, line.text)) |branch| {
                        if (!branch.indirect) {
                            if (project.targetAnywhere(branch.target)) |target| return target;
                        }
                        if (branch.label.len != 0 and std.mem.indexOfScalar(u8, branch.label, '+') == null) {
                            if (project.findSymbol(callgraph.baseName(branch.label))) |target| return target;
                        }
                    }
                    break;
                }
            },
            .decompilation => if (project.decompilation) |decompilation| {
                var candidates: [2]?model.DecompAnnotation = .{ null, null };
                if (self.decomp_selected) |selected| {
                    if (selected.annotation < decompilation.annotations.len) candidates[0] = decompilation.annotations[selected.annotation];
                }
                if (self.decomp_cursor_line) |line| if (decompilation.lineRange(line)) |range| {
                    for (decompilation.annotations) |annotation| {
                        if (annotation.kind != .function or annotation.end <= range.start or annotation.start >= range.end) continue;
                        candidates[1] = annotation;
                        break;
                    }
                };
                for (candidates) |candidate| {
                    const annotation = candidate orelse continue;
                    if (annotation.kind != .function) continue;
                    if (annotation.address) |address| {
                        if (project.targetAnywhere(address)) |target| return target;
                    }
                    // Imports are annotated with their PLT address and an
                    // r2 name (`sym.imp.printf`): resolve them by name.
                    if (project.findSymbol(model.stripSymbolPrefix(annotation.name))) |target| return target;
                }
            },
            .sidebar, .calls => {},
        }
        return project.targetByLocation(self.selection_address, self.selection_library);
    }

    fn askCallChain(self: *Session, target: model.Target) void {
        if (self.confirm) |*old| old.deinit(self.allocator);
        self.confirm = null;
        const raw = self.allocator.dupe(u8, target.raw_name) catch return;
        const display = self.allocator.dupe(u8, target.display_name) catch {
            self.allocator.free(raw);
            return;
        };
        self.confirm = .{ .location = .{ .address = target.address, .library = target.library_index }, .raw_name = raw, .display = display };
        // Start building while the question is on screen.
        self.requestCallGraph();
    }

    fn dismissConfirm(self: *Session) void {
        if (self.confirm) |*confirm| confirm.deinit(self.allocator);
        self.confirm = null;
    }

    fn applyConfirm(self: *Session) void {
        const confirm = self.confirm orelse return;
        self.confirm = null;
        self.allocator.free(confirm.display);
        if (confirm.trace) |trace| {
            self.allocator.free(confirm.raw_name);
            var owned = trace;
            if (confirm.yes) self.openTraceTab(owned) else owned.deinit(self.allocator);
            return;
        }
        if (!confirm.yes) {
            self.allocator.free(confirm.raw_name);
            return;
        }
        self.openCallTab(confirm.location, confirm.raw_name);
    }

    fn handleConfirmEvent(self: *Session, event: harness_mod.InputEvent) void {
        const confirm = if (self.confirm) |*value| value else return;
        switch (event) {
            .cursor_left => confirm.yes = true,
            .cursor_right => confirm.yes = false,
            .completion_accept => confirm.yes = !confirm.yes,
            .insert_text => |text| if (text.len == 1) switch (text[0]) {
                'y', 'Y' => {
                    confirm.yes = true;
                    self.applyConfirm();
                },
                'n', 'N' => self.dismissConfirm(),
                'h' => confirm.yes = true,
                'l' => confirm.yes = false,
                else => {},
            },
            .newline => self.applyConfirm(),
            .completion_dismiss => self.dismissConfirm(),
            else => {},
        }
    }

    /// Takes ownership of `raw_name`. A tab already centered there is reused.
    fn openCallTab(self: *Session, location: model.CodeLocation, raw_name: []u8) void {
        for (self.call_tabs.items, 0..) |tab, index| {
            if (tab.trace_key != null or !tab.location.eql(location)) continue;
            self.allocator.free(raw_name);
            self.selectTab(index + 1);
            return;
        }
        self.call_tabs.append(self.allocator, .{ .location = location, .raw_name = raw_name }) catch {
            self.allocator.free(raw_name);
            self.setStatus(true, "could not open a call-chain tab");
            return;
        };
        self.attachCallView(&self.call_tabs.items[self.call_tabs.items.len - 1]);
        self.requestCallGraph();
        self.selectTab(self.call_tabs.items.len);
    }

    fn selectTab(self: *Session, index: usize) void {
        if (index > self.call_tabs.items.len) return;
        self.preview_delay = null;
        self.canvas_drag = null;
        if (index == self.active_tab) {
            self.focus = if (index == 0) .assembly else .calls;
            return;
        }
        const from_assembly = self.active_tab == 0;
        self.active_tab = index;
        if (index == 0) {
            self.focus = .assembly;
            self.restoreCallHome();
            return;
        }
        if (from_assembly) self.call_home = .{ .address = self.selection_address, .library = self.selection_library };
        self.focus = .calls;
        // Bring the C pane back to this tab's selection.
        if (self.activeCallView()) |view| view.selection_changed = true;
    }

    fn cycleTab(self: *Session) void {
        if (self.call_tabs.items.len == 0) return;
        self.selectTab((self.active_tab + 1) % (self.call_tabs.items.len + 1));
    }

    fn closeTab(self: *Session, index: usize) void {
        if (index == 0 or index > self.call_tabs.items.len) return;
        const was_active = self.active_tab == index;
        self.call_tabs.items[index - 1].deinit(self.allocator);
        _ = self.call_tabs.orderedRemove(index - 1);
        if (!was_active) {
            if (self.active_tab > index) self.active_tab -= 1;
            return;
        }
        if (self.call_tabs.items.len == 0) {
            self.active_tab = 0;
            self.focus = .assembly;
            self.restoreCallHome();
            return;
        }
        self.active_tab = @min(index, self.call_tabs.items.len);
        self.focus = .calls;
        if (self.activeCallView()) |view| view.selection_changed = true;
    }

    /// Leaving the call view without opening a card returns to the function
    /// that was on screen before it.
    fn restoreCallHome(self: *Session) void {
        const home = self.call_home orelse return;
        self.call_home = null;
        if (home.address == self.selection_address and home.library == self.selection_library) return;
        const project = if (self.project) |*value| value else return;
        const target = project.targetByLocation(home.address, home.library) orelse return;
        self.jumpTo(target, false);
    }

    /// Per-frame: layout on change, springs, debounced preview.
    fn updateCallView(self: *Session, dt: f32) void {
        self.ui_time += dt;
        const project = if (self.project) |*value| value else return;
        const tab = self.activeCallTab() orelse return;
        const graph = self.tabGraph(tab) orelse return;
        self.attachCallView(tab);
        const view = if (tab.view) |*value| value else return;
        view.ensureBuilt(self.allocator, graph, project, @floatFromInt(self.options.font_px)) catch {
            self.setStatus(true, "out of memory laying out the call view");
            return;
        };
        view.update(dt);
        if (view.selection_changed) {
            view.selection_changed = false;
            self.preview_delay = if (self.preview_now) 0 else 0.18;
            self.preview_now = false;
        }
        if (self.preview_delay) |delay| {
            const left = delay - dt;
            if (left > 0) {
                self.preview_delay = left;
            } else {
                self.preview_delay = null;
                self.previewSelected();
            }
        }
    }

    fn previewSelected(self: *Session) void {
        const project = if (self.project) |*value| value else return;
        const tab = self.activeCallTab() orelse return;
        const graph = self.tabGraph(tab) orelse return;
        const view = if (tab.view) |*value| value else return;
        const node = view.selectedNode() orelse return;
        const target = graph.target(project, node.graph_node) orelse {
            if (graph.isSeed(node.graph_node))
                self.setStatusFmt(false, "{s} is the traced data itself", .{graph.label(project, node.graph_node)})
            else
                self.setStatusFmt(false, "{s} is imported from a library that is not indexed", .{graph.label(project, node.graph_node)});
            return;
        };
        const site = landingSite(view, graph);
        self.jumpTo(target, false);
        self.pending_call_site = site;
        self.applyCallSiteHighlight();
    }

    /// Enter / double-click: the card becomes the function on screen, as a
    /// recorded jump, and the assembly tab returns.
    fn commitSelected(self: *Session) void {
        const project = if (self.project) |*value| value else return;
        const tab = self.activeCallTab() orelse return;
        const graph = self.tabGraph(tab) orelse return;
        const view = if (tab.view) |*value| value else return;
        const node = view.selectedNode() orelse return;
        const target = graph.target(project, node.graph_node) orelse {
            self.setStatusFmt(true, "{s} has no code in the analysed files", .{graph.label(project, node.graph_node)});
            return;
        };
        const site = landingSite(view, graph);
        self.jumpTo(target, false);
        self.recordJump(target);
        self.pending_call_site = site;
        self.applyCallSiteHighlight();
        self.call_home = null;
        self.preview_delay = null;
        self.active_tab = 0;
        self.focus = .assembly;
        self.setStatusFmt(false, "opened {s}", .{target.display_name});
    }

    /// Lands the C cursor on the call the preview leads through, once the
    /// decompilation is on screen (now, or when it arrives).
    fn applyCallSiteHighlight(self: *Session) void {
        const site = self.pending_call_site orelse return;
        const project = if (self.project) |*value| value else return;
        const decompilation = project.decompilation orelse return;
        self.pending_call_site = null;
        var line = decompilation.lineForAddress(site);
        if (line == null) {
            // No annotation at the call itself: the closest statement before it.
            var best: ?model.DecompAnnotation = null;
            for (decompilation.annotations) |annotation| {
                const address = annotation.address orelse continue;
                if (address > site or address < project.decompilation_address) continue;
                if (best == null or address > best.?.address.?) best = annotation;
            }
            if (best) |annotation| line = decompilation.lineAt(annotation.start);
        }
        const found = line orelse return;
        self.decomp_cursor_line = found;
        self.decomp_selected = null;
        self.decomp_scroll = found -| 4;
        self.refreshLinkedAsmAddresses();
        self.focusAssembly(site);
    }

    fn recenterCallView(self: *Session, index: u32) void {
        const project = if (self.project) |*value| value else return;
        const tab = self.activeCallTab() orelse return;
        const graph = self.tabGraph(tab) orelse return;
        const view = if (tab.view) |*value| value else return;
        if (index >= view.nodes.items.len) return;
        const graph_node = view.nodes.items[index].graph_node;
        view.recenter(index);
        // A trace keeps its title: the seed did not change.
        if (tab.trace_key != null) return;
        // The tab is now about the new center: label and identity follow.
        if (graph.target(project, graph_node)) |target| {
            const raw = self.allocator.dupe(u8, target.raw_name) catch return;
            self.allocator.free(tab.raw_name);
            tab.raw_name = raw;
            tab.location = .{ .address = target.address, .library = target.library_index };
        }
    }

    fn canvasRect(self: *const Session, width: f32, height: f32) batcher_mod.Rect {
        const split = self.layout.contentSplit(self.options.font_px, width, height);
        const top = headerRuleY(self.options.font_px) + 1;
        return .{ .x = split.asm_x, .y = top, .w = split.asm_w, .h = @max(0, split.asm_bottom - top) };
    }

    const TabHit = struct { index: usize, close: bool };
    const TabExtent = struct { w: f32, close: f32 };

    fn tabLabel(self: *const Session, buf: []u8, short: []u8, index: usize) []const u8 {
        if (index == 0) return "Assembly";
        const tab = self.call_tabs.items[index - 1];
        if (tab.trace_key != null) {
            const label = std.fmt.bufPrint(buf, "↝ {s}", .{tab.raw_name}) catch return "↝";
            return callview.truncate(short, label, 26);
        }
        const name = if (self.project) |*project|
            project.displayForAddress(tab.location.address, tab.location.library) orelse tab.raw_name
        else
            tab.raw_name;
        const label = std.fmt.bufPrint(buf, "↕ {s}", .{name}) catch return "↕";
        return callview.truncate(short, label, 26);
    }

    fn tabExtent(self: *const Session, index: usize) TabExtent {
        var buf: [256]u8 = undefined;
        var short: [256]u8 = undefined;
        const label = self.tabLabel(&buf, &short, index);
        const cell = decompCellWidth(self.options.font_px);
        const cells: f32 = @floatFromInt(std.unicode.utf8CountCodepoints(label) catch label.len);
        const close: f32 = if (index == 0) 0 else cell * 2.6;
        return .{ .w = cells * cell + 26 + close, .close = close };
    }

    /// The main-area tab strip shares the assembly pane's header band; it
    /// exists only once a call tab is open.
    fn tabAt(self: *const Session, width: f32, height: f32, px: f32, py: f32) ?TabHit {
        if (self.call_tabs.items.len == 0 or py > headerRuleY(self.options.font_px)) return null;
        const split = self.layout.contentSplit(self.options.font_px, width, height);
        var x = split.asm_x;
        for (0..self.call_tabs.items.len + 1) |index| {
            const extent = self.tabExtent(index);
            if (px >= x and px < x + extent.w)
                return .{ .index = index, .close = extent.close > 0 and px >= x + extent.w - extent.close };
            x += extent.w + 4;
        }
        return null;
    }

    fn handleConfirmMouse(self: *Session, event: harness_mod.InputEvent, scale: f32, width: f32, height: f32) void {
        const confirm = if (self.confirm) |*value| value else return;
        const layout = confirmLayout(width, height, self.options.font_px);
        switch (event) {
            .mouse_motion => |mouse| {
                const px = mouse.x * scale;
                const py = mouse.y * scale;
                self.pointer = .{ px, py };
                if (rectContains(layout.yes, px, py)) confirm.yes = true;
                if (rectContains(layout.no, px, py)) confirm.yes = false;
            },
            .mouse_button_down => |mouse| {
                if (mouse.button != platform_mod.c.SDL_BUTTON_LEFT) return;
                const px = mouse.x * scale;
                const py = mouse.y * scale;
                if (rectContains(layout.yes, px, py)) {
                    confirm.yes = true;
                    self.applyConfirm();
                } else if (rectContains(layout.no, px, py) or !rectContains(layout.panel, px, py)) {
                    self.dismissConfirm();
                }
            },
            else => {},
        }
    }

    fn pointerInCanvas(self: *const Session, width: f32, height: f32, px: f32, py: f32) bool {
        if (self.active_tab == 0 or self.active_tab > self.call_tabs.items.len) return false;
        const rect = self.canvasRect(width, height);
        return px >= rect.x and px <= rect.x + rect.w and py >= rect.y and py <= rect.y + rect.h;
    }

    /// Screen area of a focusable pane (the call canvas shares the assembly slot).
    fn paneRect(self: *const Session, pane: Focus, width: f32, height: f32) batcher_mod.Rect {
        const split = self.layout.contentSplit(self.options.font_px, width, height);
        return switch (pane) {
            .sidebar => .{ .x = 0, .y = 0, .w = self.layout.sidebarWidth(width, height, self.options.font_px), .h = height - statusHeight(self.options.font_px) },
            .assembly, .calls => .{ .x = split.asm_x, .y = 0, .w = split.asm_w, .h = split.asm_bottom },
            .decompilation => .{ .x = split.decomp_x, .y = split.decomp_y, .w = split.decomp_w, .h = split.decomp_h },
        };
    }

    fn paneAt(self: *const Session, width: f32, height: f32, px: f32, py: f32) ?Focus {
        const main: Focus = if (self.active_tab != 0 and self.active_tab <= self.call_tabs.items.len) .calls else .assembly;
        for ([_]Focus{ .sidebar, .decompilation, main }) |pane| {
            if (rectContains(self.paneRect(pane, width, height), px, py)) return pane;
        }
        return null;
    }

    /// Keys while the call canvas owns focus. Up is the future, down the past.
    fn handleCallsEvent(self: *Session, event: harness_mod.InputEvent, width: f32, height: f32) bool {
        const rect = self.canvasRect(width, height);
        const view = self.activeCallView();
        switch (event) {
            .cursor_up => if (view) |v| v.navigate(rect, .up),
            .cursor_down => if (view) |v| v.navigate(rect, .down),
            .cursor_left => if (view) |v| v.navigate(rect, .left),
            .cursor_right => if (view) |v| v.navigate(rect, .right),
            .cursor_home => if (view) |v| v.fit(rect, true),
            .newline => self.commitSelected(),
            .completion_dismiss => self.selectTab(0),
            .completion_accept => self.cycleTab(),
            .terminal_control => |byte| {
                if (byte != 23) return false;
                self.closeTab(self.active_tab);
            },
            .insert_text => |text| {
                if (text.len != 1) return true;
                const v = view orelse return true;
                switch (text[0]) {
                    'k' => v.navigate(rect, .up),
                    'j' => v.navigate(rect, .down),
                    'h' => v.navigate(rect, .left),
                    'l' => v.navigate(rect, .right),
                    'f', '0' => v.fit(rect, true),
                    '=', '+' => v.zoomBy(1.25),
                    '-' => v.zoomBy(0.8),
                    'c' => self.recenterCallView(v.selected),
                    ' ' => {
                        const node = v.selectedNode() orelse return true;
                        const direction: callview.Direction = if (node.direction == .center)
                            (if (v.callees_range.hidden != 0 or v.callers_range.hidden == 0) .callee else .caller)
                        else
                            node.direction;
                        v.toggle(self.allocator, v.selected, direction) catch {};
                    },
                    else => {},
                }
            },
            else => return false,
        }
        return true;
    }

    fn handleCanvasPress(self: *Session, width: f32, height: f32, px: f32, py: f32, clicks: u8) void {
        self.focus = .calls;
        self.selection = null;
        self.selecting = false;
        const rect = self.canvasRect(width, height);
        if (self.activeCallView()) |view| {
            if (view.badgeAt(rect, px, py)) |badge| {
                view.toggle(self.allocator, badge.index, badge.direction) catch {};
                return;
            }
            if (view.nodeAt(rect, px, py)) |index| {
                view.select(index);
                self.preview_now = true;
                if (clicks >= 2) {
                    self.commitSelected();
                    return;
                }
            }
        }
        // Any press can become a pan: the canvas follows the pointer.
        self.canvas_drag = .{ .x = px, .y = py };
    }

    fn freeXrefs(self: *Session) void {
        for (self.xrefs) |*xref| xref.deinit(self.allocator);
        self.allocator.free(self.xrefs);
        self.xrefs = &.{};
    }

    fn rebuildRows(self: *Session) void {
        if (self.project == null) {
            self.rows.clearRetainingCapacity();
            return;
        }
        // Remember what the cursor pointed at; toggling a library or applying
        // a rename must not throw the user back to the top of the list.
        const previous: ?Row = if (self.cursor_row < self.rows.items.len) self.rows.items[self.cursor_row] else null;
        self.rows.clearRetainingCapacity();
        const project = if (self.project) |*value| value else return;
        const filter = self.filter.items;
        switch (self.sidebar_tab) {
            .symbols => {
                for (project.app_symbols) |*symbol| {
                    if (!symbolMatches(symbol, filter)) continue;
                    self.rows.append(self.allocator, .{
                        .kind = .app_symbol,
                        .name = symbol.display_name,
                        .address = symbol.address,
                    }) catch return;
                }
                if (filter.len != 0) {
                    // A search covers every library export, including symbols
                    // whose library row is currently collapsed.
                    for (project.libraries, 0..) |*library, index| {
                        for (library.symbols) |*symbol| {
                            if (!symbolMatches(symbol, filter)) continue;
                            self.rows.append(self.allocator, .{
                                .kind = .library_symbol,
                                .name = symbol.display_name,
                                .address = symbol.address,
                                .library = index,
                                .depth = 1,
                            }) catch return;
                        }
                    }
                } else {
                    self.rows.append(self.allocator, .{
                        .kind = .libraries_header,
                        .name = "Linked libraries",
                        .expanded = self.libraries_open,
                        .depth = 0,
                    }) catch return;
                    if (self.libraries_open) {
                        for (project.libraries, 0..) |*library, index| {
                            self.rows.append(self.allocator, .{
                                .kind = .library,
                                .name = library.name,
                                .library = index,
                                .expanded = library.expanded,
                                .depth = 1,
                            }) catch return;
                            if (!library.expanded) continue;
                            for (library.symbols) |*symbol| {
                                self.rows.append(self.allocator, .{
                                    .kind = .library_symbol,
                                    .name = symbol.display_name,
                                    .address = symbol.address,
                                    .library = index,
                                    .depth = 2,
                                }) catch return;
                            }
                        }
                    }
                }
            },
            .strings => {
                for (project.strings) |*entry| {
                    if (filter.len != 0 and !model.containsIgnoreCase(entry.text, filter)) continue;
                    self.rows.append(self.allocator, .{
                        .kind = .string_entry,
                        .name = entry.text,
                        .address = entry.address,
                    }) catch return;
                }
            },
        }
        self.cursor_row = if (previous) |old| self.findRowLike(old) orelse 0 else 0;
        self.clampScroll();
        // Renames land here too; call cards re-measure their labels.
        for (self.call_tabs.items) |*tab| if (tab.view) |*view| {
            view.dirty = true;
        };
    }

    /// Printable input belongs to whichever pane was clicked last. The C pane
    /// owns x/d; the assembly pane has no text commands, so typing there
    /// neither jumps nor leaks into the sidebar filter.
    fn typeText(self: *Session, text: []const u8) void {
        if ((self.focus == .assembly or self.focus == .decompilation) and std.mem.eql(u8, text, "h")) {
            self.toggleWordMark();
            return;
        }
        if ((self.focus == .assembly or self.focus == .decompilation) and std.mem.eql(u8, text, "H")) {
            self.clearWordMarks();
            return;
        }
        switch (self.focus) {
            .sidebar => self.appendFilter(text),
            .decompilation => if (!self.handleDecompCommand(text)) self.handleCallChainKey(text),
            .assembly => self.handleCallChainKey(text),
            .calls => {},
        }
    }

    /// `c` in the assembly or C pane asks for the call chain of the call
    /// under the cursor, else of the function being read; `t` asks to trace
    /// the value under the cursor.
    fn handleCallChainKey(self: *Session, text: []const u8) void {
        if (std.mem.eql(u8, text, "t")) {
            const target = self.traceTarget() orelse {
                self.setStatus(true, "nothing to trace here: pick an assigned variable, global, parameter, call or constant");
                return;
            };
            self.askTrace(target);
            return;
        }
        if (!std.mem.eql(u8, text, "c")) return;
        const target = self.callChainTarget() orelse {
            self.setStatus(true, "select a function first");
            return;
        };
        self.askCallChain(target);
    }

    /// What a trace starts from: the global, parameter, call or constant
    /// under the cursor in the C or assembly pane, or the selected sidebar
    /// string or function. Traces cover the analysed binary only.
    fn traceTarget(self: *Session) ?TraceTarget {
        const project = if (self.project) |*value| value else return null;
        var title_buf: [256]u8 = undefined;
        switch (self.focus) {
            .sidebar => {
                if (self.cursor_row >= self.rows.items.len) return null;
                const row = self.rows.items[self.cursor_row];
                switch (row.kind) {
                    .string_entry => {
                        var short: [96]u8 = undefined;
                        const title = std.fmt.bufPrint(&title_buf, "\"{s}\"", .{callview.truncate(&short, row.name, 20)}) catch row.name;
                        return TraceTarget.init(self.allocator, .{ .kind = .memory, .value = row.address }, title);
                    },
                    .app_symbol, .library_symbol => {
                        const target = project.targetByLocation(row.address, row.library) orelse return null;
                        return self.resultTarget(target, &title_buf);
                    },
                    .libraries_header, .library => return null,
                }
            },
            .decompilation => {
                if (self.selection_library != null) return null;
                const decompilation = if (project.decompilation) |*value| value else return null;
                const index = self.decompAnnotationIndex() orelse return null;
                if (index >= decompilation.annotations.len) return null;
                const annotation = decompilation.annotations[index];
                const name = model.stripSymbolPrefix(annotation.name);
                switch (annotation.kind) {
                    .global => {
                        const address = annotation.address orelse return null;
                        return TraceTarget.init(self.allocator, .{ .kind = .memory, .value = address, .name = name }, name);
                    },
                    .parameter => {
                        const slot = parameterSlot(decompilation, annotation.name) orelse return null;
                        const function = project.targetByLocation(project.decompilation_address, null) orelse return null;
                        const title = std.fmt.bufPrint(&title_buf, "{s} (arg{d} of {s})", .{ name, slot + 1, function.display_name }) catch name;
                        return TraceTarget.init(self.allocator, .{ .kind = .param, .value = function.address, .index = slot }, title);
                    },
                    .function => {
                        const resolved = if (annotation.address) |address| project.targetAnywhere(address) else null;
                        const target = resolved orelse project.findSymbol(name) orelse return null;
                        return self.resultTarget(target, &title_buf);
                    },
                    .constant => {
                        if (annotation.end > decompilation.code.len or annotation.start >= annotation.end) return null;
                        const text = std.mem.trim(u8, decompilation.code[annotation.start..annotation.end], " \t");
                        const value = parseConstant(text) orelse return null;
                        return TraceTarget.init(self.allocator, .{ .kind = .constant, .value = value }, text);
                    },
                    .local => {
                        const assigned = decompilation.annotations[localAssignment(decompilation, index) orelse return null];
                        var addresses: std.ArrayList(u64) = .empty;
                        defer addresses.deinit(self.allocator);
                        decompilation.appendLineAddresses(self.allocator, decompilation.lineAt(assigned.start), &addresses) catch return null;
                        // Only this function's instructions; global annotations carry data addresses.
                        var lo: u64 = std.math.maxInt(u64);
                        var hi: u64 = 0;
                        for (addresses.items) |address| for (project.assembly) |line| {
                            if (line.address != address) continue;
                            lo = @min(lo, address);
                            hi = @max(hi, address);
                            break;
                        };
                        if (lo > hi) return null;
                        const function = project.targetByLocation(project.decompilation_address, null) orelse return null;
                        const display = project.decompTokenName(project.decompilation_address, annotation, null);
                        const title = std.fmt.bufPrint(&title_buf, "{s} (in {s})", .{ display, function.display_name }) catch display;
                        return TraceTarget.init(self.allocator, .{ .kind = .local, .value = function.address, .lo = lo, .hi = hi }, title);
                    },
                    .other => return null,
                }
            },
            .assembly => {
                if (self.selection_library != null) return null;
                const address = self.asm_cursor_address orelse return null;
                const line = for (project.assembly) |line| {
                    if (line.address == address) break line;
                } else return null;
                if (callgraph.parseInstruction(address, line.text)) |branch| {
                    if (branch.jump) return null;
                    const resolved = if (branch.indirect) null else project.targetAnywhere(branch.target);
                    const target = resolved orelse project.findSymbol(callgraph.baseName(branch.label)) orelse return null;
                    return self.resultTarget(target, &title_buf);
                }
                return asmTraceTarget(self.allocator, line.text);
            },
            .calls => return null,
        }
    }

    /// A function's return value; library functions are traced as the
    /// binary's imports of the same name.
    fn resultTarget(self: *Session, target: model.Target, title_buf: []u8) ?TraceTarget {
        const title = std.fmt.bufPrint(title_buf, "{s}() result", .{target.display_name}) catch target.display_name;
        const value = if (target.library_index == null) target.address else 0;
        return TraceTarget.init(self.allocator, .{ .kind = .result, .value = value, .name = callgraph.baseName(target.raw_name) }, title);
    }

    fn appendFilter(self: *Session, text: []const u8) void {
        if (self.mode != .project or self.filter.items.len + text.len > 256) return;
        self.filter.appendSlice(self.allocator, text) catch return;
        self.applyFilter();
    }

    fn backspaceFilter(self: *Session) void {
        if (self.filter.items.len == 0) return;
        var len = self.filter.items.len - 1;
        while (len > 0 and (self.filter.items[len] & 0xC0) == 0x80) len -= 1;
        self.filter.shrinkRetainingCapacity(len);
        self.applyFilter();
    }

    fn clearFilter(self: *Session) void {
        if (self.filter.items.len == 0) return;
        self.filter.clearRetainingCapacity();
        self.applyFilter();
    }

    /// A filter change starts a new result list at its first row.
    fn applyFilter(self: *Session) void {
        self.rebuildRows();
        self.cursor_row = 0;
        self.row_scroll = 0;
    }

    fn switchTab(self: *Session, tab: SidebarTab) void {
        if (self.sidebar_tab == tab) return;
        self.sidebar_tab = tab;
        self.cursor_row = 0;
        self.row_scroll = 0;
        self.rebuildRows();
    }

    fn findRowLike(self: *const Session, want: Row) ?usize {
        for (self.rows.items, 0..) |row, index| {
            if (row.kind != want.kind) continue;
            if (want.library != row.library) continue;
            if (want.kind == .library_symbol or want.kind == .app_symbol or want.kind == .string_entry) {
                if (row.address == want.address) return index;
            } else {
                return index;
            }
        }
        return null;
    }

    fn selectInitialSymbol(self: *Session) void {
        const project = if (self.project) |*value| value else return;
        var target: ?model.Target = null;
        if (project.findSymbol("main")) |main| {
            if (main.library_index == null) target = main;
        }
        if (target == null) {
            if (project.app_symbols.len > 0)
                target = model.targetOf(&project.app_symbols[0], null)
            else if (project.libraries.len > 0 and project.libraries[0].symbols.len > 0)
                target = model.targetOf(&project.libraries[0].symbols[0], 0);
        }
        if (target) |value| self.jumpTo(value, true);
    }

    fn jumpTo(self: *Session, target: model.Target, record: bool) void {
        if (self.project == null) return;
        self.pending_call_site = null;
        // An explicit navigation supersedes the call view's way back.
        if (record) self.call_home = null;
        // Re-picking the function already on screen must not tear it down and
        // refetch identical panes; a failed request can be retried.
        if (self.selection_address == target.address and
            self.selection_library == target.library_index and
            (self.decompiling or self.project.?.decompilation != null) and
            (self.disassembling or self.project.?.assembly.len != 0))
            return;
        self.cancelRename();
        // Park the outgoing panes under their own location before clearing;
        // the target may already be parked and can be installed below without
        // spawning radare2 or Ghidra again.
        const leaving_line = self.decomp_cursor_line;
        const leaving_annotation = if (self.decomp_selected) |selected| selected.annotation else null;
        self.project.?.stashPanes(.{
            .address = self.selection_address,
            .library = self.selection_library,
        });
        // Never leave the previous function's instructions or C under a new
        // header while the worker fetches the requested range.
        self.project.?.clearAssembly();
        self.project.?.clearDecompilation();
        self.selection_address = target.address;
        self.selection_library = target.library_index;
        if (self.findRowFor(target)) |index| self.setCursorRow(index);
        self.asm_scroll = 0;
        self.asm_end = 0;
        self.asm_first = null;
        self.asm_last = null;
        self.decompiling = true;
        self.disassembling = false;
        if (self.decomp_error) |message| self.allocator.free(message);
        self.decomp_error = null;
        self.decomp_scroll = 0;
        self.decomp_cursor_line = null;
        self.decomp_selected = null;
        self.selection = null;
        self.selecting = false;
        self.closeContextMenu();
        self.pending_decomp_line = null;
        self.pending_decomp_annotation = null;
        self.linked_asm_addresses.clearRetainingCapacity();
        self.asm_focus_address = null;
        self.xref_token +%= 1;
        self.disasm_token +%= 1;
        self.decomp_token +%= 1;
        const location = model.CodeLocation{ .address = target.address, .library = target.library_index };
        var restored_assembly = false;
        var restored_decompilation = false;
        if (self.project) |*project| {
            restored_assembly = project.restoreAssembly(location, target.display_name) catch false;
            if (project.restoreDecompilation(location)) {
                restored_decompilation = true;
                self.decompiling = false;
            }
        }
        if (restored_assembly) _ = self.applyAssemblyExtent(target.address, target.size);
        var queue_failed = false;
        if (self.project) |*project| {
            if (!restored_assembly) {
                self.disassembling = true;
                self.analysis.disassemble(
                    self.disasm_token,
                    project.assemblyPath(target),
                    target.display_name,
                    target.address,
                    target.size,
                    target.library_index,
                ) catch {
                    self.setStatus(true, "could not queue disassembly");
                    self.disassembling = false;
                    queue_failed = true;
                };
            }
            if (!restored_decompilation) {
                self.analysis.decompile(
                    self.decomp_token,
                    project.assemblyPath(target),
                    target.display_name,
                    target.address,
                    target.size,
                    target.library_index,
                ) catch {
                    self.decompiling = false;
                    self.setStatus(true, "could not queue decompilation");
                    queue_failed = true;
                };
            }
        }
        if (!queue_failed) {
            if (restored_decompilation)
                self.setStatusFmt(false, "{s} decompiled (cached)", .{target.display_name})
            else
                self.setStatusFmt(false, "loading {s}…", .{target.display_name});
        }
        if (record) {
            self.history.updatePosition(leaving_line, leaving_annotation);
            self.recordJump(target);
        }
    }

    fn findRowFor(self: *const Session, target: model.Target) ?usize {
        for (self.rows.items, 0..) |row, index| {
            if (row.library != target.library_index) continue;
            if (row.kind != .app_symbol and row.kind != .library_symbol) continue;
            if (row.address == target.address) return index;
        }
        return null;
    }

    fn setCursorRow(self: *Session, index: usize) void {
        if (self.rows.items.len == 0) {
            self.cursor_row = 0;
            return;
        }
        self.cursor_row = @min(index, self.rows.items.len - 1);
        self.ensureCursorVisible();
    }

    fn moveCursor(self: *Session, delta: isize) void {
        if (self.rows.items.len == 0) return;
        if (delta < 0) {
            const step: usize = @intCast(-delta);
            self.cursor_row = if (self.cursor_row > step) self.cursor_row - step else 0;
        } else {
            self.cursor_row = @min(self.cursor_row + @as(usize, @intCast(delta)), self.rows.items.len - 1);
        }
        self.ensureCursorVisible();
    }

    fn visibleSidebarRows(self: *Session, height: f32) usize {
        const row_h = lineHeight(self.options.font_px);
        const reserve = statusHeight(self.options.font_px) + 8;
        const usable = @max(0.0, height - sidebarRowsTop(self.options.font_px) - reserve);
        return @max(1, @as(usize, @intFromFloat(@floor(usable / row_h))));
    }

    fn ensureCursorVisible(self: *Session) void {
        const visible = @max(self.sidebar_visible, 1);
        if (self.cursor_row < self.row_scroll) self.row_scroll = self.cursor_row;
        if (self.cursor_row >= self.row_scroll + visible) self.row_scroll = self.cursor_row - visible + 1;
    }

    fn clampScroll(self: *Session) void {
        if (self.rows.items.len == 0) {
            self.row_scroll = 0;
            self.cursor_row = 0;
        } else {
            self.cursor_row = @min(self.cursor_row, self.rows.items.len - 1);
            self.row_scroll = clampRowScroll(self.row_scroll, self.rows.items.len, self.sidebar_visible);
        }
    }

    fn activateRow(self: *Session, index: usize) void {
        if (index >= self.rows.items.len) return;
        const row = self.rows.items[index];
        self.cursor_row = index;
        switch (row.kind) {
            .libraries_header => self.toggleLibraries(),
            .library => {
                if (row.library) |library_index| {
                    if (self.project) |*project| {
                        if (library_index < project.libraries.len)
                            project.libraries[library_index].expanded = !project.libraries[library_index].expanded;
                    }
                    self.rebuildRows();
                }
            },
            .app_symbol, .library_symbol => {
                if (self.project) |*project| {
                    if (project.targetByLocation(row.address, row.library)) |target|
                        self.jumpTo(target, true);
                }
            },
            .string_entry => {},
        }
    }

    fn historyBack(self: *Session) void {
        if (self.mark_applied > 0 and self.mark_edits.items[self.mark_applied - 1].jump == self.history.index) {
            self.mark_applied -= 1;
            self.applyMarkEdit(self.mark_edits.items[self.mark_applied], true);
            return;
        }
        self.history.updatePosition(self.decomp_cursor_line, if (self.decomp_selected) |selected| selected.annotation else null);
        const jump = self.history.previous() orelse {
            self.setStatus(false, "start of jump history");
            return;
        };
        self.jumpToHistory(jump);
    }

    fn historyForward(self: *Session) void {
        if (self.mark_applied < self.mark_edits.items.len and self.mark_edits.items[self.mark_applied].jump == self.history.index) {
            self.applyMarkEdit(self.mark_edits.items[self.mark_applied], false);
            self.mark_applied += 1;
            return;
        }
        self.history.updatePosition(self.decomp_cursor_line, if (self.decomp_selected) |selected| selected.annotation else null);
        const jump = self.history.next() orelse {
            self.setStatus(false, "end of jump history");
            return;
        };
        self.jumpToHistory(jump);
    }

    /// A new jump starts a new timeline: undone mark edits cannot be redone.
    fn recordJump(self: *Session, target: model.Target) void {
        const before = .{ self.history.index, self.history.items.items.len };
        self.history.record(target) catch {};
        if (before[0] != self.history.index or before[1] != self.history.items.items.len)
            self.dropMarkEdits(self.mark_applied);
    }

    /// Frees mark edits from index `from` on.
    fn dropMarkEdits(self: *Session, from: usize) void {
        for (self.mark_edits.items[from..]) |*edit| edit.deinit(self.allocator);
        self.mark_edits.shrinkRetainingCapacity(from);
        self.mark_applied = @min(self.mark_applied, from);
    }

    /// Takes ownership of `words` (freed on failure).
    fn recordMarkEdit(self: *Session, function: u64, added: bool, words: []model.Project.Mark) void {
        self.dropMarkEdits(self.mark_applied);
        var edit = MarkEdit{ .jump = self.history.index, .function = function, .library = self.selection_library, .added = added, .words = words };
        self.mark_edits.append(self.allocator, edit) catch return edit.deinit(self.allocator);
        self.mark_applied = self.mark_edits.items.len;
    }

    /// Plays an edit backward (`undo`) or forward again.
    fn applyMarkEdit(self: *Session, edit: MarkEdit, undo: bool) void {
        const project = if (self.project) |*value| value else return;
        const restore = edit.added != undo;
        for (edit.words) |mark| {
            if (restore)
                project.restoreHighlight(edit.function, mark.word, mark.color, project.libraryIdentity(edit.library)) catch {}
            else
                project.removeHighlight(edit.function, mark.word, edit.library);
        }
        self.setStatusFmt(false, "{s} {d} mark{s}", .{ if (restore) "restored" else "removed", edit.words.len, if (edit.words.len == 1) "" else "s" });
        self.persistMeta() catch self.setStatus(true, "Project save failed; changes remain in memory");
    }

    fn jumpToHistory(self: *Session, jump: model.Jump) void {
        const project = if (self.project) |*value| value else return;
        const target = project.targetByLocation(jump.address, jump.library_index) orelse model.Target{
            .raw_name = jump.raw_name,
            .display_name = project.displayForAddress(jump.address, jump.library_index) orelse jump.raw_name,
            .address = jump.address,
            .size = jump.size,
            .library_index = jump.library_index,
        };
        self.jumpTo(target, false);
        self.pending_decomp_line = jump.decomp_line;
        self.pending_decomp_annotation = jump.decomp_annotation;
        self.applyPendingDecompPosition();
    }

    /// Restores a history jump's C line once its decompilation is available,
    /// from the worker or the parked-pane cache.
    fn applyPendingDecompPosition(self: *Session) void {
        const line = self.pending_decomp_line orelse return;
        const project = if (self.project) |*value| value else return;
        const decompilation = project.decompilation orelse return;
        self.pending_decomp_line = null;
        const annotation = self.pending_decomp_annotation;
        self.pending_decomp_annotation = null;
        if (line >= decompilation.lineCount()) return;
        self.decomp_cursor_line = line;
        self.decomp_selected = null;
        self.decomp_scroll = line -| 2;
        self.refreshLinkedAsmAddresses();
        if (annotation) |index| {
            if (index < decompilation.annotations.len)
                self.decomp_selected = .{ .line = line, .annotation = index };
        }
    }

    fn toggleLibraries(self: *Session) void {
        self.libraries_open = !self.libraries_open;
        self.rebuildRows();
    }

    fn librariesHeaderIndex(self: *const Session) ?usize {
        for (self.rows.items, 0..) |row, index| {
            if (row.kind == .libraries_header) return index;
        }
        return null;
    }

    fn closePicker(self: *Session) void {
        self.cancelPointerGesture();
        self.picker.hide();
        self.picker_mode = .none;
        if (self.file_scan) |scan| {
            scan.destroy();
            self.file_scan = null;
        }
    }

    fn openProjectPicker(self: *Session) void {
        self.closePicker();
        var entries: std.ArrayList(picker_mod.Entry) = .empty;
        defer entries.deinit(self.allocator);
        entries.append(self.allocator, .{
            .text = "+  Open / new project",
            .detail = "choose a binary",
            .id = picker_action_id,
        }) catch return;
        for (self.entries, 0..) |entry, index| {
            entries.append(self.allocator, .{
                .text = entry.name,
                .detail = entry.binary,
                .id = @intCast(index),
            }) catch return;
        }
        self.picker.show(.commands, entries.items) catch return;
        self.picker_mode = .project;
    }

    fn switchToFilePicker(self: *Session) void {
        self.closePicker();
        self.picker.show(.files, &.{}) catch return;
        self.picker_mode = .file;
        const scan = picker_mod.FileScan.create(self.allocator, self.io, self.cwd, true) catch {
            self.setStatus(true, "could not start a file scan");
            return;
        };
        self.file_scan = scan;
    }

    fn pollFileScan(self: *Session) void {
        if (self.picker_mode != .file) return;
        const scan = self.file_scan orelse return;
        const chunk = (scan.poll() catch return) orelse return;
        var entries: std.ArrayList(picker_mod.Entry) = .empty;
        defer entries.deinit(self.allocator);
        for (chunk) |path| entries.append(self.allocator, .{ .text = path, .detail = "" }) catch return;
        self.picker.appendEntries(entries.items) catch {};
    }

    fn acceptPicker(self: *Session) void {
        switch (self.picker_mode) {
            .none => return,
            .project => {
                const entry = self.picker.selectedEntry() orelse return;
                if (entry.id == picker_action_id) {
                    self.switchToFilePicker();
                    return;
                }
                const index: usize = entry.id;
                if (index >= self.entries.len) return;
                const binary = self.entries[index].binary;
                self.closePicker();
                self.openBinary(binary) catch |err| self.setStatusFmt(true, "could not open: {s}", .{@errorName(err)});
            },
            .file => {
                const chosen = self.picker.selectedEntry();
                const path = if (chosen) |entry| entry.text else if (self.picker.query.items.len != 0)
                    self.picker.query.items
                else
                    return;
                self.closePicker();
                self.openBinary(path) catch |err| self.setStatusFmt(true, "could not open: {s}", .{@errorName(err)});
            },
            .xrefs => {
                const chosen = self.picker.selectedEntry() orelse return;
                const index: usize = chosen.id;
                self.closePicker();
                if (index < self.xrefs.len) self.jumpToXref(&self.xrefs[index]);
            },
        }
    }

    fn handleControl(self: *Session, line: []const u8) []u8 {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{ .allocate = .alloc_always }) catch {
            return self.errorReply("invalid JSON");
        };
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |object| object,
            else => return self.errorReply("command must be a JSON object"),
        };
        const cmd_value = root.get("cmd") orelse return self.errorReply("missing cmd");
        const command = switch (cmd_value) {
            .string => |text| text,
            else => return self.errorReply("cmd must be a string"),
        };
        if (std.mem.eql(u8, command, "status")) return self.statusReply();
        if (std.mem.eql(u8, command, "open")) {
            const path = jsonString(root.get("path")) orelse return self.errorReply("open requires path");
            self.openBinary(path) catch |err| return self.errorReplyNamed(@errorName(err));
            return self.replyJson(.{
                .ok = true,
                .opened = path,
                .analyzing = self.analyzing,
            });
        }
        if (std.mem.eql(u8, command, "symbols")) {
            const filter = jsonString(root.get("filter")) orelse "";
            return self.symbolsReply(filter);
        }
        if (std.mem.eql(u8, command, "libraries")) {
            return self.librariesReply();
        }
        if (std.mem.eql(u8, command, "goto")) {
            const query = jsonString(root.get("symbol")) orelse jsonString(root.get("address")) orelse
                return self.errorReply("goto requires symbol or address");
            if (self.project) |*project| {
                if (project.findSymbol(query)) |target| {
                    self.jumpTo(target, true);
                    return self.replyJson(.{
                        .ok = true,
                        .name = target.display_name,
                        .address = target.address,
                        .library = project.libraryIdentity(target.library_index),
                    });
                }
                return self.errorReply("symbol not found");
            }
            return self.errorReply("no project is open");
        }
        if (std.mem.eql(u8, command, "decompile")) {
            if (self.project) |*project| {
                var target: ?model.Target = null;
                if (jsonString(root.get("symbol"))) |query| {
                    target = project.findSymbol(query) orelse return self.errorReply("symbol not found");
                    self.jumpTo(target.?, true);
                } else if (project.targetByLocation(self.selection_address, self.selection_library)) |current| {
                    target = current;
                } else {
                    return self.errorReply("no symbol selected");
                }
                return self.replyJson(.{
                    .ok = true,
                    .name = target.?.display_name,
                    .address = target.?.address,
                    .library = project.libraryIdentity(target.?.library_index),
                    .decompiling = self.decompiling,
                });
            }
            return self.errorReply("no project is open");
        }
        if (std.mem.eql(u8, command, "decompilation")) {
            const project = if (self.project) |*value| value else return self.errorReply("no project is open");
            if (project.decompilation != null) {
                const code = project.renderDecompilation(self.allocator, self.selection_library) catch return self.errorReply("out of memory");
                defer self.allocator.free(code);
                return self.replyJson(.{
                    .ok = true,
                    .decompiling = false,
                    .address = project.decompilation_address,
                    .library = project.libraryIdentity(self.selection_library),
                    .code = code,
                });
            }
            return self.replyJson(.{
                .ok = self.decomp_error == null,
                .decompiling = self.decompiling,
                .address = self.selection_address,
                .library = project.libraryIdentity(self.selection_library),
                .@"error" = if (self.decomp_error) |message| message else null,
            });
        }
        if (std.mem.eql(u8, command, "assembly") or std.mem.eql(u8, command, "disassembly")) {
            const project = if (self.project) |*value| value else return self.errorReply("no project is open");
            const LineDto = struct { address: u64, text: []const u8 };
            var lines: std.ArrayList(LineDto) = .empty;
            defer lines.deinit(self.allocator);
            for (project.assembly) |instruction| {
                lines.append(self.allocator, .{ .address = instruction.address, .text = instruction.text }) catch return self.errorReply("out of memory");
            }
            return self.replyJson(.{
                .ok = true,
                .label = project.assembly_label,
                .address = project.assembly_address,
                .library = project.libraryIdentity(self.selection_library),
                .lines = lines.items,
            });
        }
        if (std.mem.eql(u8, command, "rename")) {
            const name = jsonString(root.get("name")) orelse return self.errorReply("rename requires name");
            if (self.project) |*project| {
                if (jsonString(root.get("symbol"))) |symbol| {
                    const found = project.findSymbol(symbol) orelse return self.errorReply("symbol not found");
                    const address = found.address;
                    const library_index = found.library_index;
                    const old_copy = self.allocator.dupe(u8, found.display_name) catch return self.errorReply("out of memory");
                    defer self.allocator.free(old_copy);
                    const old = old_copy;
                    if (!(project.rename(symbol, name) catch false)) return self.errorReply("rename rejected");
                    self.rebuildRows();
                    if (project.assembly_address == address and project.assembly_label.len != 0) {
                        if (project.targetByLocation(address, library_index)) |current| {
                            project.relabelAssembly(current.display_name) catch {};
                        }
                    }
                    self.selection = null;
                    self.persistMeta() catch return self.saveFailureReply();
                    self.setStatusFmt(false, "renamed {s} → {s}", .{ old, name });
                    return self.replyJson(.{ .ok = true, .symbol = old, .name = name });
                }
                const address = jsonAddress(root.get("address")) orelse return self.errorReply("rename requires symbol or address");
                if (project.targetByLocation(address, null)) |found| {
                    const old_copy = self.allocator.dupe(u8, found.display_name) catch return self.errorReply("out of memory");
                    defer self.allocator.free(old_copy);
                    project.putAddressRename(address, name, null) catch return self.errorReply("rename rejected");
                    self.rebuildRows();
                    if (project.assembly_address == address) {
                        if (project.targetByLocation(address, null)) |current|
                            project.relabelAssembly(current.display_name) catch {};
                    }
                    self.selection = null;
                    self.persistMeta() catch return self.saveFailureReply();
                    self.setStatusFmt(false, "renamed {s} → {s}", .{ old_copy, name });
                    return self.replyJson(.{ .ok = true, .symbol = old_copy, .name = name, .address = address });
                }
                project.putAddressRename(address, name, null) catch return self.errorReply("rename rejected");
                self.selection = null;
                self.persistMeta() catch return self.saveFailureReply();
                self.setStatusFmt(false, "renamed {x} → {s}", .{ address, name });
                return self.replyJson(.{ .ok = true, .address = address, .name = name });
            }
            return self.errorReply("no project is open");
        }
        if (std.mem.eql(u8, command, "rename-variable")) {
            const function_query = jsonString(root.get("function")) orelse return self.errorReply("rename-variable requires function");
            const variable = jsonString(root.get("variable")) orelse return self.errorReply("rename-variable requires variable");
            const name = jsonString(root.get("name")) orelse return self.errorReply("rename-variable requires name");
            if (name.len == 0 or name.len > 512) return self.errorReply("rename rejected");
            const project = if (self.project) |*value| value else return self.errorReply("no project is open");
            const target = project.findSymbol(function_query) orelse return self.errorReply("function not found");
            project.putVariableRename(target.address, variable, name, target.library_index) catch return self.errorReply("rename rejected");
            self.selection = null;
            self.persistMeta() catch return self.saveFailureReply();
            self.setStatusFmt(false, "renamed {s} → {s}", .{ variable, name });
            return self.replyJson(.{ .ok = true, .function = target.display_name, .variable = variable, .name = name });
        }
        if (std.mem.eql(u8, command, "callgraph")) return self.callGraphReply(root);
        if (std.mem.eql(u8, command, "trace")) return self.traceReply(root);
        if (std.mem.eql(u8, command, "view")) return self.viewReply();
        if (std.mem.eql(u8, command, "rename-batch")) return self.renameBatchReply(root);
        return self.errorReply("unknown command");
    }

    /// The call tree for one function, as text and as nested JSON, with
    /// every rename applied. `open: true` also shows it to the human.
    fn callGraphReply(self: *Session, root: std.json.ObjectMap) []u8 {
        const project = if (self.project) |*value| value else return self.errorReply("no project is open");
        if (self.analyzing) return self.replyJson(.{ .ok = true, .building = true });
        const target = if (jsonString(root.get("symbol")) orelse jsonString(root.get("address"))) |query|
            project.findSymbol(query) orelse return self.errorReply("symbol not found")
        else
            project.targetByLocation(self.selection_address, self.selection_library) orelse return self.errorReply("no symbol selected");
        const location = model.CodeLocation{ .address = target.address, .library = target.library_index };
        if (jsonBool(root.get("open")) orelse false) {
            const raw = self.allocator.dupe(u8, target.raw_name) catch return self.errorReply("out of memory");
            self.openCallTab(location, raw);
        }
        const graph = if (self.call_graph) |*value| value else {
            if (self.call_graph_error) |message| {
                if (!self.call_graph_building) return self.errorReply(message);
            } else self.requestCallGraph();
            return self.replyJson(.{ .ok = true, .building = true });
        };
        const node = graph.nodeFor(project, location, target.raw_name) orelse return self.errorReply("not in the call graph");
        var tab = callview.Tab.init(node);
        defer tab.deinit(self.allocator);
        tab.limits.up = @intCast(std.math.clamp(jsonInteger(root.get("up")) orelse 10, 1, 32));
        tab.limits.down = @intCast(std.math.clamp(jsonInteger(root.get("down")) orelse 3, 1, 16));
        tab.ensureBuilt(self.allocator, graph, project, 16) catch return self.errorReply("out of memory");
        return self.treeReply(&tab, graph, project);
    }

    /// A value trace as text and nested JSON (`comes_from` / `flows_to`).
    /// Seeds: `symbol`/`address` (data, or a function with `arg` N / `ret`)
    /// or `const`. Replies `building: true` until the worker answers.
    fn traceReply(self: *Session, root: std.json.ObjectMap) []u8 {
        const project = if (self.project) |*value| value else return self.errorReply("no project is open");
        if (self.analyzing) return self.replyJson(.{ .ok = true, .building = true });
        var title_buf: [256]u8 = undefined;
        var seed: analysis.TraceSeed = undefined;
        var title: []const u8 = undefined;
        if (jsonString(root.get("const"))) |text| {
            seed = .{ .kind = .constant, .value = parseConstant(std.mem.trim(u8, text, " ")) orelse return self.errorReply("const must be a number") };
            title = text;
        } else {
            const query = jsonString(root.get("symbol")) orelse jsonString(root.get("address")) orelse
                return self.errorReply("trace requires symbol, address or const");
            const found = project.findSymbol(query);
            if (jsonInteger(root.get("arg"))) |arg| {
                if (arg < 1 or arg > 14) return self.errorReply("arg must be 1..14");
                const function = found orelse return self.errorReply("function not found");
                if (function.library_index != null) return self.errorReply("traces cover the analysed binary only");
                seed = .{ .kind = .param, .value = function.address, .index = @intCast(arg - 1) };
                title = std.fmt.bufPrint(&title_buf, "arg{d} of {s}", .{ arg, function.display_name }) catch function.display_name;
            } else if (jsonBool(root.get("ret")) orelse false) {
                const name = if (found) |function| callgraph.baseName(function.raw_name) else query;
                const value: u64 = if (found) |function| (if (function.library_index == null) function.address else 0) else 0;
                seed = .{ .kind = .result, .value = value, .name = name };
                title = std.fmt.bufPrint(&title_buf, "{s}() result", .{if (found) |function| function.display_name else query}) catch query;
            } else if (model.parseHexAddress(query)) |address| {
                seed = .{ .kind = .memory, .value = address };
                title = query;
            } else {
                if (found != null) return self.errorReply("that is a function: pass arg N or ret");
                seed = .{ .kind = .memory, .value = 0, .name = query };
                title = query;
            }
        }
        const key = seed.key();
        if (jsonBool(root.get("open")) orelse false) {
            const target = TraceTarget.init(self.allocator, seed, title) orelse return self.errorReply("out of memory");
            self.openTraceTab(target);
        }
        const entry = self.traceEntry(key) orelse {
            _ = self.requestTrace(seed) orelse return self.errorReply("could not queue the trace");
            return self.replyJson(.{ .ok = true, .building = true });
        };
        if (entry.err) |message| {
            const reply = self.errorReply(message);
            // Reported once; the next request retries unless a tab shows it.
            if (!self.traceInUse(key)) self.dropTrace(key);
            return reply;
        }
        const graph = if (entry.graph) |*value| value else return self.replyJson(.{ .ok = true, .building = true });
        var tab = callview.Tab.init(graph.flow.?.center);
        defer tab.deinit(self.allocator);
        const depth: u8 = @intCast(std.math.clamp(jsonInteger(root.get("depth")) orelse 6, 1, 32));
        tab.limits.up = depth;
        tab.limits.down = depth;
        tab.ensureBuilt(self.allocator, graph, project, 16) catch return self.errorReply("out of memory");
        return self.treeReply(&tab, graph, project);
    }

    fn treeReply(self: *Session, tab: *const callview.Tab, graph: *callview.Graph, project: *const model.Project) []u8 {
        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        tab.writeText(&text.writer, graph, project) catch return self.errorReply("out of memory");
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        var s: std.json.Stringify = .{ .writer = &out.writer };
        writeTree(&s, tab, graph, project, text.written()) catch return self.errorReply("out of memory");
        return out.toOwnedSlice() catch self.fallbackErrorReply();
    }

    /// What the human is looking at, so "rename everything from A to D"
    /// can refer to the screen: active tab, function, C line, call tree.
    fn viewReply(self: *Session) []u8 {
        const project = if (self.project) |*value| value else return self.errorReply("no project is open");
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        var s: std.json.Stringify = .{ .writer = &out.writer };
        self.writeView(&s, project) catch return self.errorReply("out of memory");
        return out.toOwnedSlice() catch self.fallbackErrorReply();
    }

    fn writeView(self: *Session, s: *std.json.Stringify, project: *model.Project) !void {
        try s.beginObject();
        try s.objectField("ok");
        try s.write(true);
        try s.objectField("tab");
        try s.write(if (self.active_tab == 0) "assembly" else "calls");
        try s.objectField("tabs");
        try s.beginArray();
        for (0..self.call_tabs.items.len + 1) |index| {
            var buf: [256]u8 = undefined;
            var short: [256]u8 = undefined;
            try s.write(self.tabLabel(&buf, &short, index));
        }
        try s.endArray();
        try s.objectField("function");
        try s.write(if (project.targetByLocation(self.selection_address, self.selection_library)) |target| symbolDto(project, target) else null);
        try s.objectField("decompiling");
        try s.write(self.decompiling);
        try s.objectField("c_line");
        try s.write(self.decomp_cursor_line);
        try s.objectField("c_line_text");
        if (self.decomp_cursor_line) |line| {
            var rendered: std.ArrayList(u8) = .empty;
            defer rendered.deinit(self.allocator);
            var spans: std.ArrayList(LineSpan) = .empty;
            defer spans.deinit(self.allocator);
            try self.renderDecompLine(self.allocator, line, &rendered, &spans);
            try s.write(rendered.items);
        } else try s.write(null);
        try s.objectField("calls");
        const view_tab = self.activeCallTab();
        const graph_for_tab: ?*callview.Graph = if (view_tab) |value| self.tabGraph(value) else null;
        if (view_tab != null and view_tab.?.view != null and graph_for_tab != null) {
            const view = &view_tab.?.view.?;
            const graph = graph_for_tab.?;
            var text: std.Io.Writer.Allocating = .init(self.allocator);
            defer text.deinit();
            try view.writeText(&text.writer, graph, project);
            try writeTree(s, view, graph, project, text.written());
        } else try s.write(null);
        try s.endObject();
    }

    /// Many renames in one step, one metadata write: what an agent naming a
    /// whole call chain sends.
    fn renameBatchReply(self: *Session, root: std.json.ObjectMap) []u8 {
        const project = if (self.project) |*value| value else return self.errorReply("no project is open");
        const list = switch (root.get("renames") orelse return self.errorReply("rename-batch requires renames")) {
            .array => |array| array,
            else => return self.errorReply("renames must be an array"),
        };
        const Result = struct { query: []const u8, name: []const u8, ok: bool, @"error": ?[]const u8 = null };
        var results: std.ArrayList(Result) = .empty;
        defer results.deinit(self.allocator);
        var applied: usize = 0;
        for (list.items) |item| {
            const object = switch (item) {
                .object => |value| value,
                else => {
                    results.append(self.allocator, .{ .query = "", .name = "", .ok = false, .@"error" = "entry must be an object" }) catch return self.errorReply("out of memory");
                    continue;
                },
            };
            const name = jsonString(object.get("name")) orelse "";
            const query = jsonString(object.get("symbol")) orelse jsonString(object.get("address")) orelse "";
            const failure: ?[]const u8 = blk: {
                if (name.len == 0 or name.len > 512) break :blk "name must be 1-512 bytes";
                if (jsonString(object.get("symbol"))) |symbol| {
                    const found = project.findSymbol(symbol) orelse break :blk "symbol not found";
                    project.putAddressRename(found.address, name, found.library_index) catch break :blk "rename rejected";
                } else if (jsonAddress(object.get("address"))) |address| {
                    project.putAddressRename(address, name, null) catch break :blk "rename rejected";
                } else break :blk "entry needs symbol or address";
                break :blk null;
            };
            if (failure == null) applied += 1;
            results.append(self.allocator, .{ .query = query, .name = name, .ok = failure == null, .@"error" = failure }) catch return self.errorReply("out of memory");
        }
        if (applied != 0) {
            self.rebuildRows();
            if (project.assembly_label.len != 0) {
                if (project.targetByLocation(project.assembly_address, self.selection_library)) |current|
                    project.relabelAssembly(current.display_name) catch {};
            }
            self.selection = null;
            self.persistMeta() catch return self.saveFailureReply();
            self.setStatusFmt(false, "renamed {d} symbols", .{applied});
        }
        return self.replyJson(.{ .ok = applied == list.items.len, .applied = applied, .results = results.items });
    }

    fn replyJson(self: *Session, value: anytype) []u8 {
        return std.json.Stringify.valueAlloc(self.allocator, value, .{}) catch self.fallbackErrorReply();
    }

    fn errorReply(self: *Session, message: []const u8) []u8 {
        return self.replyJson(.{ .ok = false, .@"error" = message });
    }

    fn saveFailureReply(self: *Session) []u8 {
        const message = "Project save failed; changes remain in memory";
        self.setStatus(true, message);
        return self.errorReply(message);
    }

    fn errorReplyNamed(self: *Session, message: []const u8) []u8 {
        return self.errorReply(message);
    }

    fn fallbackErrorReply(self: *Session) []u8 {
        return self.allocator.dupe(u8, "{\"ok\":false,\"error\":\"out of memory\"}") catch &.{};
    }

    fn statusReply(self: *Session) []u8 {
        var selected: ?SymbolDto = null;
        var project_dto: ?ProjectDto = null;
        var symbol_count: usize = 0;
        var library_count: usize = 0;
        if (self.project) |*project| {
            symbol_count = project.app_symbols.len;
            library_count = project.libraries.len;
            project_dto = .{ .name = project.display_name, .binary = project.binary_path };
            if (project.targetByLocation(self.selection_address, self.selection_library)) |target|
                selected = symbolDto(project, target);
        }
        return self.replyJson(.{
            .ok = true,
            .mode = if (self.mode == .project) "project" else "menu",
            .project = project_dto,
            .analyzing = self.analyzing,
            .symbols = symbol_count,
            .libraries = library_count,
            .selected = selected,
            .decompiling = self.decompiling,
            .decompiled = if (self.project) |*project| project.decompilation != null else false,
            .decompiler_error = if (self.decomp_error) |message| message else null,
            .mirror = self.mirror_dir,
        });
    }

    fn librariesReply(self: *Session) []u8 {
        const project = if (self.project) |*value| value else return self.errorReply("no project is open");
        const LibraryDto = struct { name: []const u8, path: []const u8, symbols: usize };
        var list: std.ArrayList(LibraryDto) = .empty;
        defer list.deinit(self.allocator);
        for (project.libraries) |library| {
            list.append(self.allocator, .{
                .name = library.name,
                .path = library.path,
                .symbols = library.symbols.len,
            }) catch return self.errorReply("out of memory");
        }
        return self.replyJson(.{ .ok = true, .libraries = list.items });
    }

    fn symbolsReply(self: *Session, filter: []const u8) []u8 {
        if (self.project == null) return self.errorReply("no project is open");
        var list: std.ArrayList(SymbolDto) = .empty;
        defer list.deinit(self.allocator);
        const project = if (self.project) |*value| value else return self.errorReply("no project is open");
        for (project.app_symbols) |*symbol| {
            if (filter.len != 0 and !model.containsIgnoreCase(symbol.display_name, filter) and !model.containsIgnoreCase(symbol.raw_name, filter)) continue;
            list.append(self.allocator, .{
                .name = symbol.display_name,
                .raw = symbol.raw_name,
                .address = symbol.address,
                .library = null,
            }) catch return self.errorReply("out of memory");
            if (list.items.len >= 200) break;
        }
        if (list.items.len < 200) {
            outer: for (project.libraries) |*library| {
                for (library.symbols) |*symbol| {
                    if (filter.len != 0 and !model.containsIgnoreCase(symbol.display_name, filter) and !model.containsIgnoreCase(symbol.raw_name, filter)) continue;
                    list.append(self.allocator, .{
                        .name = symbol.display_name,
                        .raw = symbol.raw_name,
                        .address = symbol.address,
                        .library = library.name,
                    }) catch return self.errorReply("out of memory");
                    if (list.items.len >= 200) break :outer;
                }
            }
        }
        return self.replyJson(.{ .ok = true, .symbols = list.items });
    }

    fn pointerOverPicker(self: *const Session, width: f32, height: f32, px: f32, py: f32) ?usize {
        if (!self.picker.open) return null;
        const rect = pickerRect(self.options.font_px, self.picker.window().count, width, height);
        if (px < rect.x or px > rect.x + rect.w or py < rect.y or py > rect.y + rect.h) return null;
        const view = self.picker.window();
        return pickerRowForY(rect.y, lineHeight(self.options.font_px), py, @min(view.count, pickerRows(rect, self.options.font_px)), view.first);
    }

    fn menuRowAt(self: *const Session, height: f32, px: f32, py: f32) ?usize {
        if (px < 36) return null;
        const line_h = lineHeight(self.options.font_px);
        return menuRowForY(line_h, menuRowsTop(self.options.font_px), height - statusHeight(self.options.font_px), self.menu_scroll, self.entries.len, py);
    }

    fn sidebarRowAt(self: *const Session, width: f32, height: f32, px: f32, py: f32) ?usize {
        if (px >= self.layout.sidebarWidth(width, height, self.options.font_px)) return null;
        const row_h = lineHeight(self.options.font_px);
        const reserve = statusHeight(self.options.font_px) + 8;
        return sidebarRowForY(sidebarRowsTop(self.options.font_px), row_h, height - reserve, self.row_scroll, self.rows.items.len, py);
    }

    /// Ctrl+= / Ctrl+- / Ctrl+0 scale the whole RE surface. There is no pane
    /// tree here, so the `_all` variants mean the same thing.
    fn handleZoom(self: *Session, event: harness_mod.InputEvent) bool {
        return applyZoom(&self.options, self.base_font_px, event);
    }

    fn handleEvent(self: *Session, event: harness_mod.InputEvent, platform: *platform_mod.Window) void {
        if (self.renaming != null) {
            self.handleRenameEvent(event);
            return;
        }
        if (self.context_menu != null) {
            switch (event) {
                .completion_dismiss => {
                    self.closeContextMenu();
                    return;
                },
                .clipboard_copy => {
                    self.copySelection(platform);
                    return;
                },
                .cursor_up => {
                    if (self.context_menu) |*menu| {
                        if (menu.count != 0) {
                            self.context_hover = if (self.context_hover) |hover|
                                (if (hover > 0) hover - 1 else 0)
                            else
                                menu.count - 1;
                        }
                    }
                    return;
                },
                .cursor_down => {
                    if (self.context_menu) |*menu| {
                        if (menu.count != 0) {
                            self.context_hover = if (self.context_hover) |hover|
                                @min(hover + 1, menu.count - 1)
                            else
                                0;
                        }
                    }
                    return;
                },
                .newline => {
                    if (self.context_hover) |row| self.runContextAction(row, platform);
                    return;
                },
                else => {},
            }
            return;
        }
        if (self.handleZoom(event)) return;
        if (self.picker.open) {
            self.handlePickerEvent(event, platform);
            return;
        }
        if (self.confirm != null) {
            self.handleConfirmEvent(event);
            return;
        }
        if (self.mode == .project and self.call_tabs.items.len != 0) switch (event) {
            // M-1 is the assembly tab, M-2.. the call-chain tabs.
            .workspace_switch => |slot| {
                self.selectTab(slot);
                return;
            },
            else => {},
        };
        if (self.mode == .project and self.focus == .calls and self.handleCallsEvent(event, self.frame_width, self.frame_height)) return;
        if (self.handlePaneNavigation(event)) return;
        switch (jumpActionFor(event)) {
            .none => {},
            .back => {
                self.historyBack();
                return;
            },
            .forward => {
                self.historyForward();
                return;
            },
        }
        switch (event) {
            .insert_text => |text| {
                if (self.mode == .menu) {
                    if (text.len != 0 and (text[0] == 'n' or text[0] == 'o')) self.openProjectPicker();
                } else {
                    self.typeText(text);
                }
            },
            .backspace => if (self.mode == .project and self.focus == .sidebar) self.backspaceFilter(),
            // Tab flips between the symbol and string lists; in the code
            // panes it walks the main-area tabs.
            .completion_accept => if (self.mode == .project) {
                if (self.focus == .sidebar)
                    self.switchTab(if (self.sidebar_tab == .symbols) .strings else .symbols)
                else
                    self.cycleTab();
            },
            .clipboard_copy => self.copySelection(platform),
            .completion_dismiss => {
                if (self.mode == .project) {
                    // Escape clears a text selection first, then leaves the
                    // decompiler, then clears the filter, then shows the menu.
                    if (self.selection != null) {
                        self.selection = null;
                        self.selecting = false;
                    } else if (self.focus == .decompilation) {
                        self.focus = if (self.active_tab != 0) .calls else .assembly;
                        self.decomp_selected = null;
                        self.decomp_cursor_line = null;
                        self.linked_asm_addresses.clearRetainingCapacity();
                    } else if (self.filter.items.len != 0) {
                        self.clearFilter();
                    } else {
                        self.mode = .menu;
                        self.reloadProjects() catch {};
                        self.setStatus(false, "");
                    }
                } else self.quit = true;
            },
            .palette => if (self.mode == .project) self.beginRename(),
            .picker_files => self.openProjectPicker(),
            .cursor_up => {
                if (self.mode == .menu) {
                    self.menu_selected = if (self.menu_selected > 0) self.menu_selected - 1 else 0;
                    self.ensureMenuVisible();
                } else if (self.focus == .sidebar) self.moveCursor(-1);
            },
            .cursor_down => {
                if (self.mode == .menu) {
                    self.menu_selected = @min(self.menu_selected + 1, self.entries.len);
                    self.ensureMenuVisible();
                } else if (self.focus == .sidebar) self.moveCursor(1);
            },
            .newline => {
                if (self.mode == .menu) {
                    if (self.menu_selected == 0) {
                        self.openProjectPicker();
                    } else if (self.menu_selected - 1 < self.entries.len) {
                        const binary = self.entries[self.menu_selected - 1].binary;
                        self.openBinary(binary) catch |err| self.setStatusFmt(true, "could not open: {s}", .{@errorName(err)});
                    }
                } else if (self.focus == .sidebar) self.activateRow(self.cursor_row);
            },
            .cursor_left => {
                if (self.mode == .project and self.focus == .sidebar and self.cursor_row < self.rows.items.len) {
                    const row = self.rows.items[self.cursor_row];
                    if (row.kind == .libraries_header and self.libraries_open) {
                        self.toggleLibraries();
                    } else if (row.kind == .library and row.expanded) {
                        self.activateRow(self.cursor_row);
                    }
                }
            },
            .cursor_right => {
                if (self.mode == .project and self.focus == .sidebar and self.cursor_row < self.rows.items.len) {
                    const row = self.rows.items[self.cursor_row];
                    if (row.kind == .libraries_header and !self.libraries_open) {
                        self.toggleLibraries();
                    } else if (row.kind == .library and !row.expanded) {
                        self.activateRow(self.cursor_row);
                    }
                }
            },
            .terminal_control => |byte| switch (byte) {
                15 => self.historyBack(),
                21 => self.historyForward(),
                else => {},
            },
            else => {},
        }
    }

    fn ensureMenuVisible(self: *Session) void {
        // The action row is always visible at the top; project rows scroll.
        const visible = @max(self.menu_visible, 1);
        if (self.menu_selected == 0) {
            self.menu_scroll = 0;
        } else if (self.menu_selected - 1 < self.menu_scroll) {
            self.menu_scroll = self.menu_selected - 1;
        } else if (self.menu_selected - 1 >= self.menu_scroll + visible) {
            self.menu_scroll = self.menu_selected - visible;
        }
    }

    fn handlePickerEvent(self: *Session, event: harness_mod.InputEvent, platform: *platform_mod.Window) void {
        switch (event) {
            .insert_text => |text| self.picker.insertText(text) catch {},
            .backspace => self.picker.backspace() catch {},
            .cursor_up, .picker_files => self.picker.move(-1),
            .cursor_down => self.picker.move(1),
            .terminal_control => |byte| switch (byte) {
                16 => self.picker.move(-1),
                14 => self.picker.move(1),
                else => {},
            },
            .newline => self.acceptPicker(),
            .completion_dismiss => {
                self.closePicker();
                self.setStatus(false, "");
            },
            .mouse_motion => |mouse| {
                const scale = drawableScale(platform);
                const px = mouse.x * scale;
                const py = mouse.y * scale;
                const pixels = platform.pixelSize();
                self.pointer = .{ px, py };
                self.hover.picker_row = self.pointerOverPicker(@floatFromInt(pixels[0]), @floatFromInt(pixels[1]), px, py);
                self.picker.hovered = self.hover.picker_row;
            },
            .mouse_button_down => |mouse| {
                const scale = drawableScale(platform);
                const px = mouse.x * scale;
                const py = mouse.y * scale;
                const pixels = platform.pixelSize();
                const width: f32 = @floatFromInt(pixels[0]);
                const height: f32 = @floatFromInt(pixels[1]);
                if (self.pointerOverPicker(width, height, px, py)) |ranked_index| {
                    const already = self.picker.selected == ranked_index;
                    self.picker.selected = ranked_index;
                    const entry = self.picker.selectedEntry() orelse return;
                    if (mouse.clicks >= 2 or already or entry.id == picker_action_id) self.acceptPicker();
                }
            },
            .mouse_wheel => |wheel| {
                if (wheel.y == 0) return;
                const pixels = platform.pixelSize();
                if (self.pointerOverPicker(@floatFromInt(pixels[0]), @floatFromInt(pixels[1]), wheel.mouse_x * drawableScale(platform), wheel.mouse_y * drawableScale(platform)) == null) return;
                const count = self.picker.ranked.items.len;
                const rect = pickerRect(self.options.font_px, self.picker.window().count, @floatFromInt(pixels[0]), @floatFromInt(pixels[1]));
                const max_scroll = count -| @max(pickerRows(rect, self.options.font_px), 1);
                const delta: isize = @intFromFloat(-wheel.y * 3.0);
                if (delta < 0) {
                    const step: usize = @intCast(-delta);
                    self.picker.scroll = if (self.picker.scroll > step) self.picker.scroll - step else 0;
                } else {
                    self.picker.scroll = @min(self.picker.scroll + @as(usize, @intCast(delta)), max_scroll);
                }
                self.picker.hovered = null;
            },
            else => {},
        }
        if (event != .mouse_wheel) {
            const pixels = platform.pixelSize();
            const rect = pickerRect(self.options.font_px, self.picker.window().count, @floatFromInt(pixels[0]), @floatFromInt(pixels[1]));
            const visible = @max(pickerRows(rect, self.options.font_px), 1);
            if (self.picker.selected < self.picker.scroll) self.picker.scroll = self.picker.selected;
            if (self.picker.selected >= self.picker.scroll + visible)
                self.picker.scroll = self.picker.selected - visible + 1;
        }
    }

    fn handleMouse(self: *Session, event: harness_mod.InputEvent, platform: *platform_mod.Window, width: f32, height: f32) void {
        if (self.renaming != null) return;
        if (self.confirm != null) {
            self.handleConfirmMouse(event, drawableScale(platform), width, height);
            return;
        }
        const scale = drawableScale(platform);
        switch (event) {
            .mouse_motion => |mouse| {
                const px = mouse.x * scale;
                const py = mouse.y * scale;
                self.pointer = .{ px, py };
                if (self.context_menu != null) {
                    self.context_hover = self.contextRowAt(px, py);
                    return;
                }
                if (self.selecting) {
                    if (self.selection) |*selection| {
                        const split = self.layout.contentSplit(self.options.font_px, width, height);
                        if (self.textPointAt(selection.pane, split, px, py)) |point|
                            selection.cursor = point;
                    }
                    return;
                }
                if (self.dragging_divider) |divider| {
                    self.layout.dragTo(divider, self.options.font_px, width, height, px, py);
                    return;
                }
                if (self.canvas_drag) |*drag| {
                    if (self.activeCallView()) |view| view.panBy(px - drag.x, py - drag.y);
                    drag.* = .{ .x = px, .y = py, .moved = true };
                    return;
                }
                self.hovered_divider = if (self.mode == .project)
                    self.layout.dividerAt(self.options.font_px, width, height, px, py)
                else
                    null;
                switch (self.mode) {
                    .menu => {
                        self.hover.menu_row = self.menuRowAt(height, px, py);
                    },
                    .project => {
                        self.hover.sidebar_row = if (self.hovered_divider == null)
                            self.sidebarRowAt(width, height, px, py)
                        else
                            null;
                        self.hover.over_sidebar = px < self.layout.sidebarWidth(width, height, self.options.font_px);
                        if (self.activeCallView()) |view| {
                            view.hovered = if (self.pointerInCanvas(width, height, px, py))
                                view.nodeAt(self.canvasRect(width, height), px, py)
                            else
                                null;
                        }
                        // Keys act on the pane under the pointer; no click needed.
                        if (self.hovered_divider == null) if (self.paneAt(width, height, px, py)) |pane| {
                            self.focus = pane;
                        };
                    },
                }
            },
            .mouse_button_down => |mouse| {
                const px = mouse.x * scale;
                const py = mouse.y * scale;
                if (self.context_menu != null) {
                    if (mouse.button == platform_mod.c.SDL_BUTTON_LEFT) {
                        if (self.contextRowAt(px, py)) |row| self.runContextAction(row, platform);
                    }
                    self.closeContextMenu();
                    return;
                }
                if (mouse.button == platform_mod.c.SDL_BUTTON_RIGHT and self.mode == .project) {
                    self.openContextMenu(width, height, px, py);
                    return;
                }
                if (mouse.button != platform_mod.c.SDL_BUTTON_LEFT) return;
                // Dividers own pointer gestures before rows, tabs or panes.
                if (self.mode == .project) {
                    if (self.layout.beginDrag(self.options.font_px, width, height, px, py)) |divider| {
                        self.dragging_divider = divider;
                        self.hovered_divider = divider;
                        return;
                    }
                }
                if (self.mode == .project) {
                    if (self.tabAt(width, height, px, py)) |hit| {
                        if (hit.close) self.closeTab(hit.index) else self.selectTab(hit.index);
                        return;
                    }
                    if (self.pointerInCanvas(width, height, px, py)) {
                        self.handleCanvasPress(width, height, px, py, mouse.clicks);
                        return;
                    }
                }
                switch (self.mode) {
                    .menu => {
                        if (self.menuRowAt(height, px, py)) |row| {
                            self.menu_selected = row;
                            if (row == 0) {
                                self.openProjectPicker();
                            } else {
                                const index = row - 1;
                                if (index < self.entries.len) {
                                    const binary = self.entries[index].binary;
                                    self.openBinary(binary) catch |err| self.setStatusFmt(true, "could not open: {s}", .{@errorName(err)});
                                }
                            }
                        }
                    },
                    .project => {
                        if (px < self.layout.sidebarWidth(width, height, self.options.font_px)) {
                            self.focus = .sidebar;
                            self.selection = null;
                            self.selecting = false;
                            if (sidebarTabAt(self.options.font_px, px, py)) |tab| {
                                self.switchTab(tab);
                                return;
                            }
                        }
                        if (self.sidebarRowAt(width, height, px, py)) |row| {
                            self.activateRow(row);
                        } else {
                            const split = self.layout.contentSplit(self.options.font_px, width, height);
                            self.click_word = self.paneWordAt(self.allocator, width, height, px, py);
                            if (pointerInDecomp(split, px, py)) {
                                self.focus = .decompilation;
                                if (self.project) |*project| {
                                    if (project.decompilation) |*decomp| {
                                        if (decompLineAt(split, self.options.font_px, self.decomp_scroll, decomp.lineCount(), px, py)) |line| {
                                            self.decomp_cursor_line = line;
                                            self.decomp_selected = if (self.decompTokenAt(split, line, px)) |annotation|
                                                SelectedToken{ .line = line, .annotation = annotation }
                                            else
                                                null;
                                            if (self.textPointAt(.decompilation, split, px, py)) |point| {
                                                self.selection = .{ .pane = .decompilation, .anchor = point, .cursor = point };
                                                self.selecting = true;
                                            }
                                            self.refreshLinkedAsmAddresses();
                                            self.revealAssemblyForDecompLine(width, height);
                                        }
                                    }
                                }
                            } else {
                                self.focus = .assembly;
                                if (self.textPointAt(.assembly, split, px, py)) |point| {
                                    self.selection = .{ .pane = .assembly, .anchor = point, .cursor = point };
                                    self.selecting = true;
                                } else {
                                    self.selection = null;
                                    self.selecting = false;
                                }
                                self.selectAssemblyLine(width, height, px, py);
                            }
                        }
                    },
                }
            },
            .mouse_button_up => {
                self.selecting = false;
                self.canvas_drag = null;
                if (self.selection) |selection| {
                    if (selection.anchor.line == selection.cursor.line and
                        selection.anchor.column == selection.cursor.column)
                        self.selection = null;
                }
                if (self.dragging_divider) |divider| {
                    self.layout.endDrag(divider);
                    self.dragging_divider = null;
                    self.hovered_divider = self.layout.dividerAt(
                        self.options.font_px,
                        width,
                        height,
                        self.pointer[0],
                        self.pointer[1],
                    );
                }
            },
            .mouse_wheel => |wheel| {
                self.closeContextMenu();
                if (self.mode == .project and self.pointerInCanvas(width, height, wheel.mouse_x * scale, wheel.mouse_y * scale)) {
                    if (self.activeCallView()) |view| {
                        // Ctrl+wheel zooms about the pointer; plain wheel and
                        // two-finger scrolling pan. shortcut: no pinch, vendored SDL 3.2 lacks pinch events; add when SDL >= 3.4.
                        if (platform_mod.c.SDL_GetModState() & platform_mod.c.SDL_KMOD_CTRL != 0)
                            view.zoomAt(self.canvasRect(width, height), @exp(wheel.y * 0.18), wheel.mouse_x * scale, wheel.mouse_y * scale)
                        else
                            view.panBy(-wheel.x * 60, wheel.y * 60);
                    }
                    return;
                }
                if (wheel.y == 0) return;
                const px = wheel.mouse_x * scale;
                self.wheel_rows += -wheel.y * 3.0;
                const whole: isize = @intFromFloat(@trunc(self.wheel_rows));
                if (whole == 0) return;
                self.wheel_rows -= @floatFromInt(whole);
                switch (self.mode) {
                    .menu => {
                        const max_scroll = self.entries.len -| self.menu_visible;
                        if (whole < 0) {
                            const step: usize = @intCast(-whole);
                            self.menu_scroll = if (self.menu_scroll > step) self.menu_scroll - step else 0;
                        } else {
                            self.menu_scroll = @min(self.menu_scroll + @as(usize, @intCast(whole)), max_scroll);
                        }
                    },
                    .project => {
                        const over_sidebar = px < self.layout.sidebarWidth(width, height, self.options.font_px);
                        const split = self.layout.contentSplit(self.options.font_px, width, height);
                        const over_decomp = pointerInDecomp(split, px, wheel.mouse_y * scale);
                        if (over_sidebar) {
                            // The pointer did not move, but the row under it did.
                            self.hover.sidebar_row = null;
                            const visible = self.visibleSidebarRows(height);
                            const max_scroll = self.rows.items.len -| visible;
                            if (whole < 0) {
                                const step: usize = @intCast(-whole);
                                self.row_scroll = if (self.row_scroll > step) self.row_scroll - step else 0;
                            } else {
                                self.row_scroll = @min(self.row_scroll + @as(usize, @intCast(whole)), max_scroll);
                            }
                        } else if (over_decomp) {
                            const visible = decompVisibleRows(self.options.font_px, split);
                            var count: usize = 0;
                            if (self.project) |*project| {
                                if (project.decompilation) |*decompilation| count = decompilation.lineCount();
                            }
                            const max_scroll = count -| visible;
                            if (whole < 0) {
                                const step: usize = @intCast(-whole);
                                self.decomp_scroll = if (self.decomp_scroll > step) self.decomp_scroll - step else 0;
                            } else {
                                self.decomp_scroll = @min(self.decomp_scroll + @as(usize, @intCast(whole)), max_scroll);
                            }
                        } else {
                            const visible = asmVisibleRows(self.options.font_px, split);
                            const count = if (self.project) |*project| project.assembly.len else 0;
                            const max_scroll = count -| visible;
                            if (whole < 0) {
                                const step: usize = @intCast(-whole);
                                self.asm_scroll = if (self.asm_scroll > step) self.asm_scroll - step else 0;
                            } else {
                                self.asm_scroll = @min(self.asm_scroll + @as(usize, @intCast(whole)), max_scroll);
                            }
                        }
                    },
                }
            },
            else => {},
        }
    }

    fn handlePaneNavigation(self: *Session, event: harness_mod.InputEvent) bool {
        if (self.mode != .project or self.focus == .sidebar or self.focus == .calls) return false;
        const project = self.project orelse return false;
        const scroll = if (self.focus == .decompilation) &self.decomp_scroll else &self.asm_scroll;
        const count = if (self.focus == .decompilation)
            (if (project.decompilation) |decompilation| decompilation.lineCount() else 0)
        else
            project.assembly.len;
        switch (event) {
            .cursor_home => scroll.* = 0,
            .cursor_end => scroll.* = count,
            .scroll_half_page_up => scroll.* -|= 8,
            .scroll_half_page_down => scroll.* = @min(scroll.* + 8, count),
            else => return false,
        }
        return true;
    }
    fn cancelPointerGesture(self: *Session) void {
        self.selecting = false;
        if (self.dragging_divider) |divider| self.layout.endDrag(divider);
        self.dragging_divider = null;
        self.hovered_divider = null;
    }


    /// Instructions behind the selected C line, shared by both panes so the
    /// tint persists while the pointer moves. No decompilation, no linkage.
    fn refreshLinkedAsmAddresses(self: *Session) void {
        self.linked_asm_addresses.clearRetainingCapacity();
        const project = self.project orelse return;
        const decompilation = project.decompilation orelse return;
        const line = self.decomp_cursor_line orelse return;
        decompilation.appendLineAddresses(self.allocator, line, &self.linked_asm_addresses) catch {};
    }

    /// Clicking a C line brings its first instruction into view; the tint is
    /// invisible when the two panes are scrolled apart.
    fn revealAssemblyForDecompLine(self: *Session, width: f32, height: f32) void {
        const project = if (self.project) |*value| value else return;
        const decompilation = project.decompilation orelse return;
        const line = self.decomp_cursor_line orelse return;
        const address = decompilation.lineAddress(line) orelse return;
        const index = for (project.assembly, 0..) |asm_line, asm_index| {
            if (asm_line.address == address) break asm_index;
        } else return;
        const split = self.layout.contentSplit(self.options.font_px, width, height);
        const visible = asmVisibleRows(self.options.font_px, split);
        if (index >= self.asm_scroll and index < self.asm_scroll + visible) return;
        self.asm_scroll = index -| 2;
    }

    /// The reciprocal: an assembly click moves the C cursor to the line that
    /// instruction was decompiled from and scrolls it into view.
    fn selectAssemblyLine(self: *Session, width: f32, height: f32, px: f32, py: f32) void {
        const project = if (self.project) |*value| value else return;
        const split = self.layout.contentSplit(self.options.font_px, width, height);
        const index = asmLineAt(split, self.options.font_px, self.asm_scroll, project.assembly.len, px, py) orelse return;
        const address = project.assembly[index].address;
        self.asm_cursor_address = address;
        const line = if (project.decompilation) |decompilation|
            decompilation.lineForAddress(address)
        else
            null;
        const matched = line orelse {
            // Instructions the decompiler never attributed to a C line still
            // mark themselves, so a click is visible even with nothing to map.
            self.decomp_cursor_line = null;
            self.decomp_selected = null;
            self.linked_asm_addresses.clearRetainingCapacity();
            self.linked_asm_addresses.append(self.allocator, address) catch {};
            return;
        };
        self.decomp_cursor_line = matched;
        self.decomp_selected = null;
        self.refreshLinkedAsmAddresses();
        const visible = decompVisibleRows(self.options.font_px, split);
        if (matched < self.decomp_scroll or matched >= self.decomp_scroll + visible)
            self.decomp_scroll = matched -| 2;
    }

    /// Renders one C line exactly as the pane draws it (renamed identifiers
    /// and substituted type spellings) and reports where annotations land.
    fn renderDecompLine(
        self: *const Session,
        allocator: std.mem.Allocator,
        line: usize,
        rendered: *std.ArrayList(u8),
        spans: *std.ArrayList(LineSpan),
    ) !void {
        const project = if (self.project) |*value| value else return;
        const decompilation = if (project.decompilation) |*value| value else return;
        const range = decompilation.lineRange(line) orelse return;
        var cursor = range.start;
        for (decompilation.annotations, 0..) |annotation, index| {
            if (annotation.name.len == 0) continue;
            const start = @max(annotation.start, range.start);
            const end = @min(annotation.end, range.end);
            if (start >= end or start < cursor) continue;
            try project.appendRenamedCode(allocator, rendered, decompilation.code[cursor..start]);
            const span_start = rendered.items.len;
            try rendered.appendSlice(allocator, project.decompTokenName(project.decompilation_address, annotation, self.selection_library));
            try spans.append(allocator, .{ .annotation = index, .start = span_start, .end = rendered.items.len });
            cursor = end;
        }
        try project.appendRenamedCode(allocator, rendered, decompilation.code[cursor..range.end]);
    }

    fn decompTokenAt(self: *Session, split: ContentSplit, line: usize, px: f32) ?usize {
        const text_x = split.decomp_x + 12;
        if (px < text_x) return null;
        const cell: usize = @intFromFloat(@floor((px - text_x) / decompCellWidth(self.options.font_px)));
        var rendered: std.ArrayList(u8) = .empty;
        defer rendered.deinit(self.allocator);
        var spans: std.ArrayList(LineSpan) = .empty;
        defer spans.deinit(self.allocator);
        self.renderDecompLine(self.allocator, line, &rendered, &spans) catch return null;
        const column = byteColumnAt(rendered.items, cell);
        for (spans.items) |span| {
            if (column >= span.start and column < span.end) return span.annotation;
        }
        return null;
    }

    fn decompColumnAt(self: *const Session, split: ContentSplit, line: usize, px: f32) usize {
        const text_x = split.decomp_x + 12;
        if (px < text_x) return 0;
        const column: usize = @intFromFloat(@floor((px - text_x) / decompCellWidth(self.options.font_px)));
        var rendered: std.ArrayList(u8) = .empty;
        defer rendered.deinit(self.allocator);
        var spans: std.ArrayList(LineSpan) = .empty;
        defer spans.deinit(self.allocator);
        self.renderDecompLine(self.allocator, line, &rendered, &spans) catch return 0;
        return byteColumnAt(rendered.items, column);
    }

    /// Word under a column in rendered text, if that column is inside one.
    fn wordAt(text: []const u8, column: usize) ?TextRange {
        if (column >= text.len or !isWordByte(text[column])) return null;
        var start = column;
        while (start > 0 and isWordByte(text[start - 1])) start -= 1;
        var end = column + 1;
        while (end < text.len and isWordByte(text[end])) end += 1;
        return .{ .start = start, .end = end };
    }

    /// Word under the pointer in the assembly or C pane, as drawn.
    fn paneWordAt(self: *const Session, allocator: std.mem.Allocator, width: f32, height: f32, px: f32, py: f32) PaneWord {
        const project = if (self.project) |*value| value else return .{};
        const split = self.layout.contentSplit(self.options.font_px, width, height);
        var rendered: std.ArrayList(u8) = .empty;
        defer rendered.deinit(allocator);
        var cells: f32 = undefined;
        var function: ?u64 = null;
        var at: struct { TextPane, usize } = undefined;
        if (pointerInDecomp(split, px, py)) {
            const decompilation = project.decompilation orelse return .{};
            const line = decompLineAt(split, self.options.font_px, self.decomp_scroll, decompilation.lineCount(), px, py) orelse return .{};
            at = .{ .decompilation, line };
            var spans: std.ArrayList(LineSpan) = .empty;
            defer spans.deinit(allocator);
            self.renderDecompLine(allocator, line, &rendered, &spans) catch return .{};
            cells = (px - (split.decomp_x + 12)) / decompCellWidth(self.options.font_px);
            function = project.decompilation_address;
        } else {
            // A call tab replaces the assembly pane.
            if (self.active_tab != 0) return .{};
            const line = asmLineAt(split, self.options.font_px, self.asm_scroll, project.assembly.len, px, py) orelse return .{};
            at = .{ .assembly, line };
            appendAsmDisplay(allocator, &rendered, project.assembly[line]) catch return .{};
            cells = (px - split.asm_x) / decompCellWidth(self.options.font_px);
            const address = project.assembly[line].address;
            if (self.asm_end != 0 and address >= project.assembly_address and address < self.asm_end)
                function = project.assembly_address;
        }
        if (cells < 0) return .{};
        const range = wordAt(rendered.items, byteColumnAt(rendered.items, @intFromFloat(@floor(cells)))) orelse return .{};
        var word: PaneWord = .{ .function = function, .pane = at[0], .line = at[1], .start = range.start };
        if (range.end - range.start > word.bytes.len) return .{};
        word.len = @intCast(range.end - range.start);
        @memcpy(word.bytes[0..word.len], rendered.items[range.start..range.end]);
        return word;
    }

    /// Per frame, so scrolling under a still pointer retargets it too.
    fn updateHoverWord(self: *Session, arena: std.mem.Allocator) void {
        const free = self.mode == .project and !self.picker.open and self.context_menu == null and
            self.renaming == null and self.confirm == null and !self.selecting and self.dragging_divider == null;
        const word = if (free) self.paneWordAt(arena, self.frame_width, self.frame_height, self.pointer[0], self.pointer[1]) else PaneWord{};
        if (!std.mem.eql(u8, word.text(), self.hover_word.text())) self.hover_since = self.ui_time;
        self.hover_word = word;
    }

    fn settledHoverWord(self: *const Session) []const u8 {
        return if (self.ui_time - self.hover_since >= hover_delay_s) self.hover_word.text() else "";
    }

    /// `h`: marks the hovered (else last clicked) word in its function with
    /// that function's next free color; `h` on a marked word removes it.
    fn toggleWordMark(self: *Session) void {
        const project = if (self.project) |*value| value else return;
        const word = if (self.hover_word.len != 0) self.hover_word else self.click_word;
        if (word.len == 0) return self.setStatus(true, "point at or click a word to mark it");
        const function = word.function orelse return self.setStatus(true, "that line belongs to a neighbouring function");
        // A click from before a navigation must not mark the old function.
        if (function != project.assembly_address and function != project.decompilation_address)
            return self.setStatus(true, "point at or click a word to mark it");
        const before = project.highlightColor(function, word.text(), self.selection_library);
        const color = project.toggleHighlight(function, word.text(), self.selection_library) catch
            return self.setStatus(true, "mark rejected");
        if (color != null)
            self.setStatusFmt(false, "marked {s}", .{word.text()})
        else
            self.setStatusFmt(false, "unmarked {s}", .{word.text()});
        self.persistMeta() catch self.setStatus(true, "Project save failed; changes remain in memory");
        const words = self.allocator.alloc(model.Project.Mark, 1) catch return;
        const owned = self.allocator.dupe(u8, word.text()) catch return self.allocator.free(words);
        words[0] = .{ .word = owned, .color = color orelse before orelse 0 };
        self.recordMarkEdit(function, color != null, words);
    }

    /// `H`: removes the `h` marks of the function on screen whose word
    /// appears in the focused pane; a word both panes show (a shared symbol)
    /// is one mark and leaves both.
    fn clearWordMarks(self: *Session) void {
        const project = if (self.project) |*value| value else return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        var spans: std.ArrayList(LineSpan) = .empty;
        defer spans.deinit(self.allocator);
        const function = if (self.focus == .decompilation) project.decompilation_address else project.assembly_address;
        if (self.focus == .decompilation) {
            const decompilation = project.decompilation orelse return;
            for (0..decompilation.lineCount()) |line| {
                self.renderDecompLine(self.allocator, line, &text, &spans) catch return self.setStatus(true, "out of memory");
                text.append(self.allocator, '\n') catch return self.setStatus(true, "out of memory");
            }
        } else for (project.assembly) |line| {
            if (self.asm_end == 0 or line.address < project.assembly_address or line.address >= self.asm_end) continue;
            appendAsmDisplay(self.allocator, &text, line) catch return self.setStatus(true, "out of memory");
            text.append(self.allocator, '\n') catch return self.setStatus(true, "out of memory");
        }
        var removed: std.ArrayList(model.Project.Mark) = .empty;
        project.clearHighlights(function, self.selection_library, text.items, self.allocator, &removed) catch {};
        if (removed.items.len == 0) {
            removed.deinit(self.allocator);
            return self.setStatus(false, "no marks in this pane");
        }
        self.setStatusFmt(false, "cleared {d} marks (C-o restores)", .{removed.items.len});
        self.persistMeta() catch self.setStatus(true, "Project save failed; changes remain in memory");
        const words = removed.toOwnedSlice(self.allocator) catch {
            for (removed.items) |mark| self.allocator.free(mark.word);
            return removed.deinit(self.allocator);
        };
        self.recordMarkEdit(function, false, words);
    }

    /// The clicked word when it sits on `line` of the focused `pane`.
    fn clickedWordOn(self: *const Session, pane: TextPane, line: usize) ?ClickedWord {
        const word = &self.click_word;
        if (word.len == 0 or word.pane != pane or word.line != line) return null;
        const focused: TextPane = switch (self.focus) {
            .assembly => .assembly,
            .decompilation => .decompilation,
            else => return null,
        };
        if (focused != pane) return null;
        return .{ .word = word.text(), .start = word.start };
    }
    fn replacementTypeAt(project: *const model.Project, text: []const u8, column: usize) ?TextRange {
        var found: ?TextRange = null;
        var values = project.type_renames.valueIterator();
        while (values.next()) |value| {
            if (value.*.len == 0) continue;
            var offset: usize = 0;
            while (std.mem.indexOfPos(u8, text, offset, value.*)) |start| {
                const end = start + value.*.len;
                offset = end;
                if (column < start or column >= end) continue;
                if (start > 0 and (text[start - 1] == '_' or std.ascii.isAlphanumeric(text[start - 1]))) continue;
                if (end < text.len and (text[end] == '_' or std.ascii.isAlphanumeric(text[end]))) continue;
                if (found == null or end - start > found.?.end - found.?.start)
                    found = .{ .start = start, .end = end };
            }
        }
        return found;
    }


    /// True when the word is drawn in a type position: a known Ghidra/C type,
    /// a previous type substitution, a tagged struct/union/enum, or a leading
    /// declaration word followed by `*`.
    fn isTypeWord(project: *const model.Project, text: []const u8, start: usize, end: usize) bool {
        const word = text[start..end];
        if (isWordIn(&c_types, word)) return true;
        if (isWordIn(&c_keywords, word) and
            !std.mem.eql(u8, word, "signed") and
            !std.mem.eql(u8, word, "unsigned")) return false;
        if (project.typeName(word) != null) return true;
        var values = project.type_renames.valueIterator();
        while (values.next()) |value| {
            if (std.mem.eql(u8, value.*, word)) return true;
        }
        const before = std.mem.trimEnd(u8, text[0..start], " \t");
        if (std.mem.endsWith(u8, before, "struct") or
            std.mem.endsWith(u8, before, "union") or
            std.mem.endsWith(u8, before, "enum")) return true;
        const after = std.mem.trimStart(u8, text[end..], " \t");
        const at_start = before.len == 0;
        if (at_start and after.len != 0 and (after[0] == '*' or after[0] == '_' or std.ascii.isAlphabetic(after[0])))
            return true;
        if (after.len != 0 and after[0] == '*') return true;
        return false;
    }

    fn asmColumnAt(self: *const Session, line: usize, px: f32, split: ContentSplit) usize {
        const project = self.project orelse return 0;
        if (line >= project.assembly.len) return 0;
        var rendered: std.ArrayList(u8) = .empty;
        defer rendered.deinit(self.allocator);
        appendAsmDisplay(self.allocator, &rendered, project.assembly[line]) catch return 0;
        const column: usize = @intFromFloat(@floor(@max(0, px - split.asm_x) / decompCellWidth(self.options.font_px)));
        return byteColumnAt(rendered.items, column);
    }

    fn textPointAt(self: *const Session, pane: TextPane, split: ContentSplit, px: f32, py: f32) ?TextPoint {
        const project = self.project orelse return null;
        switch (pane) {
            .decompilation => {
                const decompilation = project.decompilation orelse return null;
                const line = decompLineAt(split, self.options.font_px, self.decomp_scroll, decompilation.lineCount(), px, py) orelse return null;
                return .{ .line = line, .column = self.decompColumnAt(split, line, px) };
            },
            .assembly => {
                const line = asmLineAt(split, self.options.font_px, self.asm_scroll, project.assembly.len, px, py) orelse return null;
                return .{ .line = line, .column = self.asmColumnAt(line, px, split) };
            },
        }
    }

    fn selectRange(self: *Session, pane: TextPane, line: usize, start: usize, end: usize) void {
        self.selection = .{
            .pane = pane,
            .anchor = .{ .line = line, .column = start },
            .cursor = .{ .line = line, .column = end },
        };
    }

    fn selectionSpan(self: *const Session, pane: TextPane, line: usize) ?struct { start: usize, end: usize } {
        const selection = self.selection orelse return null;
        if (selection.pane != pane) return null;
        const ordered = selection.ordered();
        if (line < ordered.start.line or line > ordered.end.line) return null;
        const start = if (line == ordered.start.line) ordered.start.column else 0;
        const end = if (line == ordered.end.line) ordered.end.column else std.math.maxInt(usize);
        if (start >= end) return null;
        return .{ .start = start, .end = end };
    }

    fn appendSelectionText(self: *const Session, out: *std.ArrayList(u8)) !void {
        const selection = self.selection orelse return;
        const ordered = selection.ordered();
        const limit = switch (selection.pane) {
            .decompilation => blk: {
                const project = self.project orelse break :blk 0;
                const decompilation = project.decompilation orelse break :blk 0;
                break :blk decompilation.lineCount();
            },
            .assembly => if (self.project) |project| project.assembly.len else 0,
        };
        var line = ordered.start.line;
        while (line <= ordered.end.line and line < limit) : (line += 1) {
            if (line != ordered.start.line) try out.append(self.allocator, '\n');
            const start = if (line == ordered.start.line) ordered.start.column else 0;
            switch (selection.pane) {
                .decompilation => {
                    var rendered: std.ArrayList(u8) = .empty;
                    defer rendered.deinit(self.allocator);
                    var spans: std.ArrayList(LineSpan) = .empty;
                    defer spans.deinit(self.allocator);
                    try self.renderDecompLine(self.allocator, line, &rendered, &spans);
                    const end = @min(if (line == ordered.end.line) ordered.end.column else rendered.items.len, rendered.items.len);
                    const first = @min(start, end);
                    if (end > first) try out.appendSlice(self.allocator, rendered.items[first..end]);
                },
                .assembly => {
                    const project = self.project orelse continue;
                    var rendered: std.ArrayList(u8) = .empty;
                    defer rendered.deinit(self.allocator);
                    try appendAsmDisplay(self.allocator, &rendered, project.assembly[line]);
                    const end = @min(if (line == ordered.end.line) ordered.end.column else rendered.items.len, rendered.items.len);
                    const first = @min(start, end);
                    if (end > first) try out.appendSlice(self.allocator, rendered.items[first..end]);
                },
            }
        }
    }

    fn copySelection(self: *Session, platform: *platform_mod.Window) void {
        if (self.selection == null) return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        self.appendSelectionText(&out) catch return;
        if (out.items.len == 0) return;
        if (platform.setClipboardText(out.items))
            self.setStatusFmt(false, "copied {d} bytes", .{out.items.len})
        else
            self.setStatus(true, "clipboard unavailable");
    }

    fn closeContextMenu(self: *Session) void {
        if (self.context_menu) |*menu| {
            if (menu.type_name) |name| self.allocator.free(name);
            if (menu.trace_target) |*target| target.deinit(self.allocator);
        }
        self.context_menu = null;
        self.context_hover = null;
    }

    fn contextAnnotationLabel(kind: model.DecompKind) ?[]const u8 {
        return switch (kind) {
            .function => "Rename function",
            .global => "Rename symbol",
            .local => "Rename variable",
            .parameter => "Rename parameter",
            .constant, .other => null,
        };
    }

    fn pushContextItem(menu: *ContextMenu, action: ContextAction, label: []const u8) void {
        if (menu.count >= menu.actions.len) return;
        menu.actions[menu.count] = action;
        menu.labels[menu.count] = label;
        menu.count += 1;
    }

    fn pushContextAddressItem(menu: *ContextMenu, action: ContextAction, label: []const u8, address: u64) void {
        if (menu.count >= menu.actions.len) return;
        pushContextItem(menu, action, label);
        menu.addresses[menu.count - 1] = address;
    }

    fn copyAddress(self: *Session, platform: *platform_mod.Window, address: u64) void {
        var buffer: [24]u8 = undefined;
        const text = model.formatAddress(&buffer, address);
        if (platform.setClipboardText(text))
            self.setStatusFmt(false, "copied {s}", .{text})
        else
            self.setStatus(true, "clipboard unavailable");
    }

    /// Right-click targeting: an annotated identifier gets Rename, a type
    /// word gets Change type, and either gets Copy for the token under it.
    fn openContextMenu(self: *Session, width: f32, height: f32, px: f32, py: f32) void {
        self.closeContextMenu();
        self.cancelPointerGesture();
        const split = self.layout.contentSplit(self.options.font_px, width, height);
        var menu = ContextMenu{ .x = px, .y = py, .w = 0, .h = 0 };
        if (px < self.layout.sidebarWidth(width, height, self.options.font_px)) {
            const row_index = self.sidebarRowAt(width, height, px, py) orelse return;
            const row = self.rows.items[row_index];
            if (row.address == 0) return;
            switch (row.kind) {
                .app_symbol, .library_symbol, .string_entry => {},
                .libraries_header, .library => return,
            }
            const project = if (self.project) |*value| value else return;
            self.focus = .sidebar;
            self.cursor_row = row_index;
            // Library exports are reported relative to their own ELF image
            // base (zero); the main binary's non-PIE base is parsed on open.
            const base = if (row.library == null) project.image_base else 0;
            if (row.kind != .string_entry) {
                if (project.targetByLocation(row.address, row.library)) |target| {
                    menu.chain_target = target;
                    pushContextItem(&menu, .call_chain, "Call chain");
                }
            }
            if (self.traceTarget()) |target| {
                menu.trace_target = target;
                pushContextItem(&menu, .trace, target.menuLabel());
            }
            pushContextAddressItem(&menu, .copy_relative_address, "Copy relative address", row.address -| base);
            pushContextAddressItem(&menu, .copy_absolute_address, "Copy absolute address", row.address);
        } else if (self.pointerInCanvas(width, height, px, py)) {
            self.focus = .calls;
            const project = if (self.project) |*value| value else return;
            const tab = self.activeCallTab() orelse return;
            const graph = self.tabGraph(tab) orelse return;
            const view = if (tab.view) |*value| value else return;
            const index = view.nodeAt(self.canvasRect(width, height), px, py) orelse return;
            view.select(index);
            self.preview_now = true;
            menu.graph_node = index;
            pushContextItem(&menu, .open_node, "Open function");
            if (index != 0) pushContextItem(&menu, .recenter_node, "Center here");
            if (graph.target(project, view.nodes.items[index].graph_node)) |target|
                pushContextAddressItem(&menu, .copy_absolute_address, "Copy address", target.address);
        } else if (pointerInDecomp(split, px, py)) {
            self.focus = .decompilation;
            const project = if (self.project) |*value| value else return;
            const decompilation = if (project.decompilation) |*value| value else return;
            const line = decompLineAt(split, self.options.font_px, self.decomp_scroll, decompilation.lineCount(), px, py) orelse return;
            self.decomp_cursor_line = line;
            self.decomp_selected = null;
            self.refreshLinkedAsmAddresses();
            var rendered: std.ArrayList(u8) = .empty;
            defer rendered.deinit(self.allocator);
            var spans: std.ArrayList(LineSpan) = .empty;
            defer spans.deinit(self.allocator);
            self.renderDecompLine(self.allocator, line, &rendered, &spans) catch return;
            const text_x = split.decomp_x + 12;
            const column: usize = if (px < text_x) 0 else @intFromFloat(@floor((px - text_x) / decompCellWidth(self.options.font_px)));
            const clamped = byteColumnAt(rendered.items, column);
            for (spans.items) |span| {
                if (clamped < span.start or clamped >= span.end) continue;
                const annotation = decompilation.annotations[span.annotation];
                self.decomp_selected = .{ .line = line, .annotation = span.annotation };
                if (contextAnnotationLabel(annotation.kind)) |label|
                    pushContextItem(&menu, .rename, label);
                self.selectRange(.decompilation, line, span.start, span.end);
                pushContextItem(&menu, .copy, "Copy");
                break;
            } else if (replacementTypeAt(project, rendered.items, clamped) orelse wordAt(rendered.items, clamped)) |word| {
                self.decomp_selected = null;
                self.selectRange(.decompilation, line, word.start, word.end);
                if (isTypeWord(project, rendered.items, word.start, word.end)) {
                    menu.type_name = self.allocator.dupe(u8, rendered.items[word.start..word.end]) catch null;
                    pushContextItem(&menu, .change_type, "Change type");
                }
                pushContextItem(&menu, .copy, "Copy");
            } else {
                self.selection = null;
            }
            if (self.callChainTarget()) |target| {
                menu.chain_target = target;
                pushContextItem(&menu, .call_chain, "Call chain");
            }
            if (self.traceTarget()) |target| {
                menu.trace_target = target;
                pushContextItem(&menu, .trace, target.menuLabel());
            }
            if (menu.count == 0) return;
            menu.annotation = if (self.decomp_selected) |selected| selected.annotation else null;
        } else if (px >= split.asm_x and px <= split.asm_x + split.asm_w and py >= asmRowsTop(self.options.font_px) and py <= split.asm_bottom) {
            self.focus = .assembly;
            const project = if (self.project) |*value| value else return;
            const line = asmLineAt(split, self.options.font_px, self.asm_scroll, project.assembly.len, px, py) orelse return;
            var rendered: std.ArrayList(u8) = .empty;
            defer rendered.deinit(self.allocator);
            appendAsmDisplay(self.allocator, &rendered, project.assembly[line]) catch return;
            self.asm_cursor_address = project.assembly[line].address;
            const column: usize = @intFromFloat(@floor(@max(0, px - split.asm_x) / decompCellWidth(self.options.font_px)));
            const clamped = byteColumnAt(rendered.items, column);
            if (wordAt(rendered.items, clamped)) |word| {
                self.selectRange(.assembly, line, word.start, word.end);
                pushContextItem(&menu, .copy, "Copy");
            } else {
                self.selection = null;
            }
            if (self.callChainTarget()) |target| {
                menu.chain_target = target;
                pushContextItem(&menu, .call_chain, "Call chain");
            }
            if (self.traceTarget()) |target| {
                menu.trace_target = target;
                pushContextItem(&menu, .trace, target.menuLabel());
            }
            if (menu.count == 0) return;
        } else {
            return;
        }
        const line_h = lineHeight(self.options.font_px);
        const cell = decompCellWidth(self.options.font_px);
        var widest: f32 = 0;
        for (menu.labels[0..menu.count], 0..) |label, index| {
            var row_width = @as(f32, @floatFromInt(label.len)) * cell;
            // Room for the widest formatted u64 (`0x` plus 16 hex digits).
            if (menu.addresses[index] != null) row_width += 16 + 18 * cell;
            widest = @max(widest, row_width);
        }
        menu.w = @max(160, widest + 24);
        menu.h = @as(f32, @floatFromInt(menu.count)) * line_h + 8;
        const status_h = statusHeight(self.options.font_px);
        menu.x = std.math.clamp(px, 8.0, @max(8.0, width - menu.w - 8));
        menu.y = std.math.clamp(py, 8.0, @max(8.0, height - status_h - menu.h - 8));
        self.context_menu = menu;
    }

    fn contextRowAt(self: *const Session, px: f32, py: f32) ?usize {
        const menu = self.context_menu orelse return null;
        if (px < menu.x or px > menu.x + menu.w or py < menu.y or py > menu.y + menu.h) return null;
        const top = menu.y + 4; // padding above the first row: no row, and never a negative one
        if (py < top) return null;
        const row: usize = @intFromFloat(@floor((py - top) / lineHeight(self.options.font_px)));
        if (row >= menu.count) return null;
        return row;
    }

    fn runContextAction(self: *Session, index: usize, platform: ?*platform_mod.Window) void {
        const menu = self.context_menu orelse return;
        if (index >= menu.count) return;
        const action = menu.actions[index];
        switch (action) {
            .rename => {
                if (menu.annotation) |annotation| {
                    if (self.project) |*project| {
                        if (project.decompilation) |*decompilation|
                            self.startRenameForAnnotation(decompilation, annotation);
                    }
                }
            },
            .change_type => {
                if (menu.type_name) |name| self.startRenameState(.type, 0, null, 0, name);
            },
            .copy => if (platform) |window| self.copySelection(window),
            .copy_relative_address, .copy_absolute_address => {
                if (menu.addresses[index]) |address| if (platform) |window| self.copyAddress(window, address);
            },
            .call_chain => if (menu.chain_target) |target| self.askCallChain(target),
            .trace => if (self.context_menu) |*live| if (live.trace_target) |target| {
                // The confirmation owns it now; closing the menu must not free it.
                live.trace_target = null;
                self.askTrace(target);
            },
            .open_node => if (menu.graph_node) |node| {
                if (self.activeCallView()) |view| view.select(node);
                self.commitSelected();
            },
            .recenter_node => if (menu.graph_node) |node| self.recenterCallView(node),
        }
        self.closeContextMenu();
    }

    fn firstTokenOnLine(self: *const Session, line: usize) ?usize {
        const project = if (self.project) |*value| value else return null;
        const decompilation = if (project.decompilation) |*value| value else return null;
        const range = decompilation.lineRange(line) orelse return null;
        for (decompilation.annotations, 0..) |annotation, index| {
            if (annotation.kind == .other or annotation.kind == .constant or annotation.name.len == 0) continue;
            if (annotation.end <= range.start or annotation.start >= range.end) continue;
            return index;
        }
        return null;
    }

    /// The decompiler annotation commands act on: the clicked token, else the
    /// first identifier on the cursor line.
    fn decompAnnotationIndex(self: *Session) ?usize {
        if (self.focus != .decompilation) return null;
        const project = if (self.project) |*value| value else return null;
        const decompilation = project.decompilation orelse return null;
        if (self.decomp_selected) |selected| {
            if (selected.annotation < decompilation.annotations.len) return selected.annotation;
        }
        if (self.decomp_cursor_line) |line| return self.firstTokenOnLine(line);
        return null;
    }

    /// x = cross references, d = definition. Only while the C pane owns focus,
    /// so ordinary typing in the sidebar still filters symbol names.
    fn handleDecompCommand(self: *Session, text: []const u8) bool {
        if (text.len != 1 or self.focus != .decompilation) return false;
        if (text[0] != 'x' and text[0] != 'd') return false;
        const index = self.decompAnnotationIndex() orelse {
            self.setStatus(true, "click a name in the decompiler first");
            return true;
        };
        const project = if (self.project) |*value| value else return true;
        const decompilation = project.decompilation orelse return true;
        if (index >= decompilation.annotations.len) return true;
        const annotation = decompilation.annotations[index];
        if (text[0] == 'x') {
            self.requestXrefs(project, annotation);
        } else {
            self.jumpToDefinition(project, annotation);
        }
        return true;
    }

    fn requestXrefs(self: *Session, project: *model.Project, annotation: model.DecompAnnotation) void {
        const address = annotation.address orelse {
            self.setStatus(true, "that identifier has no address to reference");
            return;
        };
        const label = project.decompTokenName(project.decompilation_address, annotation, self.selection_library);
        self.xref_library = self.selection_library;
        self.freeXrefs();
        self.xref_token +%= 1;
        self.analysis.xrefs(self.xref_token, project.pathForLibrary(self.xref_library), address) catch {
            self.setStatus(true, "could not queue a reference lookup");
            return;
        };
        self.setStatusFmt(false, "finding references to {s}…", .{label});
    }

    fn jumpToDefinition(self: *Session, project: *model.Project, annotation: model.DecompAnnotation) void {
        switch (annotation.kind) {
            .local, .parameter => {
                self.setStatus(true, "a local has no definition address");
                return;
            },
            .constant => {
                self.setStatus(true, "a constant has no definition address");
                return;
            },
            else => {},
        }
        const address = annotation.address orelse {
            self.setStatus(true, "that identifier has no definition address");
            return;
        };
        if (project.targetByLocation(address, self.selection_library)) |target| {
            self.jumpTo(target, true);
        } else {
            // A decompiler-only data name has no nm entry; name the synthetic
            // target from the pane so the assembly header stays readable.
            var name_buffer: [512]u8 = undefined;
            const name = std.fmt.bufPrint(
                &name_buffer,
                "{s}",
                .{project.decompTokenName(project.decompilation_address, annotation, self.selection_library)},
            ) catch "data";
            self.jumpTo(.{
                .raw_name = name,
                .display_name = name,
                .address = address,
                .size = 0,
                .library_index = self.selection_library,
            }, true);
        }
        self.focusAssembly(address);
    }

    fn jumpToXref(self: *Session, xref: *const model.Xref) void {
        const project = if (self.project) |*value| value else return;
        const base_address = xref.function_address orelse xref.from;
        var target: ?model.Target = null;
        if (project.targetByLocation(base_address, self.xref_library)) |found| {
            target = found;
        } else {
            target = project.symbolContaining(xref.from, self.xref_library);
        }
        var name_buffer: [128]u8 = undefined;
        const resolved = target orelse blk: {
            const name = if (xref.function_name.len != 0)
                model.stripSymbolPrefix(xref.function_name)
            else if (project.displayForAddress(base_address, self.xref_library)) |display|
                display
            else
                std.fmt.bufPrint(&name_buffer, "sub_{x}", .{base_address}) catch "sub";
            break :blk model.Target{
                .raw_name = name,
                .display_name = name,
                .address = base_address,
                .size = 0,
                .library_index = self.xref_library,
            };
        };
        self.jumpTo(resolved, true);
        self.focusAssembly(xref.from);
        var address_buffer: [24]u8 = undefined;
        self.setStatusFmt(false, "reference at {s}", .{model.formatAddress(&address_buffer, xref.from)});
    }

    fn xrefCallerLabel(self: *const Session, project: *const model.Project, xref: model.Xref) []const u8 {
        if (xref.function_address) |address| {
            if (project.targetByLocation(address, self.xref_library)) |target| return target.display_name;
        }
        if (project.symbolContaining(xref.from, self.xref_library)) |target| return target.display_name;
        if (xref.function_name.len != 0) return model.stripSymbolPrefix(xref.function_name);
        return "??";
    }

    fn openXrefPicker(self: *Session) !void {
        const project = if (self.project) |*value| value else return;
        var entries: std.ArrayList(picker_mod.Entry) = .empty;
        defer entries.deinit(self.allocator);
        for (self.xrefs, 0..) |xref, index| {
            var label_buffer: [768]u8 = undefined;
            var detail_buffer: [64]u8 = undefined;
            var address_buffer: [24]u8 = undefined;
            const caller = self.xrefCallerLabel(project, xref);
            const label = if (xref.opcode.len != 0)
                std.fmt.bufPrint(&label_buffer, "{s}  {s}", .{ caller, xref.opcode }) catch caller
            else
                caller;
            const address = model.formatAddress(&address_buffer, xref.from);
            const detail = if (xref.kind.len != 0)
                std.fmt.bufPrint(&detail_buffer, "{s}  {s}", .{ address, xref.kind }) catch address
            else
                address;
            try entries.append(self.allocator, .{
                .text = label,
                .detail = detail,
                .id = @intCast(index),
            });
        }
        self.closePicker();
        try self.picker.show(.references, entries.items);
        self.picker_mode = .xrefs;
    }

    fn beginRename(self: *Session) void {
        const project = if (self.project) |*value| value else return;
        if (self.decompAnnotationIndex()) |annotation| {
            const decompilation = if (project.decompilation) |*value| value else return;
            self.startRenameForAnnotation(decompilation, annotation);
            return;
        }
        if (project.targetByLocation(self.selection_address, self.selection_library)) |target| {
            self.startRenameState(.symbol, target.address, target.library_index, target.address, target.display_name);
            return;
        }
        self.setStatus(true, "click a name in the decompiler first");
    }

    fn startRenameForAnnotation(self: *Session, decompilation: *const model.Decompilation, index: usize) void {
        const project = if (self.project) |*value| value else return;
        const annotation = decompilation.annotations[index];
        switch (annotation.kind) {
            .local, .parameter => {
                if (annotation.name.len == 0) return;
                self.startRenameState(.variable, 0, self.selection_library, project.decompilation_address, annotation.name);
            },
            .function, .global => {
                const address = annotation.address orelse {
                    self.setStatus(true, "that identifier has no address to rename");
                    return;
                };
                if (project.targetByLocation(address, self.selection_library)) |target| {
                    self.startRenameState(.symbol, target.address, target.library_index, project.decompilation_address, target.display_name);
                } else {
                    self.startRenameState(.address, address, self.selection_library, project.decompilation_address, project.decompTokenName(project.decompilation_address, annotation, self.selection_library));
                }
            },
            .constant, .other => self.setStatus(true, "constants cannot be renamed"),
        }
    }

    fn startRenameState(
        self: *Session,
        kind: RenameKind,
        address: u64,
        library: ?usize,
        function_address: u64,
        original: []const u8,
    ) void {
        self.cancelPointerGesture();
        const original_copy = self.allocator.dupe(u8, original) catch return;
        if (self.renaming) |*old| old.deinit(self.allocator);
        self.renaming = .{
            .kind = kind,
            .address = address,
            .library = library,
            .function_address = function_address,
            .original = original_copy,
        };
        self.setStatus(false, "");
    }

    fn cancelRename(self: *Session) void {
        if (self.renaming) |*rename| rename.deinit(self.allocator);
        self.renaming = null;
    }

    fn handleRenameEvent(self: *Session, event: harness_mod.InputEvent) void {
        if (self.renaming == null) return;
        const rename = &self.renaming.?;
        switch (event) {
            .insert_text => |text| {
                if (rename.text.items.len + text.len > 512) return;
                rename.text.appendSlice(self.allocator, text) catch {};
                rename.edited = true;
            },
            .backspace => {
                rename.edited = true;
                if (rename.text.items.len == 0) return;
                var len = rename.text.items.len - 1;
                while (len > 0 and (rename.text.items[len] & 0xC0) == 0x80) len -= 1;
                rename.text.shrinkRetainingCapacity(len);
            },
            .newline => self.applyRename(),
            .completion_dismiss => self.cancelRename(),
            else => {},
        }
    }

    fn applyRename(self: *Session) void {
        const project = if (self.project) |*value| value else return;
        const rename = if (self.renaming) |*value| value else return;
        if (!rename.edited and rename.text.items.len == 0) {
            self.cancelRename();
            return;
        }
        const new_name = std.mem.trim(u8, rename.text.items, " \t\r\n");
        if (rename.kind == .type) {
            if (!isValidTypeName(new_name)) {
                self.setStatus(true, "not a valid C type");
                return;
            }
        } else if (new_name.len == 0 or new_name.len > 512) {
            self.cancelRename();
            return;
        }
        switch (rename.kind) {
            .symbol, .address => {
                project.putAddressRename(rename.address, new_name, rename.library) catch {
                    self.setStatus(true, "rename rejected");
                    return;
                };
                if (project.assembly_address == rename.address) {
                    if (project.targetByLocation(rename.address, rename.library)) |current|
                        project.relabelAssembly(current.display_name) catch {};
                }
            },
            .variable => {
                project.putVariableRename(rename.function_address, rename.original, new_name, rename.library) catch {
                    self.setStatus(true, "rename rejected");
                    return;
                };
            },
            .type => {
                project.putTypeRename(rename.original, new_name) catch {
                    self.setStatus(true, "rename rejected");
                    return;
                };
            },
        }
        self.selection = null;
        self.rebuildRows();
        self.persistMeta() catch {
            self.setStatus(true, "Project save failed; changes remain in memory");
            self.cancelRename();
            return;
        };
        if (rename.kind == .type)
            self.setStatusFmt(false, "type {s} → {s}", .{ rename.original, new_name })
        else
            self.setStatusFmt(false, "renamed {s} → {s}", .{ rename.original, new_name });
        self.cancelRename();
    }

    fn pollControl(self: *Session) void {
        const server = self.control orelse return;
        while (server.poll()) |command| {
            const reply = self.handleControl(command.line);
            self.allocator.free(command.line);
            server.reply(command.id, reply);
        }
    }
};

const JumpAction = enum { none, back, forward };

/// C-o/C-u and M-o/M-u in this surface. The editor's key table already turns
/// those chords into these events; RE only assigns jump-history meaning.
fn jumpActionFor(event: harness_mod.InputEvent) JumpAction {
    return switch (event) {
        .terminal_control => |byte| if (byte == 15) .back else if (byte == 21) .forward else .none,
        .buffer_history_previous => .back,
        .run_last_shell_command => .forward,
        else => .none,
    };
}

pub fn clampRowScroll(scroll: usize, count: usize, visible: usize) usize {
    return @min(scroll, count -| @max(visible, 1));
}

fn symbolMatches(symbol: *const model.Symbol, filter: []const u8) bool {
    return filter.len == 0 or
        model.containsIgnoreCase(symbol.display_name, filter) or
        model.containsIgnoreCase(symbol.raw_name, filter);
}

pub fn pickerRowForY(panel_y: f32, line_h: f32, py: f32, visible_rows: usize, first: usize) ?usize {
    const list_top = panel_y + pickerPad() + line_h;
    if (py < list_top) return null;
    const row: usize = @intFromFloat(@floor((py - list_top) / line_h));
    if (row >= visible_rows) return null;
    return first + row;
}

pub fn menuRowForY(line_h: f32, top: f32, bottom: f32, scroll: usize, entry_count: usize, py: f32) ?usize {
    const row_h = line_h + 8;
    if (py < top or py > bottom) return null;
    if (py < top + row_h) return 0;
    const list_top = top + row_h + line_h * 0.7 + line_h + 4;
    if (py < list_top) return null;
    const index: usize = @intFromFloat(@floor((py - list_top) / row_h));
    const entry_index = scroll + index;
    if (entry_index >= entry_count) return null;
    return entry_index + 1;
}

pub fn sidebarRowForY(top: f32, row_h: f32, bottom: f32, scroll: usize, count: usize, py: f32) ?usize {
    if (py < top or py > bottom) return null;
    const index: usize = @intFromFloat(@floor((py - top) / row_h));
    const row = scroll + index;
    if (row >= count) return null;
    return row;
}

fn drawableScale(platform: *const platform_mod.Window) f32 {
    const pixels = platform.pixelSize();
    const logical = platform.logicalSize();
    if (logical[0] == 0) return 1;
    const scale = @as(f32, @floatFromInt(pixels[0])) / @as(f32, @floatFromInt(logical[0]));
    return if (std.math.isFinite(scale) and scale > 0) scale else 1;
}

fn sidebarBounds(width: f32, height: f32, font_px: u32) batcher_mod.Rect {
    return .{ .x = 0, .y = 0, .w = width, .h = @max(0, height - statusHeight(font_px)) };
}

fn statusHeight(font_px: u32) f32 {
    return lineHeight(font_px) + 6;
}

fn pickerPad() f32 {
    return 10;
}

/// Header baselines and row tops track the live font, so zooming never stacks
/// one line on the next. The coefficients reproduce the original 16px layout.
fn menuHeaderBaseline(font_px: u32) f32 {
    return lineHeight(font_px) * 1.5 + baselineOffset(font_px);
}
fn menuHeaderStep(font_px: u32) f32 {
    return lineHeight(font_px) * 1.3;
}
fn menuRowsTop(font_px: u32) f32 {
    return menuHeaderBaseline(font_px) + 2 * menuHeaderStep(font_px) + lineHeight(font_px) * 1.15;
}

fn sidebarHeaderBaseline(font_px: u32) f32 {
    return lineHeight(font_px) + afterBaseline(font_px);
}
fn sidebarSearchTop(font_px: u32) f32 {
    return sidebarHeaderBaseline(font_px) + lineHeight(font_px) * 0.55;
}
fn sidebarSearchRect(font_px: u32, sidebar_w: f32) batcher_mod.Rect {
    return .{
        .x = 10,
        .y = sidebarSearchTop(font_px),
        .w = @max(0, sidebar_w - 20),
        .h = lineHeight(font_px) + 4,
    };
}
fn sidebarRowsTop(font_px: u32) f32 {
    return sidebarSearchTop(font_px) + lineHeight(font_px) + 12;
}
/// "Symbols" and "Strings" are both seven monospace cells, so one fixed tab
/// width keeps the hit box and the label in the same place.
fn sidebarTabRect(index: usize, font_px: u32) batcher_mod.Rect {
    const label_cells = 7.0;
    const tab_w = @as(f32, @floatFromInt(font_px)) * 0.62 * label_cells + 28;
    return .{
        .x = 12 + @as(f32, @floatFromInt(index)) * tab_w,
        .y = sidebarHeaderBaseline(font_px) - lineHeight(font_px) * 0.9,
        .w = tab_w,
        .h = lineHeight(font_px) * 1.35,
    };
}
fn sidebarTabAt(font_px: u32, px: f32, py: f32) ?SidebarTab {
    for ([_]SidebarTab{ .symbols, .strings }, 0..) |tab, index| {
        const rect = sidebarTabRect(index, font_px);
        if (px >= rect.x and px <= rect.x + rect.w and py >= rect.y and py <= rect.y + rect.h) return tab;
    }
    return null;
}

/// The title line is centered in its band: the rule underneath sits as far
/// below the text as the pane edge sits above it.
fn contentHeaderBaseline(font_px: u32) f32 {
    return headerPad(font_px) + baselineOffset(font_px);
}
fn headerRuleY(font_px: u32) f32 {
    return 2 * headerPad(font_px) + lineHeight(font_px);
}
fn headerPad(font_px: u32) f32 {
    return @round(@as(f32, @floatFromInt(font_px)) * 0.4);
}
fn asmRowsTop(font_px: u32) f32 {
    return headerRuleY(font_px) + lineHeight(font_px) * 0.45;
}
fn asmVisibleRows(font_px: u32, split: ContentSplit) usize {
    const line_h = asmLineHeight(font_px);
    return @max(1, @as(usize, @intFromFloat(@floor(@max(0.0, split.asm_bottom - asmRowsTop(font_px)) / line_h))));
}

fn asmLineHeight(font_px: u32) f32 {
    return @round(@as(f32, @floatFromInt(font_px)) * 1.35);
}

pub const DecompPlacement = enum { right, bottom };

/// A window tiled to the side is taller than it is wide; there the C pane
/// belongs underneath the assembly. A normal landscape editor window keeps it
/// on the right.
pub fn decompPlacement(width: f32, height: f32) DecompPlacement {
    if (width < 980 or width < height * 1.25) return .bottom;
    return .right;
}

pub const ContentSplit = struct {
    asm_x: f32,
    asm_w: f32,
    asm_bottom: f32,
    decomp_x: f32,
    decomp_y: f32,
    decomp_w: f32,
    decomp_h: f32,
    placement: DecompPlacement,
};

const Divider = enum { sidebar, content };

/// Every pane declares a `split_mod.Split`: minimum extents, automatic share
/// and whether it exposes a pointer handle. A new pane is one field here (plus
/// its draw function), never another bespoke divider-drag handler.
const PaneLayout = struct {
    sidebar: split_mod.Split = .{
        .axis = .columns,
        .fraction = 0.30,
        .limits = .{ .min_first = 220, .min_second = 360, .auto_min = 320, .auto_max = 520 },
        .resizable = true,
        // Rows stay clickable to the last character; the 28px gutter is free.
        .hit_first = 4,
        .hit_second = 14,
    },
    decomp_right: split_mod.Split = .{
        .axis = .columns,
        .sized = .second,
        .fraction = 0.42,
        .limits = .{ .min_first = 220, .min_second = 260, .auto_min = 300, .auto_max = 760, .gap = 20 },
        .resizable = true,
        .hit_first = 9,
        .hit_second = 9,
    },
    decomp_bottom: split_mod.Split = .{
        .axis = .rows,
        .sized = .second,
        .fraction = 0.46,
        .limits = .{ .min_first = 120, .min_second = 120, .auto_min = 180, .auto_max = 520, .gap = 16 },
        .resizable = true,
        .hit_first = 8,
        .hit_second = 8,
    },

    fn sidebarWidth(self: *const PaneLayout, width: f32, height: f32, font_px: u32) f32 {
        return self.sidebar.parts(sidebarBounds(width, height, font_px)).first.w;
    }

    fn contentBounds(self: *const PaneLayout, width: f32, height: f32, font_px: u32) batcher_mod.Rect {
        const left = self.sidebarWidth(width, height, font_px) + 28;
        return .{
            .x = left,
            .y = 0,
            .w = @max(0, width - 28 - left),
            .h = @max(0, height - statusHeight(font_px) - 8),
        };
    }

    fn contentSplit(self: *const PaneLayout, font_px: u32, width: f32, height: f32) ContentSplit {
        const bounds = self.contentBounds(width, height, font_px);
        const placement = decompPlacement(width, height);
        if (placement == .right) {
            const parts = self.decomp_right.parts(bounds);
            return .{
                .asm_x = parts.first.x,
                .asm_w = parts.first.w,
                .asm_bottom = bounds.y + bounds.h,
                .decomp_x = parts.second.x,
                .decomp_y = 0,
                .decomp_w = parts.second.w,
                .decomp_h = bounds.h,
                .placement = .right,
            };
        }
        const parts = self.decomp_bottom.parts(bounds);
        return .{
            .asm_x = parts.first.x,
            .asm_w = parts.first.w,
            .asm_bottom = parts.first.y + parts.first.h,
            .decomp_x = parts.second.x,
            .decomp_y = parts.second.y,
            .decomp_w = parts.second.w,
            .decomp_h = parts.second.h,
            .placement = .bottom,
        };
    }

    fn dividerAt(self: *const PaneLayout, font_px: u32, width: f32, height: f32, px: f32, py: f32) ?Divider {
        if (self.sidebar.hit(sidebarBounds(width, height, font_px), px, py)) return .sidebar;
        const content = if (decompPlacement(width, height) == .right) &self.decomp_right else &self.decomp_bottom;
        if (content.hit(self.contentBounds(width, height, font_px), px, py)) return .content;
        return null;
    }

    fn beginDrag(self: *PaneLayout, font_px: u32, width: f32, height: f32, px: f32, py: f32) ?Divider {
        const divider = self.dividerAt(font_px, width, height, px, py) orelse return null;
        switch (divider) {
            .sidebar => _ = self.sidebar.beginDrag(sidebarBounds(width, height, font_px), px, py),
            .content => {
                const content = if (decompPlacement(width, height) == .right) &self.decomp_right else &self.decomp_bottom;
                _ = content.beginDrag(self.contentBounds(width, height, font_px), px, py);
            },
        }
        return divider;
    }

    fn dragTo(self: *PaneLayout, divider: Divider, font_px: u32, width: f32, height: f32, px: f32, py: f32) void {
        switch (divider) {
            .sidebar => self.sidebar.dragTo(sidebarBounds(width, height, font_px), px, py),
            .content => {
                const content = if (decompPlacement(width, height) == .right) &self.decomp_right else &self.decomp_bottom;
                content.dragTo(self.contentBounds(width, height, font_px), px, py);
            },
        }
    }

    fn endDrag(self: *PaneLayout, divider: Divider) void {
        switch (divider) {
            .sidebar => self.sidebar.endDrag(),
            // Placement can change mid-session; clearing both is harmless.
            .content => {
                self.decomp_right.endDrag();
                self.decomp_bottom.endDrag();
            },
        }
    }

    fn dividerRect(self: *const PaneLayout, divider: Divider, font_px: u32, width: f32, height: f32) batcher_mod.Rect {
        return switch (divider) {
            .sidebar => self.sidebar.parts(sidebarBounds(width, height, font_px)).divider,
            .content => if (decompPlacement(width, height) == .right)
                self.decomp_right.parts(self.contentBounds(width, height, font_px)).divider
            else
                self.decomp_bottom.parts(self.contentBounds(width, height, font_px)).divider,
        };
    }
};

fn decompVisibleRows(font_px: u32, split: ContentSplit) usize {
    const top = split.decomp_y + asmRowsTop(font_px);
    const line_h = asmLineHeight(font_px);
    return @max(1, @as(usize, @intFromFloat(@floor(@max(0.0, split.decomp_y + split.decomp_h - top) / line_h))));
}

fn pointerInDecomp(split: ContentSplit, px: f32, py: f32) bool {
    return px >= split.decomp_x and px <= split.decomp_x + split.decomp_w and
        py >= split.decomp_y and py <= split.decomp_y + split.decomp_h;
}

fn decompLineAt(split: ContentSplit, font_px: u32, scroll: usize, count: usize, px: f32, py: f32) ?usize {
    if (!pointerInDecomp(split, px, py)) return null;
    const top = split.decomp_y + asmRowsTop(font_px);
    if (py < top) return null;
    const line_h = asmLineHeight(font_px);
    const row: usize = @intFromFloat(@floor((py - top) / line_h));
    const line = scroll + row;
    if (line >= count) return null;
    return line;
}

/// JetBrains Mono advances 600/1000 em; hit testing, selection and drawing
/// share this cell so a click lands on the glyph the user aimed at.
fn decompCellWidth(font_px: u32) f32 {
    return @as(f32, @floatFromInt(font_px)) * 0.6;
}

/// Byte positions stay on codepoint boundaries; tabs use the shaper's four cells.
fn byteColumnAt(text: []const u8, cell: usize) usize {
    const view = std.unicode.Utf8View.init(text) catch return 0;
    var it = view.iterator();
    var column: usize = 0;
    while (it.i < text.len) {
        const start = it.i;
        const cp = it.nextCodepoint() orelse break;
        const next = column + if (cp == '\t') 4 - column % 4 else @as(usize, 1);
        if (cell < next) return start;
        column = next;
    }
    return text.len;
}

fn textCellAt(text: []const u8, byte_column: usize) usize {
    const view = std.unicode.Utf8View.init(text) catch return 0;
    var it = view.iterator();
    var column: usize = 0;
    while (it.i < @min(byte_column, text.len)) {
        const cp = it.nextCodepoint() orelse break;
        column += if (cp == '\t') 4 - column % 4 else @as(usize, 1);
    }
    return column;
}

fn asmLineAt(split: ContentSplit, font_px: u32, scroll: usize, count: usize, px: f32, py: f32) ?usize {
    if (px < split.asm_x or px > split.asm_x + split.asm_w) return null;
    const top = asmRowsTop(font_px);
    if (py < top or py > split.asm_bottom) return null;
    const line_h = asmLineHeight(font_px);
    const row: usize = @intFromFloat(@floor((py - top) / line_h));
    const index = scroll + row;
    if (index >= count) return null;
    return index;
}

const asm_text_column: usize = 13;

/// One assembly row as a uniform text grid: address, padding to the text
/// column, then the instruction. Selection, copy and drawing share it.
fn appendAsmDisplay(allocator: std.mem.Allocator, out: *std.ArrayList(u8), line: model.AsmLine) !void {
    var address_buf: [24]u8 = undefined;
    const address = model.formatAddress(&address_buf, line.address);
    try out.appendSlice(allocator, address);
    var column = address.len;
    while (column < asm_text_column) : (column += 1) try out.append(allocator, ' ');
    try out.appendSlice(allocator, line.text);
}

fn pickerRect(font_px: u32, rows: usize, width: f32, height: f32) batcher_mod.Rect {
    const line_h = lineHeight(font_px);
    const panel_w = @min(width - 96, @max(620.0, width * 0.56));
    // Query + rows + footer, plus padding. The footer is a real line: leaving
    // it out made it draw on top of the last row.
    const wanted_h = 2 * pickerPad() + line_h * (2 + @as(f32, @floatFromInt(rows)));
    const panel_h = @min(wanted_h, @max(0, height - 56 - statusHeight(font_px)));
    const max_y = @max(24, height - panel_h - statusHeight(font_px) - 8);
    return .{
        .x = @round((width - panel_w) * 0.5),
        .y = std.math.clamp(@round((height - panel_h) * 0.42), 24, max_y),
        .w = panel_w,
        .h = panel_h,
    };
}

fn pickerRows(rect: batcher_mod.Rect, font_px: u32) usize {
    const line_h = lineHeight(font_px);
    return @min(picker_mod.Picker.max_visible, @as(usize, @intFromFloat(@floor(@max(0, rect.h - 2 * pickerPad() - 2 * line_h) / line_h))));
}

/// Baseline of the picker's footer line, which sits below the last result row.
fn pickerFooterBaseline(rect: batcher_mod.Rect, font_px: u32) f32 {
    return rect.y + rect.h - pickerPad() - lineHeight(font_px) + baselineOffset(font_px);
}

fn jsonString(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    return switch (v) {
        .string => |text| text,
        else => null,
    };
}

fn jsonAddress(value: ?std.json.Value) ?u64 {
    return switch (value orelse return null) {
        .string => |text| model.parseHexAddress(text),
        .integer => |integer| if (integer >= 0) @intCast(integer) else null,
        else => null,
    };
}

fn jsonBool(value: ?std.json.Value) ?bool {
    return switch (value orelse return null) {
        .bool => |flag| flag,
        else => null,
    };
}

fn jsonInteger(value: ?std.json.Value) ?i64 {
    return switch (value orelse return null) {
        .integer => |integer| integer,
        else => null,
    };
}

fn writeTree(s: *std.json.Stringify, tab: *const callview.Tab, graph: *callview.Graph, project: *const model.Project, text: []const u8) !void {
    try s.beginObject();
    try s.objectField("ok");
    try s.write(true);
    try s.objectField("text");
    try s.write(text);
    try s.objectField("tree");
    try tab.writeJson(s, graph, project);
    try s.endObject();
}

const SymbolDto = struct {
    name: []const u8,
    raw: []const u8,
    address: u64,
    library: ?[]const u8 = null,
};

const ProjectDto = struct { name: []const u8, binary: []const u8 };

fn symbolDto(project: *const model.Project, target: model.Target) SymbolDto {
    return .{
        .name = target.display_name,
        .raw = target.raw_name,
        .address = target.address,
        .library = if (target.library_index) |index| project.libraries[index].name else null,
    };
}

/// Where a preview lands the C cursor: for a trace, the function's first
/// touch of the data; for a call chain, the call leading up the lit story.
fn landingSite(view: *const callview.Tab, graph: *const callview.Graph) ?u64 {
    if (graph.flow) |*flow| if (view.selectedNode()) |node| {
        if (flow.site[node.graph_node] != 0) return flow.site[node.graph_node];
    };
    return view.previewSite();
}

/// The occurrence of local `index` whose assignment gives it the value
/// there: itself when assigned, else the nearest assignment before it, else
/// the first after it (a loop variable read above its update).
fn localAssignment(decompilation: *const model.Decompilation, index: usize) ?usize {
    const clicked = decompilation.annotations[index];
    var before: ?usize = null;
    var after: ?usize = null;
    for (decompilation.annotations, 0..) |annotation, i| {
        if (annotation.kind != .local or !std.mem.eql(u8, annotation.name, clicked.name)) continue;
        if (!assignsLocal(decompilation.code, annotation.start, annotation.end)) continue;
        if (i == index) return i;
        if (annotation.start < clicked.start) {
            if (before == null or annotation.start > decompilation.annotations[before.?].start) before = i;
        } else if (after == null or annotation.start < decompilation.annotations[after.?].start) after = i;
    }
    return before orelse after;
}

/// `name = …` or `name op= …` at code[start..end]; not `*name = …` (a store
/// through it) and not `==`.
fn assignsLocal(code: []const u8, start: usize, end: usize) bool {
    var b = @min(start, code.len);
    while (b > 0 and (code[b - 1] == ' ' or code[b - 1] == '\t')) b -= 1;
    if (b > 0 and (code[b - 1] == '*' or code[b - 1] == '.')) return false;
    var e = @min(end, code.len);
    while (e < code.len and (code[e] == ' ' or code[e] == '\t')) e += 1;
    if (e < code.len and std.mem.indexOfScalar(u8, "+-*/%&|^", code[e]) != null) e += 1;
    return e < code.len and code[e] == '=' and (e + 1 == code.len or code[e + 1] != '=');
}

test "local assignments: plain, compound and declared; not comparisons or stores through it" {
    try testing.expect(assignsLocal("x = f();", 0, 1));
    try testing.expect(assignsLocal("  x += 2;", 2, 3));
    try testing.expect(assignsLocal("int x = 5;", 4, 5));
    try testing.expect(!assignsLocal("if (x == 2)", 4, 5));
    try testing.expect(!assignsLocal("*x = 1;", 1, 2));
    try testing.expect(!assignsLocal("f(x);", 2, 3));
    try testing.expect(!assignsLocal("x <= y", 0, 1));
}

/// C position of a parameter in the decompiled signature, as a trace
/// parameter slot. shortcut: assumes integer/pointer parameters; float
/// parameters live in xmm slots (see REVERSE_ENGINEERING.md open challenges).
fn parameterSlot(decompilation: *const model.Decompilation, name: []const u8) ?u8 {
    const body = std.mem.indexOfScalar(u8, decompilation.code, '{') orelse decompilation.code.len;
    var seen: [14][]const u8 = undefined;
    var count: usize = 0;
    for (decompilation.annotations) |annotation| {
        if (annotation.kind != .parameter or annotation.start >= body) continue;
        const repeat = for (seen[0..count]) |previous| {
            if (std.mem.eql(u8, previous, annotation.name)) break true;
        } else false;
        if (repeat) continue;
        if (std.mem.eql(u8, annotation.name, name)) return @intCast(count);
        if (count == seen.len) return null;
        seen[count] = annotation.name;
        count += 1;
    }
    return null;
}

/// A C or assembly literal (`0x1337`, `4919`, `16U`, `-1`).
fn parseConstant(text: []const u8) ?u64 {
    const t = std.mem.trimEnd(u8, text, "uUlL");
    if (t.len == 0) return null;
    if (std.mem.startsWith(u8, t, "0x") or std.mem.startsWith(u8, t, "0X")) return std.fmt.parseInt(u64, t[2..], 16) catch null;
    if (t[0] == '-') return @bitCast(std.fmt.parseInt(i64, t, 10) catch return null);
    return std.fmt.parseInt(u64, t, 10) catch null;
}

/// Data an instruction refers to (`# 4018 <counter>`), else its immediate.
fn asmTraceTarget(allocator: std.mem.Allocator, text: []const u8) ?TraceTarget {
    if (std.mem.indexOf(u8, text, "# ")) |hash| {
        const comment = std.mem.trim(u8, text[hash + 2 ..], " \t");
        const end = std.mem.indexOfAny(u8, comment, " \t") orelse comment.len;
        const address = std.fmt.parseInt(u64, comment[0..end], 16) catch return null;
        const open = std.mem.indexOfScalar(u8, comment, '<');
        const close = std.mem.lastIndexOfScalar(u8, comment, '>');
        var buf: [32]u8 = undefined;
        const title = if (open != null and close != null and close.? > open.?)
            comment[open.? + 1 .. close.?]
        else
            std.fmt.bufPrint(&buf, "0x{x}", .{address}) catch "data";
        return TraceTarget.init(allocator, .{ .kind = .memory, .value = address }, title);
    }
    const space = std.mem.indexOfAny(u8, text, " \t") orelse return null;
    var operands = std.mem.splitScalar(u8, text[space..], ',');
    while (operands.next()) |raw| {
        const operand = std.mem.trim(u8, raw, " \t");
        if (!std.mem.startsWith(u8, operand, "0x")) continue;
        const value = parseConstant(operand) orelse continue;
        return TraceTarget.init(allocator, .{ .kind = .constant, .value = value }, operand);
    }
    return null;
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: Options) !Stats {
    const font_bytes = try framework_mod.default_font.read(allocator, io, options.font_path);
    defer allocator.free(font_bytes);
    // Scripted runs stay deterministic and never touch the user's global
    // preferences. Interactive launches restore the last RE zoom.
    const base_font_px = options.font_px;
    var startup_font_px = base_font_px;
    var saved_preferences = preferences.Preferences{};
    var preferences_path: ?[]u8 = null;
    defer if (preferences_path) |path| allocator.free(path);
    if (options.max_frames == null) {
        preferences_path = preferences.defaultPath(allocator) catch |err| blk: {
            std.debug.print("nitro re: UI preferences unavailable: {s}\n", .{@errorName(err)});
            break :blk null;
        };
        if (preferences_path) |path| {
            saved_preferences = preferences.load(allocator, io, path) catch |err| blk: {
                std.debug.print("nitro re: ignoring unreadable UI preferences: {s}\n", .{@errorName(err)});
                break :blk preferences.Preferences{};
            };
            startup_font_px = scaledFontPx(base_font_px, saved_preferences.font_scale);
        }
    }
    const hosted = modes_mod.hosted();
    const borrowed = if (hosted) modes_mod.surface() else null;
    var app = if (borrowed) |surface_now|
        try framework_mod.App.initHosted(allocator, .{
            .title = "nitro re",
            .font_bytes = font_bytes,
            .font_px = startup_font_px,
        }, surface_now.window, surface_now.renderer)
    else
        try framework_mod.App.init(allocator, .{
            .title = "nitro re",
            .window_size = options.window_size,
            .font_bytes = font_bytes,
            .font_px = startup_font_px,
        });
    defer app.deinit();
    if (hosted) {
        if (borrowed == null) {
            modes_mod.publishSurface(app.winPtr(), app.rendererPtr());
            app.borrowed_window = modes_mod.surface().?.window;
            app.borrowed_renderer = modes_mod.surface().?.renderer;
        }
        try modes_mod.publishOutlines(app.font.curves);
    }
    app.winPtr().pointer_hover = true;

    var session_options = options;
    session_options.font_px = startup_font_px;
    var session = try Session.init(allocator, io, session_options);
    defer session.deinit();
    session.base_font_px = base_font_px;
    if (saved_preferences.sidebar_width > 0) session.layout.sidebar.manual = saved_preferences.sidebar_width;
    if (saved_preferences.decomp_right_width > 0) session.layout.decomp_right.manual = saved_preferences.decomp_right_width;
    if (saved_preferences.decomp_bottom_height > 0) session.layout.decomp_bottom.manual = saved_preferences.decomp_bottom_height;
    if (options.project) |path| {
        session.openBinary(path) catch |err| session.setStatusFmt(true, "could not open project: {s}", .{@errorName(err)});
    }

    var translated_events: std.ArrayList(harness_mod.InputEvent) = .empty;
    defer translated_events.deinit(allocator);

    var stats: Stats = .{ .project = session.mode == .project };
    var captured_frame: i64 = -1;
    while (options.max_frames == null or stats.frames < options.max_frames.?) {
        try modes_mod.park();
        const frame = try app.begin();
        if (frame.quit and hosted) modes_mod.requestQuit();
        if ((if (hosted) modes_mod.takeQuitRequest() else frame.quit) or session.quit) break;

        session.pollControl();
        session.pollAnalysis();
        session.pollFileScan();

        // The generic window emits platform events; the editor adapter keeps
        // C-o/C-u, M-o/M-u, M-q, arrows and mouse semantics identical.
        translated_events.clearRetainingCapacity();
        for (frame.events) |event| switch (event) {
            .focus_lost => session.cancelPointerGesture(),
            else => {},
        };
        session.frame_width = frame.width;
        session.frame_height = frame.height;
        var adapter = input_mod.Platform{ .win = app.winPtr().* };
        adapter.translate(frame.events, &translated_events);
        for (translated_events.items) |event| {
            if (hosted) {
                switch (modes_mod.handleEvent(event, drawableScale(app.winPtr()))) {
                    .consumed => continue,
                    else => {},
                }
            }
            switch (event) {
                .mouse_motion, .mouse_button_down, .mouse_button_up, .mouse_wheel => {
                    if (session.picker.open)
                        session.handlePickerEvent(event, app.winPtr())
                    else
                        session.handleMouse(event, app.winPtr(), frame.width, frame.height);
                },
                else => session.handleEvent(event, app.winPtr()),
            }
        }

        session.updateCallView(frame.dt_s);
        session.updateHoverWord(app.arena.allocator());
        session.tickMirror(frame.dt_s);
        const arena = app.arena.allocator();
        try drawFrame(&session, arena, &app.batcher, &app.font, frame.width, frame.height);
        if (hosted) modes_mod.draw(arena, &app.batcher, &app.font, session.options.font_px, frame.width, frame.height);

        const capture_this_frame = if (options.capture_path != null)
            stats.frames == (options.capture_frame orelse (if (options.max_frames) |max| max - 1 else 0))
        else
            false;
        if (capture_this_frame) try app.rendererPtr().armCapture();
        app.present(null) catch |err| switch (err) {
            error.DeviceLost => continue,
            else => return err,
        };
        if (capture_this_frame) {
            const path = options.capture_path.?;
            const pixels = try app.rendererPtr().captureFrame(allocator);
            defer allocator.free(pixels);
            const extent = app.rendererPtr().captureExtent();
            const png = try capture_mod.encodePng(allocator, pixels, extent[0], extent[1]);
            defer allocator.free(png);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
            captured_frame = @intCast(stats.frames);
        }
        stats.frames += 1;
        app.winPtr().idle_wait_ms = app.pace();
    }
    if (preferences_path) |path| {
        preferences.save(allocator, io, path, .{
            .font_scale = fontScale(session.options.font_px, base_font_px),
            .sidebar_width = session.layout.sidebar.manual orelse 0,
            .decomp_right_width = session.layout.decomp_right.manual orelse 0,
            .decomp_bottom_height = session.layout.decomp_bottom.manual orelse 0,
        }) catch |err| std.debug.print("nitro re: UI preferences not saved: {s}\n", .{@errorName(err)});
    }
    if (session.project) |*project| {
        stats.symbols = project.app_symbols.len;
        stats.libraries = project.libraries.len;
    }
    stats.project = session.mode == .project;
    stats.captured_frame = captured_frame;
    return stats;
}

fn drawFrame(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    width: f32,
    height: f32,
) !void {
    // Zoom is a scale change on exact outlines: no atlas, no re-upload.
    font.setPixelHeight(@floatFromInt(session.options.font_px));
    batcher.quad(.{ .x = 0, .y = 0, .w = width, .h = height }, background);
    if (session.mode == .menu) try drawMenu(session, arena, batcher, font, width, height) else try drawProject(session, arena, batcher, font, width, height);
    if (session.picker.open) try drawPicker(session, arena, batcher, font, width, height);
    try drawContextMenu(session, arena, batcher, font);
    try drawStatusBar(session, arena, batcher, font, width, height);
    try drawRenameOverlay(session, arena, batcher, font, width, height);
    try drawConfirmOverlay(session, arena, batcher, font, width, height);
}

fn drawMenu(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    width: f32,
    height: f32,
) !void {
    const line_h = lineHeight(session.options.font_px);
    const row_h = line_h + 8;
    const header = menuHeaderBaseline(session.options.font_px);
    const step = menuHeaderStep(session.options.font_px);
    _ = try drawText(arena, batcher, font, "NITRO", 48, header, accent_color);
    _ = try drawText(arena, batcher, font, "REVERSE ENGINEERING", 48, header + step, text_color);
    _ = try drawText(arena, batcher, font, "Choose a project, or start from any executable or shared library.", 48, header + 2 * step, muted_color);

    const top = menuRowsTop(session.options.font_px);
    // Action row first: "open / new project" must never scroll away.
    const action_rect = batcher_mod.Rect{ .x = 36, .y = top - 4, .w = width - 72, .h = row_h };
    if (session.menu_selected == 0 or session.hover.menu_row == 0)
        batcher.quad(action_rect, if (session.menu_selected == 0) selected_color else hover_color);
    _ = try drawText(arena, batcher, font, "+  Open / new project", 48, top + baselineOffset(session.options.font_px), accent_color);
    const hint_width = try textWidth(arena, font, "M-q");
    const hint_x = width - 48 - hint_width;
    if (hint_x > 48 + try textWidth(arena, font, "+  Open / new project") + 16)
        _ = try drawText(arena, batcher, font, "M-q", hint_x, top + baselineOffset(session.options.font_px), muted_color);

    var list_top = top + row_h + line_h * 0.7;
    _ = try drawText(arena, batcher, font, "EXISTING PROJECTS", 48, list_top, muted_color);
    list_top += line_h + 4;
    if (session.entries.len == 0) {
        _ = try drawText(arena, batcher, font, "No projects yet. Open a binary to create the first one.", 48, list_top + baselineOffset(session.options.font_px), muted_color);
        return;
    }
    const visible = @max(1, @as(usize, @intFromFloat(@floor(@max(0.0, height - list_top - statusHeight(session.options.font_px)) / row_h))));
    session.menu_visible = visible;
    const end = @min(session.entries.len, session.menu_scroll + visible);
    for (session.entries[session.menu_scroll..end], session.menu_scroll..) |entry, index| {
        const y = list_top + row_h * @as(f32, @floatFromInt(index - session.menu_scroll));
        const selected = session.menu_selected == index + 1;
        if (selected or session.hover.menu_row == index + 1)
            batcher.quad(.{ .x = 36, .y = y - 4, .w = width - 72, .h = row_h }, if (selected) selected_color else hover_color);
        const baseline = y + baselineOffset(session.options.font_px);
        const name_color = if (selected) accent_color else text_color;
        const name_width = try textWidth(arena, font, entry.name);
        const name_end = 48 + name_width;
        const detail_width = try textWidth(arena, font, entry.binary);
        const detail_x = width - 48 - detail_width;
        batcher.pushScissor(.{ .x = 48, .y = y, .w = @max(0, width - 96), .h = row_h });
        _ = try drawText(arena, batcher, font, entry.name, 48, baseline, name_color);
        if (detail_x > name_end + 16) {
            _ = try drawText(arena, batcher, font, entry.binary, detail_x, baseline, muted_color);
        } else if (name_end + 24 < width - 48) {
            // Right alignment no longer fits: show the path clipped after the name.
            batcher.pushScissor(.{ .x = name_end + 16, .y = y, .w = @max(0, width - 64 - name_end), .h = row_h });
            _ = try drawText(arena, batcher, font, entry.binary, name_end + 16, baseline, muted_color);
            batcher.popScissor();
        }
        batcher.popScissor();
    }
    if (session.menu_scroll > 0) _ = try drawText(arena, batcher, font, "↑ more", width - 96, top + row_h, muted_color);
    if (end < session.entries.len) _ = try drawText(arena, batcher, font, "↓ more", width - 96, height - statusHeight(session.options.font_px) - line_h, muted_color);
}

fn drawProject(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    width: f32,
    height: f32,
) !void {
    if (session.project == null) {
        _ = try drawText(arena, batcher, font, "No project open. Press M-q.", 32, lineHeight(session.options.font_px) * 2, muted_color);
        return;
    }
    const project = if (session.project) |*value| value else unreachable;
    const sidebar_w = session.layout.sidebarWidth(width, height, session.options.font_px);
    const status_h = statusHeight(session.options.font_px);
    const row_h = lineHeight(session.options.font_px);
    batcher.quad(.{ .x = 0, .y = 0, .w = sidebar_w, .h = height - status_h }, sidebar_color);
    batcher.quad(.{ .x = sidebar_w, .y = 0, .w = 1, .h = height - status_h }, border_color);
    batcher.pushScissor(.{ .x = 0, .y = 0, .w = sidebar_w, .h = @max(0, height - status_h) });
    const sidebar_header = sidebarHeaderBaseline(session.options.font_px);
    const tabs = [_]SidebarTab{ .symbols, .strings };
    for (tabs, 0..) |tab, index| {
        const label = if (tab == .symbols) "Symbols" else "Strings";
        const rect = sidebarTabRect(index, session.options.font_px);
        const active = session.sidebar_tab == tab;
        if (active)
            batcher.quad(.{ .x = rect.x + 6, .y = rect.y + rect.h - 2, .w = rect.w - 18, .h = 2 }, accent_color);
        _ = try drawText(arena, batcher, font, label, rect.x + 6, sidebar_header, if (active) text_color else muted_color);
    }
    var count_buf: [32]u8 = undefined;
    const total: usize = switch (session.sidebar_tab) {
        .symbols => project.app_symbols.len,
        .strings => project.strings.len,
    };
    const count = std.fmt.bufPrint(&count_buf, "{d}", .{total}) catch "0";
    _ = try drawText(arena, batcher, font, count, sidebar_w - 14 - try textWidth(arena, font, count), sidebar_header, accent_color);

    // The filter only accepts typing while its sidebar owns focus; clicking a
    // content pane moves keystrokes there.
    const sidebar_focused = session.focus == .sidebar;
    const search = sidebarSearchRect(session.options.font_px, sidebar_w);
    batcher.quad(search, panel_color);
    batcher.quad(.{ .x = search.x, .y = search.y, .w = search.w, .h = 1 }, border_color);
    batcher.quad(.{ .x = search.x, .y = search.y + search.h - 1, .w = search.w, .h = 1 }, border_color);
    const query_baseline = search.y + search.h * 0.5 + afterBaseline(session.options.font_px);
    _ = try drawText(arena, batcher, font, ">", search.x + 8, query_baseline, accent_color);
    const query_x = search.x + 8 + try textWidth(arena, font, "> ");
    batcher.pushScissor(.{ .x = query_x, .y = search.y + 1, .w = @max(0, search.x + search.w - 8 - query_x), .h = search.h - 2 });
    if (session.filter.items.len == 0) {
        _ = try drawText(arena, batcher, font, if (sidebar_focused) "type to filter" else "click to filter", query_x, query_baseline, muted_color);
    } else {
        const query_width = try drawText(arena, batcher, font, session.filter.items, query_x, query_baseline, text_color);
        if (sidebar_focused)
            batcher.quad(.{ .x = query_x + query_width + 1, .y = search.y + 5, .w = 1, .h = search.h - 10 }, accent_color);
    }
    batcher.popScissor();

    const top = sidebarRowsTop(session.options.font_px);
    const visible = session.visibleSidebarRows(height);
    session.sidebar_visible = visible;
    if (session.row_scroll > session.rows.items.len -| visible) session.row_scroll = session.rows.items.len -| visible;
    const end = @min(session.rows.items.len, session.row_scroll + visible);
    for (session.rows.items[session.row_scroll..end], session.row_scroll..) |row, index| {
        const y = top + row_h * @as(f32, @floatFromInt(index - session.row_scroll));
        const selected = row.selectable() and index == session.cursor_row;
        const hovered = session.hover.sidebar_row == index and !selected;
        const active = (row.kind == .app_symbol or row.kind == .library_symbol) and row.address == session.selection_address and row.library == session.selection_library;
        if (selected or hovered or active) {
            const color = if (selected) selected_color else if (active) .{ 0x1f, 0x2b, 0x3a, 255 } else hover_color;
            batcher.quad(.{ .x = 4, .y = y - 2, .w = sidebar_w - 8, .h = row_h }, color);
        }
        batcher.pushScissor(.{ .x = 8, .y = y, .w = @max(0, sidebar_w - 16), .h = row_h });
        const indent = rowIndentX(row.depth, session.options.font_px);
        if (row.kind == .libraries_header or row.kind == .library) {
            const triangle = if (row.expanded) "▾" else "▸";
            _ = try drawText(arena, batcher, font, triangle, indent, y + baselineOffset(session.options.font_px), muted_color);
        }
        const x = rowLabelX(row, session.options.font_px);
        const name_color = switch (row.kind) {
            .libraries_header, .library => if (row.kind == .library) library_color else accent_color,
            .app_symbol, .library_symbol, .string_entry => if (active) accent_color else text_color,
        };
        // Emit only the glyphs the row can show: long C++ names would
        // otherwise spend thousands of quads under the scissor.
        const visible_cells: usize = @intFromFloat(@max(0, (sidebar_w - x) / decompCellWidth(session.options.font_px)) + 2);
        const shown_name = row.name[0..byteColumnAt(row.name, visible_cells)];
        const name_width = try drawText(arena, batcher, font, shown_name, x, y + baselineOffset(session.options.font_px), name_color);
        if (row.kind == .libraries_header) {
            var libraries_count_buf: [24]u8 = undefined;
            const libraries_count = std.fmt.bufPrint(&libraries_count_buf, "({d})", .{project.libraries.len}) catch "";
            _ = try drawText(arena, batcher, font, libraries_count, x + name_width + 10, y + baselineOffset(session.options.font_px), muted_color);
        }
        batcher.popScissor();
    }

    batcher.popScissor();

    const split = session.layout.contentSplit(session.options.font_px, width, height);
    var label_x = split.asm_x;
    if (session.call_tabs.items.len != 0) label_x = try drawTabStrip(session, arena, batcher, font, split) + 18;
    if (session.activeCallTab() != null)
        try drawCallPane(session, arena, batcher, font, project, split, width, height)
    else
        try drawAssemblyPane(session, arena, batcher, font, project, split, label_x);
    try drawDecompilerPane(session, arena, batcher, font, project, split);
    drawFocusRing(session, batcher, width, height);
    drawDividerHighlight(session, batcher, width, height);
}

/// A 2px accent outline on the pane keys act on (the one under the pointer),
/// drawn in the gap around the pane so it never touches text.
fn drawFocusRing(session: *const Session, batcher: *batcher_mod.Batcher, width: f32, height: f32) void {
    const pane = session.paneRect(session.focus, width, height);
    const pad: f32 = 6;
    const x0 = @max(0, pane.x - pad);
    const y0 = @max(0, pane.y - pad);
    const x1 = @min(width, pane.x + pane.w + pad);
    const y1 = @min(height - statusHeight(session.options.font_px), pane.y + pane.h + pad);
    const r: batcher_mod.Rect = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    if (r.w < 4 or r.h < 4) return;
    const t: f32 = 2;
    batcher.quad(.{ .x = r.x, .y = r.y, .w = r.w, .h = t }, focus_ring_color);
    batcher.quad(.{ .x = r.x, .y = r.y + r.h - t, .w = r.w, .h = t }, focus_ring_color);
    batcher.quad(.{ .x = r.x, .y = r.y + t, .w = t, .h = r.h - 2 * t }, focus_ring_color);
    batcher.quad(.{ .x = r.x + r.w - t, .y = r.y + t, .w = t, .h = r.h - 2 * t }, focus_ring_color);
}

/// A 3px accent stripe marks the divider under the pointer or being dragged;
/// the resting 1px pane border stays quiet.
fn drawDividerHighlight(session: *const Session, batcher: *batcher_mod.Batcher, width: f32, height: f32) void {
    const divider = session.dragging_divider orelse session.hovered_divider orelse return;
    const line = session.layout.dividerRect(divider, session.options.font_px, width, height);
    if (line.w <= 1)
        batcher.quad(.{ .x = line.x - 1, .y = line.y, .w = 3, .h = line.h }, accent_color)
    else
        batcher.quad(.{ .x = line.x, .y = line.y - 1, .w = line.w, .h = 3 }, accent_color);
}

/// Main-area tabs in the assembly header band; returns the strip's right edge.
fn drawTabStrip(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    split: ContentSplit,
) !f32 {
    const font_px = session.options.font_px;
    const rule_y = headerRuleY(font_px);
    const baseline = contentHeaderBaseline(font_px);
    batcher.pushScissor(.{ .x = split.asm_x, .y = 0, .w = split.asm_w, .h = rule_y + 1 });
    defer batcher.popScissor();
    var x = split.asm_x;
    for (0..session.call_tabs.items.len + 1) |index| {
        const extent = session.tabExtent(index);
        const active = index == session.active_tab;
        if (active) {
            batcher.quad(.{ .x = x, .y = 3, .w = extent.w, .h = rule_y - 3 }, panel_color);
            batcher.quad(.{ .x = x, .y = rule_y - 2, .w = extent.w, .h = 2 }, accent_color);
        }
        var buf: [256]u8 = undefined;
        var short: [256]u8 = undefined;
        const label = session.tabLabel(&buf, &short, index);
        _ = try drawText(arena, batcher, font, label, x + 12, baseline, if (active) text_color else muted_color);
        if (extent.close > 0)
            _ = try drawText(arena, batcher, font, "×", x + extent.w - extent.close + decompCellWidth(font_px) * 0.5, baseline, muted_color);
        x += extent.w + 4;
    }
    return x;
}

fn drawCallPane(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    project: *model.Project,
    split: ContentSplit,
    width: f32,
    height: f32,
) !void {
    const rect = session.canvasRect(width, height);
    batcher.quad(.{ .x = split.asm_x, .y = headerRuleY(session.options.font_px), .w = split.asm_w, .h = 1 }, border_color);
    const tab = session.activeCallTab() orelse return;
    if (tab.view) |*view| if (session.tabGraph(tab)) |graph| {
        var painter = callview.Painter.init(arena, batcher, font, session.options.font_px);
        view.draw(&painter, rect, graph, project, session.focus == .calls);
        return;
    };
    batcher.quad(rect, .{ 0x0d, 0x10, 0x16, 255 });
    var buf: [320]u8 = undefined;
    const failure: ?[]const u8 = if (tab.trace_key) |key|
        (if (session.traceEntry(key)) |entry| entry.err else null)
    else
        session.call_graph_error;
    const message = if (tab.missing)
        std.fmt.bufPrint(&buf, "{s} is imported from a library that is not indexed; nothing to chart.", .{tab.raw_name}) catch ""
    else if (failure) |text|
        text
    else blk: {
        const dots = [_][]const u8{ "", ".", "..", "..." };
        const phase: usize = @intFromFloat(@mod(session.ui_time * 3, 4));
        const what = if (tab.trace_key != null) "Tracing the value through the binary" else "Building the call graph";
        break :blk std.fmt.bufPrint(&buf, "{s}{s}", .{ what, dots[phase] }) catch "";
    };
    const message_width = try textWidth(arena, font, message);
    batcher.pushScissor(rect);
    defer batcher.popScissor();
    _ = try drawText(arena, batcher, font, message, rect.x + @max(16, (rect.w - message_width) * 0.5), rect.y + rect.h * 0.45, if (failure != null) error_color else muted_color);
}

const ConfirmLayout = struct { panel: batcher_mod.Rect, yes: batcher_mod.Rect, no: batcher_mod.Rect };

fn confirmLayout(width: f32, height: f32, font_px: u32) ConfirmLayout {
    const line_h = lineHeight(font_px);
    const pad: f32 = 20;
    const panel_w = @min(width - 32, @max(400, width * 0.3));
    const button_h = line_h + 12;
    const button_w = @as(f32, @floatFromInt(font_px)) * 6;
    const panel_h = pad * 2 + line_h * 2.3 + 16 + button_h + line_h * 1.3;
    const x = (width - panel_w) * 0.5;
    const y = (height - panel_h) * 0.5;
    const buttons_y = y + pad + line_h * 2.3 + 16;
    return .{
        .panel = .{ .x = x, .y = y, .w = panel_w, .h = panel_h },
        .yes = .{ .x = x + panel_w * 0.5 - button_w - 8, .y = buttons_y, .w = button_w, .h = button_h },
        .no = .{ .x = x + panel_w * 0.5 + 8, .y = buttons_y, .w = button_w, .h = button_h },
    };
}

fn rectContains(rect: batcher_mod.Rect, px: f32, py: f32) bool {
    return px >= rect.x and px <= rect.x + rect.w and py >= rect.y and py <= rect.y + rect.h;
}

fn drawConfirmOverlay(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    width: f32,
    height: f32,
) !void {
    const confirm = session.confirm orelse return;
    const layout = confirmLayout(width, height, session.options.font_px);
    const font_px = session.options.font_px;
    const line_h = lineHeight(font_px);
    var painter = callview.Painter.init(arena, batcher, font, font_px);
    batcher.quad(.{ .x = 0, .y = 0, .w = width, .h = height }, .{ 0x05, 0x07, 0x0a, 0x8c });
    const panel = layout.panel;
    painter.rounded(.{ .x = panel.x - 1, .y = panel.y - 1, .w = panel.w + 2, .h = panel.h + 2 }, 11, border_color);
    painter.rounded(panel, 10, panel_color);
    const pad: f32 = 20;
    _ = try drawText(arena, batcher, font, if (confirm.trace != null) "Trace" else "Call chain for", panel.x + pad, panel.y + pad + baselineOffset(font_px), muted_color);
    var name_buf: [256]u8 = undefined;
    const cells: usize = @intFromFloat(@max(8, (panel.w - pad * 2) / decompCellWidth(font_px) - 1));
    const name = callview.truncate(&name_buf, confirm.display, cells);
    var title_buf: [272]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "{s}?", .{name}) catch name;
    _ = try drawText(arena, batcher, font, title, panel.x + pad, panel.y + pad + line_h * 1.15 + baselineOffset(font_px), accent_color);
    for ([_]bool{ true, false }) |is_yes| {
        const rect = if (is_yes) layout.yes else layout.no;
        const chosen = confirm.yes == is_yes;
        if (chosen) {
            painter.rounded(rect, 7, accent_color);
        } else {
            painter.rounded(rect, 7, border_color);
            painter.rounded(.{ .x = rect.x + 1.5, .y = rect.y + 1.5, .w = rect.w - 3, .h = rect.h - 3 }, 5.5, panel_color);
        }
        const label = if (is_yes) "Yes" else "No";
        const label_width = try textWidth(arena, font, label);
        _ = try drawText(arena, batcher, font, label, rect.x + (rect.w - label_width) * 0.5, rect.y + rect.h * 0.5 + afterBaseline(font_px), if (chosen) background else text_color);
    }
    const hint = "Enter confirm · ←/→ choose · Esc cancel";
    const hint_width = try textWidth(arena, font, hint);
    _ = try drawText(arena, batcher, font, hint, panel.x + (panel.w - hint_width) * 0.5, layout.yes.y + layout.yes.h + line_h * 0.9 + baselineOffset(font_px) * 0.5, muted_color);
}

fn drawAssemblyPane(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    project: *model.Project,
    split: ContentSplit,
    label_x: f32,
) !void {
    batcher.pushScissor(.{ .x = split.asm_x, .y = 0, .w = split.asm_w, .h = split.asm_bottom });
    defer batcher.popScissor();
    const content_x = split.asm_x;
    const header_y = contentHeaderBaseline(session.options.font_px);
    if (project.assembly_label.len != 0) {
        var header_x = label_x + try drawText(arena, batcher, font, project.assembly_label, label_x, header_y, accent_color) + 24;
        var address_buf: [24]u8 = undefined;
        const address = model.formatAddress(&address_buf, project.assembly_address);
        header_x += try drawText(arena, batcher, font, address, header_x, header_y, address_color) + 24;
        if (session.selection_library) |library_index| {
            if (library_index < project.libraries.len)
                _ = try drawText(arena, batcher, font, project.libraries[library_index].name, header_x, header_y, library_color);
        }
    } else {
        _ = try drawText(arena, batcher, font, if (session.analyzing) "Analyzing…" else "Select a symbol", label_x, header_y, muted_color);
    }
    const asm_top = asmRowsTop(session.options.font_px);
    batcher.quad(.{ .x = content_x, .y = headerRuleY(session.options.font_px), .w = split.asm_w, .h = 1 }, border_color);

    const asm_bottom = split.asm_bottom;
    const line_h = asmLineHeight(session.options.font_px);
    const visible_asm = @max(1, @as(usize, @intFromFloat(@floor(@max(0.0, asm_bottom - asm_top) / line_h))));
    if (session.asm_scroll > project.assembly.len -| visible_asm) session.asm_scroll = project.assembly.len -| visible_asm;
    const asm_end = @min(project.assembly.len, session.asm_scroll + visible_asm);
    // Addresses wider than the minimum column still leave room for the opcode.
    if (project.assembly.len == 0) {
        const hint = if (session.analyzing) "Reading symbols from the binary…" else "Click a function in the symbol list.";
        _ = try drawText(arena, batcher, font, hint, content_x, asm_top + 12, muted_color);
        return;
    }
    batcher.pushScissor(.{ .x = content_x, .y = asm_top, .w = split.asm_w, .h = @max(0, asm_bottom - asm_top) });
    const hover = session.settledHoverWord();
    const marking = hover.len != 0 or project.highlights.count() != 0;
    for (project.assembly[session.asm_scroll..asm_end], session.asm_scroll..) |line, index| {
        const y = asm_top + line_h * @as(f32, @floatFromInt(index - session.asm_scroll));
        const in_function = session.asm_end != 0 and line.address >= project.assembly_address and line.address < session.asm_end;
        // Softly tint the instructions behind the selected C line. It stays
        // quieter than selection so the user can still read operands.
        const linked = std.mem.indexOfScalar(u64, session.linked_asm_addresses.items, line.address) != null;
        if (linked)
            batcher.quad(.{ .x = content_x, .y = y, .w = split.asm_w, .h = line_h }, linked_asm_color);
        // Thicker than the header rule: these are the selected function's
        // edges, with neighbour instructions readable on either side.
        if (session.asm_first == index)
            batcher.quad(.{ .x = content_x, .y = y, .w = split.asm_w, .h = 3 }, bound_color);
        if (session.asm_last == index)
            batcher.quad(.{ .x = content_x, .y = y + line_h - 3, .w = split.asm_w, .h = 3 }, bound_color);
        const clicked = session.clickedWordOn(.assembly, index);
        if (marking or clicked != null) {
            var rendered: std.ArrayList(u8) = .empty;
            try appendAsmDisplay(arena, &rendered, line);
            drawWordMarks(batcher, project, session.selection_library, if (in_function) project.assembly_address else null, hover, clicked, rendered.items, content_x, y, decompCellWidth(session.options.font_px), line_h);
        }
        if (session.selectionSpan(.assembly, index)) |span| {
            const cell = decompCellWidth(session.options.font_px);
            var rendered: std.ArrayList(u8) = .empty;
            defer rendered.deinit(arena);
            try appendAsmDisplay(arena, &rendered, line);
            const x0 = content_x + @as(f32, @floatFromInt(textCellAt(rendered.items, span.start))) * cell;
            const x1 = if (span.end == std.math.maxInt(usize))
                content_x + split.asm_w
            else
                content_x + @as(f32, @floatFromInt(textCellAt(rendered.items, span.end))) * cell;
            const left = @min(x0, x1);
            const right = @min(@max(x0, x1), content_x + split.asm_w);
            if (right > left) batcher.quad(.{ .x = left, .y = y, .w = right - left, .h = line_h }, text_selection_color);
        }
        var address_buf: [24]u8 = undefined;
        const address = model.formatAddress(&address_buf, line.address);
        const addr_column = @as(f32, @floatFromInt(@max(asm_text_column, address.len))) * decompCellWidth(session.options.font_px);
        _ = try drawText(arena, batcher, font, address, content_x, y + baselineOffset(session.options.font_px), address_color);
        _ = try drawGridText(arena, batcher, font, line.text, content_x + addr_column, y + baselineOffset(session.options.font_px), content_x, if (in_function) (if (linked) linked_text_color else text_color) else context_color);
    }
    batcher.popScissor();
}

fn drawDecompilerPane(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    project: *model.Project,
    split: ContentSplit,
) !void {
    // A separate surface, not another document: one quiet panel background
    // and a single divider keep the two views readable at any split.
    const divider_offset: f32 = if (split.placement == .right) 10 else 0;
    batcher.quad(.{ .x = split.decomp_x - divider_offset, .y = split.decomp_y, .w = 1, .h = split.decomp_h }, border_color);
    batcher.quad(.{ .x = split.decomp_x, .y = split.decomp_y, .w = split.decomp_w, .h = split.decomp_h }, panel_color);
    if (split.placement == .bottom)
        batcher.quad(.{ .x = split.decomp_x, .y = split.decomp_y, .w = split.decomp_w, .h = 1 }, border_color);
    batcher.pushScissor(.{ .x = split.decomp_x, .y = split.decomp_y, .w = split.decomp_w, .h = split.decomp_h });
    defer batcher.popScissor();

    const header_y = split.decomp_y + contentHeaderBaseline(session.options.font_px);
    const label = if (project.assembly_label.len != 0) project.assembly_label else "Decompiler";
    batcher.pushScissor(.{ .x = split.decomp_x + 10, .y = split.decomp_y, .w = @max(0, split.decomp_w - 20), .h = @min(lineHeight(session.options.font_px) * 2, split.decomp_h) });
    var header_x = split.decomp_x + 10 + try drawText(arena, batcher, font, "C  ", split.decomp_x + 10, header_y, muted_color);
    header_x += try drawText(arena, batcher, font, label, header_x, header_y, accent_color) + 16;
    if (project.decompilation_address != 0) {
        var address_buf: [24]u8 = undefined;
        const address = model.formatAddress(&address_buf, project.decompilation_address);
        header_x += try drawText(arena, batcher, font, address, header_x, header_y, address_color) + 16;
    }
    if (session.decompiling)
        _ = try drawText(arena, batcher, font, "decompiling…", header_x, header_y, muted_color)
    else if (session.decomp_error) |message|
        _ = try drawText(arena, batcher, font, message, header_x, header_y, error_color);
    batcher.popScissor();
    batcher.quad(.{ .x = split.decomp_x + 10, .y = split.decomp_y + headerRuleY(session.options.font_px), .w = @max(0, split.decomp_w - 20), .h = 1 }, border_color);

    const rows_top = split.decomp_y + asmRowsTop(session.options.font_px);
    const line_h = asmLineHeight(session.options.font_px);
    const visible = decompVisibleRows(session.options.font_px, split);
    const decompilation = if (project.decompilation) |*value| value else {
        const hint = if (session.decompiling)
            "Ghidra is reading the function…"
        else if (session.decomp_error != null)
            "Decompiler unavailable for this function."
        else
            "Click a function in the symbol list.";
        batcher.pushScissor(.{ .x = split.decomp_x + 10, .y = rows_top, .w = @max(0, split.decomp_w - 20), .h = line_h });
        _ = try drawText(arena, batcher, font, hint, split.decomp_x + 12, rows_top + 12, muted_color);
        batcher.popScissor();
        return;
    };
    if (session.decomp_scroll > decompilation.lineCount() -| visible)
        session.decomp_scroll = decompilation.lineCount() -| visible;
    const end = @min(decompilation.lineCount(), session.decomp_scroll + visible);
    batcher.pushScissor(.{ .x = split.decomp_x + 2, .y = rows_top, .w = @max(0, split.decomp_w - 4), .h = @max(0, split.decomp_y + split.decomp_h - rows_top) });
    const hover = session.settledHoverWord();
    const marking = hover.len != 0 or project.highlights.count() != 0;
    for (session.decomp_scroll..end) |line_index| {
        const y = rows_top + line_h * @as(f32, @floatFromInt(line_index - session.decomp_scroll));
        const cursor = session.decomp_cursor_line == line_index;
        if (cursor)
            batcher.quad(.{ .x = split.decomp_x + 2, .y = y, .w = @max(0, split.decomp_w - 4), .h = line_h }, selected_color);
        const clicked = session.clickedWordOn(.decompilation, line_index);
        if (marking or clicked != null) {
            var rendered: std.ArrayList(u8) = .empty;
            var spans: std.ArrayList(LineSpan) = .empty;
            try session.renderDecompLine(arena, line_index, &rendered, &spans);
            drawWordMarks(batcher, project, session.selection_library, project.decompilation_address, hover, clicked, rendered.items, split.decomp_x + 12, y, decompCellWidth(session.options.font_px), line_h);
        }
        if (session.selectionSpan(.decompilation, line_index)) |span| {
            const text_x = split.decomp_x + 12;
            const cell = decompCellWidth(session.options.font_px);
            var rendered: std.ArrayList(u8) = .empty;
            defer rendered.deinit(arena);
            var spans: std.ArrayList(LineSpan) = .empty;
            defer spans.deinit(arena);
            try session.renderDecompLine(arena, line_index, &rendered, &spans);
            const x0 = text_x + @as(f32, @floatFromInt(textCellAt(rendered.items, span.start))) * cell;
            const x1 = if (span.end == std.math.maxInt(usize))
                split.decomp_x + split.decomp_w
            else
                text_x + @as(f32, @floatFromInt(textCellAt(rendered.items, span.end))) * cell;
            const left = @min(x0, x1);
            const right = @min(@max(x0, x1), split.decomp_x + split.decomp_w);
            if (right > left) batcher.quad(.{ .x = left, .y = y, .w = right - left, .h = line_h }, text_selection_color);
        }
        try drawDecompLine(arena, batcher, font, project, session.selection_library, decompilation, line_index, split.decomp_x + 12, y + baselineOffset(session.options.font_px), split.decomp_w - 24);
    }
    batcher.popScissor();
}

fn isWordByte(byte: u8) bool {
    return byte == '_' or std.ascii.isAlphanumeric(byte);
}

const ClickedWord = struct { word: []const u8, start: usize };

/// Backgrounds behind one rendered line: `h` marks when the line belongs to
/// `function`, the settled hover word anywhere, and the clicked occurrence
/// (`clicked`: the word and its byte start on this line).
fn drawWordMarks(
    batcher: *batcher_mod.Batcher,
    project: *const model.Project,
    library: ?usize,
    function: ?u64,
    hover: []const u8,
    clicked: ?ClickedWord,
    text: []const u8,
    x: f32,
    y: f32,
    cell: f32,
    line_h: f32,
) void {
    var end: usize = 0;
    while (end < text.len) {
        if (!isWordByte(text[end])) {
            end += 1;
            continue;
        }
        const start = end;
        while (end < text.len and isWordByte(text[end])) end += 1;
        const word = text[start..end];
        const slot = if (function) |address| project.highlightColor(address, word, library) else null;
        const hovered = hover.len != 0 and std.mem.eql(u8, word, hover);
        // The word check drops a click left over from another function's text.
        const picked = if (clicked) |click| click.start == start and std.mem.eql(u8, word, click.word) else false;
        if (slot == null and !hovered and !picked) continue;
        const first = textCellAt(text, start);
        const rect: batcher_mod.Rect = .{
            .x = x + @as(f32, @floatFromInt(first)) * cell,
            .y = y,
            .w = @as(f32, @floatFromInt(textCellAt(text, end) - first)) * cell,
            .h = line_h,
        };
        if (slot) |index| batcher.quad(rect, mark_colors[index]);
        if (hovered) batcher.quad(rect, hover_word_color);
        if (picked) {
            batcher.quad(rect, clicked_word_color);
            batcher.quad(.{ .x = rect.x, .y = rect.y + rect.h - 2, .w = rect.w, .h = 2 }, clicked_word_line_color);
        }
    }
}

fn drawDecompLine(
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    project: *const model.Project,
    library: ?usize,
    decompilation: *const model.Decompilation,
    line_index: usize,
    x: f32,
    baseline: f32,
    max_width: f32,
) !void {
    const range = decompilation.lineRange(line_index) orelse return;
    var cursor = range.start;
    var draw_x = x;
    for (decompilation.annotations) |annotation| {
        if (annotation.name.len == 0) continue;
        const start = @max(annotation.start, range.start);
        const end = @min(annotation.end, range.end);
        if (start >= end) continue;
        if (start < cursor) continue;
        if (start > cursor) {
            draw_x += try drawCodeText(arena, batcher, font, project, decompilation.code[cursor..start], draw_x, baseline, x);
            if (draw_x - x > max_width) return;
        }
        const name = project.decompTokenName(project.decompilation_address, annotation, library);
        const color: [4]u8 = switch (annotation.kind) {
            .function => accent_color,
            .global => library_color,
            .constant => address_color,
            .local, .parameter, .other => text_color,
        };
        draw_x += try drawGridText(arena, batcher, font, name, draw_x, baseline, x, color);
        cursor = end;
        if (draw_x - x > max_width) return;
    }
    if (cursor < range.end)
        _ = try drawCodeText(arena, batcher, font, project, decompilation.code[cursor..range.end], draw_x, baseline, x);
}

const CodeKind = enum { plain, keyword, type, number, string, comment };

fn codeColor(kind: CodeKind) [4]u8 {
    return switch (kind) {
        .plain => text_color,
        .keyword => keyword_color,
        .type => type_color,
        .number => number_color,
        .string => string_color,
        .comment => muted_color,
    };
}

const c_keywords = [_][]const u8{
    "if",       "else",     "while",  "for",      "do",     "switch",   "case",   "default",
    "break",    "continue", "return", "goto",     "sizeof", "typedef",  "struct", "union",
    "enum",     "static",   "const",  "volatile", "extern", "register", "inline", "signed",
    "unsigned", "true",     "false",  "nullptr",
};

const c_types = [_][]const u8{
    "void",       "char",       "short",       "int",        "long",       "float",
    "double",     "bool",       "_Bool",       "size_t",     "ssize_t",    "int8_t",
    "int16_t",    "int32_t",    "int64_t",     "uint8_t",    "uint16_t",   "uint32_t",
    "uint64_t",   "intptr_t",   "uintptr_t",   "wchar_t",    "char16_t",   "char32_t",
    "code",       "byte",       "word",        "dword",      "qword",      "undefined",
    "undefined1", "undefined2", "undefined3",  "undefined4", "undefined5", "undefined6",
    "undefined7", "undefined8", "undefined16", "uint",       "ulong",      "uchar",
    "ushort",     "longlong",   "ulonglong",   "int3",
};

fn isWordIn(list: []const []const u8, word: []const u8) bool {
    for (list) |candidate| if (std.mem.eql(u8, candidate, word)) return true;
    return false;
}

fn isTypeModifier(word: []const u8) bool {
    const modifiers = [_][]const u8{ "const", "volatile", "struct", "union", "enum", "signed", "unsigned" };
    return isWordIn(&modifiers, word);
}

/// Accepts declared type spellings (`const char *`, `unsigned long`,
/// `struct foo *`, `uint8_t[16]`, a lone typedef name) and rejects statements
/// or declarators. Shortcut: function-pointer types are rejected; the tokens
/// this surface edits are r2ghidra type names, not whole declarators.
fn isValidTypeName(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 256) return false;
    var i: usize = 0;
    var has_name = false;
    var allow_plain = true;
    var base: ?[]const u8 = null;
    var short_count: u8 = 0;
    var long_count: u8 = 0;
    var signedness: bool = false;
    var needs_tag = false;
    var declarator = false;
    while (i < trimmed.len) {
        const ch = trimmed[i];
        if (ch == ' ' or ch == '\t') {
            i += 1;
            continue;
        }
        if (ch == '*') {
            if (!has_name or needs_tag) return false;
            declarator = true;
            i += 1;
            continue;
        }
        if (ch == '[') {
            if (!has_name or needs_tag) return false;
            declarator = true;
            i += 1;
            while (i < trimmed.len and std.ascii.isDigit(trimmed[i])) i += 1;
            if (i >= trimmed.len or trimmed[i] != ']') return false;
            i += 1;
            continue;
        }
        if (ch == '_' or std.ascii.isAlphabetic(ch)) {
            const start = i;
            i += 1;
            while (i < trimmed.len and (trimmed[i] == '_' or std.ascii.isAlphanumeric(trimmed[i]))) i += 1;
            const word = trimmed[start..i];
            if (isWordIn(&c_types, word)) {
                if (declarator or needs_tag) return false;
                if (std.mem.eql(u8, word, "short")) {
                    short_count += 1;
                    if (short_count > 1) return false;
                } else if (std.mem.eql(u8, word, "long")) {
                    long_count += 1;
                    if (long_count > 2) return false;
                } else {
                    if (base != null) return false;
                    base = word;
                }
                has_name = true;
                allow_plain = false;
                continue;
            }
            if (isWordIn(&c_keywords, word)) {
                if (!isTypeModifier(word)) return false;
                if (std.mem.eql(u8, word, "signed") or std.mem.eql(u8, word, "unsigned")) {
                    if (signedness or declarator or needs_tag) return false;
                    signedness = true;
                    has_name = true;
                    allow_plain = false;
                } else if (std.mem.eql(u8, word, "struct") or
                    std.mem.eql(u8, word, "union") or
                    std.mem.eql(u8, word, "enum"))
                {
                    if (has_name or declarator or needs_tag) return false;
                    needs_tag = true;
                    allow_plain = true;
                }
                continue;
            }
            if (!allow_plain or declarator) return false;
            needs_tag = false;
            base = word;
            has_name = true;
            allow_plain = false;
            continue;
        }
        return false;
    }
    if (!has_name or needs_tag or (short_count != 0 and long_count != 0)) return false;
    if (base) |word| {
        if (std.mem.eql(u8, word, "int")) return true;
        if (std.mem.eql(u8, word, "char")) return short_count == 0 and long_count == 0;
        if (std.mem.eql(u8, word, "double")) return !signedness and short_count == 0 and long_count <= 1;
        return !signedness and short_count == 0 and long_count == 0;
    }
    return true;
}

const CodeToken = struct { kind: CodeKind, end: usize };

fn codeTokenAt(text: []const u8, start: usize) CodeToken {
    const ch = text[start];
    if (ch >= 0x80) {
        var end = start + 1;
        while (end < text.len and (text[end] & 0xC0) == 0x80) end += 1;
        return .{ .kind = .plain, .end = end };
    }
    if (ch == '/' and start + 1 < text.len) {
        if (text[start + 1] == '/') return .{ .kind = .comment, .end = text.len };
        if (text[start + 1] == '*') {
            if (std.mem.indexOf(u8, text[start + 2 ..], "*/")) |close|
                return .{ .kind = .comment, .end = start + 2 + close + 2 };
            return .{ .kind = .comment, .end = text.len };
        }
    }
    if (ch == '"' or ch == '\'') {
        var end = start + 1;
        while (end < text.len) : (end += 1) {
            if (text[end] == '\\') {
                end += 1;
                continue;
            }
            if (text[end] == ch) return .{ .kind = .string, .end = end + 1 };
        }
        return .{ .kind = .string, .end = text.len };
    }
    if (std.ascii.isDigit(ch)) {
        var end = start + 1;
        while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '.' or text[end] == '\'')) end += 1;
        return .{ .kind = .number, .end = end };
    }
    if (ch == '_' or std.ascii.isAlphabetic(ch)) {
        var end = start + 1;
        while (end < text.len and (text[end] == '_' or std.ascii.isAlphanumeric(text[end]))) end += 1;
        const word = text[start..end];
        if (isWordIn(&c_keywords, word)) return .{ .kind = .keyword, .end = end };
        if (isWordIn(&c_types, word)) return .{ .kind = .type, .end = end };
        return .{ .kind = .plain, .end = end };
    }
    return .{ .kind = .plain, .end = start + 1 };
}

/// Colors one plain decompiler segment; semantic annotation spans are drawn
/// by `drawDecompLine` itself, so this never has to know about identifiers
/// that carry their own color.
fn drawCodeText(
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    project: *const model.Project,
    text: []const u8,
    x: f32,
    baseline: f32,
    origin_x: f32,
) !f32 {
    var draw_x = x;
    var i: usize = 0;
    var run_start: usize = 0;
    var run_kind: CodeKind = .plain;
    while (i < text.len) {
        const token = codeTokenAt(text, i);
        if (token.kind != run_kind) {
            if (i > run_start)
                draw_x += try drawGridText(arena, batcher, font, text[run_start..i], draw_x, baseline, origin_x, codeColor(run_kind));
            run_start = i;
            run_kind = token.kind;
        }
        if ((token.kind == .plain or token.kind == .type or token.kind == .keyword) and project.typeName(text[i..token.end]) != null) {
            if (i > run_start)
                draw_x += try drawGridText(arena, batcher, font, text[run_start..i], draw_x, baseline, origin_x, codeColor(run_kind));
            draw_x += try drawGridText(arena, batcher, font, project.typeName(text[i..token.end]).?, draw_x, baseline, origin_x, codeColor(token.kind));
            run_start = token.end;
        }
        i = token.end;
    }
    if (run_start < text.len)
        draw_x += try drawGridText(arena, batcher, font, text[run_start..], draw_x, baseline, origin_x, codeColor(run_kind));
    return draw_x - x;
}

/// Syntax-colored runs must share tab stops with the entire selectable line.
fn drawGridText(
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    text: []const u8,
    x: f32,
    baseline: f32,
    origin_x: f32,
    color: [4]u8,
) !f32 {
    var draw_x = x;
    var start: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte != '\t') continue;
        draw_x += try drawText(arena, batcher, font, text[start..index], draw_x, baseline, color);
        const cell = (try font.glyph(' ')).advance;
        const column: usize = @intFromFloat(@round(@max(0, draw_x - origin_x) / cell));
        const tabs: usize = @max(1, font.tab_columns);
        draw_x += @as(f32, @floatFromInt(tabs - column % tabs)) * cell;
        start = index + 1;
    }
    draw_x += try drawText(arena, batcher, font, text[start..], draw_x, baseline, color);
    return draw_x - x;
}


fn drawContextMenu(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
) !void {
    const menu = if (session.context_menu) |value| value else return;
    batcher.quad(.{ .x = menu.x - 2, .y = menu.y - 2, .w = menu.w + 4, .h = menu.h + 4 }, border_color);
    batcher.quad(.{ .x = menu.x, .y = menu.y, .w = menu.w, .h = menu.h }, panel_color);
    const line_h = lineHeight(session.options.font_px);
    for (menu.labels[0..menu.count], 0..) |label, index| {
        const row_y = menu.y + 4 + line_h * @as(f32, @floatFromInt(index));
        const hovered = session.context_hover == index;
        if (hovered)
            batcher.quad(.{ .x = menu.x + 2, .y = row_y, .w = menu.w - 4, .h = line_h }, selected_color);
        const baseline = row_y + baselineOffset(session.options.font_px);
        _ = try drawText(
            arena,
            batcher,
            font,
            label,
            menu.x + 10,
            baseline,
            if (hovered) accent_color else text_color,
        );
        if (menu.addresses[index]) |address| {
            var address_buf: [24]u8 = undefined;
            const text = model.formatAddress(&address_buf, address);
            const width = try textWidth(arena, font, text);
            _ = try drawText(arena, batcher, font, text, menu.x + menu.w - 10 - width, baseline, address_color);
        }
    }
}

/// Small modal editor over the surface. The old value renders fully selected
/// until the first keystroke; Enter applies, Escape restores nothing.
fn drawRenameOverlay(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    width: f32,
    height: f32,
) !void {
    const rename = if (session.renaming) |*value| value else return;
    const line_h = lineHeight(session.options.font_px);
    const pad: f32 = 14;
    const panel_w = @min(width - 32, @max(360, width * 0.34));
    const input_h = line_h + 8;
    const panel_h = pad * 2 + line_h + 6 + input_h + 8 + line_h;
    const x = (width - panel_w) * 0.5;
    const y = (height - panel_h) * 0.5;
    batcher.quad(.{ .x = x - 2, .y = y - 2, .w = panel_w + 4, .h = panel_h + 4 }, border_color);
    batcher.quad(.{ .x = x, .y = y, .w = panel_w, .h = panel_h }, panel_color);
    _ = try drawText(
        arena,
        batcher,
        font,
        rename.title(),
        x + pad,
        y + pad + baselineOffset(session.options.font_px),
        accent_color,
    );
    const input_y = y + pad + line_h + 6;
    batcher.quad(.{ .x = x + pad - 1, .y = input_y - 1, .w = panel_w - pad * 2 + 2, .h = input_h + 2 }, border_color);
    batcher.quad(.{ .x = x + pad, .y = input_y, .w = panel_w - pad * 2, .h = input_h }, sidebar_color);
    const text_x = x + pad + 8;
    const baseline = input_y + 4 + baselineOffset(session.options.font_px);
    const typed = rename.edited or rename.text.items.len != 0;
    const original = if (rename.kind == .variable and session.project != null)
        session.project.?.variableName(rename.function_address, rename.original, rename.library) orelse rename.original
    else
        rename.original;
    const shown = if (typed) rename.text.items else original;
    const shown_width = try textWidth(arena, font, shown);
    batcher.pushScissor(.{ .x = x + pad, .y = input_y, .w = panel_w - pad * 2, .h = input_h });
    if (!typed)
        batcher.quad(.{ .x = text_x - 2, .y = input_y + 3, .w = shown_width + 4, .h = line_h - 2 }, selected_color);
    _ = try drawText(arena, batcher, font, shown, text_x, baseline, text_color);
    batcher.quad(.{ .x = text_x + shown_width + 1, .y = input_y + 3, .w = 2, .h = line_h - 2 }, accent_color);
    batcher.popScissor();
    _ = try drawText(
        arena,
        batcher,
        font,
        "Enter apply · Esc cancel",
        x + pad,
        input_y + input_h + 8 + baselineOffset(session.options.font_px),
        muted_color,
    );
}

fn drawPicker(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    width: f32,
    height: f32,
) !void {
    const rect = pickerRect(session.options.font_px, session.picker.window().count, width, height);
    const line_h = lineHeight(session.options.font_px);
    const pad = pickerPad();
    batcher.quad(.{ .x = rect.x - 2, .y = rect.y - 2, .w = rect.w + 4, .h = rect.h + 4 }, border_color);
    batcher.quad(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h }, panel_color);
    batcher.pushScissor(rect);
    defer batcher.popScissor();
    const query_y = rect.y + pad + baselineOffset(session.options.font_px);
    _ = try drawText(arena, batcher, font, ">", rect.x + pad, query_y, accent_color);
    const query_x = rect.x + pad + try textWidth(arena, font, "> ");
    batcher.pushScissor(.{ .x = query_x, .y = rect.y, .w = rect.w - (query_x - rect.x) - pad, .h = line_h + 2 });
    _ = try drawText(arena, batcher, font, session.picker.query.items, query_x, query_y, text_color);
    batcher.popScissor();

    var count_buf: [64]u8 = undefined;
    const count = std.fmt.bufPrint(&count_buf, "{d}/{d}", .{ session.picker.ranked.items.len, session.picker.entries.items.len }) catch "";
    _ = try drawText(arena, batcher, font, count, rect.x + rect.w - pad - try textWidth(arena, font, count), query_y, muted_color);

    const view = session.picker.window();
    const list_top = rect.y + pad + line_h;
    const visible = @min(view.count, pickerRows(rect, session.options.font_px));
    for (0..visible) |row| {
        const ranked = session.picker.ranked.items[view.first + row];
        const entry = session.picker.entries.items[ranked.index];
        const row_y = list_top + line_h * @as(f32, @floatFromInt(row));
        const selected = view.first + row == session.picker.selected;
        const hovered = session.picker.hovered == view.first + row and !selected;
        if (selected or hovered)
            batcher.quad(.{ .x = rect.x + 2, .y = row_y, .w = rect.w - 4, .h = line_h }, if (selected) selected_color else hover_color);
        const baseline = row_y + baselineOffset(session.options.font_px);
        var text_right = rect.x + rect.w - pad;
        if (entry.detail.len != 0) {
            const detail_width = try textWidth(arena, font, entry.detail);
            const detail_x = @max(rect.x + pad, text_right - detail_width);
            batcher.pushScissor(.{ .x = detail_x, .y = row_y, .w = @max(0, text_right - detail_x), .h = line_h });
            _ = try drawText(arena, batcher, font, entry.detail, detail_x, baseline, muted_color);
            batcher.popScissor();
            text_right = @max(rect.x + pad, detail_x - 8);
        }
        batcher.pushScissor(.{ .x = rect.x + pad, .y = row_y, .w = @max(0, text_right - (rect.x + pad)), .h = line_h });
        _ = try drawText(arena, batcher, font, entry.text, rect.x + pad, baseline, if (selected) accent_color else text_color);
        batcher.popScissor();
    }
    if (view.count == 0 and pickerRows(rect, session.options.font_px) != 0) {
        _ = try drawText(arena, batcher, font, "type a path", rect.x + pad, list_top + baselineOffset(session.options.font_px), muted_color);
    }
    const footer = switch (session.picker_mode) {
        .file => "Enter open · double-click open · Esc close",
        .xrefs => "↑/↓ select · Enter jump · Esc close",
        else => "↑/↓ select · Enter open · double-click open · Esc close",
    };
    _ = try drawText(arena, batcher, font, footer, rect.x + pad, pickerFooterBaseline(rect, session.options.font_px), muted_color);
}

fn drawStatusBar(
    session: *Session,
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    width: f32,
    height: f32,
) !void {
    const status_h = statusHeight(session.options.font_px);
    const y = height - status_h;
    batcher.quad(.{ .x = 0, .y = y, .w = width, .h = status_h }, sidebar_color);
    batcher.quad(.{ .x = 0, .y = y, .w = width, .h = 1 }, border_color);
    const baseline = y + status_h * 0.5 + afterBaseline(session.options.font_px);
    const hints = if (session.mode == .menu)
        "M-q projects · ↑/↓ · Enter open · Esc quit"
    else if (session.focus == .calls)
        "drag/wheel pan · ctrl+wheel zoom · arrows walk (↑ future) · space expand · c center · Enter open · f fit · Esc back"
    else
        "drag select · right-click menu · x refs · d define · c call chain · t trace value · h mark word · H clear marks · M-x rename · Esc back";
    var message_x = width - 16;
    if (session.status_len != 0) {
        const message_width = try textWidth(arena, font, session.statusText());
        const right = if (session.project) |project| project.display_name else "";
        const right_width = try textWidth(arena, font, right);
        const available = width - 32 - @max(300.0, right_width + 24);
        message_x = @max(16, width - right_width - 24 - @min(message_width, @max(0.0, available)));
    }
    // Big zoom can make both lines wider than the window; the message wins.
    const hints_width = try textWidth(arena, font, hints);
    if (16 + hints_width <= message_x - 12)
        _ = try drawText(arena, batcher, font, hints, 16, baseline, muted_color);
    if (session.status_len != 0) {
        const color = if (session.status_error) error_color else accent_color;
        _ = try drawText(arena, batcher, font, session.statusText(), message_x, baseline, color);
    }
}

fn afterBaseline(font_px: u32) f32 {
    return @round(@as(f32, @floatFromInt(font_px)) * 0.32);
}

fn textWidth(arena: std.mem.Allocator, font: *outline_mod.Font, text: []const u8) !f32 {
    const cps = try shape.decode(arena, text);
    return shape.runWidth(font, cps, &.{});
}

fn drawText(
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    text: []const u8,
    x: f32,
    baseline: f32,
    color: [4]u8,
) !f32 {
    const cps = try shape.decode(arena, text);
    const placed = try shape.layoutLine(arena, font, cps, x, baseline);
    for (placed) |p| {
        if (p.glyph.curve_count == 0 or p.glyph.width <= 0 or p.glyph.height <= 0) continue;
        batcher.glyph(
            .{ .x = p.x, .y = p.y, .w = p.glyph.width, .h = p.glyph.height },
            p.glyph.curve_first,
            p.glyph.curve_count,
            color,
        );
    }
    return shape.runWidth(font, cps, &.{}) catch 0;
}

const testing = std.testing;

test "C-o/C-u and M-o/M-u map to jump history in the RE surface" {
    try testing.expectEqual(.back, jumpActionFor(.{ .terminal_control = 15 }));
    try testing.expectEqual(.forward, jumpActionFor(.{ .terminal_control = 21 }));
    try testing.expectEqual(.back, jumpActionFor(.buffer_history_previous));
    try testing.expectEqual(.forward, jumpActionFor(.run_last_shell_command));
    try testing.expectEqual(.none, jumpActionFor(.newline));
}

test "type editor accepts C type spellings and rejects statements" {
    try testing.expect(isValidTypeName("int"));
    try testing.expect(isValidTypeName("unsigned long long"));
    try testing.expect(isValidTypeName("const char *"));
    try testing.expect(isValidTypeName("struct packet *"));
    try testing.expect(isValidTypeName("uint8_t[16]"));
    try testing.expect(isValidTypeName("FILE"));
    try testing.expect(!isValidTypeName(""));
    try testing.expect(!isValidTypeName("return"));
    try testing.expect(!isValidTypeName("int x"));
    try testing.expect(!isValidTypeName("int; drop table"));
    try testing.expect(!isValidTypeName("123"));
    try testing.expect(!isValidTypeName("char *s = \"x\""));
    for ([_][]const u8{ "int float", "unsigned double", "signed unsigned int", "short long", "long long double", "int int", "struct int", "struct", "* int", "[4]int", "int * long" }) |invalid| {
        try testing.expect(!isValidTypeName(invalid));
    }
    for ([_][]const u8{ "long double", "long int unsigned", "signed char", "const struct packet * volatile", "int const *[4]" }) |valid| {
        try testing.expect(isValidTypeName(valid));
    }
}

test "Ctrl+= / Ctrl+- / Ctrl+0 resize the RE surface" {
    var options = Options{ .font_px = 16 };
    try testing.expect(applyZoom(&options, 16, .font_increase));
    try testing.expectEqual(@as(u32, 18), options.font_px);
    try testing.expect(applyZoom(&options, 16, .font_decrease));
    try testing.expectEqual(@as(u32, 16), options.font_px);
    try testing.expect(applyZoom(&options, 16, .font_increase_all));
    try testing.expectEqual(@as(u32, 18), options.font_px);
    try testing.expect(applyZoom(&options, 16, .font_reset_all));
    try testing.expectEqual(@as(u32, 16), options.font_px);
    // Reset returns to the CLI/startup size, not a hardcoded default.
    options.font_px = 40;
    try testing.expect(applyZoom(&options, 24, .font_reset));
    try testing.expectEqual(@as(u32, 24), options.font_px);
    // Clamped, and never a no-op step.
    options.font_px = min_font_px;
    try testing.expect(applyZoom(&options, 16, .font_decrease));
    try testing.expectEqual(min_font_px, options.font_px);
    options.font_px = max_font_px;
    try testing.expect(applyZoom(&options, 16, .font_increase));
    try testing.expectEqual(max_font_px, options.font_px);
    // Other events are not swallowed.
    options.font_px = 20;
    try testing.expect(!applyZoom(&options, 16, .newline));
    try testing.expectEqual(@as(u32, 20), options.font_px);
    // Persisted zoom is a scale over the CLI base size, clamped to the font range.
    try testing.expectEqual(@as(u32, 18), scaledFontPx(16, 1.125));
    try testing.expectEqual(@as(f32, 1.125), fontScale(18, 16));
    try testing.expectEqual(@as(u32, min_font_px), scaledFontPx(16, 0.01));
    try testing.expectEqual(@as(u32, max_font_px), scaledFontPx(16, 100));
}

test "picker panel reserves a footer line below the last row" {
    const font_px: u32 = 20;
    const line_h = lineHeight(font_px);
    const rows: usize = 3;
    const rect = pickerRect(font_px, rows, 800, 600);
    // Query + rows + footer + padding.
    try testing.expectEqual(2 * pickerPad() + line_h * (2 + @as(f32, @floatFromInt(rows))), rect.h);
    const footer = pickerFooterBaseline(rect, font_px);
    const last_row_bottom = rect.y + pickerPad() + line_h * (1 + @as(f32, @floatFromInt(rows)));
    try testing.expect(footer > last_row_bottom);
    // The footer's descender stays inside the panel.
    try testing.expect(footer + (line_h - baselineOffset(font_px)) <= rect.y + rect.h);
    // The panel never covers the status bar.
    try testing.expect(rect.y + rect.h <= 600 - statusHeight(font_px) - 8);
}

test "assembly and decompiler titles are centered between the pane edge and their rule" {
    for ([_]u32{ 8, 13, 16, 26, 48 }) |font_px| {
        // The title's line box is one lineHeight tall, its baseline baselineOffset
        // below the box top; the band leaves the same gap above and below it.
        const box_top = contentHeaderBaseline(font_px) - baselineOffset(font_px);
        const box_bottom = box_top + lineHeight(font_px);
        try testing.expectApproxEqAbs(box_top, headerRuleY(font_px) - box_bottom, 0.001);
        try testing.expect(asmRowsTop(font_px) > headerRuleY(font_px));
    }
}

test "picker panel stays on screen in a short window" {
    const rect = pickerRect(20, 8, 800, 200);
    try testing.expect(rect.y >= 0);
    try testing.expect(rect.y + rect.h <= 200);
    const rows = pickerRows(rect, 20);
    const list_bottom = rect.y + pickerPad() + lineHeight(20) * @as(f32, @floatFromInt(rows + 1));
    try testing.expect(list_bottom <= pickerFooterBaseline(rect, 20) - baselineOffset(20));
    try testing.expectEqual(@as(?usize, null), pickerRowForY(rect.y, lineHeight(20), list_bottom + 1, rows, 0));
}

const support = @import("test_support.zig");

fn waitSessionAnalysis(session: *Session) !void {
    for (0..20_000) |_| {
        session.pollAnalysis();
        if (!session.analyzing) return;
        std.Io.sleep(session.io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    return error.AnalysisTimedOut;
}

fn waitSessionAssembly(session: *Session) !void {
    for (0..5_000) |_| {
        session.pollAnalysis();
        if (session.project) |*project| {
            if (project.assembly.len != 0) return;
        }
        std.Io.sleep(session.io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    return error.DisassemblyTimedOut;
}

fn parseReply(allocator: std.mem.Allocator, reply: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, reply, .{ .allocate = .alloc_always });
}

test "call chain: c asks first, the tab previews walks, Enter opens and Esc returns home" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const fixture = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(fixture);
    support.clearLocalMeta(io, allocator, fixture);
    defer support.clearLocalMeta(io, allocator, fixture);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir_buffer[0..len]});
    defer allocator.free(config);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");

    var session = try Session.init(allocator, io, .{ .control = false });
    defer session.deinit();
    try session.openBinary(fixture);
    try waitSessionAnalysis(&session);
    const main = session.project.?.findSymbol("main").?;
    session.jumpTo(main, true);
    try waitSessionAssembly(&session);

    // `c` on main's call to packet_parse asks about packet_parse, Yes first.
    session.focus = .assembly;
    for (session.project.?.assembly) |line| {
        if (std.mem.startsWith(u8, line.text, "call") and std.mem.indexOf(u8, line.text, "<packet_parse>") != null) {
            session.asm_cursor_address = line.address;
            break;
        }
    }
    try testing.expect(session.asm_cursor_address != null);
    session.typeText("c");
    try testing.expectEqualStrings("packet_parse", session.confirm.?.display);
    try testing.expect(session.confirm.?.yes);
    session.handleConfirmEvent(.newline);
    try testing.expect(session.confirm == null);
    try testing.expectEqual(@as(usize, 1), session.active_tab);
    try testing.expectEqual(Focus.calls, session.focus);

    for (0..60_000) |_| {
        session.pollAnalysis();
        if (session.call_graph != null or session.call_graph_error != null) break;
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    try testing.expect(session.call_graph != null);
    session.updateCallView(0.016);
    const view = session.activeCallView().?;
    try testing.expectEqualStrings("packet_parse", session.call_graph.?.label(&session.project.?, view.nodes.items[0].graph_node));

    // Up walks into the future; the C pane follows after the debounce.
    try testing.expect(session.handleCallsEvent(.cursor_up, 1280, 800));
    const callee = view.selectedNode().?.*;
    try testing.expectEqual(callview.Direction.callee, callee.direction);
    session.updateCallView(0.05);
    session.updateCallView(0.3);
    const callee_target = session.call_graph.?.target(&session.project.?, callee.graph_node).?;
    try testing.expectEqual(callee_target.address, session.selection_address);

    // Enter makes it the function on screen as a recorded jump.
    try testing.expect(session.handleCallsEvent(.newline, 1280, 800));
    try testing.expectEqual(@as(usize, 0), session.active_tab);
    try testing.expectEqual(callee_target.address, session.history.items.items[session.history.index].address);

    // Back in the tab, previewing a caller and pressing Esc returns home.
    session.selectTab(1);
    try testing.expect(session.handleCallsEvent(.cursor_down, 1280, 800));
    try testing.expect(session.handleCallsEvent(.cursor_down, 1280, 800));
    session.updateCallView(0.05);
    session.updateCallView(0.3);
    try testing.expect(session.selection_address != callee_target.address);
    try testing.expect(session.handleCallsEvent(.completion_dismiss, 1280, 800));
    try testing.expectEqual(@as(usize, 0), session.active_tab);
    try testing.expectEqual(callee_target.address, session.selection_address);
}

test "t on a C local traces the value from its assignment" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const fixture = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(fixture);
    support.clearLocalMeta(io, allocator, fixture);
    defer support.clearLocalMeta(io, allocator, fixture);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir_buffer[0..len]});
    defer allocator.free(config);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");

    var session = try Session.init(allocator, io, .{ .control = false });
    defer session.deinit();
    try session.openBinary(fixture);
    try waitSessionAnalysis(&session);
    const main = session.project.?.findSymbol("main").?;
    session.jumpTo(main, true);
    try waitSessionAssembly(&session);
    const call = for (session.project.?.assembly) |line| {
        if (std.mem.startsWith(u8, line.text, "call") and std.mem.indexOf(u8, line.text, "<encode_packet>") != null) break line.address;
    } else return error.TestUnexpectedResult;

    // r2ghidra's shape: the assignment's offsets point at the call; the
    // clicked occurrence (the argument) is not itself assigned.
    const json = try std.fmt.allocPrint(allocator,
        \\{{"code":"int main()\n{{\n  int value;\n  value = encode_packet(buf);\n  use(value);\n}}\n","annotations":[
        \\{{"start":4,"end":8,"type":"function_name","name":"sym.main","offset":{d}}},
        \\{{"start":19,"end":24,"type":"local_variable","name":"value"}},
        \\{{"start":28,"end":33,"type":"local_variable","name":"value"}},
        \\{{"start":34,"end":35,"type":"offset","offset":{d}}},
        \\{{"start":62,"end":67,"type":"local_variable","name":"value"}}]}}
    , .{ main.address, call });
    defer allocator.free(json);
    var decompilation = try model.parseDecompilation(allocator, json);
    defer decompilation.deinit(allocator);
    session.project.?.setDecompilation(main.address, decompilation);
    decompilation = .{};

    session.focus = .decompilation;
    const annotations = session.project.?.decompilation.?.annotations;
    const use = for (annotations, 0..) |annotation, index| {
        if (annotation.kind == .local and annotation.start == 62) break index;
    } else return error.TestUnexpectedResult;
    session.decomp_selected = .{ .line = 4, .annotation = use };
    session.typeText("t");
    const trace = session.confirm.?.trace.?;
    try testing.expect(trace.seed.kind == .local);
    try testing.expectEqual(call, trace.seed.hi);
    const key = trace.seed.key(); // the confirmation frees `trace` once answered
    session.handleConfirmEvent(.newline);

    for (0..60_000) |_| {
        session.pollAnalysis();
        if (session.traceEntry(key)) |entry| if (entry.graph != null or entry.err != null) break;
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    const graph = &session.traceEntry(key).?.graph.?;
    const encode = session.project.?.findSymbol("encode_packet").?;
    const encode_node = graph.nodeFor(&session.project.?, .{ .address = encode.address, .library = null }, encode.raw_name).?;
    // The value comes back from encode_packet into main.
    try testing.expectEqual(@import("dataflow.zig").EdgeKind.ret, graph.edgeInfo(encode_node, graph.flow.?.center, true).?.kind);
}

test "decompiler split follows landscape width and nested rows indent" {
    try testing.expectEqual(DecompPlacement.right, decompPlacement(1280, 800));
    try testing.expectEqual(DecompPlacement.right, decompPlacement(1920, 1080));
    try testing.expectEqual(DecompPlacement.bottom, decompPlacement(900, 1200));
    try testing.expectEqual(DecompPlacement.bottom, decompPlacement(760, 1400));
    try testing.expectEqual(DecompPlacement.bottom, decompPlacement(960, 700));

    const layout = PaneLayout{};
    const right = layout.contentSplit(16, 1280, 800);
    try testing.expectEqual(DecompPlacement.right, right.placement);
    try testing.expect(right.decomp_x > right.asm_x + right.asm_w);
    try testing.expect(right.decomp_x + right.decomp_w <= 1280 - 28 + 0.01);
    const bottom = layout.contentSplit(16, 760, 1400);
    try testing.expectEqual(DecompPlacement.bottom, bottom.placement);
    try testing.expect(bottom.decomp_y > bottom.asm_bottom);
    try testing.expect(bottom.decomp_y + bottom.decomp_h <= 1400);

    // Both panes expose a divider; dragging the sidebar edge resizes it.
    const sidebar_divider = layout.sidebar.parts(sidebarBounds(1280, 800, 16)).divider;
    try testing.expectEqual(@as(?Divider, .sidebar), layout.dividerAt(16, 1280, 800, sidebar_divider.x + 2, 100));
    try testing.expectEqual(@as(?Divider, .content), layout.dividerAt(16, 1280, 800, right.decomp_x - 10, 100));
    var resized = PaneLayout{};
    try testing.expectEqual(@as(?Divider, .sidebar), resized.beginDrag(16, 1280, 800, sidebar_divider.x + 2, 100));
    resized.dragTo(.sidebar, 16, 1280, 800, 500, 100);
    try testing.expectEqual(@as(f32, 498), resized.sidebarWidth(1280, 800, 16));
    resized.endDrag(.sidebar);
    try testing.expectEqual(@as(?f32, null), resized.sidebar.drag_offset);

    try testing.expect(rowIndentX(0, 16) < rowIndentX(1, 16));
    try testing.expect(rowIndentX(1, 16) < rowIndentX(2, 16));
}

test "mouse row geometry agrees with picker, menu and sidebar layouts" {
    try testing.expectEqual(@as(?usize, 2), pickerRowForY(100, 20, 130, 5, 2));
    try testing.expectEqual(@as(?usize, 2), pickerRowForY(100, 20, 149.5, 5, 2));
    try testing.expectEqual(@as(?usize, 3), pickerRowForY(100, 20, 150, 5, 2));
    try testing.expectEqual(@as(?usize, null), pickerRowForY(100, 20, 109, 5, 2));
    try testing.expectEqual(@as(?usize, null), pickerRowForY(100, 20, 250, 5, 2));

    // Action row first, then a gap, then project rows and empty space.
    try testing.expectEqual(@as(?usize, 0), menuRowForY(20, 100, 400, 0, 3, 110));
    try testing.expectEqual(@as(?usize, null), menuRowForY(20, 100, 400, 0, 3, 145));
    try testing.expectEqual(@as(?usize, 1), menuRowForY(20, 100, 400, 0, 3, 185));
    try testing.expectEqual(@as(?usize, 3), menuRowForY(20, 100, 400, 2, 3, 185));
    try testing.expectEqual(@as(?usize, null), menuRowForY(20, 100, 400, 0, 3, 401));

    try testing.expectEqual(@as(?usize, 3), sidebarRowForY(64, 20, 300, 3, 20, 64));
    try testing.expectEqual(@as(?usize, 4), sidebarRowForY(64, 20, 300, 3, 20, 84));
    try testing.expectEqual(@as(?usize, null), sidebarRowForY(64, 20, 300, 20, 20, 84));
    try testing.expectEqual(@as(?usize, null), sidebarRowForY(64, 20, 300, 0, 20, 301));
    // Fewer rows than the viewport must clamp to zero, never underflow.
    try testing.expectEqual(@as(usize, 0), clampRowScroll(9, 3, 20));
    try testing.expectEqual(@as(usize, 5), clampRowScroll(9, 25, 20));
    try testing.expectEqual(@as(usize, 0), clampRowScroll(0, 0, 20));

    // Sweep every pointer position over and around the panels: each hit test
    // must answer null or a real row, never convert a negative offset.
    var py: f32 = -120;
    while (py <= 520) : (py += 0.5) {
        if (pickerRowForY(100, 20, py, 5, 2)) |row| try testing.expect(row >= 2 and row < 7);
        if (menuRowForY(20, 100, 400, 0, 3, py)) |row| try testing.expect(row <= 3);
        if (sidebarRowForY(64, 20, 300, 3, 20, py)) |row| try testing.expect(row >= 3 and row < 23);
    }
}

test "menu and file picker remain usable with keyboard and mouse state" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir_buffer[0..len]});
    defer allocator.free(config);
    const socket_path = try std.fmt.allocPrint(allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer allocator.free(socket_path);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");

    var session = try Session.init(allocator, io, .{ .control_path = socket_path });
    defer session.deinit();
    session.openProjectPicker();
    try testing.expectEqual(PickerMode.project, session.picker_mode);
    try testing.expect(session.picker.entries.items.len >= 1);
    const action = session.picker.selectedEntry().?;
    try testing.expectEqual(picker_action_id, action.id);
    session.acceptPicker();
    try testing.expectEqual(PickerMode.file, session.picker_mode);
    try testing.expect(session.file_scan != null);
    try session.picker.insertText("demo_debug");
    for (0..5_000) |_| {
        session.pollFileScan();
        if (session.picker.entries.items.len > 0) break;
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    try testing.expect(session.picker.entries.items.len > 0);
    // A click is a selection; a second click on the selected row accepts.
    session.picker.selected = 0;
    const first = session.picker.window().first;
    try testing.expectEqual(first, session.picker.window().first);
    session.closePicker();
    try testing.expect(!session.picker.open);
    try testing.expect(session.file_scan == null);
}

test "session opens a real fixture and applies live control commands" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const fixture = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(fixture);
    support.clearLocalMeta(io, allocator, fixture);
    defer support.clearLocalMeta(io, allocator, fixture);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir_buffer[0..len]});
    defer allocator.free(config);
    const socket_path = try std.fmt.allocPrint(allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer allocator.free(socket_path);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");

    var session = try Session.init(allocator, io, .{ .control_path = socket_path });
    defer session.deinit();
    const menu_status = session.handleControl("{\"cmd\":\"status\"}");
    defer allocator.free(menu_status);
    var menu = try parseReply(allocator, menu_status);
    defer menu.deinit();
    try testing.expectEqualStrings("menu", menu.value.object.get("mode").?.string);
    try testing.expect(std.meta.activeTag(menu.value.object.get("project").?) == .null);

    try session.openBinary(fixture);
    try waitSessionAnalysis(&session);
    try testing.expect(session.project.?.app_symbols.len >= 10);
    try testing.expect(session.project.?.strings.len > 0);
    // Linked libraries start expanded; each library itself stays collapsed.
    try testing.expect(session.libraries_open);
    const header = session.librariesHeaderIndex().?;
    try testing.expect(header >= session.project.?.app_symbols.len);
    try testing.expect(session.rows.items[header].expanded);
    try testing.expect(session.rows.items.len > session.project.?.libraries.len + header);
    try testing.expectEqual(@as(u8, 0), session.rows.items[header].depth);
    for (session.rows.items[header + 1 .. header + 1 + session.project.?.libraries.len]) |row| {
        try testing.expectEqual(RowKind.library, row.kind);
        try testing.expectEqual(@as(u8, 1), row.depth);
    }
    session.toggleLibraries();
    try testing.expect(!session.libraries_open);
    try testing.expectEqual(header, session.librariesHeaderIndex().?);
    try testing.expect(!session.rows.items[header].expanded);
    try testing.expectEqual(header + 1, session.rows.items.len);
    const visible = session.visibleSidebarRows(1600);
    const header_y = sidebarRowsTop(session.options.font_px) +
        lineHeight(session.options.font_px) * @as(f32, @floatFromInt(header)) + 1;
    try testing.expectEqual(header, session.sidebarRowAt(1200, 1600, 40, header_y).?);
    session.toggleLibraries();
    try testing.expectEqual(visible, session.visibleSidebarRows(1600));
    try testing.expectEqual(header, session.sidebarRowAt(1200, 1600, 40, header_y).?);
    try testing.expectEqual(@as(usize, 0), session.row_scroll);
    for (session.rows.items) |row| {
        try testing.expectEqual(row.kind == .app_symbol or row.kind == .library_symbol or
            row.kind == .string_entry, row.selectable());
    }
    session.activateRow(header + 1);
    try testing.expect(!session.rows.items[session.cursor_row].selectable());
    session.activateRow(header + 1);
    // The initial jump selects main and lands its disassembly.
    try waitSessionAssembly(&session);

    const status_reply = session.handleControl("{\"cmd\":\"status\"}");
    defer allocator.free(status_reply);
    var status = try parseReply(allocator, status_reply);
    defer status.deinit();
    try testing.expectEqualStrings("project", status.value.object.get("mode").?.string);
    try testing.expect(status.value.object.get("symbols").?.integer >= 10);

    const rename_reply = session.handleControl("{\"cmd\":\"rename\",\"symbol\":\"main\",\"name\":\"agent_main\"}");
    defer allocator.free(rename_reply);
    var renamed = try parseReply(allocator, rename_reply);
    defer renamed.deinit();
    try testing.expect(renamed.value.object.get("ok").?.bool);
    try testing.expect(session.project.?.findSymbol("agent_main") != null);
    try testing.expectEqualStrings("agent_main", session.project.?.displayForAddress(session.project.?.findSymbol("agent_main").?.address, null).?);
    try testing.expectEqualStrings("agent_main", session.project.?.assembly_label);
    var renamed_row = false;
    for (session.rows.items) |row| {
        if (std.mem.eql(u8, row.name, "agent_main")) renamed_row = true;
    }
    try testing.expect(renamed_row);

    const variable_reply = session.handleControl("{\"cmd\":\"rename-variable\",\"function\":\"agent_main\",\"variable\":\"value\",\"name\":\"total\"}");
    defer allocator.free(variable_reply);
    var variable = try parseReply(allocator, variable_reply);
    defer variable.deinit();
    try testing.expect(variable.value.object.get("ok").?.bool);
    const main_address = session.project.?.findSymbol("agent_main").?.address;
    try testing.expectEqualStrings("total", session.project.?.variableName(main_address, "value", null).?);
    try testing.expectEqual(@as(usize, 1), session.project.?.variable_renames.count());

    const address_reply = session.handleControl("{\"cmd\":\"rename\",\"address\":\"0x1234\",\"name\":\"global_state\"}");
    defer allocator.free(address_reply);
    var address = try parseReply(allocator, address_reply);
    defer address.deinit();
    try testing.expect(address.value.object.get("ok").?.bool);
    try testing.expectEqualStrings("global_state", session.project.?.displayForAddress(0x1234, null).?);

    const meta_path = session.meta_path.?;
    try support.waitForPath(io, meta_path, 10_000);
    var renamed_on_disk = false;
    for (0..10_000) |_| {
        const meta_bytes = std.Io.Dir.cwd().readFileAlloc(io, meta_path, allocator, .limited(projects.max_meta_bytes)) catch {
            std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
            continue;
        };
        defer allocator.free(meta_bytes);
        var meta = projects.decode(allocator, meta_bytes) catch {
            std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
            continue;
        };
        defer meta.deinit();
        if (meta.value.variables.len != 0 and meta.value.addresses.len == 2) {
            try testing.expectEqual(@as(usize, 0), meta.value.renames.len);
            try testing.expectEqual(@as(usize, 1), meta.value.variables.len);
            try testing.expectEqualStrings("total", meta.value.variables[0].new_name);
            var names: [2][]const u8 = .{ meta.value.addresses[0].name, meta.value.addresses[1].name };
            if (meta.value.addresses[0].address == 0x1234) std.mem.swap([]const u8, &names[0], &names[1]);
            try testing.expectEqualStrings("agent_main", names[0]);
            try testing.expectEqualStrings("global_state", names[1]);
            renamed_on_disk = true;
            break;
        }
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    try testing.expect(renamed_on_disk);

    const goto_reply = session.handleControl("{\"cmd\":\"goto\",\"symbol\":\"packet_parse\"}");
    defer allocator.free(goto_reply);
    var jumped = try parseReply(allocator, goto_reply);
    defer jumped.deinit();
    try testing.expect(jumped.value.object.get("ok").?.bool);
    try waitSessionAssembly(&session);
    try testing.expect(std.mem.indexOf(u8, session.project.?.assembly_label, "packet_parse") != null);

    const symbols_reply = session.handleControl("{\"cmd\":\"symbols\",\"filter\":\"packet\"}");
    defer allocator.free(symbols_reply);
    var symbols = try parseReply(allocator, symbols_reply);
    defer symbols.deinit();
    try testing.expect(symbols.value.object.get("symbols").?.array.items.len >= 1);

    const libraries_reply = session.handleControl("{\"cmd\":\"libraries\"}");
    defer allocator.free(libraries_reply);
    var libraries = try parseReply(allocator, libraries_reply);
    defer libraries.deinit();
    var saw_libc = false;
    for (libraries.value.object.get("libraries").?.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("name").?.string, "libc")) saw_libc = true;
        try testing.expect(item.object.get("symbols").?.integer > 0);
    }
    try testing.expect(saw_libc);

    // C-o/M-o back to the renamed main; C-u/M-u forward to packet_parse.
    session.historyBack();
    try waitSessionAssembly(&session);
    try testing.expectEqualStrings("agent_main", session.project.?.assembly_label);
    session.historyForward();
    try waitSessionAssembly(&session);
    try testing.expect(std.mem.indexOf(u8, session.project.?.assembly_label, "packet_parse") != null);

    const open_line = try std.fmt.allocPrint(allocator, "{{\"cmd\":\"open\",\"path\":\"{s}\"}}", .{fixture});
    defer allocator.free(open_line);
    const opened = session.handleControl(open_line);
    defer allocator.free(opened);
    var open_reply = try parseReply(allocator, opened);
    defer open_reply.deinit();
    try testing.expect(open_reply.value.object.get("ok").?.bool);
    try waitSessionAnalysis(&session);
    try testing.expectEqualStrings(fixture, session.project.?.binary_path);

    const missing_open = session.handleControl("{\"cmd\":\"open\",\"path\":\"/definitely/missing\"}");
    defer allocator.free(missing_open);
    var missing_reply = try parseReply(allocator, missing_open);
    defer missing_reply.deinit();
    try testing.expect(!missing_reply.value.object.get("ok").?.bool);

    const bad_json = session.handleControl("not-json");
    defer allocator.free(bad_json);
    var bad = try parseReply(allocator, bad_json);
    defer bad.deinit();
    try testing.expect(!bad.value.object.get("ok").?.bool);
    const bad_rename = session.handleControl("{\"cmd\":\"rename\",\"symbol\":\"missing\",\"name\":\"x\"}");
    defer allocator.free(bad_rename);
    var bad_r = try parseReply(allocator, bad_rename);
    defer bad_r.deinit();
    try testing.expect(!bad_r.value.object.get("ok").?.bool);
}

test "selection highlight and context menu draw through the frame batcher" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir_buffer[0..len]});
    defer allocator.free(config);
    const socket_path = try std.fmt.allocPrint(allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer allocator.free(socket_path);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");

    var session = try Session.init(allocator, io, .{ .control_path = socket_path });
    defer session.deinit();
    session.mode = .project;
    session.project = try model.Project.init(allocator, "/tmp/nitro-re-render-test");
    var decompilation = try model.parseDecompilation(
        allocator,
        "{\"code\":\"int main()\\n{\\n  return 0;\\n}\\n\",\"annotations\":[]}",
    );
    session.project.?.setDecompilation(0x1000, decompilation);
    decompilation = .{};
    session.selection_address = 0x1000;
    session.decomp_cursor_line = 0;
    session.selection = .{
        .pane = .decompilation,
        .anchor = .{ .line = 0, .column = 0 },
        .cursor = .{ .line = 0, .column = 3 },
    };
    session.context_menu = .{
        .x = 40,
        .y = 40,
        .w = 180,
        .h = 60,
        .actions = .{ .rename, .copy, .copy, .copy, .copy, .copy },
        .labels = .{ "Rename variable", "Copy", "", "", "", "" },
        .count = 2,
        .annotation = 0,
    };
    session.startRenameState(.type, 0, null, 0, "undefined4");
    var copied: std.ArrayList(u8) = .empty;
    defer copied.deinit(allocator);
    try session.appendSelectionText(&copied);
    try testing.expectEqualStrings("int", copied.items);

    const font_bytes = try framework_mod.default_font.read(allocator, io, null);
    defer allocator.free(font_bytes);
    var font = try outline_mod.Font.init(allocator, font_bytes, 16);
    defer font.deinit();
    var batcher = batcher_mod.Batcher.init(allocator);
    defer batcher.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    try drawFrame(&session, arena_state.allocator(), &batcher, &font, 1280, 800);
    const batch = try batcher.finish();
    defer allocator.free(batch.vertices);
    defer allocator.free(batch.indices);
    defer allocator.free(batch.ops);
    defer allocator.free(batch.glyphs);
    var selection_drawn = false;
    for (batch.vertices) |vertex| {
        if (std.mem.eql(u8, &vertex.color, &text_selection_color)) selection_drawn = true;
    }
    try testing.expect(selection_drawn);
    try testing.expect(batch.vertices.len > 0);
}

test "resting on a word lights its matches and h marks it in that function only" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir_buffer[0..len]});
    defer allocator.free(config);
    const socket_path = try std.fmt.allocPrint(allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer allocator.free(socket_path);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");

    var session = try Session.init(allocator, io, .{ .control_path = socket_path });
    defer session.deinit();
    session.mode = .project;
    session.project = try model.Project.init(allocator, "/tmp/nitro-re-mark-test");
    var decompilation = try model.parseDecompilation(
        allocator,
        "{\"code\":\"int value = 1;\\nreturn value + values;\\n\",\"annotations\":[]}",
    );
    session.project.?.setDecompilation(0x1000, decompilation);
    decompilation = .{};
    session.selection_address = 0x1000;
    session.focus = .decompilation;

    const split = session.layout.contentSplit(session.options.font_px, session.frame_width, session.frame_height);
    const cell = decompCellWidth(session.options.font_px);
    session.pointer = .{
        split.decomp_x + 12 + cell * 5.5,
        split.decomp_y + asmRowsTop(session.options.font_px) + asmLineHeight(session.options.font_px) * 0.5,
    };
    session.updateHoverWord(allocator);
    try testing.expectEqualStrings("value", session.hover_word.text());
    try testing.expectEqualStrings("", session.settledHoverWord());
    session.ui_time += hover_delay_s;
    session.updateHoverWord(allocator);
    try testing.expectEqualStrings("value", session.settledHoverWord());

    session.typeText("h");
    try testing.expectEqual(@as(?u8, 0), session.project.?.highlightColor(0x1000, "value", null));
    try testing.expectEqual(@as(?u8, null), session.project.?.highlightColor(0x2000, "value", null));

    const font_bytes = try framework_mod.default_font.read(allocator, io, null);
    defer allocator.free(font_bytes);
    var font = try outline_mod.Font.init(allocator, font_bytes, 16);
    defer font.deinit();
    var batcher = batcher_mod.Batcher.init(allocator);
    defer batcher.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    // A click at the same spot marks exactly that occurrence, not the second `value`.
    session.click_word = session.paneWordAt(allocator, session.frame_width, session.frame_height, session.pointer[0], session.pointer[1]);
    try drawFrame(&session, arena_state.allocator(), &batcher, &font, session.frame_width, session.frame_height);
    const batch = try batcher.finish();
    defer allocator.free(batch.vertices);
    defer allocator.free(batch.indices);
    defer allocator.free(batch.ops);
    defer allocator.free(batch.glyphs);
    // Two whole-word `value`s, each a mark quad plus a hover quad; `values` gets neither.
    var mark_vertices: usize = 0;
    var hover_vertices: usize = 0;
    var clicked_vertices: usize = 0;
    for (batch.vertices) |vertex| {
        if (std.mem.eql(u8, &vertex.color, &mark_colors[0])) mark_vertices += 1;
        if (std.mem.eql(u8, &vertex.color, &hover_word_color)) hover_vertices += 1;
        if (std.mem.eql(u8, &vertex.color, &clicked_word_line_color)) clicked_vertices += 1;
    }
    try testing.expectEqual(@as(usize, 8), mark_vertices);
    try testing.expectEqual(@as(usize, 8), hover_vertices);
    try testing.expectEqual(@as(usize, 4), clicked_vertices);

    session.typeText("h");
    try testing.expectEqual(@as(?u8, null), session.project.?.highlightColor(0x1000, "value", null));

    // H in the C pane clears this function's marks on words the C text shows;
    // an assembly-only word and other functions' marks stay.
    _ = try session.project.?.toggleHighlight(0x1000, "value", null);
    _ = try session.project.?.toggleHighlight(0x1000, "values", null);
    _ = try session.project.?.toggleHighlight(0x1000, "rbp", null);
    _ = try session.project.?.toggleHighlight(0x2000, "value", null);
    session.typeText("H");
    try testing.expectEqual(@as(?u8, null), session.project.?.highlightColor(0x1000, "value", null));
    try testing.expectEqual(@as(?u8, null), session.project.?.highlightColor(0x1000, "values", null));
    try testing.expect(session.project.?.highlightColor(0x1000, "rbp", null) != null);
    try testing.expect(session.project.?.highlightColor(0x2000, "value", null) != null);

    // C-o puts the cleared marks back with their colors; C-u clears them again.
    session.historyBack();
    try testing.expect(session.project.?.highlightColor(0x1000, "value", null) != null);
    try testing.expect(session.project.?.highlightColor(0x1000, "values", null) != null);
    session.historyForward();
    try testing.expectEqual(@as(?u8, null), session.project.?.highlightColor(0x1000, "value", null));
    // A further C-u has no mark edit left and falls through to jump history.
    session.historyForward();
    try testing.expectEqual(@as(?u8, null), session.project.?.highlightColor(0x1000, "values", null));
    // C-o undoes the H, then the earlier `h` unmark and `h` mark in turn.
    session.historyBack();
    session.historyBack();
    try testing.expectEqual(@as(?u8, 0), session.project.?.highlightColor(0x1000, "value", null));
    session.historyBack(); // undoes the very first `h`: value was never marked before it
    try testing.expectEqual(@as(?u8, null), session.project.?.highlightColor(0x1000, "value", null));
    try testing.expect(session.project.?.highlightColor(0x1000, "values", null) != null);

    // The pane under the pointer is the one keys act on.
    try testing.expectEqual(@as(?Focus, .decompilation), session.paneAt(session.frame_width, session.frame_height, split.decomp_x + 20, split.decomp_y + 40));
    try testing.expectEqual(@as(?Focus, .sidebar), session.paneAt(session.frame_width, session.frame_height, 5, 100));
}

test "renames persist in a hidden project file and reload from it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const fixture = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(fixture);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const dir = dir_buffer[0..len];
    const binary = try std.fs.path.join(allocator, &.{ dir, "tool" });
    defer allocator.free(binary);
    try std.Io.Dir.cwd().copyFile(fixture, std.Io.Dir.cwd(), binary, io, .{});
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir});
    defer allocator.free(config);
    const socket_path = try std.fmt.allocPrint(allocator, "{s}/control.sock", .{dir});
    defer allocator.free(socket_path);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");
    const local_path = try projects.localPath(allocator, binary);
    defer allocator.free(local_path);
    try testing.expectEqualStrings(".tool.nitro-re.json", std.fs.path.basename(local_path));

    {
        var session = try Session.init(allocator, io, .{ .control_path = socket_path });
        defer session.deinit();
        try session.openBinary(binary);
        try waitSessionAnalysis(&session);
        if (session.project) |*project| try testing.expect(try project.rename("main", "agent_main")) else return error.NoProject;
        try session.persistMeta();
        try support.waitForPath(io, local_path, 2_000);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, local_path, allocator, .limited(projects.max_meta_bytes));
        defer allocator.free(bytes);
        var parsed = try projects.decodeLocal(allocator, bytes);
        defer parsed.deinit();
        try testing.expectEqualStrings("agent_main", parsed.value.addresses[0].name);
    }
    {
        var session = try Session.init(allocator, io, .{ .control_path = socket_path });
        defer session.deinit();
        try session.openBinary(binary);
        try waitSessionAnalysis(&session);
        try testing.expect(session.project.?.findSymbol("agent_main") != null);
    }
    // A conflicted shared file is reported and left exactly as it is.
    const conflict = "<<<<<<< ours\n{}\n=======\n";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = local_path, .data = conflict });
    {
        var session = try Session.init(allocator, io, .{ .control_path = socket_path });
        defer session.deinit();
        try session.openBinary(binary);
        try testing.expect(session.status_error);
        try testing.expect(session.local_meta_path == null);
        try waitSessionAnalysis(&session);
        try testing.expect(try session.project.?.rename("main", "after_conflict"));
        try session.persistMeta();
        const registry = session.meta_path.?;
        for (0..2_000) |_| {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, registry, allocator, .limited(projects.max_meta_bytes));
            defer allocator.free(bytes);
            if (std.mem.indexOf(u8, bytes, "after_conflict") != null) break;
            std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
        } else return error.RegistryNotSaved;
    }
    const kept = try std.Io.Dir.cwd().readFileAlloc(io, local_path, allocator, .limited(1024));
    defer allocator.free(kept);
    try testing.expectEqualStrings(conflict, kept);
}

test "decompiler selection links assembly and renames apply from the C pane" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const fixture = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(fixture);
    support.clearLocalMeta(io, allocator, fixture);
    defer support.clearLocalMeta(io, allocator, fixture);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir_buffer[0..len]});
    defer allocator.free(config);
    const socket_path = try std.fmt.allocPrint(allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer allocator.free(socket_path);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");

    var session = try Session.init(allocator, io, .{ .control_path = socket_path });
    defer session.deinit();
    try session.openBinary(fixture);
    try waitSessionAnalysis(&session);
    try waitSessionAssembly(&session);
    const main_address = session.project.?.findSymbol("main").?.address;

    const json = try std.fmt.allocPrint(allocator,
        \\{{"code":"int main()\n{{\n  int x;\n  x = helper();\n}}\n","annotations":[
        \\{{"start":4,"end":8,"type":"function_name","name":"sym.main","offset":{d}}},
        \\{{"start":19,"end":20,"type":"local_variable","name":"x"}},
        \\{{"start":24,"end":25,"type":"local_variable","name":"x"}},
        \\{{"start":24,"end":34,"type":"offset","offset":{d}}},
        \\{{"start":28,"end":34,"type":"function_name","name":"sym.helper","offset":{d}}}]}}
    , .{ main_address, main_address + 0x10, main_address });
    defer allocator.free(json);
    var decompilation = try model.parseDecompilation(allocator, json);
    defer decompilation.deinit(allocator);
    session.project.?.setDecompilation(main_address, decompilation);
    decompilation = .{};

    const split = session.layout.contentSplit(16, 1280, 800);
    try testing.expectEqual(DecompPlacement.right, split.placement);
    // Pointer motion alone links nothing; only the selected line does.
    session.pointer = .{ split.decomp_x + 20, split.decomp_y + asmRowsTop(16) + asmLineHeight(16) * 3 + 2 };
    session.refreshLinkedAsmAddresses();
    try testing.expectEqual(@as(usize, 0), session.linked_asm_addresses.items.len);
    session.decomp_cursor_line = 3;
    session.refreshLinkedAsmAddresses();
    try testing.expect(std.mem.indexOfScalar(u64, session.linked_asm_addresses.items, main_address + 0x10) != null);

    // Clicking that C line reveals its instruction even when the panes are
    // scrolled apart.
    var asm_index: ?usize = null;
    for (session.project.?.assembly, 0..) |line, index| {
        if (line.address == main_address + 0x10) {
            asm_index = index;
            break;
        }
    }
    try testing.expect(asm_index != null);
    session.asm_scroll = asm_index.? + asmVisibleRows(16, split);
    session.decomp_cursor_line = 3;
    session.revealAssemblyForDecompLine(1280, 800);
    try testing.expectEqual(asm_index.? -| 2, session.asm_scroll);

    // The reciprocal click: an assembly instruction moves the C cursor to
    // its decompiled line and links every instruction of that C line.
    session.decomp_scroll = 40;
    session.asm_scroll = asm_index.? -| 1;
    const asm_y = asmRowsTop(16) + asmLineHeight(16) * @as(f32, @floatFromInt(asm_index.? - session.asm_scroll)) + 1;
    session.selectAssemblyLine(1280, 800, split.asm_x + 5, asm_y);
    try testing.expectEqual(@as(?usize, 3), session.decomp_cursor_line);
    try testing.expectEqual(@as(usize, 1), session.decomp_scroll);
    try testing.expect(std.mem.indexOfScalar(u64, session.linked_asm_addresses.items, main_address + 0x10) != null);
    try testing.expect(std.mem.indexOfScalar(u64, session.linked_asm_addresses.items, main_address) != null);

    // An instruction the decompiler never attributed to a C line still marks
    // itself, and clears the old C selection instead of leaving it stale.
    var unmapped: ?usize = null;
    for (session.project.?.assembly, 0..) |line, index| {
        if (session.project.?.decompilation.?.lineForAddress(line.address) == null) {
            unmapped = index;
            break;
        }
    }
    try testing.expect(unmapped != null);
    session.decomp_cursor_line = 3;
    session.asm_scroll = unmapped.? -| 1;
    const unmapped_y = asmRowsTop(16) + asmLineHeight(16) * @as(f32, @floatFromInt(unmapped.? - session.asm_scroll)) + 1;
    session.selectAssemblyLine(1280, 800, split.asm_x + 5, unmapped_y);
    try testing.expectEqual(@as(?usize, null), session.decomp_cursor_line);
    try testing.expectEqual(@as(usize, 1), session.linked_asm_addresses.items.len);
    try testing.expectEqual(session.project.?.assembly[unmapped.?].address, session.linked_asm_addresses.items[0]);

    // The selected C line's local is selectable and renamable.
    var local_index: ?usize = null;
    for (session.project.?.decompilation.?.annotations, 0..) |annotation, index| {
        if (annotation.kind == .local and std.mem.eql(u8, annotation.name, "x")) {
            local_index = index;
            break;
        }
    }
    try testing.expect(local_index != null);
    session.focus = .decompilation;
    session.decomp_cursor_line = 2;
    session.decomp_selected = .{ .line = 2, .annotation = local_index.? };
    session.beginRename();
    try testing.expect(session.renaming != null);
    try testing.expectEqual(RenameKind.variable, session.renaming.?.kind);
    try session.renaming.?.text.appendSlice(allocator, "count");
    session.applyRename();
    try testing.expectEqualStrings("count", session.project.?.variableName(main_address, "x", null).?);

    // Right-click targets: the return type offers Change type, the function
    // name offers Rename function.
    session.decomp_scroll = 0;
    const cell = decompCellWidth(session.options.font_px);
    const menu_y = split.decomp_y + asmRowsTop(session.options.font_px) + asmLineHeight(session.options.font_px) * 0.5;
    session.openContextMenu(1280, 800, split.decomp_x + 12 + cell * 1.0, menu_y);
    try testing.expect(session.context_menu != null);
    var change_found = false;
    for (session.context_menu.?.actions[0..session.context_menu.?.count]) |action| {
        if (action == .change_type) change_found = true;
    }
    try testing.expect(change_found);
    session.closeContextMenu();
    session.openContextMenu(1280, 800, split.decomp_x + 12 + cell * 4.5, menu_y);
    try testing.expect(session.context_menu != null);
    try testing.expectEqual(ContextAction.rename, session.context_menu.?.actions[0]);
    try testing.expectEqualStrings("Rename function", session.context_menu.?.labels[0]);
    session.closeContextMenu();

    // A valid type replaces the rendered spelling; nonsense keeps the editor
    // open and changes nothing.
    session.startRenameState(.type, 0, null, 0, "int");
    try session.renaming.?.text.appendSlice(allocator, "uint32_t");
    session.applyRename();
    try testing.expectEqualStrings("uint32_t", session.project.?.typeName("int").?);
    var rendered: std.ArrayList(u8) = .empty;
    defer rendered.deinit(allocator);
    var spans: std.ArrayList(LineSpan) = .empty;
    defer spans.deinit(allocator);
    try session.renderDecompLine(allocator, 0, &rendered, &spans);
    try testing.expect(std.mem.indexOf(u8, rendered.items, "uint32_t main()") != null);
    session.startRenameState(.type, 0, null, 0, "uint32_t");
    try session.renaming.?.text.appendSlice(allocator, "int x");
    session.applyRename();
    try testing.expect(session.renaming != null);
    session.cancelRename();

    // Right-clicking the rendered local opens Rename variable; keyboard
    // typing replaces the selected original and Enter commits it.
    var local_rendered: std.ArrayList(u8) = .empty;
    defer local_rendered.deinit(allocator);
    var local_spans: std.ArrayList(LineSpan) = .empty;
    defer local_spans.deinit(allocator);
    session.decomp_scroll = 0;
    try session.renderDecompLine(allocator, 2, &local_rendered, &local_spans);
    try testing.expect(local_spans.items.len > 0);
    const local_x = split.decomp_x + 12 + @as(f32, @floatFromInt(local_spans.items[0].start + 1)) * cell;
    const local_y = split.decomp_y + asmRowsTop(session.options.font_px) + asmLineHeight(session.options.font_px) * 2.5;
    session.openContextMenu(1280, 800, local_x, local_y);
    try testing.expect(session.context_menu != null);
    try testing.expectEqual(ContextAction.rename, session.context_menu.?.actions[0]);
    try testing.expectEqualStrings("Rename variable", session.context_menu.?.labels[0]);
    // The menu opens under the pointer; its padding must hit no row, not a
    // negative one (usize conversion used to abort the process).
    const opened = session.context_menu.?;
    try testing.expectEqual(@as(?usize, null), session.contextRowAt(opened.x + 5, opened.y + 1));
    try testing.expectEqual(@as(?usize, 0), session.contextRowAt(opened.x + 5, opened.y + 5));
    // Same sweep at the Session level: the menu's whole rect (padding, rows,
    // border) must answer null or a row that exists.
    var sy: f32 = opened.y - 10;
    while (sy <= opened.y + opened.h + 10) : (sy += 0.5) {
        var sx: f32 = opened.x - 10;
        while (sx <= opened.x + opened.w + 10) : (sx += 7.5) {
            if (session.contextRowAt(sx, sy)) |row| try testing.expect(row < session.context_menu.?.count);
        }
    }
    session.runContextAction(0, null);
    try testing.expect(session.renaming != null);
    try testing.expectEqual(RenameKind.variable, session.renaming.?.kind);
    session.handleRenameEvent(.{ .insert_text = "total" });
    session.handleRenameEvent(.newline);
    try testing.expect(session.renaming == null);
    try testing.expectEqualStrings("total", session.project.?.variableName(main_address, "x", null).?);

    // M-x in the assembly pane reaches the same symbol rename the agent uses.
    session.focus = .assembly;
    session.selection_address = main_address;
    session.selection_library = null;
    session.beginRename();
    try session.renaming.?.text.appendSlice(allocator, "agent_main");
    session.applyRename();
    try testing.expect(session.project.?.findSymbol("agent_main") != null);
    try testing.expectEqualStrings("agent_main", session.project.?.assembly_label);

    // `d` on a decompiler token jumps to that symbol's address.
    const packet = session.project.?.findSymbol("packet_parse").?;
    const definition_json = try std.fmt.allocPrint(allocator,
        \\{{"code":"int main()\n{{\n  return packet_parse();\n}}\n","annotations":[
        \\{{"start":10,"end":22,"type":"function_name","name":"sym.packet_parse","offset":{d}}}]}}
    , .{packet.address});
    defer allocator.free(definition_json);
    var definition = try model.parseDecompilation(allocator, definition_json);
    session.project.?.setDecompilation(main_address, definition);
    definition = .{};
    session.focus = .decompilation;
    session.decomp_cursor_line = 2;
    session.decomp_selected = .{ .line = 2, .annotation = 0 };
    try testing.expect(session.handleDecompCommand("d"));
    try testing.expectEqual(packet.address, session.selection_address);
    try testing.expectEqual(@as(?u64, packet.address), session.asm_focus_address);

    // Several cross references open the picker; accepting one jumps to the
    // caller and reveals the exact call instruction.
    const xrefs = try allocator.alloc(model.Xref, 2);
    xrefs[0] = .{
        .from = main_address + 0x10,
        .kind = try allocator.dupe(u8, "CALL"),
        .opcode = try allocator.dupe(u8, "call packet_parse"),
        .function_address = main_address,
        .function_name = try allocator.dupe(u8, "main"),
        .reference = try allocator.dupe(u8, "sym.packet_parse"),
    };
    xrefs[1] = .{
        .from = main_address + 0x20,
        .kind = try allocator.dupe(u8, "CALL"),
        .opcode = try allocator.dupe(u8, "call packet_parse"),
        .function_address = main_address,
        .function_name = try allocator.dupe(u8, "main"),
        .reference = try allocator.dupe(u8, "sym.packet_parse"),
    };
    session.freeXrefs();
    session.xrefs = xrefs;
    session.xref_library = null;
    try session.openXrefPicker();
    try testing.expectEqual(PickerMode.xrefs, session.picker_mode);
    try testing.expectEqual(@as(usize, 2), session.picker.entries.items.len);
    session.picker.selected = 1;
    session.acceptPicker();
    try testing.expect(!session.picker.open);
    try testing.expectEqual(main_address, session.selection_address);
    // main's panes were parked when `d` jumped away; the revisit is a cache
    // hit, so the focus is consumed immediately instead of waiting for a
    // worker result that will never arrive.
    try testing.expectEqual(@as(?u64, null), session.asm_focus_address);
    try testing.expect(!session.decompiling);
    try testing.expectEqual(@as(u64, main_address), session.project.?.decompilation_address);
    try testing.expect(session.project.?.decompilation != null);
    try waitSessionAssembly(&session);
    for (session.project.?.assembly, 0..) |line, index| {
        if (line.address != main_address + 0x20) continue;
        try testing.expectEqual(index -| 2, session.asm_scroll);
        break;
    }
    // Without a C view there is nothing to link: assembly clicks stay plain.
    session.project.?.clearDecompilation();
    session.refreshLinkedAsmAddresses();
    try testing.expectEqual(@as(usize, 0), session.linked_asm_addresses.items.len);
}

test "jump history restores the clicked decompiler line" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const fixture = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(fixture);
    support.clearLocalMeta(io, allocator, fixture);
    defer support.clearLocalMeta(io, allocator, fixture);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir_buffer[0..len]});
    defer allocator.free(config);
    const socket_path = try std.fmt.allocPrint(allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer allocator.free(socket_path);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");

    var session = try Session.init(allocator, io, .{ .control_path = socket_path });
    defer session.deinit();
    try session.openBinary(fixture);
    try waitSessionAnalysis(&session);
    const main_address = session.project.?.findSymbol("main").?.address;
    const packet = session.project.?.findSymbol("packet_parse").?;

    const json = try std.fmt.allocPrint(allocator,
        \\{{"code":"int main()\n{{\n  int x;\n  x = helper();\n}}\n","annotations":[
        \\{{"start":4,"end":8,"type":"function_name","name":"sym.main","offset":{d}}},
        \\{{"start":19,"end":20,"type":"local_variable","name":"x"}}]}}
    , .{main_address});
    defer allocator.free(json);
    var decompilation = try model.parseDecompilation(allocator, json);
    session.project.?.setDecompilation(main_address, decompilation);
    decompilation = .{};
    session.selection_address = main_address;
    session.selection_library = null;
    session.decomp_cursor_line = 3;
    session.decomp_selected = .{ .line = 3, .annotation = 1 };

    // Leaving the function records the clicked line on its history entry.
    session.jumpTo(packet, true);
    try testing.expectEqual(@as(?usize, 3), session.history.items.items[0].decomp_line);
    try testing.expectEqual(@as(?usize, 1), session.history.items.items[0].decomp_annotation);

    // C-o returns to main and restores the line and token.
    session.historyBack();
    try testing.expectEqual(main_address, session.selection_address);
    try testing.expectEqual(@as(?usize, 3), session.decomp_cursor_line);
    try testing.expectEqual(@as(?usize, 1), session.decomp_selected.?.annotation);
}

test "sidebar tabs and the live filter drive symbols and strings" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const fixture = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(fixture);
    support.clearLocalMeta(io, allocator, fixture);
    defer support.clearLocalMeta(io, allocator, fixture);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir_buffer[0..len]});
    defer allocator.free(config);
    const socket_path = try std.fmt.allocPrint(allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer allocator.free(socket_path);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");

    var session = try Session.init(allocator, io, .{ .control_path = socket_path });
    defer session.deinit();
    try session.openBinary(fixture);
    try waitSessionAnalysis(&session);

    // Typing filters immediately: there is no focus click to make first.
    session.appendFilter("packet");
    try testing.expectEqualStrings("packet", session.filter.items);
    try testing.expect(session.rows.items.len > 0);
    for (session.rows.items) |row| {
        try testing.expect(row.kind == .app_symbol or row.kind == .library_symbol);
        try testing.expect(model.containsIgnoreCase(row.name, "packet"));
    }
    session.backspaceFilter();
    try testing.expectEqualStrings("packe", session.filter.items);
    session.clearFilter();
    try testing.expectEqual(@as(usize, 0), session.filter.items.len);
    try testing.expect(session.rows.items.len >= session.project.?.app_symbols.len);

    // Right-clicking a symbol offers its call chain, a return-value trace and
    // both address forms with the value on the row; hover reveals none.
    const first_symbol = session.rows.items[0];
    try testing.expectEqual(RowKind.app_symbol, first_symbol.kind);
    try testing.expect(first_symbol.address != 0);
    const relative = first_symbol.address / 2;
    session.project.?.image_base = first_symbol.address - relative;
    const row_y = sidebarRowsTop(16) + 1;
    session.openContextMenu(1280, 800, 40, row_y);
    try testing.expect(session.context_menu != null);
    const menu = session.context_menu.?;
    try testing.expectEqual(@as(u8, 4), menu.count);
    try testing.expectEqual(ContextAction.call_chain, menu.actions[0]);
    try testing.expectEqual(first_symbol.address, menu.chain_target.?.address);
    try testing.expectEqual(ContextAction.trace, menu.actions[1]);
    try testing.expect(menu.trace_target.?.seed.kind == .result);
    try testing.expectEqual(first_symbol.address, menu.trace_target.?.seed.value);
    try testing.expectEqual(ContextAction.copy_relative_address, menu.actions[2]);
    try testing.expectEqual(ContextAction.copy_absolute_address, menu.actions[3]);
    try testing.expectEqualStrings("Copy relative address", menu.labels[2]);
    try testing.expectEqualStrings("Copy absolute address", menu.labels[3]);
    try testing.expectEqual(@as(?u64, relative), menu.addresses[2]);
    try testing.expectEqual(@as(?u64, first_symbol.address), menu.addresses[3]);
    try testing.expect(menu.w > 160);
    session.closeContextMenu();
    session.project.?.image_base = 0;

    // A right-click on a non-address row (the libraries folder) is inert.
    var folder_y: ?f32 = null;
    for (session.rows.items, 0..) |row, index| {
        if (row.kind != .library) continue;
        folder_y = sidebarRowsTop(16) + lineHeight(16) * @as(f32, @floatFromInt(index - session.row_scroll)) + 1;
        break;
    }
    if (folder_y) |y| {
        session.openContextMenu(1280, 800, 40, y);
        try testing.expect(session.context_menu == null);
    }

    // The strings tab reuses the same field to filter string text.
    session.switchTab(.strings);
    try testing.expectEqual(@as(usize, session.project.?.strings.len), session.rows.items.len);
    try testing.expectEqual(RowKind.string_entry, session.rows.items[0].kind);
    session.appendFilter("hello");
    try testing.expect(session.rows.items.len >= 1);
    for (session.rows.items) |row| {
        try testing.expectEqual(RowKind.string_entry, row.kind);
        try testing.expect(model.containsIgnoreCase(row.name, "hello"));
    }
    // Enter on a string keeps the row selected; there are no strings in code.
    session.activateRow(session.cursor_row);
    try testing.expectEqual(RowKind.string_entry, session.rows.items[session.cursor_row].kind);

    // Tab geometry matches the two labels, and misses outside them.
    const first = sidebarTabRect(0, 16);
    const second = sidebarTabRect(1, 16);
    try testing.expectEqual(@as(?SidebarTab, .symbols), sidebarTabAt(16, first.x + 2, first.y + 2));
    try testing.expectEqual(@as(?SidebarTab, .strings), sidebarTabAt(16, second.x + 2, second.y + 2));
    try testing.expect(sidebarTabAt(16, 2, 2) == null);
}

test "content pane focus keeps typing out of the sidebar filter" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const fixture = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(fixture);
    support.clearLocalMeta(io, allocator, fixture);
    defer support.clearLocalMeta(io, allocator, fixture);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir_buffer[0..len]});
    defer allocator.free(config);
    const socket_path = try std.fmt.allocPrint(allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer allocator.free(socket_path);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");

    var session = try Session.init(allocator, io, .{ .control_path = socket_path });
    defer session.deinit();
    try session.openBinary(fixture);
    try waitSessionAnalysis(&session);
    try testing.expectEqual(Focus.sidebar, session.focus);

    session.typeText("packet");
    try testing.expectEqualStrings("packet", session.filter.items);

    // A click on the C pane moves typing there; ordinary letters can no
    // longer edit the sidebar query behind the user's back.
    session.focus = .decompilation;
    session.typeText("z");
    session.typeText("more");
    try testing.expectEqualStrings("packet", session.filter.items);

    // The assembly pane takes the text too and has no commands to run.
    session.focus = .assembly;
    session.typeText("q");
    try testing.expectEqualStrings("packet", session.filter.items);

    // Returning to the sidebar restores live filtering.
    session.focus = .sidebar;
    session.typeText("z");
    try testing.expectEqualStrings("packetz", session.filter.items);
}

test "re-clicking the open symbol keeps its panes" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const fixture = try support.requireFixture(allocator, "demo_debug");
    defer allocator.free(fixture);
    support.clearLocalMeta(io, allocator, fixture);
    defer support.clearLocalMeta(io, allocator, fixture);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &dir_buffer);
    const config = try std.fmt.allocPrint(allocator, "{s}/re", .{dir_buffer[0..len]});
    defer allocator.free(config);
    const socket_path = try std.fmt.allocPrint(allocator, "{s}/control.sock", .{dir_buffer[0..len]});
    defer allocator.free(socket_path);
    support.setEnv("NITRO_RE_CONFIG", config);
    defer support.unsetEnv("NITRO_RE_CONFIG");

    var session = try Session.init(allocator, io, .{ .control_path = socket_path });
    defer session.deinit();
    try session.openBinary(fixture);
    try waitSessionAnalysis(&session);
    try waitSessionAssembly(&session);

    // Startup selects `main`; settle it as a fully loaded function.
    const main = session.project.?.findSymbol("main").?;
    try testing.expectEqual(main.address, session.selection_address);
    var decompilation = try model.parseDecompilation(allocator, "{\"code\":\"int main() {}\",\"annotations\":[]}");
    session.project.?.setDecompilation(main.address, decompilation);
    decompilation = .{};
    session.decompiling = false;
    const row = session.findRowFor(main).?;
    const disasm_token = session.disasm_token;
    const decomp_token = session.decomp_token;

    session.activateRow(row);

    try testing.expectEqual(disasm_token, session.disasm_token);
    try testing.expectEqual(decomp_token, session.decomp_token);
    try testing.expectEqual(main.address, session.project.?.decompilation_address);
    try testing.expect(!session.decompiling);
}

test "text panes preserve UTF-8 positions, focused keys, type edits and async selection" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var session = Session{
        .allocator = allocator,
        .io = io,
        .options = .{ .control = false },
        .cwd = try allocator.dupeSentinel(u8, "/tmp", 0),
        .picker = picker_mod.Picker.init(allocator),
        .analysis = try analysis.Worker.create(allocator, io, null),
        .history = model.History.init(allocator),
    };
    defer session.deinit();
    session.mode = .project;
    session.project = try model.Project.init(allocator, "/tmp/nitro-re-ui-test");
    const address: u64 = 0x7fff123456789abc;
    session.selection_address = address;
    const lines = try allocator.alloc(model.AsmLine, 1);
    lines[0] = .{ .address = address, .text = try allocator.dupe(u8, "mov é") };
    try session.project.?.setAssembly("synthetic", address, lines);
    session.project.?.setDecompilation(address, try model.parseDecompilation(allocator,
        \\{"code":"/*é*/ int x;\nint main()\n","annotations":[{"start":11,"end":12,"type":"local_variable","name":"x"}]}
    ));
    const split = session.layout.contentSplit(16, 1280, 800);
    const cell = decompCellWidth(16);
    const text_x = split.decomp_x + 12;
    const row_y = asmRowsTop(16) + asmLineHeight(16) * 0.5;
    try testing.expectEqual(@as(usize, 2), session.decompColumnAt(split, 0, text_x + cell * 2.5));
    try testing.expectEqual(@as(usize, 4), session.decompColumnAt(split, 0, text_x + cell * 3.5));
    try testing.expectEqual(@as(?usize, 0), session.decompTokenAt(split, 0, text_x + cell * 10.5));
    session.selectRange(.decompilation, 0, 2, 4);
    var copied: std.ArrayList(u8) = .empty;
    defer copied.deinit(allocator);
    try session.appendSelectionText(&copied);
    try testing.expectEqualStrings("é", copied.items);
    try testing.expectEqual(@as(usize, 24), session.asmColumnAt(0, split.asm_x + cell * 23.5, split));
    session.selectRange(.assembly, 0, 22, 24);
    copied.clearRetainingCapacity();
    try session.appendSelectionText(&copied);
    try testing.expectEqualStrings("é", copied.items);

    // A replacement with spaces remains one editable type, including on revisit.
    try session.project.?.putTypeRename("int", "unsigned long");
    session.openContextMenu(1280, 800, text_x + cell * 16.5, row_y);
    try testing.expectEqualStrings("unsigned long", session.context_menu.?.type_name.?);
    session.runContextAction(0, null);
    session.handleRenameEvent(.{ .insert_text = "uint64_t" });
    session.handleRenameEvent(.newline);
    try testing.expectEqualStrings("uint64_t", session.project.?.typeName("int").?);
    try testing.expect(session.selection == null);

    // Deleting the replacement must not resurrect the fully selected old value.
    session.startRenameState(.variable, 0, null, address, "x");
    session.handleRenameEvent(.{ .insert_text = "é" });
    session.handleRenameEvent(.backspace);
    try testing.expect(session.renaming.?.edited);
    try testing.expectEqual(@as(usize, 0), session.renaming.?.text.items.len);
    session.handleRenameEvent(.newline);
    try testing.expect(session.renaming == null);
    try testing.expect(session.project.?.variableName(address, "x", null) == null);
    session.startRenameState(.type, 0, null, 0, "int");
    session.handleRenameEvent(.newline);
    try testing.expect(session.renaming == null);

    var window: platform_mod.Window = undefined; // These keys must not consult the pointer/window.
    session.focus = .decompilation;
    session.pointer = .{ split.asm_x, row_y };
    session.asm_scroll = 7;
    session.decomp_scroll = 5;
    session.handleEvent(.cursor_home, &window);
    try testing.expectEqual(@as(usize, 0), session.decomp_scroll);
    try testing.expectEqual(@as(usize, 7), session.asm_scroll);
    session.focus = .assembly;
    session.pointer = .{ text_x, row_y };
    session.decomp_scroll = 5;
    session.handleEvent(.cursor_home, &window);
    try testing.expectEqual(@as(usize, 0), session.asm_scroll);
    try testing.expectEqual(@as(usize, 5), session.decomp_scroll);
    session.focus = .sidebar;
    session.handleEvent(.scroll_half_page_up, &window);
    try testing.expectEqual(@as(usize, 5), session.decomp_scroll);

    // A click made while Ghidra is working survives the late C result.
    session.project.?.clearDecompilation();
    session.focus = .assembly;
    session.selectAssemblyLine(1280, 800, split.asm_x + 5, row_y);
    session.project.?.setDecompilation(address, try model.parseDecompilation(allocator,
        \\{"code":"return 0;\n","annotations":[{"start":0,"end":9,"type":"offset","offset":9223110577876409020}]}
    ));
    session.decompilationArrived();
    try testing.expectEqual(@as(?usize, 0), session.decomp_cursor_line);
    try testing.expectEqual(address, session.linked_asm_addresses.items[0]);
    session.decomp_selected = .{ .line = 0, .annotation = 0 };
    session.pending_decomp_line = 0;
    session.pending_decomp_annotation = null;
    session.applyPendingDecompPosition();
    try testing.expect(session.decomp_selected == null);

    // Decompiled data/synthetic functions have no nm row, but still belong in history.
    const synthetic = model.Target{ .raw_name = "synthetic", .display_name = "synthetic", .address = address, .size = 1, .library_index = null };
    try session.history.record(synthetic);
    session.project.?.stashPanes(.{ .address = address, .library = null });
    const other = model.Target{ .raw_name = "other", .display_name = "other", .address = 0x2000, .size = 1, .library_index = null };
    try session.history.record(other);
    session.selection_address = other.address;
    _ = session.applyAssemblyExtent(std.math.maxInt(u64) - 1, 16);
    try testing.expectEqual(std.math.maxInt(u64), session.asm_end);
    session.historyBack();
    try testing.expectEqual(address, session.selection_address);
    try testing.expectEqualStrings("synthetic", session.project.?.assembly_label);
    try testing.expect(session.project.?.decompilation != null);
    try testing.expect(!session.disassembling and !session.decompiling);

    session.selecting = true;
    session.dragging_divider = .content;
    session.layout.decomp_bottom.drag_offset = 2;
    session.cancelPointerGesture();
    try testing.expect(!session.selecting);
    try testing.expect(session.dragging_divider == null);
    try testing.expect(session.layout.decomp_bottom.drag_offset == null);
    var message: [513]u8 = @splat('x');
    message[511] = 0xc3;
    message[512] = 0xa9;
    session.setStatus(false, &message);
    try testing.expectEqual(@as(usize, 511), session.status_len);
    try testing.expect(std.unicode.utf8ValidateSlice(session.statusText()));
}

test "selection cells and rendered syntax share UTF-8 and tab advances" {
    const allocator = testing.allocator;
    const font_bytes = try framework_mod.default_font.read(allocator, testing.io, null);
    defer allocator.free(font_bytes);
    var font = try outline_mod.Font.init(allocator, font_bytes, 16);
    defer font.deinit();
    var project = try model.Project.init(allocator, "/tmp/nitro-re-grid-test");
    defer project.deinit();
    try project.putTypeRename("unsigned", "uint64_t");
    var rendered: std.ArrayList(u8) = .empty;
    defer rendered.deinit(allocator);
    try project.appendRenamedCode(allocator, &rendered, "unsigned\té int");
    const end_cell = textCellAt(rendered.items, rendered.items.len);
    try testing.expectEqual(rendered.items.len, byteColumnAt(rendered.items, end_cell));
    try testing.expectEqual(@as(usize, 8), byteColumnAt(rendered.items, 9));
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var batcher = batcher_mod.Batcher.init(arena.allocator());
    defer batcher.deinit();
    const width = try drawCodeText(arena.allocator(), &batcher, &font, &project, "unsigned\té int", 0, 30, 0);
    try testing.expectApproxEqAbs(@as(f32, @floatFromInt(end_cell)) * decompCellWidth(16), width, 0.01);
    for ([_]u32{ 8, 16, 48, 96 }) |font_px| {
        const split = (PaneLayout{}).contentSplit(font_px, 760, 180);
        try testing.expect(split.asm_bottom <= split.decomp_y);
        try testing.expect(split.decomp_y + split.decomp_h <= 180);
    }
}

test "UI metadata preserves image scopes and displays asynchronous save failures" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &directory);
    var session = Session{
        .allocator = allocator,
        .io = io,
        .options = .{ .control = false },
        .cwd = try allocator.dupeSentinel(u8, directory[0..length], 0),
        .picker = picker_mod.Picker.init(allocator),
        .analysis = try analysis.Worker.create(allocator, io, null),
        .history = model.History.init(allocator),
    };
    defer session.deinit();
    session.project = try model.Project.init(allocator, "/tmp/nitro-re-metadata-test");
    const libraries = try allocator.alloc(model.Library, 1);
    libraries[0] = .{
        .name = try allocator.dupe(u8, "libx"),
        .path = try allocator.dupe(u8, "/tmp/libx.so"),
        .symbols = try model.parseNm(allocator, "0000000000001000 0000000000000010 T library_func\n"),
    };
    session.project.?.adopt(try model.parseNm(allocator, "0000000000001000 0000000000000010 T main_func\n"), libraries);
    session.selection_address = 0x1000;
    session.selection_library = 0;
    session.beginRename();
    try testing.expectEqual(@as(?usize, 0), session.renaming.?.library);
    try testing.expectEqualStrings("library_func", session.renaming.?.original);
    session.cancelRename();
    const reply = session.handleControl("{\"cmd\":\"decompile\"}");
    defer allocator.free(reply);
    var decoded_reply = try parseReply(allocator, reply);
    defer decoded_reply.deinit();
    try testing.expectEqualStrings("library_func", decoded_reply.value.object.get("name").?.string);
    try testing.expectEqualStrings("libx.so", decoded_reply.value.object.get("library").?.string);
    try session.project.?.putAddressRename(0x1000, "main_data", null);
    try session.project.?.putAddressRename(0x1000, "library_data", 0);
    try session.project.?.putVariableRename(0x1000, "x", "main_x", null);
    try session.project.?.putVariableRename(0x1000, "x", "library_x", 0);
    session.meta_path = try std.fs.path.join(allocator, &.{ directory[0..length], "registry.json" });
    session.local_meta_path = try std.fs.path.join(allocator, &.{ directory[0..length], "local.json" });
    try session.persistMeta();
    try support.waitForPath(io, session.local_meta_path.?, 2_000);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, session.local_meta_path.?, allocator, .limited(projects.max_meta_bytes));
    defer allocator.free(bytes);
    var parsed = try projects.decodeLocal(allocator, bytes);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.addresses.len);
    try testing.expectEqual(@as(usize, 2), parsed.value.variables.len);
    try testing.expect(parsed.value.addresses[0].library == null);
    try testing.expectEqualStrings("libx.so", parsed.value.addresses[1].library.?);
    try testing.expect(parsed.value.variables[0].library == null);
    try testing.expectEqualStrings("libx.so", parsed.value.variables[1].library.?);
    allocator.free(session.meta_path.?);
    session.meta_path = try allocator.dupe(u8, directory[0..length]); // A directory cannot be replaced by the save file.
    try session.persistMeta();
    for (0..2_000) |_| {
        session.pollAnalysis();
        if (session.status_error) break;
        std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    try testing.expect(session.status_error);
    try testing.expectEqualStrings("Project save failed; changes remain in memory", session.statusText());
}
