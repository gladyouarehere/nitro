//! editor/run — interactive view, latency overlay, and durable file sessions.
//!
//! Owns the real window loop: generic window -> editor input adapter ->
//! headless harness -> per-frame arena layout -> quad batch -> Vulkan present,
//! plus the honest latency overlay. File-backed sessions feed immutable rope
//! snapshots to the persistence worker; the frame thread only queues snapshots and drains
//! acknowledgements. Motion is presentation-only: critically damped springs
//! animate document scroll and caret geometry here without entering the
//! deterministic editor core.
//!
//! ---------------------------------------------------------------------------
//! Frame loop
//! ---------------------------------------------------------------------------
//! 1. input.pump: generic window events -> harness input events through the
//!    editor keymap (text bytes copied into `text_buf`; insert events borrow
//!    slices of it until applied).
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
//! 8. IME: platform.composition().text is drawn from the same animated caret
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
const zig_builtin = @import("builtin");
const platform_mod = @import("input.zig");
const pacing = @import("../framework/pacing.zig");
const time_c = @import("c_time");
const renderer_mod = @import("../gpu/root.zig");
const batcher_mod = @import("../ui/batcher.zig");
const capture_mod = @import("../gpu/capture.zig");
const picker_mod = @import("picker.zig");
const lsp_completion_mod = @import("lsp_completion.zig");
const commands_mod = @import("commands.zig");
const modal_mod = @import("modal.zig");
const find_mod = @import("find.zig");
const palette_mod = @import("palette.zig");
const tags_mod = @import("tags.zig");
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
const ui_preferences = @import("ui_preferences.zig");
const ghost_mod = @import("ghost.zig");
const state_mod = @import("state.zig");
const document_mod = @import("document.zig");
const notebook_mod = @import("notebook.zig");
const notebook_session_mod = @import("notebook_session.zig");
const notebook_view_mod = @import("notebook_view.zig");
const notebook_canvas_mod = @import("notebook_canvas.zig");
const notebook_lsp_mod = @import("notebook_lsp.zig");
const markdown_view = @import("markdown_view.zig");
const ai_client_mod = @import("../ai/client.zig");
const ai_protocol = @import("../ai/protocol.zig");
const panes_mod = @import("panes.zig");
const session_mod = @import("session.zig");
const file_tree_mod = @import("file_tree.zig");
const tree_context_mod = @import("tree_context.zig");
const tree_style = @import("tree_style.zig");
const surface_scroll = @import("surface_scroll.zig");
const terminal_mod = @import("terminal.zig");
const terminal_runtime_mod = if (@import("builtin").os.tag == .windows)
    @import("terminal_runtime_windows.zig")
else
    @import("terminal_runtime.zig");
const project_context_mod = @import("project_context.zig");
const python_env_mod = @import("python_env.zig");
const python_tools_mod = @import("python_tools.zig");
const go_tools_mod = @import("go_tools.zig");
const grammar_tools_mod = @import("grammar_tools.zig");
const language_support_mod = @import("language_support.zig");
const python_modules_mod = @import("python_modules.zig");
const python_indent_mod = @import("python_indent.zig");
const remote_workspace_mod = @import("remote_workspace.zig");
const agent_chat_mod = @import("agent_chat.zig");

const WorkspaceChrome = struct {
    initialized: bool = false,
    tree_visible: bool = true,
    tree_focused: bool = false,
    terminal_tab: ?usize = null,
    terminal_visible: bool = false,
    terminal_focused: bool = false,
    chat_visible: bool = false,
    /// One independent text scale per pane kind. A zero slot means the
    /// workspace has not been initialized yet and inherits the session base.
    pane_font_px: [4]f32 = .{ 0, 0, 0, 0 },
    /// Shared tabs, status, tree chrome, and overlays change only with the
    /// workspace-wide (Shift+Ctrl) scale, never with a pane-local zoom.
    chrome_font_px: f32 = 0,
    /// Width of the file-tree pane in drawable pixels. Zero inherits the
    /// session's bounded automatic width until the first tree scan completes.
    tree_width_px: f32 = 0,
    tree_width_manual: bool = false,
    terminal_height_px: f32 = 184,
    chat_width_px: f32 = 320,
    tree_scroll: surface_scroll.Scroll = .{},
    chat_scroll: surface_scroll.Scroll = .{},
};

fn restoreWorkspacePreferences(slot: *WorkspaceChrome, saved: ui_preferences.Workspace, base: f32, restore_fonts: bool) void {
    if (!saved.configured) return;
    slot.initialized = true;
    if (restore_fonts) {
        for (&slot.pane_font_px, saved.font_scale) |*px, scale| px.* = std.math.clamp(base * scale, min_font_px, max_font_px);
        slot.chrome_font_px = std.math.clamp(base * saved.chrome_scale, min_font_px, max_font_px);
    }
    slot.tree_visible = saved.tree_visible;
    slot.tree_width_manual = saved.tree_width != null;
    slot.tree_width_px = saved.tree_width orelse 0;
    slot.terminal_height_px = saved.terminal_height;
    slot.chat_width_px = saved.chat_width;
}

fn currentUIPreferences(slots: []const WorkspaceChrome, active: usize, tree: *const file_tree_mod.FileTree, tree_width: f32, base: f32, modal: bool, modal_default: bool) ui_preferences.Preferences {
    var p = ui_preferences.Preferences{ .active_workspace = active, .modal = modal, .modal_default = modal_default };
    for (slots, &p.workspaces, 0..) |slot, *saved, i| {
        saved.configured = slot.initialized;
        if (!slot.initialized) continue;
        for (slot.pane_font_px, &saved.font_scale) |px, *scale| scale.* = if (px > 0) px / base else 1;
        saved.chrome_scale = if (slot.chrome_font_px > 0) slot.chrome_font_px / base else 1;
        saved.tree_visible = if (i == active) tree.isVisible() else slot.tree_visible;
        saved.tree_width = if (slot.tree_width_manual) (if (i == active) tree_width else slot.tree_width_px) else null;
        saved.terminal_height = slot.terminal_height_px;
        saved.chat_width = slot.chat_width_px;
    }
    return p;
}

const tree_scan_mod = @import("file_tree_scan.zig");

const TreeHistory = struct {
    allocator: std.mem.Allocator,
    paths: std.ArrayList([]u8) = .empty,
    index: usize = 0,

    fn init(allocator: std.mem.Allocator, initial: []const u8) !TreeHistory {
        var self = TreeHistory{ .allocator = allocator };
        errdefer self.deinit();
        const owned = try allocator.dupe(u8, initial);
        errdefer allocator.free(owned);
        try self.paths.append(allocator, owned);
        return self;
    }

    fn deinit(self: *TreeHistory) void {
        for (self.paths.items) |path| self.allocator.free(path);
        self.paths.deinit(self.allocator);
    }

    fn current(self: *const TreeHistory) []const u8 {
        return self.paths.items[self.index];
    }

    fn canForward(self: *const TreeHistory) bool {
        return self.index + 1 < self.paths.items.len;
    }

    fn canBack(self: *const TreeHistory) bool {
        const path = self.current();
        const parent = std.fs.path.dirname(path) orelse return false;
        return !std.mem.eql(u8, parent, path);
    }

    fn push(self: *TreeHistory, path: []const u8) !void {
        while (self.paths.items.len > self.index + 1) {
            self.allocator.free(self.paths.pop().?);
        }
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.paths.append(self.allocator, owned);
        self.index = self.paths.items.len - 1;
    }

    fn back(self: *TreeHistory) bool {
        const current_path = self.current();
        const parent = std.fs.path.dirname(current_path) orelse return false;
        if (std.mem.eql(u8, parent, current_path)) return false;
        if (self.index > 0 and std.mem.eql(u8, self.paths.items[self.index - 1], parent)) {
            self.index -= 1;
            return true;
        }
        const owned = self.allocator.dupe(u8, parent) catch return false;
        self.paths.insert(self.allocator, self.index, owned) catch {
            self.allocator.free(owned);
            return false;
        };
        return true;
    }

    fn forward(self: *TreeHistory) bool {
        if (!self.canForward()) return false;
        self.index += 1;
        return true;
    }
};

/// The buffer picker is also a history navigator. Slots are stable for the
/// lifetime of a session, so this remains correct while the visible buffer
/// array is reordered every time a file is activated.
const BufferHistory = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(usize) = .empty,
    index: usize = 0,

    fn init(allocator: std.mem.Allocator, initial: usize) !BufferHistory {
        var self = BufferHistory{ .allocator = allocator };
        try self.slots.append(allocator, initial);
        return self;
    }

    fn deinit(self: *BufferHistory) void {
        self.slots.deinit(self.allocator);
    }

    fn visit(self: *BufferHistory, slot: usize) !void {
        if (self.slots.items[self.index] == slot) return;
        while (self.slots.items.len > self.index + 1) _ = self.slots.pop();
        try self.slots.append(self.allocator, slot);
        self.index = self.slots.items.len - 1;
    }

    fn previous(self: *BufferHistory) ?usize {
        if (self.index == 0) return null;
        self.index -= 1;
        return self.slots.items[self.index];
    }

    fn next(self: *BufferHistory) ?usize {
        if (self.index + 1 >= self.slots.items.len) return null;
        self.index += 1;
        return self.slots.items[self.index];
    }

    fn remove(self: *BufferHistory, slot: usize) void {
        const old_index = self.index;
        var new_index: ?usize = null;
        var write: usize = 0;
        for (self.slots.items, 0..) |value, old| {
            if (value == slot) continue;
            if (old == old_index) new_index = write;
            self.slots.items[write] = value;
            write += 1;
        }
        self.slots.shrinkRetainingCapacity(write);
        if (write == 0) {
            self.slots.append(self.allocator, slot) catch return;
            self.index = 0;
        } else if (new_index) |value| {
            self.index = value;
        } else {
            self.index = @min(old_index -| 1, write - 1);
        }
    }
};

/// Recent remote targets are kept separately from the tree's directory
/// history. SSH and Docker have different target grammars, so sharing one
/// list would make Ctrl-P surface entries that the active tile cannot accept.
const RemoteHistory = struct {
    allocator: std.mem.Allocator,
    ssh: std.ArrayList([]u8) = .empty,
    docker: std.ArrayList([]u8) = .empty,

    fn deinit(self: *RemoteHistory) void {
        for (self.ssh.items) |item| self.allocator.free(item);
        for (self.docker.items) |item| self.allocator.free(item);
        self.ssh.deinit(self.allocator);
        self.docker.deinit(self.allocator);
    }

    fn items(self: *RemoteHistory, kind: remote_workspace_mod.Kind) *std.ArrayList([]u8) {
        return switch (kind) {
            .ssh => &self.ssh,
            .docker => &self.docker,
        };
    }

    fn itemsConst(self: *const RemoteHistory, kind: remote_workspace_mod.Kind) *const std.ArrayList([]u8) {
        return switch (kind) {
            .ssh => &self.ssh,
            .docker => &self.docker,
        };
    }

    fn record(self: *RemoteHistory, kind: remote_workspace_mod.Kind, target: []const u8) !void {
        if (target.len == 0) return;
        const list = self.items(kind);
        var index: usize = 0;
        while (index < list.items.len) : (index += 1) {
            if (std.mem.eql(u8, list.items[index], target)) {
                self.allocator.free(list.orderedRemove(index));
                break;
            }
        }
        const copy = try self.allocator.dupe(u8, target);
        errdefer self.allocator.free(copy);
        try list.append(self.allocator, copy);
        if (list.items.len > remote_workspace_mod.history_capacity)
            self.allocator.free(list.orderedRemove(0));
    }

    fn latest(self: *const RemoteHistory, kind: remote_workspace_mod.Kind) ?[]const u8 {
        const list = self.itemsConst(kind);
        if (list.items.len == 0) return null;
        return list.items[list.items.len - 1];
    }

    fn latestIndex(self: *const RemoteHistory, kind: remote_workspace_mod.Kind) ?usize {
        const list = self.itemsConst(kind);
        if (list.items.len == 0) return null;
        return list.items.len - 1;
    }
};

const RemoteConnectPrompt = struct {
    kind: ?remote_workspace_mod.Kind = null,
    bytes: [remote_workspace_mod.max_request_path]u8 = undefined,
    len: usize = 0,
    failed: bool = false,
    history_index: ?usize = null,

    fn open(self: *RemoteConnectPrompt, kind: remote_workspace_mod.Kind, initial: []const u8, history_index: ?usize) void {
        self.kind = kind;
        self.len = @min(initial.len, self.bytes.len);
        @memcpy(self.bytes[0..self.len], initial[0..self.len]);
        self.failed = false;
        self.history_index = history_index;
    }

    fn close(self: *RemoteConnectPrompt) void {
        self.kind = null;
        self.len = 0;
        self.failed = false;
        self.history_index = null;
    }

    fn text(self: *const RemoteConnectPrompt) []const u8 {
        return self.bytes[0..self.len];
    }

    fn append(self: *RemoteConnectPrompt, input: []const u8) void {
        const count = @min(input.len, self.bytes.len - self.len);
        @memcpy(self.bytes[self.len..][0..count], input[0..count]);
        self.len += count;
        self.failed = false;
        self.history_index = null;
    }

    fn backspace(self: *RemoteConnectPrompt) void {
        if (self.len == 0) return;
        self.len -= 1;
        while (self.len > 0 and (self.bytes[self.len] & 0xC0) == 0x80) self.len -= 1;
        self.failed = false;
        self.history_index = null;
    }

    fn selectHistory(self: *RemoteConnectPrompt, index: usize, target: []const u8) void {
        self.len = @min(target.len, self.bytes.len);
        @memcpy(self.bytes[0..self.len], target[0..self.len]);
        self.history_index = index;
        self.failed = false;
    }

    fn previousHistory(self: *RemoteConnectPrompt, history: *const RemoteHistory) bool {
        const kind = self.kind orelse return false;
        const list = history.itemsConst(kind);
        if (list.items.len == 0) return false;
        const current = self.history_index orelse list.items.len;
        if (current == 0) return false;
        self.selectHistory(current - 1, list.items[current - 1]);
        return true;
    }

    fn nextHistory(self: *RemoteConnectPrompt, history: *const RemoteHistory) bool {
        const kind = self.kind orelse return false;
        const list = history.itemsConst(kind);
        const current = self.history_index orelse return false;
        if (current + 1 >= list.items.len) return false;
        self.selectHistory(current + 1, list.items[current + 1]);
        return true;
    }
};

fn remotePromptRect(sidebar_top: f32, row_h: f32, sidebar_w: f32) batcher_mod.Rect {
    return .{ .x = 10, .y = sidebar_top + 2 * row_h + 2, .w = @max(0, sidebar_w - 20), .h = @max(0, row_h - 4) };
}

fn remotePromptRowRect(sidebar_top: f32, row_h: f32, sidebar_w: f32) batcher_mod.Rect {
    return .{ .x = 0, .y = sidebar_top + 2 * row_h, .w = sidebar_w, .h = row_h };
}

/// A click in the prompt row stays with the input. Outside clicks release its
/// keyboard focus and continue through normal pointer routing in this frame.
fn remotePromptConsumesClick(prompt: *RemoteConnectPrompt, tree_focused: *bool, px: f32, py: f32, rect: batcher_mod.Rect) bool {
    if (pointInRect(px, py, rect)) return true;
    prompt.close();
    tree_focused.* = false;
    return false;
}

const CreatePromptKind = enum { file, directory };

/// Centered filename/directory prompt used by the file-tree toolbar and its
/// named commands. It is deliberately byte-cursor based like the terminal
/// line discipline, with all movement snapping to UTF-8 boundaries.
const CreatePrompt = struct {
    kind: ?CreatePromptKind = null,
    bytes: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,
    cursor: usize = 0,
    failed: bool = false,

    fn open(self: *CreatePrompt, kind: CreatePromptKind) void {
        self.kind = kind;
        self.len = 0;
        self.cursor = 0;
        self.failed = false;
    }

    fn close(self: *CreatePrompt) void {
        self.kind = null;
        self.len = 0;
        self.cursor = 0;
        self.failed = false;
    }

    fn text(self: *const CreatePrompt) []const u8 {
        return self.bytes[0..self.len];
    }

    fn insert(self: *CreatePrompt, input: []const u8) void {
        const count = @min(input.len, self.bytes.len - self.len);
        if (count == 0) return;
        std.mem.copyBackwards(u8, self.bytes[self.cursor + count .. self.len + count], self.bytes[self.cursor..self.len]);
        @memcpy(self.bytes[self.cursor .. self.cursor + count], input[0..count]);
        self.len += count;
        self.cursor += count;
        self.failed = false;
    }

    fn backspace(self: *CreatePrompt) void {
        if (self.cursor == 0) return;
        const start = previousUtf8Boundary(self.bytes[0..self.len], self.cursor);
        std.mem.copyForwards(u8, self.bytes[start..self.len], self.bytes[self.cursor..self.len]);
        self.len -= self.cursor - start;
        self.cursor = start;
        self.failed = false;
    }

    fn delete(self: *CreatePrompt) void {
        if (self.cursor >= self.len) return;
        const delete_end = nextUtf8Boundary(self.bytes[0..self.len], self.cursor);
        std.mem.copyForwards(u8, self.bytes[self.cursor..self.len], self.bytes[delete_end..self.len]);
        self.len -= delete_end - self.cursor;
        self.failed = false;
    }

    fn left(self: *CreatePrompt) void {
        self.cursor = previousUtf8Boundary(self.bytes[0..self.len], self.cursor);
    }

    fn right(self: *CreatePrompt) void {
        self.cursor = nextUtf8Boundary(self.bytes[0..self.len], self.cursor);
    }

    fn home(self: *CreatePrompt) void {
        self.cursor = 0;
    }

    fn end(self: *CreatePrompt) void {
        self.cursor = self.len;
    }
};

fn previousUtf8Boundary(bytes: []const u8, cursor: usize) usize {
    var at = @min(cursor, bytes.len);
    if (at > 0) at -= 1;
    while (at > 0 and (bytes[at] & 0xc0) == 0x80) at -= 1;
    return at;
}

fn nextUtf8Boundary(bytes: []const u8, cursor: usize) usize {
    var at = @min(cursor, bytes.len);
    if (at < bytes.len) {
        at += 1;
        while (at < bytes.len and (bytes[at] & 0xc0) == 0x80) at += 1;
    }
    return at;
}

/// Ctrl+E's inline instruction box. It lives in the document pane, anchored
/// under the cursor's line, and owns the keyboard until Enter or Escape.
/// Byte-cursor like CreatePrompt, but a prompt is text for the model: control
/// bytes and invalid UTF-8 are refused rather than silently carried.
const EditPrompt = struct {
    bytes: [edit_prompt_capacity]u8 = undefined,
    len: usize = 0,
    cursor: usize = 0,

    fn open(self: *EditPrompt) void {
        self.len = 0;
        self.cursor = 0;
    }

    fn close(self: *EditPrompt) void {
        self.len = 0;
        self.cursor = 0;
    }

    fn text(self: *const EditPrompt) []const u8 {
        return self.bytes[0..self.len];
    }

    fn insert(self: *EditPrompt, input: []const u8) bool {
        if (input.len == 0) return true;
        if (!std.unicode.utf8ValidateSlice(input)) return false;
        if (std.mem.indexOfAny(u8, input, "\x00\x01\x02\x03\x04\x05\x06\x07\x08\t\n\x0b\x0c\r\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1a\x1b\x1c\x1d\x1e\x1f\x7f") != null) return false;
        if (input.len > self.bytes.len - self.len) return false;
        std.mem.copyBackwards(u8, self.bytes[self.cursor + input.len .. self.len + input.len], self.bytes[self.cursor..self.len]);
        @memcpy(self.bytes[self.cursor .. self.cursor + input.len], input);
        self.len += input.len;
        self.cursor += input.len;
        return true;
    }

    fn backspace(self: *EditPrompt) void {
        if (self.cursor == 0) return;
        const start = previousUtf8Boundary(self.bytes[0..self.len], self.cursor);
        std.mem.copyForwards(u8, self.bytes[start..self.len], self.bytes[self.cursor..self.len]);
        self.len -= self.cursor - start;
        self.cursor = start;
    }

    fn delete(self: *EditPrompt) void {
        if (self.cursor >= self.len) return;
        const delete_end = nextUtf8Boundary(self.bytes[0..self.len], self.cursor);
        std.mem.copyForwards(u8, self.bytes[self.cursor..self.len], self.bytes[delete_end..self.len]);
        self.len -= delete_end - self.cursor;
    }

    fn left(self: *EditPrompt) void {
        self.cursor = previousUtf8Boundary(self.bytes[0..self.len], self.cursor);
    }

    fn right(self: *EditPrompt) void {
        self.cursor = nextUtf8Boundary(self.bytes[0..self.len], self.cursor);
    }

    fn home(self: *EditPrompt) void {
        self.cursor = 0;
    }

    fn end(self: *EditPrompt) void {
        self.cursor = self.len;
    }
};

/// Long enough for a sentence or two of instruction; the wire copies at most
/// one prompt buffer, so this also bounds a single edit request.
pub const edit_prompt_capacity: usize = 1024;

const EditPromptLayout = struct {
    dock: batcher_mod.Rect,
    panel: batcher_mod.Rect,
    model: batcher_mod.Rect,
    submit: batcher_mod.Rect,
    hint: ?batcher_mod.Rect,
    row_h: f32,
    first: usize,
    rows: usize,
    const pad = 8;

    fn init(bounds: batcher_mod.Rect, left: f32, terminal_tab: ?batcher_mod.Rect, line_h: f32, column_w: f32, choices: usize, selected: usize, reviewing: bool) ?EditPromptLayout {
        const right = bounds.x + bounds.w;
        const row_h = line_h + 4;
        const w = right - left - pad * 2;
        const submit_w = column_w * 3 + pad * 2;
        if (w < submit_w + column_w * 5 + pad * 4) return null;
        const model_w = @min(w - submit_w - pad * 3, column_w * 30 + pad * 2);
        const submit_x = left + model_w + pad * 2;
        const hint_side_x = submit_x + submit_w + pad * 2;
        const hint_side_w = left + w - hint_side_x - pad;
        const hint_inside = reviewing and hint_side_w < 19 * column_w + 54;
        const footer_width = if (reviewing and !hint_inside) hint_side_x - left + 19 * column_w + 54 else submit_x + submit_w - left;
        const bottom = @min(editDockBottom(bounds, terminal_tab, left, footer_width), editDockBottom(bounds, terminal_tab, left, w) + row_h + pad);
        const height = bottom - bounds.y - pad * 2 - line_h;
        const controls_h = row_h * 2 + pad * 2;
        if (height < controls_h) return null;
        const hint_row = hint_inside and height >= controls_h + row_h;
        const base_h = controls_h + if (hint_row) row_h else 0;
        const menu_room = @max(0, @min(height, @max(base_h, bounds.h * 0.6)) - base_h);
        const rows = @min(choices, @min(8, @as(usize, @intFromFloat(menu_room / row_h))));
        const h = base_h + row_h * @as(f32, @floatFromInt(rows));
        const y = bottom - h - pad;
        const footer_y = y + pad + row_h;
        return .{
            .dock = editDockFromTop(bounds, y - pad),
            .panel = .{ .x = left, .y = y, .w = w, .h = h },
            .model = .{ .x = left + pad, .y = footer_y, .w = model_w, .h = row_h },
            .submit = .{ .x = submit_x, .y = footer_y, .w = submit_w, .h = row_h },
            .hint = if (!reviewing) null else if (hint_row)
                .{ .x = left + pad, .y = y + h - row_h - pad, .w = w - pad * 2, .h = row_h }
            else if (!hint_inside)
                .{ .x = hint_side_x, .y = footer_y, .w = hint_side_w, .h = row_h }
            else
                null,
            .row_h = row_h,
            .first = @min(selected -| (rows / 2), choices - rows),
            .rows = rows,
        };
    }

    fn inputRect(self: EditPromptLayout) batcher_mod.Rect {
        return .{ .x = self.panel.x + pad, .y = self.panel.y + pad, .w = self.panel.w - pad * 2, .h = self.row_h };
    }

    fn modelRow(self: EditPromptLayout, row: usize) batcher_mod.Rect {
        var rect = self.model;
        rect.y += self.row_h * @as(f32, @floatFromInt(row + 1));
        return rect;
    }

    fn modelAt(self: EditPromptLayout, x: f32, y: f32) ?usize {
        for (0..self.rows) |row| {
            if (pointInRect(x, y, self.modelRow(row))) return self.first + row;
        }
        return null;
    }
};

fn editDockBottom(bounds: batcher_mod.Rect, terminal_tab: ?batcher_mod.Rect, left: f32, width: f32) f32 {
    const bottom = bounds.y + bounds.h;
    if (terminal_tab) |tab| {
        if (left < tab.x + tab.w and left + width + 8 > tab.x) return @min(bottom, tab.y);
    }
    return bottom;
}

fn editDockFromTop(bounds: batcher_mod.Rect, top: f32) batcher_mod.Rect {
    return .{ .x = bounds.x, .y = top, .w = bounds.w, .h = bounds.y + bounds.h - top };
}

fn drawEditDock(batcher: *batcher_mod.Batcher, dock: batcher_mod.Rect) void {
    batcher.quad(dock, tree_style.background);
    batcher.quad(.{ .x = dock.x, .y = dock.y, .w = dock.w, .h = 1 }, tree_style.border);
}

fn drawEditProgress(arena: std.mem.Allocator, batcher: *batcher_mod.Batcher, font: *outline_mod.Font, dock: batcher_mod.Rect, left: f32, font_px: u32, label: []const u8, now: u64) !void {
    drawEditDock(batcher, dock);
    const line_h = lineHeight(font_px);
    const radius = line_h * 0.25;
    const center_x = left + radius + 2;
    const center_y = dock.y + 6 + line_h * 0.5;
    const lead: usize = @intCast((now / grammar_spinner_step_ns) % 8);
    for (0..8) |index| {
        const angle = @as(f32, @floatFromInt(index)) * (std.math.tau / 8.0);
        const trail = (lead + 8 - index) % 8;
        const color = scaledColor(tree_style.accent, 1.0 - @as(f32, @floatFromInt(trail)) * 0.1);
        tree_style.rounded(batcher, .{ .x = center_x + @cos(angle) * radius - 1.5, .y = center_y + @sin(angle) * radius - 1.5, .w = 3, .h = 3 }, color);
    }
    try drawTreeLabel(arena, batcher, font, label, left + radius * 2 + 12, dock.y + 6, dock.x + dock.w - 8, line_h, baselineOffset(font_px), tree_style.muted);
}

fn drawEditReviewHint(arena: std.mem.Allocator, batcher: *batcher_mod.Batcher, font: *outline_mod.Font, rect: batcher_mod.Rect, font_px: u32, focused: bool) !void {
    var x = rect.x;
    const baseline = rect.y + baselineOffset(font_px);
    const shortcuts: []const [2][]const u8 = if (focused) &.{ .{ "Tab", "accept" }, .{ "Esc", "discard" } } else &.{.{ "Ctrl+E", "review" }};
    for (shortcuts) |shortcut| {
        const key = try shape.decode(arena, shortcut[0]);
        const width = try shape.runWidth(font, key, &.{});
        tree_style.rounded(batcher, .{ .x = x, .y = rect.y + 3, .w = width + 10, .h = rect.h - 6 }, tree_style.surface);
        _ = try drawText(arena, batcher, font, shortcut[0], x + 5, baseline, status_text_color);
        x += width + 16;
        x += try drawText(arena, batcher, font, shortcut[1], x, baseline, tree_style.muted);
        x += 14;
    }
}

fn drawEditPrompt(
    arena: std.mem.Allocator,
    batcher: *batcher_mod.Batcher,
    font: *outline_mod.Font,
    layout: EditPromptLayout,
    prompt: *const EditPrompt,
    model: []const u8,
    names: []const [ai_client_mod.max_model_name]u8,
    lens: []const u8,
    selected: usize,
    font_px: u32,
    blink_visible: bool,
    editing_model: bool,
    refining: bool,
) !void {
    const pad = 8;
    const input = layout.inputRect();
    tree_style.rounded(batcher, input, picker_border_color);
    tree_style.rounded(batcher, .{ .x = input.x + 1, .y = input.y + 1, .w = input.w - 2, .h = input.h - 2 }, picker_panel_color);
    const text_clip: batcher_mod.Rect = .{ .x = input.x + pad, .y = input.y, .w = input.w - pad * 2, .h = input.h };
    const baseline = baselineOffset(font_px) + 1;
    const content = prompt.text();
    const prefix = try shape.decode(arena, content[0..prompt.cursor]);
    const cursor_w = try shape.runWidth(font, prefix, &.{});
    const scroll = @max(0, cursor_w + 2 - text_clip.w);
    batcher.pushScissor(text_clip);
    if (content.len == 0) {
        _ = try drawText(arena, batcher, font, if (editing_model) "Model ID…" else if (refining) "Refine this edit…" else "Edit this line…", text_clip.x, input.y + baseline, tree_style.muted);
    } else {
        _ = try drawText(arena, batcher, font, content, text_clip.x - scroll, input.y + baseline, cursor_color);
    }
    if (blink_visible) batcher.quad(.{ .x = text_clip.x + cursor_w - scroll, .y = input.y + 3, .w = 2, .h = input.h - 6 }, caret_color);
    batcher.popScissor();

    if (!editing_model) {
        const button = layout.model;
        const arrow_w = (try font.glyph('▾')).advance;
        tree_style.rounded(batcher, button, picker_hover_color);
        _ = try drawText(arena, batcher, font, "▾", button.x + button.w - pad - arrow_w, button.y + baseline, status_text_color);
        try drawTreeLabel(arena, batcher, font, model, button.x + pad, button.y, button.x + button.w - pad * 2 - arrow_w, button.h, baseline, status_text_color);
    }
    tree_style.rounded(batcher, layout.submit, picker_selected_color);
    _ = try drawText(arena, batcher, font, if (editing_model) "Set" else "Run", layout.submit.x + pad, layout.submit.y + baseline, cursor_color);
    for (0..layout.rows) |row| {
        const index = layout.first + row;
        const rect = layout.modelRow(row);
        const current = index == selected;
        if (current) tree_style.rounded(batcher, rect, picker_selected_color);
        const label = if (index < names.len) names[index][0..lens[index]] else "Enter model ID…";
        try drawTreeLabel(arena, batcher, font, label, rect.x + pad, rect.y, rect.x + rect.w - pad, rect.h, baseline, if (current) cursor_color else status_text_color);
    }
}

const agent_workspace_mod = @import("agent_workspace.zig");
const remote_runtime_mod = @import("remote_runtime.zig");
// Version lives in main (the exe root); a file-level import cycle on a
// comptime const is fine in Zig and keeps the version single-sourced.
const scheme_mod = @import("../scheme/client.zig");
const clojure_mod = @import("../clojure/client.zig");
const formatter_mod = @import("formatter.zig");
const sexp_mod = @import("sexp.zig");
const version = @import("../main.zig").version;

// ---------------------------------------------------------------------------
// Frozen public contract
// ---------------------------------------------------------------------------

pub const RunOptions = struct {
    /// Self-terminate after N presented frames (CI smoke).
    max_frames: ?u64 = null,
    /// Restore/save directory session metadata; opt out for disposable runs.
    session: bool = true,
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
    /// Optional real sidecar configuration. Without `--ai-model` or
    /// `--ai-provider`, an interactive session still starts the sidecar and
    /// uses whichever provider already has a login (Nitro's own store, Codex
    /// CLI, or Claude Code). Deterministic `--frames` runs keep the old
    /// explicit-only behavior.
    ai_provider: ?ai_protocol.Provider = null,
    ai_model: ?[]const u8 = null,
    ai_base_url: ?[]const u8 = null,
    /// `--no-ai` disables the sidecar entirely, including auto-detection.
    ai_disabled: bool = false,
    /// Null selects the daemon beside the actual editor executable.
    sidecar_path: ?[]const u8 = null,
    /// Process environment handed to the spawned sidecar child (the Io spawn
    /// layer gives a child an empty environment unless one is provided).
    child_environ: ?*const std.process.Environ.Map = null,
    /// Coverage sharpening for analytic text, in [0,1]; 0 is exact area.
    text_sharpen: f32 = renderer_mod.default_text_sharpen,
    /// Start in vim-style modal editing by default (also toggled from the palette).
    modal: bool = true,
    modal_explicit: bool = false,
    /// Interactive runs remember UI choices. --frames is deterministic unless
    /// an explicit profile is selected with --ui-state PATH.
    persist_ui: bool = true,
    ui_state_path: ?[]const u8 = null,
    /// Deterministic scripted input, one action per presented frame. Drives
    /// the real key-binding table, so a smoke exercises what a keyboard does.
    script: ?[]const u8 = null,
    /// Write the presented frame to this path as a PNG (see `capture_frame`).
    capture_path: ?[]const u8 = null,
    /// Which presented frame to capture; defaults to the run's last frame.
    capture_frame: ?u64 = null,
    /// Explicit TTF override. Null uses the configured font_path or the
    /// bundled JetBrains Mono Nerd Font, independently of system fonts.
    font_path: ?[]const u8 = null,
    font_px: u32 = 20,
    /// Static outline zoom. Geometry remains fractional; no raster atlas is
    /// regenerated because the GPU evaluates the same immutable curves.
    zoom: f32 = 1.0,
    zoom_explicit: bool = false,
    /// HDR swapchain request. `on` fails loudly when the surface cannot
    /// provide it, so a verification run cannot pass while presenting SDR.
    hdr: renderer_mod.HdrRequest = .off,
    /// Display level for SDR white inside an HDR container (cd/m²).
    sdr_white_nits: f32 = renderer_mod.default_sdr_white_nits,
    /// Logical window size override for deterministic captures (goldens).
    /// Null keeps SDL's 1280x800 default, which a tiling compositor then
    /// resizes; a scripted run pins both dimensions instead.
    window_size: ?[2]u32 = null,
};

// ---------------------------------------------------------------------------
// LSP diagnostics (Phase 3)
// ---------------------------------------------------------------------------

const lsp_mod = @import("../lsp/root.zig");

/// One server diagnostic reduced to renderable byte offsets over the LSP
/// document mirror.
pub const DiagSpan = struct {
    start: usize,
    end: usize,
    severity: u8,
    /// Owned by the diagnostic snapshot, never borrowed from the LSP store.
    message: []const u8 = "",
};

fn freeDiagnosticSpans(allocator: std.mem.Allocator, spans: []DiagSpan) void {
    for (spans) |span| allocator.free(span.message);
    allocator.free(spans);
}

/// One quiet annotation per line; errors take precedence over warnings.
fn diagnosticNoteOnLine(spans: []const DiagSpan, line_start: usize, line_len: usize) ?DiagSpan {
    var result: ?DiagSpan = null;
    for (spans) |span| {
        if (!diagnosticPointOnLine(span.start, line_start, line_len) or span.message.len == 0) continue;
        if (result == null or span.severity < result.?.severity) result = span;
    }
    return result;
}

fn diagnosticNoteBounds(document_right: f32, source_right: f32, em: f32) ?struct { left: f32, right: f32 } {
    const right = document_right - 16;
    const left = @max(source_right + 2 * em, right - 40 * em);
    if (right - left < 8 * em) return null;
    return .{ .left = left, .right = right };
}

fn diagnosticSnapshotChanged(publication_version: ?i64, document_version: i64, cached_version: i64, revision: u64, cached_revision: u64) bool {
    const accepted_version = publication_version orelse document_version;
    return accepted_version == document_version and
        (accepted_version != cached_version or revision != cached_revision);
}

test "diagnostic cache consumes accepted same-version revisions" {
    try testing.expect(diagnosticSnapshotChanged(4, 4, -1, 1, 0));
    try testing.expect(!diagnosticSnapshotChanged(4, 4, 4, 1, 1));
    try testing.expect(diagnosticSnapshotChanged(4, 4, 4, 2, 1));
    try testing.expect(!diagnosticSnapshotChanged(3, 4, 4, 3, 2));
    try testing.expect(diagnosticSnapshotChanged(null, 4, 4, 3, 2));
}

/// C-family language id for a path's extension, or null when the file is
/// outside the LSP scope (Phase 3 scope: C-family servers only).
pub fn languageIdForPath(path: []const u8) ?[]const u8 {
    const ext_start = std.mem.lastIndexOfScalar(u8, path, '.') orelse return null;
    const ext = path[ext_start + 1 ..];
    if (std.mem.eql(u8, ext, "C") or std.mem.eql(u8, ext, "H")) return "cpp";
    for ([_][]const u8{ "c", "h" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return "c";
    }
    for ([_][]const u8{ "cpp", "cxx", "cc", "c++", "hpp", "hxx", "hh", "h++", "cppm", "ixx", "ipp", "tpp", "inl" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return "cpp";
    }
    return null;
}

/// `file://` URI for a path, absolute against the process cwd (the server was
/// spawned with the same cwd, so relative references resolve identically).
/// Caller owns the result.
fn windowsFileUri(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const uri = try std.fmt.allocPrint(allocator, "file:///{s}", .{path});
    for (uri) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    return uri;
}

pub fn fileUriFor(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    if (std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".ipynb")) {
        const virtual = try std.fmt.allocPrint(allocator, "{s}.nitro.py", .{path});
        defer allocator.free(virtual);
        return sourceFileUriFor(allocator, io, virtual);
    }
    return sourceFileUriFor(allocator, io, path);
}
fn sourceFileUriFor(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var cwd_buf: [4096]u8 = undefined;
    if (@import("builtin").os.tag == .windows) {
        // Windows: resolve the cwd through the Io abstraction (no POSIX
        // getcwd). A `file:///C:/…` URI form is what clangd-type servers
        // expect on this platform.
        const absolute = (path.len >= 3 and path[1] == ':') or
            (path.len > 0 and (path[0] == '/' or path[0] == '\\'));
        const uri = if (absolute)
            try windowsFileUri(allocator, path)
        else blk: {
            const cwd_len = std.Io.Dir.cwd().realPath(io, &cwd_buf) catch 0;
            if (cwd_len == 0) break :blk try windowsFileUri(allocator, path);
            const joined = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cwd_buf[0..cwd_len], path });
            defer allocator.free(joined);
            break :blk try windowsFileUri(allocator, joined);
        };
        return uri;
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
/// Decode a local `file://` URI into an owned absolute path. Remote hosts,
/// query/fragment components, malformed escapes, and NUL bytes are rejected
/// instead of being treated as local filenames.
pub fn filePathFromUri(allocator: std.mem.Allocator, uri: []const u8) !?[]u8 {
    if (!std.mem.startsWith(u8, uri, "file://")) return null;
    var encoded = uri["file://".len..];
    if (std.mem.indexOfAny(u8, encoded, "?#")) |_| return null;
    if (std.mem.startsWith(u8, encoded, "localhost/")) encoded = encoded["localhost".len..];
    if (encoded.len == 0 or encoded[0] != '/') return null;
    var path = try allocator.alloc(u8, encoded.len);
    errdefer allocator.free(path);
    var out: usize = 0;
    var i: usize = 0;
    while (i < encoded.len) : (i += 1) {
        if (encoded[i] == '%') {
            if (i + 2 >= encoded.len) return error.InvalidUri;
            const hi = std.fmt.charToDigit(encoded[i + 1], 16) catch return error.InvalidUri;
            const lo = std.fmt.charToDigit(encoded[i + 2], 16) catch return error.InvalidUri;
            path[out] = @intCast(hi * 16 + lo);
            i += 2;
        } else {
            path[out] = encoded[i];
        }
        if (path[out] == 0) return error.InvalidUri;
        out += 1;
    }
    return try allocator.realloc(path, out);
}

fn isPythonPath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".py") or std.ascii.eqlIgnoreCase(ext, ".pyi") or std.ascii.eqlIgnoreCase(ext, ".ipynb");
}
fn notebookMode(allocator: std.mem.Allocator, editor: *state_mod.EditorState, path: ?[]const u8) !bool {
    if (notebook_mod.isNotebook(path)) return true;
    const name = path orelse return false;
    if (!std.ascii.endsWithIgnoreCase(name, ".py")) return false;
    const source = try editor.buffer.bytes(allocator);
    defer allocator.free(source);
    return notebook_lsp_mod.needsProjection("", source);
}

fn notebookBufferId(slot: usize, path: ?[]const u8) u64 {
    return std.hash.Wyhash.hash(@intCast(slot), path orelse "");
}
fn notebookVisibleLines(lines: []const []const u8, path: ?[]const u8, known_notebook: bool) usize {
    if (lines.len == 0) return 0;
    const owned = known_notebook or notebook_mod.isNotebook(path) or
        std.mem.indexOf(u8, lines[0], "nitro-cell=") != null or
        std.mem.startsWith(u8, lines[0], "# nitro-notebook-v1: ");
    if (!owned) return lines.len;
    var i = lines.len;
    var inspected: usize = 0;
    while (i != 0 and inspected < 2) : (inspected += 1) {
        i -= 1;
        if (std.mem.startsWith(u8, lines[i], "# nitro-notebook-v1: ")) return i;
    }
    return lines.len;
}
fn notebookOutputRect(right: f32, left: f32, top: f32, height: f32) batcher_mod.Rect {
    const width = @min(@max(240, (right - left) * 0.4), @max(0, right - left - 160));
    return .{ .x = right - width, .y = top, .w = width, .h = height };
}
fn notebookOutputHeight(cell: notebook_view_mod.Cell, rect: batcher_mod.Rect, row_h: f32) f32 {
    var image_h: f32 = 0;
    for (cell.plots) |plot| if (plot.width != 0) {
        image_h += (@max(1, rect.w - 24) / @as(f32, @floatFromInt(plot.width))) * @as(f32, @floatFromInt(plot.height)) + 8;
    };
    return @as(f32, @floatFromInt(cell.lines.len)) * row_h + image_h + 24;
}
fn drawNotebookOutput(arena: std.mem.Allocator, batcher: *batcher_mod.Batcher, font: *outline_mod.Font, result: *const notebook_view_mod.Result, cursor: usize, rect: batcher_mod.Rect, font_px: u32, busy: bool, scroll: f32, scroll_x: f32) !void {
    if (rect.w <= 0 or rect.h <= 0) return;
    batcher.quad(rect, .{ 23, 27, 35, 255 });
    batcher.quad(.{ .x = rect.x, .y = rect.y, .w = 1, .h = rect.h }, picker_border_color);
    batcher.pushScissor(rect);
    defer batcher.popScissor();
    const index = result.at(cursor) orelse {
        _ = try drawText(arena, batcher, font, "Notebook — insert a cell with M-x", rect.x + 12, rect.y + baselineOffset(font_px), picker_detail_color);
        return;
    };
    const cell = result.cells[index];
    var label: [128]u8 = undefined;
    const count = if (cell.count) |number| std.fmt.bufPrint(label[64..], "{d}", .{number}) catch "?" else " ";
    const title = std.fmt.bufPrint(label[0..64], "Cell {d} · In [{s}] · {s}", .{ index + 1, count, if (cell.truncated) "preview limited" else if (cell.failed) "error" else if (busy) "kernel busy" else "idle" }) catch "Notebook outputs";
    _ = try drawText(arena, batcher, font, title, rect.x + 12, rect.y + baselineOffset(font_px) + 8, if (cell.failed) status_modified_color else cursor_color);
    const row_h = lineHeight(font_px);
    const content = batcher_mod.Rect{ .x = rect.x + 8, .y = rect.y + row_h + 16, .w = @max(0, rect.w - 16), .h = @max(0, rect.h - row_h - 16) };
    batcher.pushScissor(content);
    defer batcher.popScissor();
    const first: usize = @min(cell.lines.len, @as(usize, @intFromFloat(@floor(@max(0, scroll) / row_h))));
    const shown: usize = @min(cell.lines.len - first, @as(usize, @intFromFloat(@ceil(content.h / row_h))) + 2);
    for (cell.lines[first..][0..shown], first..) |line, row| {
        const text = cell.text[line.start..line.end];
        const columns: usize = @intFromFloat(@max(0, scroll_x) / @max(1, (try font.glyph('M')).advance));
        var start = @min(text.len, columns);
        while (start < text.len and (text[start] & 0xc0) == 0x80) start += 1;
        var end = @min(text.len, start + 2048);
        while (end > start and end < text.len and (text[end] & 0xc0) == 0x80) end -= 1;
        _ = try drawText(arena, batcher, font, text[start..end], content.x + 4, content.y + @as(f32, @floatFromInt(row)) * row_h - scroll + baselineOffset(font_px), if (cell.failed) status_modified_color else text_color);
    }
    const width = @max(1, content.w - 8);
    var image_y = content.y + @as(f32, @floatFromInt(cell.lines.len)) * row_h - scroll + 8;
    for (cell.plots) |plot| {
        if (plot.width == 0) continue;
        const height = width * @as(f32, @floatFromInt(plot.height)) / @as(f32, @floatFromInt(plot.width));
        if (image_y + height >= content.y and image_y < content.y + content.h) {
            result.drawPlot(batcher, plot, .{ .x = content.x + 4, .y = image_y, .w = width, .h = height });
        }
        image_y += height + 8;
    }
    if (cell.lines.len == 0 and cell.plots.len == 0) _ = try drawText(arena, batcher, font, if (busy) "Executing explicitly requested cell…" else "No outputs · Ctrl+Enter runs this cell", content.x + 4, content.y + baselineOffset(font_px), picker_detail_color);
}

const DefinitionTarget = struct {
    uri: []const u8,
    start: lsp_mod.protocol.Position,
};

fn firstDefinition(definition: *const lsp_mod.protocol.Definition) ?DefinitionTarget {
    return switch (definition.*) {
        .none => null,
        .locations => |items| if (items.len == 0) null else .{
            .uri = items[0].uri,
            .start = items[0].range.start,
        },
        .links => |items| if (items.len == 0) null else .{
            .uri = items[0].target_uri,
            .start = items[0].target_selection_range.start,
        },
    };
}

fn observedProjectEntry(
    allocator: std.mem.Allocator,
    io: std.Io,
    project_root: []const u8,
    name: []const u8,
) bool {
    const path = std.fs.path.join(allocator, &.{ project_root, name }) catch return false;
    defer allocator.free(path);
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}
fn executableExists(allocator: std.mem.Allocator, path: []const u8) bool {
    const owned = std.mem.concatWithSentinel(allocator, u8, &.{path}, 0) catch return false;
    defer allocator.free(owned);
    return pathAccessible(owned, true);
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
    return presentedDiagnosticSpans(allocator, text, index, items, false);
}

/// Python's parser recovery treats `reurn x + y` as separate expressions.
/// Prefer the undefined statement head over its separator/unused-expression
/// fallout, and defer a missing-return complaint in that same invalid body.
/// The client's full diagnostics remain intact; this only chooses underlines.
fn pythonDiagnosticCascade(text: []const u8, items: []const lsp_mod.protocol.Diagnostic, item: lsp_mod.protocol.Diagnostic) bool {
    for (items) |primary| {
        if (!std.mem.eql(u8, primary.code orelse "", "reportUndefinedVariable")) continue;
        const line = primary.range.start.line;
        var source_lines = std.mem.splitScalar(u8, text, '\n');
        var source_row: usize = 0;
        var statement_head = false;
        while (source_lines.next()) |source_line| : (source_row += 1) {
            if (source_row != line) continue;
            const trimmed = std.mem.trimStart(u8, source_line, " \t");
            statement_head = primary.range.start.character == source_line.len - trimmed.len;
            break;
        }
        if (!statement_head) continue;
        var has_separator = false;
        for (items) |syntax| {
            if (syntax.range.start.line == line and syntax.range.start.character >= primary.range.end.character and
                std.mem.eql(u8, syntax.message, "Statements must be separated by newlines or semicolons"))
            {
                has_separator = true;
                break;
            }
        }
        if (!has_separator) continue;
        if (item.range.start.line == line and
            (std.mem.eql(u8, item.code orelse "", "reportUnusedExpression") or
                std.mem.eql(u8, item.message, "Statements must be separated by newlines or semicolons"))) return true;
        if (!std.mem.eql(u8, item.code orelse "", "reportReturnType") or
            std.mem.indexOf(u8, item.message, "must return value on all code paths") == null or
            item.range.start.line >= line) continue;
        // Restrict suppression to the function whose annotation is flagged.
        // Stop at a dedent or nested def: unrelated functions keep all errors.
        var lines = std.mem.splitScalar(u8, text, '\n');
        var row: usize = 0;
        var body_indent: ?usize = null;
        while (lines.next()) |source_line| : (row += 1) {
            if (row < item.range.start.line) continue;
            const trimmed = std.mem.trimStart(u8, source_line, " \t");
            const indent = source_line.len - trimmed.len;
            if (row == item.range.start.line) {
                if (!std.mem.startsWith(u8, trimmed, "def ") and !std.mem.startsWith(u8, trimmed, "async def ")) break;
                body_indent = indent;
                continue;
            }
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            if (indent <= body_indent.? or std.mem.startsWith(u8, trimmed, "def ") or std.mem.startsWith(u8, trimmed, "async def ")) break;
            if (row == line) return true;
            if (row > line) break;
        }
    }
    return false;
}

fn presentedDiagnosticSpans(
    allocator: std.mem.Allocator,
    text: []const u8,
    index: *const lsp_mod.position.LineIndex,
    items: []const lsp_mod.protocol.Diagnostic,
    python: bool,
) ![]DiagSpan {
    const position = lsp_mod.position;
    var spans: std.ArrayList(DiagSpan) = .empty;
    errdefer {
        for (spans.items) |span| allocator.free(span.message);
        spans.deinit(allocator);
    }
    const notebook = python and notebook_lsp_mod.needsProjection("", text);
    for (items) |item| {
        if (python and pythonDiagnosticCascade(text, items, item)) continue;
        const start = position.positionToByte(text, index, item.range.start);
        const end = position.positionToByte(text, index, item.range.end);
        if (notebook and std.mem.eql(u8, item.code orelse "", "reportUnusedExpression") and
            notebook_lsp_mod.isCellResult(text, start, end)) continue;
        const message = try allocator.dupe(u8, item.message);
        errdefer allocator.free(message);
        try spans.append(allocator, .{
            .start = @min(start, end),
            .end = @max(start, end),
            .severity = item.severity orelse 3,
            .message = message,
        });
    }
    std.mem.sort(DiagSpan, spans.items, {}, diagSpanLessThan);
    return spans.toOwnedSlice(allocator);
}

fn diagSpanLessThan(_: void, a: DiagSpan, b: DiagSpan) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.end < b.end;
}

fn diagnosticPointOnLine(at: usize, line_start: usize, line_len: usize) bool {
    return at >= line_start and at <= line_start + line_len;
}

test "missing-token diagnostics belong to line end and empty lines" {
    try testing.expect(diagnosticPointOnLine(19, 0, 19));
    try testing.expect(!diagnosticPointOnLine(19, 20, 8));
    try testing.expect(diagnosticPointOnLine(20, 20, 0));
}

test "Python indent normalization preserves statement cursor and is undoable" {
    var editor = state_mod.EditorState.init(testing.allocator);
    defer editor.deinit();
    const source = "if x:\n    if y:\n        work()\n";
    try editor.insertText(source);
    try editor.cursorTo(29);
    try normalizePythonIndentation(&editor, 0, editor.buffer.length());
    const bytes = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("if x:\n\tif y:\n\t\twork()\n", bytes);
    try testing.expectEqual(@as(u8, ')'), bytes[editor.cursor]);
    _ = try editor.undo();
    const undone = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(undone);
    try testing.expectEqualStrings(source, undone);
    _ = try editor.redo();
    const redone = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(redone);
    try testing.expectEqual(@as(u8, ')'), redone[editor.cursor]);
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
    lsp_completion_requests: u64 = 0,
    lsp_completion_responses: u64 = 0,
    lsp_completion_items: usize = 0,
    lsp_completion_visible_frames: u64 = 0,
    lsp_completion_accepted: bool = false,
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
    /// Provider and model this session resolved (explicit or auto-detected).
    /// Null unless the sidecar is alive; the model stays null when the
    /// sidecar filled in its own provider default.
    ai_provider: ?[]const u8 = null,
    ai_model: ?[]const u8 = null,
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
pub const content_left_px: f32 = 16;

fn treeDoubleClick(clicks: u8, elapsed_ns: u64) bool {
    return clicks == 2 and elapsed_ns <= 250 * std.time.ns_per_ms;
}

test "Explorer rejects slow repeated clicks even when SDL calls them a double click" {
    try std.testing.expect(treeDoubleClick(2, 200 * std.time.ns_per_ms));
    try std.testing.expect(treeDoubleClick(2, 250 * std.time.ns_per_ms));
    try std.testing.expect(!treeDoubleClick(2, 251 * std.time.ns_per_ms));
    try std.testing.expect(!treeDoubleClick(1, 100 * std.time.ns_per_ms));
}
/// Lines the top metrics overlay occupies. Interactive sessions hide it;
/// scripted runs keep drawing it so captures still show the numbers.
pub const overlay_row_count: usize = 3;
pub const cursor_width_px: f32 = 2;
pub const scroll_margin_lines: usize = 3;
/// Left edge of the first status-bar workspace chip, in drawable pixels.
const workspace_chip_start: f32 = 8;

/// The workspace whose status-bar chip contains drawable x, given the chip
/// pitch the bar last drew (0 when only the compact landmarks are shown).
fn workspaceChipAt(x: f32, step: f32, count: usize) ?usize {
    if (step <= 0 or x < workspace_chip_start) return null;
    const index: usize = @intFromFloat(@floor((x - workspace_chip_start) / step));
    return if (index < count) index else null;
}

test "workspace chips hit-test by pitch and ignore the compact bar" {
    try std.testing.expectEqual(@as(?usize, 0), workspaceChipAt(9, 24, 9));
    try std.testing.expectEqual(@as(?usize, 2), workspaceChipAt(8 + 2 * 24 + 1, 24, 9));
    try std.testing.expectEqual(@as(?usize, null), workspaceChipAt(8 + 9 * 24, 24, 9));
    try std.testing.expectEqual(@as(?usize, null), workspaceChipAt(4, 24, 9));
    try std.testing.expectEqual(@as(?usize, null), workspaceChipAt(40, 0, 9));
}
/// Keyboard line scrolling (j/k past the scroll margin) uses a
/// softer spring than the caret: key repeat arrives every ~33ms, and at the
/// caret's 12Hz each line settles before the next one starts, so held keys
/// scrolled in visible steps. 6Hz carries velocity across repeats.
pub const keyboard_scroll_omega: f32 = 2.0 * std.math.pi * 6.0;
const caret_omega: f32 = 2.0 * std.math.pi * (spring_mod.Spring.Options{}).frequency_hz;
pub const blink_period_ms: u64 = 530;
pub const latency_window: usize = 120;
pub const default_refresh_hz: f32 = 60.0;

pub const text_color: [4]u8 = .{ 0xD8, 0xD8, 0xDC, 255 };
pub const cursor_color: [4]u8 = .{ 0xE8, 0xE8, 0xEC, 255 };
/// The editor caret sits over document glyphs, so leave enough alpha for the
/// character underneath a modal block cursor to remain legible. The active
/// chrome color above stays opaque because it is also used for labels.
pub const caret_color: [4]u8 = .{ 0xE8, 0xE8, 0xEC, 175 };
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
/// Background behind every visible occurrence of the hovered word: quieter
/// than the selection so a real selection still reads first.
pub const hover_match_color: [4]u8 = .{ 0x2E, 0x35, 0x44, 255 };
/// The install card's bar target for an installer stage: the middle of that
/// stage's quarter, so it visibly moves within each step and never shows
/// complete before the grammar actually lands.
fn grammarCardFraction(stage: u8) f32 {
    const count: f32 = @floatFromInt(grammar_tools_mod.stage_count);
    return @min(0.95, (@as(f32, @floatFromInt(stage)) + 0.5) / (count + 1));
}

test "grammar card fraction rises with each stage and stays short of full" {
    var previous: f32 = 0;
    for (0..grammar_tools_mod.stage_count + 1) |stage| {
        const fraction = grammarCardFraction(@intCast(stage));
        try testing.expect(fraction > previous and fraction < 1);
        previous = fraction;
    }
}

/// Horizontal scroll that keeps a caret at `caret_x` (document pixels from
/// the line start) visible in a text area `width` wide, with four columns
/// of context on the side it is approaching. Unchanged while the caret is
/// already comfortably inside, so short moves never scroll.
fn horizontalFollow(current: f32, caret_x: f32, column_w: f32, width: f32) f32 {
    if (width <= column_w * 2) return 0;
    const margin = @min(column_w * 4, width * 0.25);
    var scroll = @max(0, current);
    if (caret_x + column_w + margin > scroll + width) scroll = caret_x + column_w + margin - width;
    if (caret_x - margin < scroll) scroll = @max(0, caret_x - margin);
    return scroll;
}

test "horizontal follow scrolls only when the caret nears an edge" {
    // 10px columns, 400px area: column 20 is visible without scrolling.
    try testing.expectEqual(@as(f32, 0), horizontalFollow(0, 200, 10, 400));
    // Column 60 is past the edge: scroll so it sits 4 columns inside.
    try testing.expectEqual(@as(f32, 250), horizontalFollow(0, 600, 10, 400));
    // Moving back a little stays put; moving near the left edge scrolls back.
    try testing.expectEqual(@as(f32, 250), horizontalFollow(250, 500, 10, 400));
    try testing.expectEqual(@as(f32, 160), horizontalFollow(250, 200, 10, 400));
    // Line start scrolls fully home.
    try testing.expectEqual(@as(f32, 0), horizontalFollow(250, 0, 10, 400));
}

/// Pointer stillness before the hovered word's occurrences light up.
pub const hover_delay_ns: u64 = 350 * std.time.ns_per_ms;
/// How long a jump's landing line stays highlighted.
pub const jump_flash_duration_ns: u64 = 700 * std.time.ns_per_ms;

/// Opacity of the landing-line highlight `elapsed` after a jump: full for a
/// short hold, then easing out so it fades rather than blinks off.
fn jumpFlashAlpha(elapsed_ns: u64) f32 {
    const hold: f32 = 0.25;
    const t = std.math.clamp(@as(f32, @floatFromInt(elapsed_ns)) / @as(f32, @floatFromInt(jump_flash_duration_ns)), 0, 1);
    if (t <= hold) return 1;
    const fade = (t - hold) / (1 - hold);
    return (1 - fade) * (1 - fade);
}

test "jump flash holds, then fades out to nothing" {
    try testing.expectEqual(@as(f32, 1), jumpFlashAlpha(0));
    try testing.expectEqual(@as(f32, 1), jumpFlashAlpha(100 * std.time.ns_per_ms));
    const mid = jumpFlashAlpha(450 * std.time.ns_per_ms);
    try testing.expect(mid > 0 and mid < 1);
    try testing.expectEqual(@as(f32, 0), jumpFlashAlpha(jump_flash_duration_ns));
}

/// One step of the install card's eight-dot spinner.
pub const grammar_spinner_step_ns: u64 = 90 * std.time.ns_per_ms;
pub const status_bar_color: [4]u8 = .{ 0x18, 0x1B, 0x22, 255 };
pub const status_text_color: [4]u8 = .{ 0x9A, 0xA6, 0xB8, 255 };
pub const status_modified_color: [4]u8 = .{ 0xE5, 0xC0, 0x7B, 255 };
/// Overlay picker (M-q, M-x): a panel floating over the document.
pub const picker_panel_color: [4]u8 = .{ 0x1B, 0x1F, 0x27, 252 };
pub const picker_border_color: [4]u8 = .{ 0x3A, 0x44, 0x55, 255 };
pub const picker_selected_color: [4]u8 = .{ 0x2B, 0x3A, 0x52, 255 };
pub const picker_hover_color: [4]u8 = .{ 0x24, 0x2B, 0x38, 255 };
pub const picker_prompt_color: [4]u8 = .{ 0x7A, 0xB8, 0xF0, 255 };
pub const picker_detail_color: [4]u8 = .{ 0x6A, 0x73, 0x7D, 255 };
/// Band behind each query occurrence in an M-c result's source text.
pub const search_match_color: [4]u8 = .{ 0x6B, 0x55, 0x1E, 255 };
/// Space between the M-c path column and the matched source.
const search_column_gap_px: f32 = 24;
/// Line numbers in the document gutter; the caret's line uses status text.
pub const line_number_color: [4]u8 = .{ 0x4E, 0x56, 0x63, 255 };
pub const file_tree_panel_width_px: f32 = 320;
const file_tree_min_width_px: f32 = 280;
const file_tree_max_width_px: f32 = 480;
/// Resize tolerance on a divider side with nothing clickable near the edge
/// (the Explorer's row ends).
const file_tree_divider_hit_px: f32 = 56;
/// Tolerance on a side where text or controls start right at the border:
/// the document's first indent level, its last rows, terminal tabs, the AI
/// pane. A wider zone there turns ordinary clicks into resize drags.
const divider_content_hit_px: f32 = 12;
const top_tab_max_width_px: f32 = 220;
const top_tab_min_width_px: f32 = 64;
const top_tab_gap_px: f32 = 8;
const top_tab_text_inset_px: f32 = 10;
/// Clicks this far below the tab row still select a tab.
const top_tab_hit_slop_px: f32 = 6;
const python_indent = @import("python_indent.zig");
const brace_indent = @import("brace_indent.zig");

fn topTabCellPx(font_px: u32) f32 {
    return @as(f32, @floatFromInt(font_px)) * 0.62;
}

fn topTabWidthPx(name: []const u8, font_px: u32) f32 {
    const natural = @as(f32, @floatFromInt(name.len)) * topTabCellPx(font_px) +
        2 * top_tab_text_inset_px;
    return @min(top_tab_max_width_px, @max(top_tab_min_width_px, natural));
}

fn autoFileTreeWidth(tree: *const file_tree_mod.FileTree, font_px: f32) f32 {
    var widest: f32 = file_tree_min_width_px;
    for (tree.nodes.items) |node| {
        const name = std.fs.path.basename(node.path);
        const depth = @as(f32, @floatFromInt(tree.depth(node.id)));
        const natural = 34 + (38 + (depth - 1) * 22) * tree_style.iconScale(font_px) + @as(f32, @floatFromInt(name.len)) * font_px * 0.62;
        widest = @max(widest, natural);
    }
    return @min(file_tree_max_width_px, widest);
}

fn clampFileTreeWidth(width: f32) f32 {
    return @min(file_tree_max_width_px, @max(file_tree_min_width_px, width));
}

/// Computes the indentation inserted after a Python newline. The returned
/// bytes borrow `out`, so callers can queue them until the same frame's
/// harness run without allocating.
fn pythonNewlineIndent(text: []const u8, cursor: usize, out: []u8) []const u8 {
    return python_indent.write(text, cursor, out);
}

/// Text inserted by normal-mode `o` for a Python buffer. The modal engine
/// remains language-neutral; the runner enriches its plain newline just
/// before applying the transaction.
fn pythonOpenBelowText(text: []const u8, cursor: usize, out: []u8) []const u8 {
    if (out.len == 0) return out;
    out[0] = '\n';
    const indent = pythonNewlineIndent(text, cursor, out[1..]);
    return out[0 .. 1 + indent.len];
}

fn pythonStructuredNewline(text: []const u8, cursor: usize, out: []u8, syntax: []const highlight_mod.SyntaxSpan) []const u8 {
    const leading = python_indent.prefix(text, cursor);
    // Prefer the grammar's suite node, including multiline signatures and
    // trailing comments. While the worker is catching up, the lexical state
    // machine handles incomplete input without parsing on the frame thread.
    for (syntax) |span| {
        if (span.kind != .suite_colon or span.start < leading.start or span.end > cursor) continue;
        const tail = std.mem.trimStart(u8, text[span.end..@min(cursor, text.len)], " \t\r");
        if (tail.len != 0 and tail[0] != '#') continue;
        if (out.len == 0) return out;
        out[0] = '\n';
        const count = @min((span.indent_columns + 3) / 4, out.len - 1);
        @memset(out[1..][0..count], '\t');
        return out[0 .. 1 + count];
    }
    return pythonOpenBelowText(text, cursor, out);
}

/// Enrich the language-neutral modal open effect before its single transaction.
/// Returned bytes borrow the caller's fixed-capacity buffer.
fn modalOpenText(text: []const u8, cursor: usize, above: bool, language: ?[]const u8, syntax: []const highlight_mod.SyntaxSpan, out: []u8) []const u8 {
    if (out.len == 0) return out;
    if (!above and language != null and std.mem.eql(u8, language.?, "python")) {
        return pythonStructuredNewline(text, modal_mod.lineEnd(text, cursor), out, syntax);
    }
    if (language) |name| if (brace_indent.Dialect.fromLanguage(name)) |dialect| {
        if (dialect != .python) return brace_indent.openText(dialect, text, modal_mod.lineEnd(text, cursor), above, out);
    };
    const p = python_indent.prefix(text, cursor);
    // A blank line has no indentation of its own: continue the previous
    // statement's level instead of the outer column it happens to carry.
    const columns = if (python_indent.blankLine(text, cursor)) python_indent.columns(text, cursor) else p.columns;
    const count = @min((columns + 3) / 4, out.len - 1);
    if (above) {
        @memset(out[0..count], '\t');
        out[count] = '\n';
    } else {
        out[0] = '\n';
        @memset(out[1..][0..count], '\t');
    }
    return out[0 .. count + 1];
}

fn indentTypedCloser(editor: *state_mod.EditorState, text: []const u8, source_start: usize, dialect: brace_indent.Dialect, typed: []const u8) !bool {
    if (editor.cursorCount() != 1 or editor.selectionRange() != null or editor.cursor < source_start) return false;
    const cursor = editor.cursor - source_start;
    const source = text[source_start..];
    const indent = brace_indent.closingPrefix(dialect, source, cursor, typed[0]) orelse return false;
    const start = source_start + brace_indent.prefix(source, cursor).start;
    if (std.mem.eql(u8, text[start..editor.cursor], indent)) {
        try editor.insertText(typed);
        return true;
    }
    var op_buffer: [3]commands_mod.EditOp = undefined;
    var ops: std.ArrayList(commands_mod.EditOp) = .initBuffer(&op_buffer);
    if (start != editor.cursor) ops.appendAssumeCapacity(.{ .delete = .{ .start = start, .end = editor.cursor } });
    if (indent.len != 0) ops.appendAssumeCapacity(.{ .insert = .{ .at = start, .text = indent } });
    const at = start + indent.len;
    ops.appendAssumeCapacity(.{ .insert = .{ .at = at, .text = typed } });
    try editor.applyTransaction(.{ .ops = ops.items, .label = "align closing delimiter" }, .{
        .undo_cursor = editor.cursor,
        .redo_cursor = at + typed.len,
    });
    return true;
}

test "typed closer and alignment undo and redo together" {
    const source = "if (ready) {\n  if (nested) {\n\t\t   // note\n";
    const cursor = std.mem.indexOf(u8, source, "   // note").?;
    var editor = state_mod.EditorState.init(testing.allocator);
    defer editor.deinit();
    try editor.insertText(source);
    try editor.cursorTo(cursor);
    try testing.expect(try indentTypedCloser(&editor, source, 0, .cpp, "}"));
    const expected = "if (ready) {\n  if (nested) {\n  }   // note\n";
    try testing.expectEqual(std.mem.indexOfScalar(u8, expected, '}').? + 1, editor.cursor);
    try testing.expect(try editor.undo());
    try testing.expectEqual(cursor, editor.cursor);
    const undone = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(undone);
    try testing.expectEqualStrings(source, undone);
    try testing.expect(try editor.redo());
    const redone = try editor.buffer.bytes(testing.allocator);
    defer testing.allocator.free(redone);
    try testing.expectEqualStrings(expected, redone);
}

fn normalizePythonIndentation(editor: *state_mod.EditorState, start: usize, end: usize) !void {
    const text = try editor.buffer.slice(editor.allocator, .{ .start = start, .end = end });
    defer editor.allocator.free(text);
    var prefixes = std.mem.splitScalar(u8, text, '\n');
    var spaces_found = false;
    while (prefixes.next()) |line| {
        const p = python_indent.prefix(line, 0);
        if (std.mem.indexOfScalar(u8, line[0..p.end], ' ') != null) {
            spaces_found = true;
            break;
        }
    }
    if (!spaces_found) return;
    const normalized = try python_indent.normalize(editor.allocator, text);
    defer editor.allocator.free(normalized);
    if (std.mem.eql(u8, text, normalized)) return;
    // Prefix-only operations preserve rope anchors in statement/literal text.
    var ops: std.ArrayList(commands_mod.EditOp) = .empty;
    defer ops.deinit(editor.allocator);
    var old_lines = std.mem.splitScalar(u8, text, '\n');
    var new_lines = std.mem.splitScalar(u8, normalized, '\n');
    var old_start = start;
    while (old_lines.next()) |old| {
        const new = new_lines.next().?;
        const before = python_indent.prefix(old, 0).end;
        const after = python_indent.prefix(new, 0).end;
        if (!std.mem.eql(u8, old[0..before], new[0..after])) {
            try ops.appendSlice(editor.allocator, &.{
                .{ .delete = .{ .start = old_start, .end = old_start + before } },
                .{ .insert = .{ .at = old_start, .text = new[0..after] } },
            });
        }
        old_start += old.len + 1;
    }
    var pair: usize = 0;
    while (pair < ops.items.len / 4) : (pair += 1) {
        const last = ops.items.len - 2 - pair * 2;
        std.mem.swap(commands_mod.EditOp, &ops.items[pair * 2], &ops.items[last]);
        std.mem.swap(commands_mod.EditOp, &ops.items[pair * 2 + 1], &ops.items[last + 1]);
    }
    if (ops.items.len != 0) {
        const had_selection = editor.selection_anchor != null;
        try editor.applyTransaction(.{ .ops = ops.items, .label = "convert indentation to tabs" }, .{ .undo_cursor = editor.cursor, .redo_cursor = editor.cursor });
        // Anchor gravity has now mapped the primary cursor through all prefix
        // replacements; redo must restore this mapped position, not the old byte.
        editor.undo_seams.items[editor.undo_seams.items.len - 1].redo_cursor = editor.cursor;
        if (had_selection) editor.setSelectionAnchor(editor.buffer.anchorOffset(editor.selection_anchor_handle));
    }
}

fn missingFormatterMessage(path: []const u8) []const u8 {
    if (isPythonPath(path)) return "Python formatter missing — install ruff or black; saved unformatted";
    const extension = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(extension, ".rs")) return "Rust formatter missing — install rustfmt; saved unformatted";
    return "C/C++ formatter missing — install clang-format; saved unformatted";
}

fn failedFormatterMessage(path: []const u8) []const u8 {
    if (isPythonPath(path)) return "Python formatter failed — check LSP diagnostics; saved unformatted";
    return "formatter failed — saved unformatted buffer";
}

/// Geometry of the transient status toast: a banner at the top right, just
/// under the buffer tabs, floating over the first document rows like the
/// picker overlays. The copy glyph lives in a right-hand zone and the message
/// is clipped to what remains. The three call sites (draw, click, drag) share
/// this so hit testing can never disagree with what is on screen. Diagnostics
/// are not status toasts; they are delayed underlines in the document.
pub const ToastRect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    text_x: f32,
    text_w: f32,
    copy_x: f32,
};

/// The copy affordance scales with the shared chrome rather than staying a
/// 13px speck when workspace-wide zoom enlarges a notification.
pub fn toastCopyWidth(font_px: u32) f32 {
    return @max(@as(f32, 28), @round(@as(f32, @floatFromInt(font_px)) * 1.45));
}

pub fn toastRect(viewport_w: f32, font_px: u32, text_width: f32, top_px: f32) ToastRect {
    const line_h = lineHeight(font_px);
    const pad_x: f32 = 14;
    const accent_w: f32 = 5;
    const copy_w = toastCopyWidth(font_px);
    const natural_w = pad_x + accent_w + 8 + @max(@as(f32, 0), text_width) + copy_w;
    const w = @min(@max(@as(f32, 0), viewport_w - 16), @max(natural_w, 240));
    const x = @max(8, viewport_w - w - 8);
    const y = top_px + 8;
    return .{
        .x = x,
        .y = y,
        .w = w,
        .h = line_h + 12,
        .text_x = x + pad_x + accent_w + 8,
        .text_w = @max(@as(f32, 1), w - (pad_x + accent_w + 8) - copy_w),
        .copy_x = x + w - copy_w,
    };
}

fn drawToastCopyGlyph(batcher: *batcher_mod.Batcher, rect: ToastRect, font_px: u32, color: [4]u8) void {
    // Two offset outlined sheets. Their 13-unit construction is scaled as a
    // whole, including stroke weight, to remain legible at every chrome size.
    const scale = @max(@as(f32, 1), @as(f32, @floatFromInt(font_px)) / 16);
    const size = 13 * scale;
    const stroke = @max(@as(f32, 1), scale);
    const x = rect.copy_x + (toastCopyWidth(font_px) - size) * 0.5;
    const y = rect.y + (rect.h - size) * 0.5;
    batcher.quad(.{ .x = x + 3 * scale, .y = y, .w = 9 * scale, .h = stroke }, color);
    batcher.quad(.{ .x = x + 3 * scale, .y = y, .w = stroke, .h = 10 * scale }, color);
    batcher.quad(.{ .x = x + 3 * scale, .y = y + 9 * scale, .w = 9 * scale, .h = stroke }, color);
    batcher.quad(.{ .x = x + 12 * scale - stroke, .y = y, .w = stroke, .h = 10 * scale }, color);
    batcher.quad(.{ .x = x, .y = y + 3 * scale, .w = 9 * scale, .h = stroke }, color);
    batcher.quad(.{ .x = x, .y = y + 3 * scale, .w = stroke, .h = 10 * scale }, color);
    batcher.quad(.{ .x = x, .y = y + 13 * scale - stroke, .w = 9 * scale, .h = stroke }, color);
    batcher.quad(.{ .x = x + 9 * scale - stroke, .y = y + 3 * scale, .w = stroke, .h = 10 * scale }, color);
}

fn statusByteAtX(text: []const u8, x: f32, text_x: f32, text_width: f32) usize {
    if (text.len == 0 or x <= text_x) return 0;
    if (x >= text_x + text_width) return text.len;
    const estimated = @as(usize, @intFromFloat(@max(0, @floor((x - text_x) / @max(@as(f32, 1), text_width) * @as(f32, @floatFromInt(text.len))))));
    var at = @min(estimated, text.len);
    while (at > 0 and at < text.len and (text[at] & 0xc0) == 0x80) at -= 1;
    return at;
}

/// Keep stable evidence even when a producer reuses a formatting buffer.
fn syncToastLifecycle(message: *[]const u8, seen: *?u64, deadline: *u64, dragging: *bool, copied: *bool, start: *usize, end: *usize, now: u64) void {
    const signature: ?u64 = if (message.*.len == 0) null else std.hash.Wyhash.hash(0, message.*);
    const changed = signature != seen.*;
    if (changed) {
        seen.* = signature;
        deadline.* = if (signature != null) now + 3 * std.time.ns_per_s else 0;
    } else if (deadline.* != 0 and now >= deadline.*) {
        message.* = "";
        seen.* = null;
        deadline.* = 0;
    }
    if (changed or message.*.len == 0) {
        dragging.* = false;
        copied.* = false;
        start.* = 0;
        end.* = 0;
    }
}

test "toast copied feedback resets on mutable message changes and expiry" {
    var storage = [_]u8{ 'o', 'n', 'e' };
    var message: []const u8 = &storage;
    var seen: ?u64 = null;
    var deadline: u64 = 0;
    var dragging = false;
    var copied = false;
    var start: usize = 0;
    var end: usize = 0;
    syncToastLifecycle(&message, &seen, &deadline, &dragging, &copied, &start, &end, 10);
    copied = true;
    dragging = true;
    end = 3;
    syncToastLifecycle(&message, &seen, &deadline, &dragging, &copied, &start, &end, 11);
    try testing.expect(copied and dragging and end == 3);
    @memcpy(&storage, "two");
    syncToastLifecycle(&message, &seen, &deadline, &dragging, &copied, &start, &end, 12);
    try testing.expect(!copied and !dragging and start == 0 and end == 0);
    try testing.expectEqual(@as(u64, 12 + 3 * std.time.ns_per_s), deadline);
    copied = true;
    syncToastLifecycle(&message, &seen, &deadline, &dragging, &copied, &start, &end, deadline);
    try testing.expect(message.len == 0 and seen == null and deadline == 0 and !copied);
    message = "two";
    syncToastLifecycle(&message, &seen, &deadline, &dragging, &copied, &start, &end, 100);
    try testing.expect(!copied and deadline != 0);
}

const WordRange = struct { start: usize, end: usize };

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The first maximal word (alnum/underscore) run starting at or after `from`.
fn wordRunAt(text: []const u8, from: usize) ?WordRange {
    var start = @min(from, text.len);
    while (start < text.len and !isWordByte(text[start])) start += 1;
    if (start == text.len) return null;
    var end = start;
    while (end < text.len and isWordByte(text[end])) end += 1;
    return .{ .start = start, .end = end };
}

/// The last maximal word run starting before `from`.
fn wordRunBefore(text: []const u8, from: usize) ?WordRange {
    var probe = @min(from, text.len);
    while (probe > 0) {
        probe -= 1;
        if (isWordByte(text[probe])) {
            var start = probe;
            while (start > 0 and isWordByte(text[start - 1])) start -= 1;
            return .{ .start = start, .end = probe + 1 };
        }
    }
    return null;
}

/// A document press completes a double click when the platform says so, or
/// when it follows the previous press within 400ms at nearly the same spot:
/// some compositor/SDL combinations report every press as a single click.
fn documentDoubleClick(clicks: u8, since_previous_ns: u64, previous: harness_mod.MousePoint, current: harness_mod.MousePoint) bool {
    if (clicks >= 2) return true;
    return since_previous_ns <= 400 * std.time.ns_per_ms and
        @abs(current.x - previous.x) <= 4 and @abs(current.y - previous.y) <= 4;
}

test "document double clicks come from the platform count or from timing" {
    const at: harness_mod.MousePoint = .{ .x = 100, .y = 50 };
    try testing.expect(documentDoubleClick(2, std.time.ns_per_s, at, at));
    try testing.expect(documentDoubleClick(1, 200 * std.time.ns_per_ms, at, .{ .x = 102, .y = 51 }));
    try testing.expect(!documentDoubleClick(1, 600 * std.time.ns_per_ms, at, at));
    try testing.expect(!documentDoubleClick(1, 200 * std.time.ns_per_ms, at, .{ .x = 140, .y = 50 }));
}

/// The word (alnum/underscore run) that actually contains byte `at`; unlike
/// `wordRangeAt` it never reaches forward to a later word. Double-click
/// selection and hover highlighting use it so whitespace selects nothing.
fn wordContaining(text: []const u8, at: usize) ?WordRange {
    const range = wordRangeAt(text, at) orelse return null;
    return if (range.start <= at and at < range.end) range else null;
}

test "wordContaining only returns the word under the byte" {
    try testing.expectEqual(WordRange{ .start = 4, .end = 9 }, wordContaining("let count = 1;", 6).?);
    try testing.expectEqual(WordRange{ .start = 0, .end = 3 }, wordContaining("let count = 1;", 0).?);
    try testing.expect(wordContaining("let count = 1;", 3) == null);
    try testing.expect(wordContaining("let count = 1;", 14) == null);
}

/// Whole-word occurrences of `word` in `line`: the byte offset of the first
/// one at or after `from`, skipping matches inside a longer identifier.
fn nextWholeWord(line: []const u8, word: []const u8, from: usize) ?usize {
    var search = from;
    while (std.mem.indexOfPos(u8, line, search, word)) |at| {
        const end = at + word.len;
        if ((at == 0 or !isWordByte(line[at - 1])) and (end == line.len or !isWordByte(line[end]))) return at;
        search = at + 1;
    }
    return null;
}

test "nextWholeWord skips identifiers that merely contain the word" {
    const line = "count = counter + count_x + count;";
    try testing.expectEqual(@as(?usize, 0), nextWholeWord(line, "count", 0));
    try testing.expectEqual(@as(?usize, 28), nextWholeWord(line, "count", 1));
    try testing.expectEqual(@as(?usize, null), nextWholeWord(line, "count", 29));
}

/// The word (alnum/underscore run) containing `cursor`, or the next word
/// starting at or after it; null when there is none.
fn wordRangeAt(text: []const u8, cursor: usize) ?WordRange {
    if (cursor < text.len and isWordByte(text[cursor])) {
        var start = cursor;
        while (start > 0 and isWordByte(text[start - 1])) start -= 1;
        var end = cursor;
        while (end < text.len and isWordByte(text[end])) end += 1;
        return .{ .start = start, .end = end };
    }
    return wordRunAt(text, cursor);
}

/// Byte offset where the previous (-1) or next (+1) occurrence of the word
/// at the cursor starts; matches are whole words (no word character on
/// either side) and wrap around the document. Null when there is no other
/// occurrence.
fn nextWordOccurrence(text: []const u8, cursor: usize, forward: bool) ?usize {
    const inside = cursor < text.len and isWordByte(text[cursor]);
    // Reference word: the run containing the cursor, else the nearest word
    // in the requested direction (the last word of the document when the
    // forward scan has nothing left ahead of the cursor).
    var here = wordRangeAt(text, cursor);
    if (here == null and !forward) here = wordRunBefore(text, cursor);
    if (here == null and forward) here = wordRunBefore(text, text.len);
    const anchor = here orelse return null;
    const word = text[anchor.start..anchor.end];
    // Inside the anchor, the neighbor starts past its end (or before its
    // start); outside, the cursor itself is the fence.
    const threshold = if (inside)
        (if (forward) anchor.end else anchor.start)
    else
        cursor;
    if (forward) {
        // First matching run starting at or after the threshold, wrapping
        // to the document start when the scan falls off the end. The only
        // match equal to the anchor is the wrap-around dead end.
        var scan = wordRunAt(text, threshold);
        var wrapped = false;
        if (scan == null) {
            scan = wordRunAt(text, 0);
            wrapped = true;
        }
        while (scan) |candidate| {
            if (std.mem.eql(u8, text[candidate.start..candidate.end], word)) {
                if (wrapped and candidate.start == anchor.start and candidate.end == anchor.end) return null;
                return candidate.start;
            }
            scan = wordRunAt(text, candidate.end);
            if (scan == null and !wrapped) {
                scan = wordRunAt(text, 0);
                wrapped = true;
            }
        }
        return null;
    }
    // Last matching run starting before the threshold; none wraps to the
    // document end, where the anchor itself is the only candidate left.
    var best: ?WordRange = null;
    var scan = wordRunAt(text, 0);
    while (scan) |candidate| {
        if (candidate.start >= threshold) break;
        if (std.mem.eql(u8, text[candidate.start..candidate.end], word)) best = candidate;
        scan = wordRunAt(text, candidate.end);
    }
    if (best) |found| return found.start;
    var last: ?WordRange = null;
    scan = wordRunAt(text, 0);
    while (scan) |candidate| {
        if (std.mem.eql(u8, text[candidate.start..candidate.end], word)) last = candidate;
        scan = wordRunAt(text, candidate.end);
    }
    if (last) |found| {
        if (found.start == anchor.start and found.end == anchor.end) return null;
        return found.start;
    }
    return null;
}

/// Jump the caret to the previous or next whole-word occurrence of the word
/// under the cursor. Returns the status message to show when nothing moved;
/// null when the caret moved. `status_message` is a `run` local, so the
/// caller displays the message the way `openFileInSession` reports through
/// its options pointer.
fn jumpWordOccurrence(h: *harness_mod.Harness, allocator: std.mem.Allocator, direction: i8) !?[]const u8 {
    const text = try h.editor().buffer.bytes(allocator);
    defer allocator.free(text);
    if (wordRangeAt(text, h.editor().cursor) == null) return "no word at cursor";
    const target = nextWordOccurrence(text, h.editor().cursor, direction > 0) orelse
        return "no other occurrence";
    try h.editor().cursorTo(target);
    h.editor().clearSelection();
    try h.refreshDisplay();
    return null;
}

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
    return token_colors[@backingInt(kind)];
}

pub const font_read_limit: std.Io.Limit = .limited(64 * 1024 * 1024);

fn documentControlRect(width: f32, top: f32, font_px: u32, kind: document_mod.Kind) batcher_mod.Rect {
    const em: f32 = @floatFromInt(font_px);
    const w = if (kind == .pdf) em * 14 else em * 9;
    return .{ .x = width - w - 8, .y = top - lineHeight(font_px), .w = w, .h = lineHeight(font_px) };
}
fn pointInRect(x: f32, y: f32, r: anytype) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}

const binary_probe_bytes: usize = 8192;
const binary_info_limit: std.Io.Limit = .limited(4096);

fn binaryFormat(bytes: []const u8) []const u8 {
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x7fELF")) return "ELF executable or object";
    if (bytes.len >= 2 and std.mem.eql(u8, bytes[0..2], "MZ")) return "Windows executable or DOS binary";
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x89PNG")) return "PNG image";
    if (bytes.len >= 5 and std.mem.eql(u8, bytes[0..5], "%PDF-")) return "PDF document";
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "!<arch>\n")) return "archive";
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "PK\x03\x04")) return "ZIP archive";
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x00asm")) return "WebAssembly module";
    if (bytes.len >= 4 and (std.mem.eql(u8, bytes[0..4], "\xCA\xFE\xBA\xBE") or
        std.mem.eql(u8, bytes[0..4], "\xCF\xFA\xED\xFE"))) return "Mach-O executable or object";
    return "binary data";
}

/// Cheap, bounded text/binary probe used before a file becomes an editor
/// buffer. It does not invoke a shell or an external process, so opening a
/// compiled binary cannot crash the parser/highlighter with arbitrary bytes.
fn probeBinary(io: std.Io, path: []const u8) !?[]const u8 {
    if (document_mod.kind(path) == .pdf) return null;
    var file = try std.Io.Dir.cwd().openFile(io, path, .{
        .allow_directory = false,
        .follow_symlinks = false,
    });
    defer file.close(io);
    var reader = file.reader(io, &.{});
    var probe: [binary_probe_bytes]u8 = undefined;
    const n = try reader.interface.readSliceShort(&probe);
    const bytes = probe[0..n];
    if (std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) {
        return binaryFormat(bytes);
    }
    return null;
}

/// Runs the native file-information utility for an explicitly opened binary.
/// The path is passed as an argv item, never interpolated into a shell
/// command. A missing utility or a non-zero exit only removes the optional
/// detail line; binary opening still succeeds using the bounded probe above.
fn binaryInfo(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?[]u8 {
    const result = switch (zig_builtin.os.tag) {
        .linux => blk: {
            const argv = [_][]const u8{ "file", "--brief", "--mime-type", path };
            break :blk std.process.run(allocator, io, .{
                .argv = &argv,
                .stdout_limit = binary_info_limit,
                .stderr_limit = binary_info_limit,
            }) catch return null;
        },
        .windows => blk: {
            const script = "$i=Get-Item -LiteralPath $args[0]; '{0} ({1} bytes)' -f $i.Name,$i.Length";
            const argv = [_][]const u8{
                "powershell.exe",
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                script,
                path,
            };
            break :blk std.process.run(allocator, io, .{
                .argv = &argv,
                .stdout_limit = binary_info_limit,
                .stderr_limit = binary_info_limit,
            }) catch return null;
        },
        else => return null,
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return null;
    const info = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (info.len == 0) return null;
    return allocator.dupe(u8, info) catch null;
}

fn binaryNotice(allocator: std.mem.Allocator, io: std.Io, path: []const u8, format: []const u8) ![]u8 {
    const info = binaryInfo(allocator, io, path);
    defer if (info) |details| allocator.free(details);
    if (info) |details| {
        return std.fmt.allocPrint(
            allocator,
            "Binary file\n\nPath: {s}\nType: {s}\nInfo: {s}\n\nRead-only binary notice.",
            .{ path, format, details },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "Binary file\n\nPath: {s}\nType: {s}\n\nRead-only binary notice.",
        .{ path, format },
    );
}

/// Reads the configured TTF or the bundled JetBrains Mono Nerd Font.
fn readFont(allocator: std.mem.Allocator, io: std.Io, configured: ?[]const u8) ![]u8 {
    return @import("../text/default_font.zig").read(allocator, io, configured);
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
pub fn contentTopPx(font_px: u32) f32 {
    return contentTopPxShown(font_px, true);
}
pub fn contentTopPxShown(font_px: u32, metrics_shown: bool) f32 {
    const metrics_top = if (!metrics_shown)
        top_pad_px
    else
        2 * top_pad_px + @as(f32, @floatFromInt(overlay_row_count)) * lineHeight(font_px);
    // One stable chrome row keeps tabs/file navigation above every surface.
    return metrics_top + lineHeight(font_px);
}
/// Content top includes one stable chrome row for tabs and file navigation.
/// Horizontal/vertical padding inside the picker panel.
pub const picker_pad_px: f32 = 10;

/// Document content starts below the metrics strip. Picker and palette panels
/// are drawn later over this area, so opening one never reflows the document.
pub fn documentTopPx(font_px: u32, metrics_shown: bool, picker_open: bool) f32 {
    _ = picker_open;
    return contentTopPxShown(font_px, metrics_shown);
}

/// The sidebar uses the row occupied by document tabs to its right. Keeping
/// this geometry separate lets the Explorer fill its column without moving
/// document content or changing tab hit targets.
pub fn sidebarTopPx(font_px: u32, metrics_shown: bool) f32 {
    return contentTopPxShown(font_px, metrics_shown) - lineHeight(font_px);
}

/// Height of the bottom status bar. One text line plus a little padding.
pub fn statusBarHeightPx(font_px: u32) f32 {
    return lineHeight(font_px) + 4;
}

/// Drawable height between a known content top and the status bar.
pub fn contentHeightAtTopPx(viewport_h: f32, top_px: f32, font_px: u32) f32 {
    return @max(0.0, viewport_h - top_px - statusBarHeightPx(font_px));
}

pub const PickerRect = struct { x: f32, y: f32, w: f32, h: f32 };

pub const CompletionPanelLayout = struct {
    rect: PickerRect,
    first: usize,
    shown: usize,
    row_height: f32,

    pub fn contains(self: CompletionPanelLayout, x: f32, y: f32) bool {
        return x >= self.rect.x and x < self.rect.x + self.rect.w and
            y >= self.rect.y and y < self.rect.y + self.rect.h;
    }

    pub fn rowAt(self: CompletionPanelLayout, x: f32, y: f32) ?usize {
        if (!self.contains(x, y)) return null;
        const row_top = self.rect.y + 4;
        if (y < row_top) return null;
        const visible_row: usize = @intFromFloat(@floor((y - row_top) / self.row_height));
        if (visible_row >= self.shown) return null;
        return self.first + visible_row;
    }
};

/// Completion geometry shared by drawing and mouse hit testing. The bottom
/// bound is the top of the terminal when it is visible, otherwise the status
/// bar, so suggestions never paint through another interactive surface.
pub fn completionPanelLayout(
    viewport_width: f32,
    content_left: f32,
    content_top: f32,
    content_bottom: f32,
    line_height: f32,
    caret: CaretPoint,
    item_count: usize,
    selected: usize,
    scroll: usize,
) ?CompletionPanelLayout {
    if (item_count == 0 or line_height <= 0 or content_bottom <= content_top) return null;
    const available_width = viewport_width - content_left - 8;
    if (available_width < 120) return null;

    const desired = @min(lsp_completion_mod.max_visible, item_count);
    const below_top = caret.y + line_height + 2;
    const below_space = @max(0.0, content_bottom - 4 - below_top);
    const above_space = @max(0.0, caret.y - 2 - (content_top + 4));
    const below_rows: usize = if (below_space >= line_height + 8)
        @intFromFloat(@floor((below_space - 8) / line_height))
    else
        0;
    const above_rows: usize = if (above_space >= line_height + 8)
        @intFromFloat(@floor((above_space - 8) / line_height))
    else
        0;
    const place_below = below_rows >= desired or below_rows >= above_rows;
    const capacity = if (place_below) below_rows else above_rows;
    const shown = @min(desired, capacity);
    if (shown == 0) return null;

    var first = @min(scroll, item_count - shown);
    const clamped_selected = @min(selected, item_count - 1);
    if (clamped_selected < first) first = clamped_selected;
    if (clamped_selected >= first + shown) first = clamped_selected - shown + 1;

    const panel_width = @min(@as(f32, 460), available_width);
    const panel_height = @as(f32, @floatFromInt(shown)) * line_height + 8;
    const panel_x = std.math.clamp(caret.x, content_left + 4, viewport_width - panel_width - 4);
    const panel_y = if (place_below) below_top else caret.y - panel_height - 2;
    return .{
        .rect = .{ .x = panel_x, .y = panel_y, .w = panel_width, .h = panel_height },
        .first = first,
        .shown = shown,
        .row_height = line_height,
    };
}

/// Geometry of the picker panel: a top band that takes its space out of the
/// document area. Shared by the input handlers and the draw path, so a click
/// can never disagree with what is on screen.
pub fn pickerPanelRect(viewport_w: f32, left_px: f32, font_px: u32, top_px: f32, rows: usize) PickerRect {
    const inner_left = left_px;
    const inner_w = @max(0.0, viewport_w - inner_left - content_left_px);
    const w = @min(inner_w, @max(520.0, inner_w * 0.62));
    return .{
        .x = inner_left + @round((inner_w - w) * 0.5),
        .y = top_px,
        .w = w,
        .h = 2 * picker_pad_px + lineHeight(font_px) * (1 + @as(f32, @floatFromInt(rows))),
    };
}

/// Ranked-list row under a panel y, or null in the query line / below the list.
pub fn pickerRowAt(panel: PickerRect, font_px: u32, py: f32) ?usize {
    const list_top = panel.y + picker_pad_px + lineHeight(font_px);
    if (py < list_top) return null;
    return @intFromFloat(@floor((py - list_top) / lineHeight(font_px)));
}
/// The first-open language prompt has a third answer: "Never", which is
/// persisted so this language stops asking across sessions.
pub const LanguagePromptChoice = enum { yes, no, never };

const LanguagePromptLayout = struct {
    rect: batcher_mod.Rect,
    row: f32,

    fn button(self: LanguagePromptLayout, choice: LanguagePromptChoice) batcher_mod.Rect {
        const pad = self.row * 0.7;
        const gap = self.row * 0.3;
        const w = (self.rect.w - 2 * pad - 2 * gap) / 3;
        return .{
            .x = self.rect.x + pad + @as(f32, @floatFromInt(@backingInt(choice))) * (w + gap),
            .y = self.rect.y + self.row * 4.65,
            .w = w,
            .h = self.row * 1.12,
        };
    }
};

fn languagePromptLayout(viewport_w: f32, viewport_h: f32, font_px: u32) LanguagePromptLayout {
    const available_w = @max(1, viewport_w - 24);
    const available_h = @max(1, viewport_h - 24);
    const row = @min(lineHeight(font_px), @min(available_w / 19, available_h / 7.1));
    const w = @min(available_w, @max(460, row * 19));
    const h = row * 7.1;
    return .{ .rect = .{ .x = @round((viewport_w - w) * 0.5), .y = @round((viewport_h - h) * 0.5), .w = w, .h = h }, .row = row };
}

fn languagePromptChoiceAt(layout: LanguagePromptLayout, px: f32, py: f32) ?LanguagePromptChoice {
    for ([_]LanguagePromptChoice{ .yes, .no, .never }) |choice| {
        if (pointInRect(px, py, layout.button(choice))) return choice;
    }
    return null;
}

/// Human-facing name for a catalog id. The installer uses the exact id.
pub fn languageDisplayName(name: []const u8, buf: []u8) []const u8 {
    const pairs = [_]struct { id: []const u8, label: []const u8 }{
        .{ .id = "c", .label = "C" },
        .{ .id = "cpp", .label = "C++" },
        .{ .id = "python", .label = "Python" },
        .{ .id = "typescript", .label = "TypeScript" },
        .{ .id = "typescriptreact", .label = "TypeScript React" },
        .{ .id = "javascript", .label = "JavaScript" },
        .{ .id = "javascriptreact", .label = "JavaScript React" },
        .{ .id = "json", .label = "JSON" },
        .{ .id = "jsonc", .label = "JSONC" },
        .{ .id = "html", .label = "HTML" },
        .{ .id = "css", .label = "CSS" },
        .{ .id = "scss", .label = "SCSS" },
        .{ .id = "less", .label = "Less" },
        .{ .id = "yaml", .label = "YAML" },
        .{ .id = "shellscript", .label = "Shell" },
        .{ .id = "zig", .label = "Zig" },
        .{ .id = "rust", .label = "Rust" },
        .{ .id = "go", .label = "Go" },
        .{ .id = "lua", .label = "Lua" },
        .{ .id = "markdown", .label = "Markdown" },
        .{ .id = "scheme", .label = "Scheme" },
        .{ .id = "clojure", .label = "Clojure" },
    };
    for (pairs) |pair| {
        if (std.mem.eql(u8, name, pair.id)) {
            const take = @min(pair.label.len, buf.len);
            @memcpy(buf[0..take], pair.label[0..take]);
            return buf[0..take];
        }
    }
    const take = @min(name.len, buf.len);
    @memcpy(buf[0..take], name[0..take]);
    if (take != 0) buf[0] = std.ascii.toUpper(buf[0]);
    return buf[0..take];
}

pub const ClosePromptChoice = enum { yes, no };
/// Which decision the Yes/No prompt is making: quitting the session, or
/// killing the current buffer (Meta+Shift+K).
pub const ClosePromptKind = enum { quit, buffer_close };
pub const ClosePromptRect = struct { x: f32, y: f32, w: f32, h: f32 };

pub fn closePromptRect(viewport_w: f32, viewport_h: f32, font_px: u32) ClosePromptRect {
    const line_h = lineHeight(font_px);
    const natural_w = @max(420.0, @as(f32, @floatFromInt(font_px)) * 14 * 0.62 + 2 * picker_pad_px);
    const w: f32 = @max(1, @min(natural_w, viewport_w - 2 * content_left_px));
    const h = 4 * line_h + 2 * picker_pad_px;
    return .{
        .x = @round((viewport_w - w) * 0.5),
        .y = @round((viewport_h - h) * 0.5),
        .w = w,
        .h = h,
    };
}

pub fn closePromptChoiceAt(rect: ClosePromptRect, font_px: u32, px: f32, py: f32) ?ClosePromptChoice {
    const button_y = rect.y + 2 * picker_pad_px + 2 * lineHeight(font_px);
    if (py < button_y or py > button_y + lineHeight(font_px)) return null;
    if (px < rect.x or px > rect.x + rect.w) return null;
    return if (px < rect.x + rect.w * 0.5) .yes else .no;
}

/// Applies a buffer-close prompt decision. Yes saves a file-backed buffer and
/// closes it once the save lands; No closes now, discarding changes. A
/// memory-only buffer cannot be saved, so Yes keeps it open with a message —
/// the same answer the quit prompt gives.
fn applyBufferCloseChoice(
    choice: ClosePromptChoice,
    journal: ?*persistence_mod.Journal,
    save_requested: *bool,
    close_after_save: *bool,
    close_force: *bool,
    events: *std.ArrayList(harness_mod.InputEvent),
    allocator: std.mem.Allocator,
    status_message: *[]const u8,
) !void {
    if (choice == .yes) {
        if (journal != null) {
            save_requested.* = true;
            close_after_save.* = true;
        } else {
            status_message.* = "this buffer cannot be saved";
        }
    } else {
        close_force.* = true;
        try events.append(allocator, .buffer_close);
    }
}

/// Drawable height available between the content top and the status bar.
pub fn contentHeightPxShown(viewport_h: u32, font_px: u32, metrics_shown: bool) f32 {
    const available = @as(f32, @floatFromInt(viewport_h)) -
        contentTopPxShown(font_px, metrics_shown) - statusBarHeightPx(font_px);
    return @max(0.0, available);
}

pub fn contentHeightPx(viewport_h: u32, font_px: u32) f32 {
    return contentHeightPxShown(viewport_h, font_px, true);
}

/// Top edge of the status bar in window pixels.
pub fn statusBarTopPx(viewport_h: u32, font_px: u32) f32 {
    return @max(0.0, @as(f32, @floatFromInt(viewport_h)) - statusBarHeightPx(font_px));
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

// The review controls occupy a visual row without becoming document text.
const ReviewRows = struct {
    hint: ?usize = null,

    fn rowForLine(self: ReviewRows, line: usize) usize {
        return if (self.hint) |hint| line + @intFromBool(line >= hint) else line;
    }

    fn sourceBoundary(self: ReviewRows, row: usize) usize {
        return if (self.hint) |hint| row - @intFromBool(row > hint) else row;
    }

    fn lineAtRow(self: ReviewRows, row: usize) ?usize {
        return if (self.hint == row) null else self.sourceBoundary(row);
    }

    fn rowCount(self: ReviewRows, lines: usize) usize {
        return lines + @intFromBool(self.hint != null);
    }

    fn visibleLines(self: ReviewRows, rows: LineRange) LineRange {
        const first = self.sourceBoundary(rows.first);
        return .{ .first = first, .count = self.sourceBoundary(rows.first + rows.count) - first };
    }
};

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

/// Screen top y of a document line under animated scroll. The metrics
/// variant shifts the whole document up when the strip is hidden.
pub fn lineTopYShown(line_index: usize, scroll_y_px: f32, font_px: u32, metrics_shown: bool) f32 {
    return contentTopPxShown(font_px, metrics_shown) +
        @as(f32, @floatFromInt(line_index)) * lineHeight(font_px) -
        scroll_y_px;
}

pub fn lineTopY(line_index: usize, scroll_y_px: f32, font_px: u32) f32 {
    return lineTopYShown(line_index, scroll_y_px, font_px, true);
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

/// A wheel arriving after an idle wait is new motion. The elapsed idle time
/// belongs to the old, settled frame and must not advance the new scroll by
/// tens of milliseconds before its first presentation.
pub fn scrollAnimationDeltaSeconds(frame_dt: f32, new_wheel_motion: bool, refresh_hz: f32) f32 {
    if (!new_wheel_motion or !std.math.isFinite(refresh_hz) or refresh_hz <= 0) return frame_dt;
    return @min(frame_dt, 1.0 / refresh_hz);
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

/// A click uses the nearest caret edge; a drag can use the boundaries of the
/// character under the press so its right half does not silently skip it.
pub const MouseTextHit = struct { caret: usize, cell_start: usize, cell_end: usize };

pub fn byteHitAtX(font: *outline_mod.Font, line: []const u8, x: f32) !MouseTextHit {
    if (!std.math.isFinite(x) or x <= 0) return .{ .caret = 0, .cell_start = 0, .cell_end = 0 };
    var byte: usize = 0;
    var pen: f32 = 0;
    var column: usize = 0;
    while (byte < line.len) {
        const width = std.unicode.utf8ByteSequenceLength(line[byte]) catch 1;
        const end = @min(line.len, byte + width);
        const cp = std.unicode.utf8Decode(line[byte..end]) catch 0xFFFD;
        const glyph = try shape.nextGlyph(font, cp, &column);
        if (x < pen + glyph.advance) return .{
            .caret = if (x < pen + glyph.advance * 0.5) byte else end,
            .cell_start = byte,
            .cell_end = end,
        };
        pen += glyph.advance;
        byte = end;
    }
    return .{ .caret = line.len, .cell_start = line.len, .cell_end = line.len };
}

pub fn byteOffsetAtX(font: *outline_mod.Font, line: []const u8, x: f32) !usize {
    return (try byteHitAtX(font, line, x)).caret;
}

/// SDL mouse coordinates are logical pixels; the document origin is already
/// in drawable pixels. Restore the pane font before measuring (the last draw
/// may have left the shared font at the status bar or popup size).
fn documentHitAtMouseX(font: *outline_mod.Font, font_px: f32, line: []const u8, mouse_x: f32, display_scale: f32, left_px: f32) !MouseTextHit {
    font.setPixelHeight(font_px);
    return byteHitAtX(font, line, mouse_x * display_scale - left_px);
}

fn documentByteAtMouseX(font: *outline_mod.Font, font_px: f32, line: []const u8, mouse_x: f32, display_scale: f32, left_px: f32) !usize {
    return (try documentHitAtMouseX(font, font_px, line, mouse_x, display_scale, left_px)).caret;
}

pub fn mouseDragThresholdPassed(press: harness_mod.MousePoint, current: harness_mod.MousePoint) bool {
    return @abs(current.x - press.x) >= 3 or @abs(current.y - press.y) >= 3;
}

pub fn mouseDragAnchor(start: usize, end: usize, press: harness_mod.MousePoint, press_line: usize, current: harness_mod.MousePoint, current_line: usize) usize {
    return if (current_line > press_line or (current_line == press_line and current.x >= press.x)) start else end;
}

/// Convert drawable-pixel mouse y to a document line below `top_px`. Content
/// chrome and the status bar are deliberately not editor hit targets.
pub fn documentLineAtTop(y: f32, scroll_y_px: f32, font_px: u32, line_count: usize, content_h_px: f32, top_px: f32) ?usize {
    if (!std.math.isFinite(y) or y < top_px or y >= top_px + content_h_px or line_count == 0) return null;
    const row = @as(usize, @intFromFloat(@floor((y - top_px + @max(0.0, scroll_y_px)) / lineHeight(font_px))));
    return if (row < line_count) row else line_count - 1;
}

pub fn documentLineAtY(y: f32, scroll_y_px: f32, font_px: u32, line_count: usize, content_h_px: f32) ?usize {
    return documentLineAtTop(y, scroll_y_px, font_px, line_count, content_h_px, contentTopPx(font_px));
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
    if (col < line.len and line[col] == '\t') {
        var column: usize = 0;
        const width: usize = @max(1, font.tab_columns);
        for (line[0..col]) |byte| {
            if (byte == '\t') {
                column += width - column % width;
            } else if ((byte & 0xc0) != 0x80) {
                column += 1;
            }
        }
        const space = font.glyph(' ') catch return cursor_width_px;
        return space.advance * @as(f32, @floatFromInt(width - column % width));
    }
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
pub fn renderedCaretAt(cursor_x_px: f32, cursor_y_px: f32, scroll_y_px: f32, left_px: f32, top_px: f32) CaretPoint {
    return .{
        .x = left_px + cursor_x_px,
        .y = top_px + cursor_y_px - scroll_y_px,
    };
}

pub fn renderedCaret(cursor_x_px: f32, cursor_y_px: f32, scroll_y_px: f32, font_px: u32) CaretPoint {
    return renderedCaretAt(cursor_x_px, cursor_y_px, scroll_y_px, content_left_px, contentTopPx(font_px));
}

/// Screen top y of a document line when the content top is already known
/// (metrics overlay hidden, picker reserving space, etc.).
pub fn lineTopAt(top_px: f32, line_index: usize, scroll_y_px: f32, font_px: u32) f32 {
    return top_px +
        @as(f32, @floatFromInt(line_index)) * lineHeight(font_px) -
        scroll_y_px;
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
    visual_blocks: []const modal_mod.Effect.Range = &.{},
    // Presentation geometry and animation the batch is built from.
    window_width: u32 = 0,
    window_height: u32 = 0,
    layout_font_px: u32 = 0,
    zoom_bits: u32 = 0,
    pane_font_px: [4]f32 = .{ 0, 0, 0, 0 },
    chrome_font_px: f32 = 0,
    scroll_value_bits: u32 = 0,
    scroll_target_bits: u32 = 0,
    cursor_x_value_bits: u32 = 0,
    cursor_x_target_bits: u32 = 0,
    cursor_y_value_bits: u32 = 0,
    cursor_y_target_bits: u32 = 0,
    blink_visible: bool = true,
    document_focused: bool = true,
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
    lsp_snapshot_revision: u64 = 0,
    // LSP completion response identity and selection. The retained response
    // bytes themselves are immutable; revision changes on adopt/move/clear.
    lsp_completion_revision: u64 = 0,
    // Picker: open/kind/selection/window inputs, query bytes, and the scan
    // state the panel renders (identity via the scan's own generation).
    picker_open: bool = false,
    picker_kind: picker_mod.Kind = .files,
    picker_selected: usize = 0,
    picker_hovered: usize = 0,
    picker_scroll: usize = 0,
    picker_ranked_len: usize = 0,
    picker_entries_len: usize = 0,
    picker_query: []const u8 = "",
    scan_cache_len: usize = 0,
    scan_cache_generation: u64 = 0,
    scan_failed: bool = false,
    scan_capped: bool = false,
    scan_status: ?[]const u8 = null,
    remote_prompt_kind: ?remote_workspace_mod.Kind = null,
    remote_prompt_text: []const u8 = "",
    remote_prompt_failed: bool = false,
    create_prompt_kind: ?CreatePromptKind = null,
    create_prompt_text: []const u8 = "",
    create_prompt_cursor: usize = 0,
    create_prompt_failed: bool = false,
    // Find bar (Ctrl+F): open flag, query bytes, and the match status the
    // bar renders. Offsets never change without the query changing, so
    // identity rides the query hash.
    find_open: bool = false,
    find_query: []const u8 = "",
    find_current: usize = 0,
    find_total: usize = 0,
    // Close confirmation overlay: both opening it and moving its selection
    // change pixels even though neither changes the document.
    close_prompt_open: bool = false,
    close_prompt_choice: ClosePromptChoice = .yes,
    close_prompt_kind: ClosePromptKind = .quit,
    language_prompt_open: bool = false,
    language_prompt_choice: LanguagePromptChoice = .yes,
    language_prompt_name: []const u8 = "",
    // Inline keyboard owners (Ctrl+E instruction box, Ctrl+K/Ctrl+L prompt).
    // Their bytes and caret are the ONLY visible change while typing, so the
    // idle gate must observe them or the box freezes until the caret blinks.
    edit_prompt_open: bool = false,
    edit_prompt_text: []const u8 = "",
    edit_prompt_cursor: usize = 0,
    edit_model_name: []const u8 = "",
    edit_model_choices: usize = 0,
    edit_model_menu: bool = false,
    edit_model_custom: bool = false,
    chat_visible: bool = false,
    agent_prompt_open: bool = false,
    agent_prompt_text: []const u8 = "",
    agent_prompt_cursor: usize = 0,
    language_install_active: bool = false,
    language_install_name: []const u8 = "",
    pane_count: usize = 1,
    pane_active_id: u64 = 1,
    pane_active_kind: panes_mod.PaneKind = .editor,
    pane_fullscreen: bool = false,
    tree_visible: bool = true,
    tree_focused: bool = false,
    tree_selected: usize = 0,
    tree_hovered: usize = 0,
    tree_control_hovered: u8 = 0,
    tree_context_revision: u64 = 0,
    tree_generation: u64 = 0,
    tree_loading: bool = false,
    tree_view_path: []const u8 = "",
    tree_history_index: usize = 0,
    tree_history_len: usize = 0,
    tree_scan_generation: u64 = 0,
    tree_width_px: f32 = 0,
    tree_width_manual: bool = false,
    terminal_height_px: f32 = 0,
    chat_width_px: f32 = 0,
    terminal_visible: bool = false,
    terminal_focused: bool = false,
    terminal_active_tab: usize = 0,
    terminal_tab_count: usize = 0,
    terminal_scrollback_generation: u64 = 0,
    active_workspace: usize = 0,
    navigation_mode: NavigationMode = .lsp,
    agent_phase: agent_chat_mod.Phase = .idle,
    agent_surface: ?agent_chat_mod.Surface = null,
    agent_request_id: i64 = 0,
    agent_stream_len: usize = 0,
    agent_history_count: usize = 0,
    agent_history_bytes: usize = 0,
    workspace_phase: agent_workspace_mod.Phase = .idle,
    workspace_surface: ?agent_workspace_mod.Surface = null,
    workspace_request_id: i64 = 0,
    workspace_timeline_count: usize = 0,
    workspace_timeline_index: usize = 0,
    workspace_selected_sequence: u64 = 0,
    workspace_context_root: u64 = 0,
    workspace_context_files: usize = 0,
    workspace_context_bytes: usize = 0,
    workspace_prompt_len: usize = 0,
    workspace_stream_len: usize = 0,
    /// Faded-in scheme result opacity (0 while no result is shown) — the
    /// pre-layout fingerprint must observe the spring or idle-skip would
    /// freeze the fade mid-flight.
    scheme_alpha_bits: u32 = 0,
    scheme_result_line: usize = 0,
    scheme_result_ok: bool = false,
    scheme_result_text: []const u8 = "",
    notebook_revision: u64 = 0,
    notebook_cache_generation: u64 = 0,
    notebook_canvas_fingerprint: u64 = 0,
    notebook_scroll_bits: u32 = 0,
    notebook_scroll_x_bits: u32 = 0,
    clojure_alpha_bits: u32 = 0,
    clojure_result_line: usize = 0,
    clojure_result_ok: bool = false,
    clojure_result_text: []const u8 = "",
    open_path: []const u8 = "",
    status_message: []const u8 = "",
    status_copied: bool = false,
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
    hashStateField(&h, @backingInt(s.modal_mode));
    hashStateField(&h, s.modal_count);
    hashStateField(&h, s.modal_search_direction);
    hashStateBytes(&h, s.command_text);
    hashStateRange(&h, s.visual_span);
    hashStateField(&h, s.visual_blocks.len);
    for (s.visual_blocks) |range| {
        hashStateField(&h, range.start);
        hashStateField(&h, range.end);
    }
    hashStateField(&h, s.window_width);
    hashStateField(&h, s.window_height);
    hashStateField(&h, s.layout_font_px);
    hashStateField(&h, s.zoom_bits);
    hashStateField(&h, s.pane_font_px);
    hashStateField(&h, s.chrome_font_px);
    hashStateField(&h, s.scroll_value_bits);
    hashStateField(&h, s.scroll_target_bits);
    hashStateField(&h, s.cursor_x_value_bits);
    hashStateField(&h, s.cursor_x_target_bits);
    hashStateField(&h, s.cursor_y_value_bits);
    hashStateField(&h, s.cursor_y_target_bits);
    hashStateField(&h, s.blink_visible);
    hashStateField(&h, s.document_focused);
    hashStateBytes(&h, s.composition);
    hashStateField(&h, s.animator_spans.len);
    for (s.animator_spans) |span| {
        hashStateField(&h, span.id);
        hashStateField(&h, @backingInt(span.kind));
        hashStateField(&h, span.line);
        hashStateField(&h, span.first);
        hashStateField(&h, span.count);
        hashStateField(&h, @as(u32, @bitCast(span.scale.value)));
    }
    hashStateField(&h, @backingInt(s.ghost_phase));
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
        hashStateField(&h, @backingInt(hunk.decision));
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
    hashStateField(&h, s.lsp_snapshot_revision);
    hashStateField(&h, s.lsp_completion_revision);
    hashStateField(&h, s.picker_open);
    hashStateField(&h, @backingInt(s.picker_kind));
    hashStateField(&h, s.picker_selected);
    hashStateField(&h, s.picker_hovered);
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
    if (s.remote_prompt_kind) |kind| {
        hashStateField(&h, @as(u64, 1));
        hashStateField(&h, @backingInt(kind));
    } else hashStateField(&h, @as(u64, 0));
    hashStateBytes(&h, s.remote_prompt_text);
    hashStateField(&h, s.remote_prompt_failed);
    if (s.create_prompt_kind) |kind| {
        hashStateField(&h, @as(u64, 1));
        hashStateField(&h, @backingInt(kind));
    } else hashStateField(&h, @as(u64, 0));
    hashStateBytes(&h, s.create_prompt_text);
    hashStateField(&h, s.create_prompt_cursor);
    hashStateField(&h, s.create_prompt_failed);
    hashStateField(&h, s.find_open);
    hashStateBytes(&h, s.find_query);
    hashStateField(&h, s.find_current);
    hashStateField(&h, s.find_total);
    hashStateField(&h, s.close_prompt_open);
    hashStateField(&h, @backingInt(s.close_prompt_choice));
    hashStateField(&h, @backingInt(s.close_prompt_kind));
    hashStateField(&h, s.language_prompt_open);
    hashStateField(&h, @backingInt(s.language_prompt_choice));
    hashStateBytes(&h, s.language_prompt_name);
    hashStateField(&h, s.edit_prompt_open);
    hashStateBytes(&h, s.edit_prompt_text);
    hashStateField(&h, s.edit_prompt_cursor);
    hashStateBytes(&h, s.edit_model_name);
    hashStateField(&h, s.edit_model_choices);
    hashStateField(&h, s.edit_model_menu);
    hashStateField(&h, s.edit_model_custom);
    hashStateField(&h, s.chat_visible);
    hashStateField(&h, s.agent_prompt_open);
    hashStateBytes(&h, s.agent_prompt_text);
    hashStateField(&h, s.agent_prompt_cursor);
    hashStateField(&h, s.language_install_active);
    hashStateBytes(&h, s.language_install_name);
    hashStateField(&h, s.pane_count);
    hashStateField(&h, s.pane_active_id);
    hashStateField(&h, @backingInt(s.pane_active_kind));
    hashStateField(&h, s.pane_fullscreen);
    hashStateField(&h, s.tree_visible);
    hashStateField(&h, s.tree_focused);
    hashStateField(&h, s.tree_selected);
    hashStateField(&h, s.tree_hovered);
    hashStateField(&h, s.tree_control_hovered);
    hashStateField(&h, s.tree_context_revision);
    hashStateField(&h, s.tree_generation);
    hashStateField(&h, s.tree_loading);
    hashStateBytes(&h, s.tree_view_path);
    hashStateField(&h, s.tree_history_index);
    hashStateField(&h, s.tree_history_len);
    hashStateField(&h, s.tree_scan_generation);
    hashStateField(&h, @as(u32, @bitCast(s.tree_width_px)));
    hashStateField(&h, s.tree_width_manual);
    hashStateField(&h, @as(u32, @bitCast(s.terminal_height_px)));
    hashStateField(&h, @as(u32, @bitCast(s.chat_width_px)));
    hashStateField(&h, s.terminal_visible);
    hashStateField(&h, s.terminal_focused);
    hashStateField(&h, s.terminal_active_tab);
    hashStateField(&h, s.terminal_tab_count);
    hashStateField(&h, s.terminal_scrollback_generation);
    hashStateField(&h, s.active_workspace);
    hashStateField(&h, @backingInt(s.navigation_mode));
    hashStateField(&h, @backingInt(s.agent_phase));
    if (s.agent_surface) |surface| {
        hashStateField(&h, @as(u64, 1));
        hashStateField(&h, @backingInt(surface));
    } else hashStateField(&h, @as(u64, 0));
    hashStateField(&h, s.agent_request_id);
    hashStateField(&h, s.agent_stream_len);
    hashStateField(&h, s.agent_history_count);
    hashStateField(&h, s.agent_history_bytes);
    hashStateField(&h, @backingInt(s.workspace_phase));
    if (s.workspace_surface) |surface| {
        hashStateField(&h, @as(u64, 1));
        hashStateField(&h, @backingInt(surface));
    } else hashStateField(&h, @as(u64, 0));
    hashStateField(&h, s.workspace_request_id);
    hashStateField(&h, s.workspace_timeline_count);
    hashStateField(&h, s.workspace_timeline_index);
    hashStateField(&h, s.workspace_selected_sequence);
    hashStateField(&h, s.workspace_context_root);
    hashStateField(&h, s.workspace_context_files);
    hashStateField(&h, s.workspace_context_bytes);
    hashStateField(&h, s.workspace_prompt_len);
    hashStateField(&h, s.workspace_stream_len);
    hashStateField(&h, s.scheme_alpha_bits);
    hashStateField(&h, s.scheme_result_line);
    hashStateField(&h, s.scheme_result_ok);
    hashStateBytes(&h, s.scheme_result_text);
    hashStateField(&h, s.notebook_revision);
    hashStateField(&h, s.notebook_cache_generation);
    hashStateField(&h, s.notebook_canvas_fingerprint);
    hashStateField(&h, s.notebook_scroll_bits);
    hashStateField(&h, s.notebook_scroll_x_bits);
    hashStateField(&h, s.clojure_alpha_bits);
    hashStateField(&h, s.clojure_result_line);
    hashStateField(&h, s.clojure_result_ok);
    hashStateBytes(&h, s.clojure_result_text);
    hashStateBytes(&h, s.open_path);
    hashStateBytes(&h, s.status_message);
    hashStateField(&h, s.status_copied);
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

fn environmentValue(name: [:0]const u8) ?[]const u8 {
    const raw = std.c.getenv(name.ptr) orelse return null;
    const value = std.mem.span(raw);
    return if (value.len == 0) null else value;
}

fn projectRootForPath(path: []const u8) []const u8 {
    if (path.len == 0 or std.mem.eql(u8, path, ".")) return ".";
    return std.fs.path.dirname(path) orelse ".";
}

fn remoteWorkerExecute(
    _: *anyopaque,
    _: *const remote_workspace_mod.Request,
    _: []const []const u8,
    message: []u8,
) !usize {
    const text = "remote worker request accepted";
    if (message.len < text.len) return error.MessageTooLarge;
    @memcpy(message[0..text.len], text);
    return text.len;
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

    fn lineAt(self: Document, offset: usize) usize {
        return std.sort.upperBound(usize, self.starts, offset, struct {
            fn compare(at: usize, start: usize) std.math.Order {
                return std.math.order(at, start);
            }
        }.compare) - 1;
    }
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
        if (std.mem.startsWith(u8, token, "wheel:")) {
            var coords = std.mem.splitScalar(u8, token[6..], ',');
            var values: [4]f32 = undefined;
            for (&values) |*value| {
                value.* = std.fmt.parseFloat(f32, coords.next() orelse return error.InvalidScript) catch return error.InvalidScript;
                if (!std.math.isFinite(value.*)) return error.InvalidScript;
            }
            if (coords.next() != null) return error.InvalidScript;
            try actions.append(allocator, .{ .key = .{ .mouse_wheel = .{ .mouse_x = values[0], .mouse_y = values[1], .x = values[2], .y = values[3] } } });
            continue;
        }
        if (std.mem.startsWith(u8, token, "click:") or std.mem.startsWith(u8, token, "dclick:") or std.mem.startsWith(u8, token, "rightclick:") or std.mem.startsWith(u8, token, "down:") or
            std.mem.startsWith(u8, token, "up:") or std.mem.startsWith(u8, token, "move:"))
        {
            const colon = std.mem.indexOfScalar(u8, token, ':').?;
            var coords = std.mem.splitScalar(u8, token[colon + 1 ..], ',');
            const x = std.fmt.parseFloat(f32, coords.next() orelse return error.InvalidScript) catch return error.InvalidScript;
            const y = std.fmt.parseFloat(f32, coords.next() orelse return error.InvalidScript) catch return error.InvalidScript;
            if (coords.next() != null or !std.math.isFinite(x) or !std.math.isFinite(y)) return error.InvalidScript;
            const mouse: harness_mod.MouseButton = .{
                .x = x,
                .y = y,
                .button = if (std.mem.startsWith(u8, token, "rightclick:")) platform_mod.c.SDL_BUTTON_RIGHT else platform_mod.c.SDL_BUTTON_LEFT,
                // `dclick:` is the second press of a double click.
                .clicks = if (std.mem.startsWith(u8, token, "dclick:")) 2 else 1,
            };
            if (std.mem.startsWith(u8, token, "move:")) {
                try actions.append(allocator, .{ .key = .{ .mouse_motion = .{ .x = x, .y = y } } });
            } else {
                if (!std.mem.startsWith(u8, token, "up:")) try actions.append(allocator, .{ .key = .{ .mouse_button_down = mouse } });
                if (!std.mem.startsWith(u8, token, "down:")) try actions.append(allocator, .{ .key = .{ .mouse_button_up = mouse } });
            }
            continue;
        }
        const chord = platform_mod.scriptChord(token) orelse return error.InvalidScript;
        const event = platform_mod.matchBinding(bindings, chord, .{ .vim_mode = "any", .language = "plain_text" }) orelse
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

/// Fit a UTF-8 prefix using shaped advances, reserving a complete ellipsis.
/// Only the visible prefix reaches the quad builder; clipping also contains
/// unusual glyph bearings inside the panel.
fn drawTreeLabel(arena: std.mem.Allocator, batcher: *batcher_mod.Batcher, font: *outline_mod.Font, label: []const u8, x: f32, top: f32, right: f32, height: f32, baseline: f32, color: [4]u8) !void {
    if (right <= x) return;
    const available = right - x;
    const ellipsis_w = (try font.glyph('…')).advance;
    const view = try std.unicode.Utf8View.init(label);
    var it = view.iterator();
    var column: usize = 0;
    var width: f32 = 0;
    var prefix: usize = 0;
    var truncated = false;
    while (it.nextCodepoint()) |cp| {
        width += (try shape.nextGlyph(font, cp, &column)).advance;
        if (width <= available - ellipsis_w) prefix = it.i;
        if (width > available) {
            truncated = true;
            break;
        }
    }
    const parent = batcher.activeScissor();
    const clip_top = @max(top, parent.y);
    const clip_left = @max(x, parent.x);
    batcher.pushScissor(.{ .x = clip_left, .y = clip_top, .w = @max(0, @min(right, parent.x + parent.w) - clip_left), .h = @max(0, @min(top + height, parent.y + parent.h) - clip_top) });
    defer batcher.popScissor();
    const written = try drawText(arena, batcher, font, if (truncated) label[0..prefix] else label, x, top + baseline, color);
    if (truncated) _ = try drawText(arena, batcher, font, "…", x + written, top + baseline, color);
}

fn drawLspDiagnosticNote(arena: std.mem.Allocator, batcher: *batcher_mod.Batcher, font: *outline_mod.Font, message: []const u8, left: f32, right: f32, top: f32, height: f32, baseline: f32, color: [4]u8) !void {
    const attribution_width = try shape.runWidth(font, &.{ 'L', 'S', 'P', ':', ' ' }, &.{});
    const available = right - left - attribution_width;
    const ellipsis_width = (try font.glyph('…')).advance;
    if (available < ellipsis_width) return;
    const first_end = std.mem.indexOfAny(u8, message, "\r\n") orelse message.len;
    const label = message[0..first_end];
    const view = try std.unicode.Utf8View.init(label);
    var it = view.iterator();
    var column: usize = 0;
    var width: f32 = 0;
    var prefix: usize = 0;
    var prefix_width: f32 = 0;
    var truncated = false;
    while (it.nextCodepoint()) |cp| {
        width += (try shape.nextGlyph(font, cp, &column)).advance;
        if (width <= available - ellipsis_width) {
            prefix = it.i;
            prefix_width = width;
        }
        if (width > available) {
            truncated = true;
            break;
        }
    }
    const shown_width = if (truncated) prefix_width + ellipsis_width else width;
    const x = right - attribution_width - shown_width;
    const parent = batcher.activeScissor();
    const clip_top = @max(top, parent.y);
    const clip_left = @max(left, parent.x);
    batcher.pushScissor(.{ .x = clip_left, .y = clip_top, .w = @max(0, @min(right, parent.x + parent.w) - clip_left), .h = @max(0, @min(top + height, parent.y + parent.h) - clip_top) });
    defer batcher.popScissor();
    _ = try drawText(arena, batcher, font, "LSP: ", x, top + baseline, color);
    const written = try drawText(arena, batcher, font, if (truncated) label[0..prefix] else label, x + attribution_width, top + baseline, color);
    if (truncated) _ = try drawText(arena, batcher, font, "…", x + attribution_width + written, top + baseline, color);
}
/// Shorten long file paths in the middle: keep the filename visible while
/// the directory prefix ends in an ellipsis. Draw within the row scissor.
fn drawPickerPath(arena: std.mem.Allocator, batcher: *batcher_mod.Batcher, font: *outline_mod.Font, path: []const u8, x: f32, top: f32, right: f32, height: f32, baseline: f32, color: [4]u8) !void {
    if (right <= x) return;
    const view = try std.unicode.Utf8View.init(path);
    var it = view.iterator();
    var column: usize = 0;
    var width: f32 = 0;
    while (it.nextCodepoint()) |cp| {
        width += (try shape.nextGlyph(font, cp, &column)).advance;
        if (width > right - x) break;
    }
    if (width <= right - x) {
        _ = try drawText(arena, batcher, font, path, x, top + baseline, color);
        return;
    }
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse {
        try drawTreeLabel(arena, batcher, font, path, x, top, right, height, baseline, color);
        return;
    };
    const filename = path[slash + 1 ..];
    const name_view = try std.unicode.Utf8View.init(filename);
    var name_it = name_view.iterator();
    column = 0;
    var name_width: f32 = 0;
    while (name_it.nextCodepoint()) |cp| {
        name_width += (try shape.nextGlyph(font, cp, &column)).advance;
    }
    const separator_w = (try font.glyph('/')).advance;
    if (name_width + separator_w >= right - x) {
        try drawTreeLabel(arena, batcher, font, filename, x, top, right, height, baseline, color);
        return;
    }
    const name_x = right - name_width;
    const separator_x = name_x - separator_w;
    try drawTreeLabel(arena, batcher, font, path[0..slash], x, top, separator_x, height, baseline, color);
    _ = try drawText(arena, batcher, font, "/", separator_x, top + baseline, color);
    _ = try drawText(arena, batcher, font, filename, name_x, top + baseline, color);
}

/// One M-c result row, ripgrep-style: a dim directory, the filename in the
/// prompt blue and an amber line number fill a shared path column; the
/// matched source starts at `content_x` so every row's code lines up, with
/// each case-insensitive occurrence of `query` on a highlight band.
fn drawSearchHitRow(arena: std.mem.Allocator, batcher: *batcher_mod.Batcher, font: *outline_mod.Font, hit: picker_mod.SearchHit, query: []const u8, x: f32, content_x: f32, top: f32, right: f32, height: f32, baseline: f32, selected: bool) !void {
    if (right <= x) return;
    const line_label = try std.fmt.allocPrint(arena, ":{d}", .{hit.line});
    const line_w = try shape.runWidth(font, try shape.decode(arena, line_label), &.{});
    const path_right = @max(x, @min(right, content_x - search_column_gap_px) - line_w);
    const path_w = try shape.runWidth(font, try shape.decode(arena, hit.path), &.{});
    const slash = std.mem.lastIndexOfScalar(u8, hit.path, '/');
    const name = if (slash) |s| hit.path[s + 1 ..] else hit.path;
    const dir = if (slash) |s| hit.path[0 .. s + 1] else "";
    const name_color = if (selected) cursor_color else picker_prompt_color;
    var path_end: f32 = undefined;
    if (path_w <= path_right - x) {
        const dir_w = try drawText(arena, batcher, font, dir, x, top + baseline, picker_detail_color);
        _ = try drawText(arena, batcher, font, name, x + dir_w, top + baseline, name_color);
        path_end = x + path_w;
    } else {
        // Too long: keep the filename whole and ellipsize the directory.
        const name_w = try shape.runWidth(font, try shape.decode(arena, name), &.{});
        if (name_w >= path_right - x) {
            try drawTreeLabel(arena, batcher, font, name, x, top, path_right, height, baseline, name_color);
        } else {
            const name_x = path_right - name_w;
            try drawTreeLabel(arena, batcher, font, dir, x, top, name_x, height, baseline, picker_detail_color);
            _ = try drawText(arena, batcher, font, name, name_x, top + baseline, name_color);
        }
        path_end = path_right;
    }
    _ = try drawText(arena, batcher, font, line_label, path_end, top + baseline, status_modified_color);

    if (right <= content_x) return;
    const parent = batcher.activeScissor();
    const clip_left = @max(content_x, parent.x);
    batcher.pushScissor(.{ .x = clip_left, .y = top, .w = @max(0, @min(right, parent.x + parent.w) - clip_left), .h = height });
    defer batcher.popScissor();
    // Bands go first so the text draws over them.
    if (query.len != 0 and query.len <= hit.text.len) {
        var i: usize = 0;
        while (i + query.len <= hit.text.len) {
            if (!std.ascii.eqlIgnoreCase(hit.text[i..][0..query.len], query)) {
                i += 1;
                continue;
            }
            const before = try shape.runWidth(font, try shape.decode(arena, hit.text[0..i]), &.{});
            const match_w = try shape.runWidth(font, try shape.decode(arena, hit.text[i..][0..query.len]), &.{});
            batcher.quad(.{ .x = content_x + before, .y = top + 2, .w = match_w, .h = height - 4 }, search_match_color);
            i += query.len;
        }
    }
    try drawTreeLabel(arena, batcher, font, hit.text, content_x, top, right, height, baseline, if (selected) cursor_color else text_color);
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
    clipboard: *platform_mod.Platform,
    modal: *modal_mod.Modal,
    edit_bounds: ?notebook_canvas_mod.codecRange = null,
};

fn fencedNotebookEffect(effect: modal_mod.Effect, bounds: notebook_canvas_mod.codecRange) modal_mod.Effect {
    const failure: modal_mod.Effect = .{ .command_failed = "Notebook editing stays inside the current cell" };
    switch (effect) {
        .delete, .change => |range| {
            const clipped: modal_mod.Effect.Range = .{ .start = std.math.clamp(range.start, bounds.start, bounds.end), .end = std.math.clamp(range.end, bounds.start, bounds.end) };
            return if (effect == .delete) .{ .delete = clipped } else .{ .change = clipped };
        },
        .insert, .open => |ins| {
            const clipped: modal_mod.Effect.Insert = .{ .at = std.math.clamp(ins.at, bounds.start, bounds.end), .text = ins.text };
            return if (effect == .insert) .{ .insert = clipped } else .{ .open = clipped };
        },
        .indent => |indent| return .{ .indent = .{ .range = .{ .start = std.math.clamp(indent.range.start, bounds.start, bounds.end), .end = std.math.clamp(indent.range.end, bounds.start, bounds.end) }, .direction = indent.direction } },
        .replace => |change| if (change.range.start < bounds.start or change.range.end > bounds.end) return failure,
        .substitute => |change| if (change.range.start < bounds.start or change.range.end > bounds.end) return failure,
        .block_operator => |block| {
            if (block.operator != 'y') for (block.ranges) |range| {
                if (range.start < bounds.start or range.end > bounds.end) return failure;
            };
        },
        else => {},
    }
    return effect;
}

/// Applies one modal effect through the command layer (decision #15).
pub fn applyModalEffect(
    h: *harness_mod.Harness,
    original_effect: modal_mod.Effect,
    requests: ModalRequests,
) !void {
    const effect = if (requests.edit_bounds) |bounds| fencedNotebookEffect(original_effect, bounds) else original_effect;
    const editor = h.editor();
    switch (effect) {
        .none, .passthrough => return,
        .move => |target| try editor.cursorTo(target),
        .yank => |yank| {
            if (!requests.clipboard.setClipboardText(yank.text)) requests.status_message.* = "Could not copy to clipboard";
            editor.clearSelection();
            try editor.cursorTo(yank.range.start);
        },
        .select_anchor => editor.setSelectionAnchor(editor.cursor),
        .select_clear => editor.clearSelection(),
        .block_operator => |block| {
            if (block.ranges.len == 0) return;
            if (block.operator != 'p' and !requests.clipboard.setClipboardText(block.text)) requests.status_message.* = "Could not copy to clipboard";
            if (block.operator == 'y') {
                editor.clearSelection();
                try editor.cursorTo(block.ranges[0].start);
            } else {
                var ops: std.ArrayList(commands_mod.EditOp) = .empty;
                defer ops.deinit(h.allocator);
                var index = block.ranges.len;
                while (index > 0) {
                    index -= 1;
                    const range = block.ranges[index];
                    if (range.end > range.start) {
                        try ops.append(h.allocator, .{ .delete = .{ .start = range.start, .end = range.end } });
                        if (block.operator == 'p') try ops.append(h.allocator, .{ .insert = .{ .at = range.start, .text = block.text } });
                    }
                }
                if (ops.items.len != 0) {
                    try editor.applyTransaction(
                        .{ .ops = ops.items, .label = "visual block" },
                        .{ .undo_cursor = block.ranges[block.ranges.len - 1].end, .redo_cursor = block.ranges[0].start },
                    );
                }
                try editor.cursorTo(block.ranges[0].start);
            }
        },
        .delete, .change => |range| {
            if (range.end > range.start) {
                if (!requests.clipboard.setClipboardText(requests.modal.register.items)) requests.status_message.* = "Could not copy to clipboard";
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
        .indent => |indent| try editor.indentLines(
            .{ .start = indent.range.start, .end = indent.range.end },
            indent.direction,
        ),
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
        // Dispatched by the caller as `.goto_definition`/`.scroll_center` events.
        .goto_definition, .scroll_center => {},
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

pub const NavigationMode = enum { lsp, tags };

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
    /// Stable slot occupied by the active buffer. Switching only changes
    /// this value; inactive buffers remain sorted in `buffers`.
    active_slot: *usize,
    /// Monotonic owner of slots assigned to newly opened files.
    next_slot: *usize,
    extensions: *extensions_mod.Runtime,
    journal: *?*persistence_mod.Journal,
    unsaved: *bool,
    lsp: *?*lsp_mod.client.Client,
    lsp_language: *?[]const u8,
    lsp_phase: *LspPhase,
    lsp_lifecycle: ?*lsp_mod.lifecycle.Lifecycle = null,
    navigation_mode: NavigationMode = .lsp,
    read_only: *bool,
    source_stamp: *?persistence_mod.SourceStamp,
    open_path: *?[]const u8,
    open_path_owned: *?[]u8,
    /// Tree single-clicks open a replaceable preview. A later ordinary open,
    /// double-click, or first edit pins it into the normal buffer set.
    preview: bool = false,
    active_preview: ?*bool = null,
    project_root: []const u8 = ".",
    python_environment: ?*const python_env_mod.Environment = null,
    go_tools: ?*go_tools_mod.Runtime = null,
    status_message: ?*[]const u8 = null,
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

pub const refreshPeriodNs = pacing.refreshPeriodNs;

pub const paceFrame = pacing.paceFrame;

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

const FormatSaveOutcome = enum { unchanged, formatted, unsupported, unavailable, failed };

fn formatBeforeSave(
    allocator: std.mem.Allocator,
    io: std.Io,
    h: *harness_mod.Harness,
    path: []const u8,
    child_environ: ?*const std.process.Environ.Map,
    extensions: *const extensions_mod.Runtime,
) FormatSaveOutcome {
    if (notebook_mod.isNotebook(path)) return .unsupported;
    const current = h.editor().buffer.bytes(allocator) catch return .failed;
    defer allocator.free(current);
    if (notebook_mod.capsuleStart(current) != null) return .unsupported;
    var result = formatter_mod.runWithTabWidth(allocator, io, path, current, child_environ, if (extensions.language(path)) |language| language.tab_width else extensions.tab_width) catch |err| switch (err) {
        error.UnsupportedLanguage => return .unsupported,
        error.FormatterNotFound => return .unavailable,
        else => return .failed,
    };
    defer result.deinit(allocator);
    if (std.mem.eql(u8, current, result.bytes)) return .unchanged;

    const range = changedRange(current, result.bytes);
    var ops: [2]commands_mod.EditOp = undefined;
    var count: usize = 0;
    if (range.old_end > range.start) {
        ops[count] = .{ .delete = .{ .start = range.start, .end = range.old_end } };
        count += 1;
    }
    if (range.new_end > range.start) {
        ops[count] = .{ .insert = .{ .at = range.start, .text = result.bytes[range.start..range.new_end] } };
        count += 1;
    }
    const cursor = h.editor().cursor;
    h.editor().applyTransaction(
        .{ .ops = ops[0..count], .label = "format before save" },
        .{ .undo_cursor = cursor, .redo_cursor = @min(cursor, result.bytes.len) },
    ) catch return .failed;
    h.editor().cursorTo(@min(cursor, result.bytes.len)) catch return .failed;
    h.editor().clearSelection();
    h.refreshDisplay() catch return .failed;
    return .formatted;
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
    const loaded = persistence_mod.readSourceWithHash(allocator, io, path, source_read_limit) catch return .failed;
    const disk = loaded.bytes;
    defer allocator.free(disk);
    const current = h.editor().buffer.bytes(allocator) catch return .failed;
    defer allocator.free(current);
    if (std.mem.eql(u8, current, disk)) {
        if (journal) |j| j.rebaseHash(loaded.base_hash);
        return .unchanged;
    }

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
    if (journal) |j| j.rebaseHash(loaded.base_hash);
    return .reloaded;
}

/// Where the language server for the open document stands. `initializing`
/// until its initialize response lands; a reused server is already `ready`.
pub const LspPhase = enum { initializing, ready, failed };

fn usesGoTools(extensions: *extensions_mod.Runtime, path: []const u8) bool {
    if (!go_tools_mod.supported) return false;
    const language = extensions.language(path) orelse return false;
    return std.mem.eql(u8, language.name, "go") and language.server.len == 1 and
        std.mem.eql(u8, language.server[0], "gopls");
}

/// Identity of the document the editor pane presents: its buffer slot plus
/// path, because a replaced Explorer preview can reuse the same slot.
fn presentedDocumentId(slot: usize, path: ?[]const u8) u64 {
    return std.hash.Wyhash.hash(slot, path orelse "");
}

pub fn openFileInSession(request: OpenRequest) !OpenOutcome {
    // Reserve both lifecycle messages before changing any buffer ownership.
    // A burst of opens may defer language tooling, but never blocks input.
    if (request.lsp_lifecycle) |lifecycle| if (!lifecycle.canQueue(2)) return .failed;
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
        if (std.mem.eql(u8, canonical, path)) {
            if (!request.preview) {
                if (request.active_preview) |preview| preview.* = false;
            }
            return .already_open;
        }
    };
    const binary_kind = probeBinary(request.io, path) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return .failed,
    };
    const binary_open = binary_kind != null;
    const pdf_open = document_mod.kind(path) == .pdf;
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
    const reload_parked = existing != null and !scratch;
    if (existing) |index| {
        next = request.buffers.items.orderedRemove(index);
    } else {
        var state = @import("state.zig").EditorState.init(request.allocator);
        errdefer state.deinit();
        if (pdf_open) {
            const syntax = try createSyntax(request.allocator, request.io, request.extensions, "");
            next = .{ .path = null, .state = state, .highlight = syntax, .journal = null, .modified = false, .read_only = true, .stamp = null, .tab_slot = request.next_slot.* };
            request.next_slot.* += 1;
        } else if (binary_kind) |format| {
            const notice = try binaryNotice(request.allocator, request.io, path, format);
            defer request.allocator.free(notice);
            try state.insertText(notice);
            state.sealHistory();
            try state.cursorTo(0);
            const syntax = try createSyntax(request.allocator, request.io, request.extensions, "");
            errdefer syntax.destroy();
            syntax.provideFullSource(try request.allocator.dupe(u8, notice));
            next = .{
                .path = null,
                .state = state,
                .highlight = syntax,
                .journal = null,
                .modified = false,
                .read_only = true,
                .stamp = null,
                .tab_slot = request.next_slot.*,
            };
            request.next_slot.* += 1;
        } else {
            const loaded = persistence_mod.load(request.allocator, request.io, path, source_read_limit) catch {
                state.deinit();
                if (old_path) |name| request.allocator.free(name);
                request.allocator.free(owned);
                return .failed;
            };
            defer request.allocator.free(loaded.bytes);
            try state.insertText(loaded.bytes);
            state.sealHistory();
            try state.cursorTo(0);
            const syntax = try createSyntax(request.allocator, request.io, request.extensions, path);
            errdefer syntax.destroy();
            syntax.provideFullSource(try request.allocator.dupe(u8, loaded.bytes));
            // A journal is writable in memory even when another Nitro session is
            // active. The save-time lock is acquired by `flush`, not by `create`.
            const new_journal = try persistence_mod.Journal.create(request.allocator, request.io, path, loaded.base_hash, true);
            next = .{
                .path = null,
                .state = state,
                .highlight = syntax,
                .journal = new_journal,
                .modified = loaded.recovered,
                .read_only = false,
                .stamp = persistence_mod.sourceStamp(request.io, path),
                .tab_slot = request.next_slot.*,
            };
            request.next_slot.* += 1;
        }
    }
    // A pinned active state is parked at its old horizontal position. A
    // replaceable tree preview is destroyed instead, so repeated single
    // clicks never accumulate entries in the buffer list.
    var old = buffers_mod.Buffer{
        .path = old_path,
        .state = request.harness.editor_state,
        .highlight = request.highlight.*,
        .journal = request.journal.*,
        .modified = request.unsaved.*,
        .read_only = request.read_only.*,
        .stamp = request.source_stamp.*,
        .tab_slot = request.active_slot.*,
    };
    const replacing_preview = if (request.active_preview) |preview| preview.* and !request.unsaved.* else false;
    if (request.active_preview) |preview| {
        if (preview.* and request.unsaved.*) preview.* = false;
    }
    if (replacing_preview) {
        if (old.journal) |old_journal| old_journal.destroy();
        old.highlight.destroy();
        old.state.deinit();
        if (old.path) |name| request.allocator.free(name);
    } else {
        // Inactive buffers are ordered by slot, so switching never changes
        // the geometry of already-pinned tabs.
        request.buffers.insertByTabSlot(old);
    }
    request.harness.editor_state = next.state;
    transferred = true;
    request.active_slot.* = next.tab_slot;
    request.highlight.* = next.highlight;
    request.highlight.*.observe(request.harness.editor());
    request.journal.* = next.journal;
    request.unsaved.* = next.modified;
    request.read_only.* = next.read_only;
    request.source_stamp.* = next.stamp;
    if (next.path) |name| request.allocator.free(name);
    if (request.open_path_owned.*) |previous| request.allocator.free(previous);
    request.open_path_owned.* = if (scratch or binary_open) null else owned;
    request.open_path.* = if (scratch or binary_open) null else owned;
    if (scratch or binary_open) request.allocator.free(owned);
    if (request.active_preview) |preview| {
        preview.* = request.preview and existing == null and !scratch and !binary_open;
    }
    try request.harness.refreshDisplay();
    // A parked buffer keeps its local transaction history when the file's
    // identity is unchanged. Atomic replacement saves swap the inode, so an
    // actual external rewrite is adopted without prompting.
    if (reload_parked and !pdf_open) {
        const stored = request.source_stamp.*;
        const current = persistence_mod.sourceStamp(request.io, path);
        const changed = if (current) |after|
            if (stored) |before| !before.eql(after) else true
        else
            false;
        if (changed) switch (adoptExternalChange(request.allocator, request.io, request.harness, request.highlight.*, request.journal.*, path)) {
            .reloaded, .unchanged => request.unsaved.* = false,
            .failed => {},
        };
        request.source_stamp.* = current;
    }

    if (request.lsp_lifecycle) |lifecycle| lifecycle.cancel();
    if (binary_open or pdf_open or request.navigation_mode == .tags) {
        if (request.lsp.*) |client| try releaseLanguageServer(request, client);
        request.lsp.* = null;
        request.lsp_language.* = null;
        request.lsp_phase.* = .failed;
        return .opened;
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
        if (request.lsp_phase.* == .initializing) {
            client.setDocument(new_uri, wanted.name) catch break :reuse;
            request.lsp_language.* = wanted.name;
            return .opened; // didOpen follows the initialize response.
        }
        // Order matters: the server must be told to forget the old document
        // before it is told about the new one.
        client.closeDocument() catch break :reuse;
        client.setDocument(new_uri, wanted.name) catch break :reuse;
        const text = request.harness.editor().buffer.bytes(request.allocator) catch break :reuse;
        defer request.allocator.free(text);
        client.openDocument(text) catch break :reuse;
        request.lsp_language.* = wanted.name;
        return .opened;
    }
    if (request.lsp.*) |client| try releaseLanguageServer(request, client);
    request.lsp.* = if (scratch)
        null
    else
        startLanguageServer(request.allocator, request.io, request.extensions, path, request.project_root, request.python_environment, request.lsp_lifecycle, request.go_tools);
    request.lsp_language.* = if (language) |lang| lang.name else null;
    request.lsp_phase.* = if (request.lsp.* == null and
        (request.lsp_lifecycle == null or !request.lsp_lifecycle.?.pending)) .failed else .initializing;

    return .opened;
}

fn releaseLanguageServer(request: OpenRequest, client: *lsp_mod.client.Client) !void {
    if (request.lsp_lifecycle) |lifecycle| try lifecycle.retire(client) else deinitClient(client, request.allocator);
}

fn clearForeignDiagnosticSnapshot(
    allocator: std.mem.Allocator,
    active_slot: usize,
    lsp_active: bool,
    owner_slot: *usize,
    spans: *[]DiagSpan,
    snapshot_version: *i64,
    snapshot_revision: *u64,
) void {
    // Buffer generations are local: an empty new file can also be generation zero.
    if (owner_slot.* == active_slot and lsp_active) return;
    freeDiagnosticSpans(allocator, spans.*);
    spans.* = &.{};
    owner_slot.* = active_slot;
    snapshot_version.* = -1;
    snapshot_revision.* = 0;
}

/// Kills the active buffer: activates the parked buffer at `next_index`, then
/// destroys the parked entry whose tab slot was the active one. Shared by the
/// `.buffer_close` command and the prompt's save-then-close decision.
///
/// `request` is an open template whose `path` is overwritten here; every other
/// field is used as passed. A parked scratch buffer is restored directly: it
/// has no filename for `openFileInSession` to resolve.
fn closeActiveBuffer(
    request: OpenRequest,
    closing_slot: usize,
    next_index: usize,
    buffer_history: *BufferHistory,
    journal_noted_gen: *u64,
    lsp_snapshot_version: *i64,
) !void {
    if (request.lsp_lifecycle) |lifecycle| if (!lifecycle.canQueue(2)) {
        if (request.status_message) |message| message.* = "Language tooling queue busy; retry close";
        return;
    };
    if (next_index >= request.buffers.items.items.len) {
        if (request.status_message) |message| message.* = "cannot close the last buffer";
        return;
    }
    var open = request;
    if (request.buffers.items.items[next_index].path) |path| {
        open.path = path;
        open.buffer_index = next_index;
        if (try openFileInSession(open) != .opened) {
            if (request.status_message) |message| message.* = "could not close buffer";
            return;
        }
    } else {
        // The initial scratch tab is a complete EditorState, not a file to
        // reload. Park the closing document, then make that state active.
        // Transfer the active path to its parked entry so no filename is
        // resolved or allocated on this switch.
        const next = request.buffers.items.orderedRemove(next_index);
        const old = buffers_mod.Buffer{
            .path = request.open_path_owned.*,
            .state = request.harness.editor_state,
            .highlight = request.highlight.*,
            .journal = request.journal.*,
            .modified = request.unsaved.*,
            .read_only = request.read_only.*,
            .stamp = request.source_stamp.*,
            .tab_slot = request.active_slot.*,
        };
        request.buffers.insertByTabSlot(old);
        request.harness.editor_state = next.state;
        request.active_slot.* = next.tab_slot;
        request.highlight.* = next.highlight;
        request.highlight.*.observe(request.harness.editor());
        request.journal.* = next.journal;
        request.unsaved.* = next.modified;
        request.read_only.* = next.read_only;
        request.source_stamp.* = next.stamp;
        request.open_path_owned.* = null;
        request.open_path.* = null;
        if (request.active_preview) |preview| preview.* = false;
        if (request.lsp_lifecycle) |lifecycle| lifecycle.cancel();
        if (request.lsp.*) |client| try releaseLanguageServer(request, client);
        request.lsp.* = null;
        request.lsp_language.* = null;
        request.lsp_phase.* = .failed;
        try request.harness.refreshDisplay();
    }
    var closed_index: usize = 0;
    while (closed_index < request.buffers.items.items.len and
        request.buffers.items.items[closed_index].tab_slot != closing_slot)
    {
        closed_index += 1;
    }
    if (closed_index >= request.buffers.items.items.len) return error.InvalidBufferState;
    var closed = request.buffers.items.orderedRemove(closed_index);
    if (closed.journal) |old_journal| old_journal.destroy();
    closed.highlight.destroy();
    closed.state.deinit();
    if (closed.path) |path| request.allocator.free(path);
    buffer_history.remove(closing_slot);
    try buffer_history.visit(open.active_slot.*);
    journal_noted_gen.* = open.harness.editor().history.generation();
    lsp_snapshot_version.* = -1;
    if (request.status_message) |message| message.* = "buffer closed";
}

fn createSyntax(allocator: std.mem.Allocator, io: std.Io, extensions: *extensions_mod.Runtime, path: []const u8) !*highlight_mod.Highlighter {
    if (extensions.language(path)) |language| {
        if (language.grammar) |grammar| {
            // The catalog may have selected a system path before a lazy install.
            const managed = try language_support_mod.installedGrammar(allocator, io, grammar, null);
            defer if (managed) |paths| {
                allocator.free(paths.library);
                allocator.free(paths.query);
            };
            const builtin: ?highlight_mod.Builtin = if (std.mem.eql(u8, grammar, "builtin:c"))
                .c
            else if (std.mem.eql(u8, grammar, "builtin:cpp"))
                .cpp
            else if (std.mem.eql(u8, grammar, "builtin:python"))
                .python
            else if (std.mem.eql(u8, grammar, "builtin:scheme"))
                .scheme
            else if (std.mem.eql(u8, grammar, "builtin:clojure"))
                .clojure
            else
                null;
            var owned_query: ?[]u8 = null;
            defer if (owned_query) |query| allocator.free(query);
            const query = if (language.query.len != 0)
                language.query
            else if (builtin == .c)
                @embedFile("../extensions/c/highlights.scm")
            else if (builtin == .cpp)
                highlight_mod.cpp_highlights
            else if (builtin == .python)
                @embedFile("../extensions/python/highlights.scm")
            else if (builtin == .scheme)
                @embedFile("../extensions/scheme/highlights.scm")
            else if (builtin == .clojure)
                @embedFile("../extensions/clojure/highlights.scm")
            else if (if (managed) |paths| @as(?[]const u8, paths.query) else language.query_file) |query_path| blk: {
                owned_query = std.Io.Dir.cwd().readFileAlloc(io, query_path, allocator, .limited(1024 * 1024)) catch |err| {
                    // A managed grammar not yet installed is expected: its
                    // first-open installer may still be running.
                    if (err != error.FileNotFound)
                        std.debug.print("nitro: highlighting query unavailable for {s}: {s}\n", .{ language.name, @errorName(err) });
                    break :blk null;
                };
                break :blk owned_query;
            } else null;
            if (query) |source| {
                return highlight_mod.Highlighter.createGrammar(allocator, true, .{
                    .library = if (builtin == null) (if (managed) |paths| paths.library else grammar) else null,
                    .symbol = language.symbol,
                    .query = source,
                    .builtin = builtin orelse .c,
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

fn pathAccessible(path: [*:0]const u8, executable: bool) bool {
    if (zig_builtin.os.tag == .windows) {
        // Windows has no executable permission bit; existence is the useful
        // preflight and UCRT exports `_access`, not the POSIX symbol.
        return _access(path, 0) == 0;
    }
    return std.c.access(path, if (executable) 1 else 0) == 0;
}

/// Returns the live Chez client, spawning it on first use. Null when the
/// interpreter is missing or the spawn fails (status explains).
fn ensureSchemeClient(
    allocator: std.mem.Allocator,
    child_environ: ?*const std.process.Environ.Map,
    slot: *?*scheme_mod.Client,
    status_message: *[]const u8,
) ?*scheme_mod.Client {
    if (slot.*) |client| return client;
    const client = scheme_mod.Client.spawn(allocator, child_environ) catch |err| {
        status_message.* = switch (err) {
            error.InterpreterNotFound => "no scheme interpreter found (install chez)",
            else => "scheme client failed to start",
        };
        return null;
    };
    slot.* = client;
    _ = client.ping() catch 0;
    return client;
}

fn ensureClojureClient(
    allocator: std.mem.Allocator,
    child_environ: ?*const std.process.Environ.Map,
    slot: *?*clojure_mod.Client,
    status_message: *[]const u8,
) ?*clojure_mod.Client {
    if (slot.*) |client| return client;
    const client = clojure_mod.Client.spawn(allocator, child_environ) catch |err| {
        status_message.* = switch (err) {
            error.InterpreterNotFound => "no Babashka/Clojure runtime found (install bb)",
            else => "Clojure client failed to start",
        };
        return null;
    };
    slot.* = client;
    _ = client.ping() catch 0;
    return client;
}

fn startLanguageServer(
    allocator: std.mem.Allocator,
    io: std.Io,
    extensions: *extensions_mod.Runtime,
    path: []const u8,
    project_root: []const u8,
    python_environment: ?*const python_env_mod.Environment,
    lifecycle: ?*lsp_mod.lifecycle.Lifecycle,
    go_tools: ?*const go_tools_mod.Runtime,
) ?*lsp_mod.client.Client {
    const language = extensions.language(path) orelse return null;
    if (language.server.len == 0) return null;
    const uri = fileUriFor(allocator, io, path) catch return null;
    defer allocator.free(uri);
    // Client.initialize derives rootUri from the URI it was initialized with.
    // Point it at a harmless child of the actual project root, then switch to
    // the document URI when the handshake completes.
    const root_marker = std.fmt.allocPrint(allocator, "{s}{s}.nitro-lsp-root", .{
        project_root,
        if (std.mem.endsWith(u8, project_root, "/")) "" else "/",
    }) catch return null;
    defer allocator.free(root_marker);
    const init_uri = fileUriFor(allocator, io, root_marker) catch return null;
    defer allocator.free(init_uri);
    const client = allocator.create(lsp_mod.client.Client) catch return null;
    client.* = lsp_mod.client.Client.init(allocator, init_uri, language.name) catch {
        allocator.destroy(client);
        return null;
    };

    const builtin_python = isPythonPath(path) and language.server.len == 2 and
        std.mem.eql(u8, language.server[0], "pyright-langserver") and
        std.mem.eql(u8, language.server[1], "--stdio");
    var selected: ?*const python_env_mod.LspCommand = null;
    if (builtin_python) if (python_environment) |environment| {
        // Discovery order is pyright, then pylsp. The first available command
        // is preferred, while an environment containing only pylsp remains
        // fully usable.
        for (environment.lsp_commands) |*command| {
            selected = command;
            break;
        }
    };
    var derived_program: ?[]u8 = null;
    defer if (derived_program) |program| allocator.free(program);
    var discovered_go: ?[:0]u8 = null;
    defer if (discovered_go) |program| allocator.free(program);
    var argv_len = language.server.len;
    if (selected) |command| argv_len = 1 + command.args.len;
    var argv = allocator.alloc([]const u8, argv_len) catch {
        deinitClient(client, allocator);
        return null;
    };
    defer allocator.free(argv);
    if (selected) |command| {
        argv[0] = command.program;
        for (command.args, 1..) |arg, i| argv[i] = arg;
    } else {
        @memcpy(argv, language.server);
        if (builtin_python) {
            var program: []const u8 = language.server[0];
            if (environmentValue("NITRO_PYRIGHT")) |override| {
                program = override;
            } else if (python_environment) |environment| {
                if (environment.project_kind != .global) {
                    derived_program = std.fmt.allocPrint(
                        allocator,
                        "{s}/bin/pyright-langserver",
                        .{environment.python_root},
                    ) catch null;
                    if (derived_program) |candidate| {
                        if (executableExists(allocator, candidate)) {
                            program = candidate;
                        } else {
                            allocator.free(candidate);
                            derived_program = null;
                            const pylsp = std.fmt.allocPrint(
                                allocator,
                                "{s}/bin/pylsp",
                                .{environment.python_root},
                            ) catch null;
                            if (pylsp) |fallback| {
                                if (executableExists(allocator, fallback)) {
                                    derived_program = fallback;
                                    program = fallback;
                                } else {
                                    allocator.free(fallback);
                                }
                            }
                        }
                    }
                }
            }
            argv[0] = program;
        }
    }
    if (usesGoTools(extensions, path)) if (go_tools) |tools| {
        if (tools.serverPath()) |program| {
            argv[0] = program;
            client.path_prefix = allocator.dupe(u8, std.fs.path.dirname(program).?) catch {
                deinitClient(client, allocator);
                return null;
            };
        } else if (go_tools_mod.findServer(allocator) catch null) |program| {
            // The managed gopls may exist before this session's Go worker has
            // run; use it without starting an install.
            discovered_go = program;
            argv[0] = program;
            client.path_prefix = allocator.dupe(u8, std.fs.path.dirname(program) orelse "") catch {
                deinitClient(client, allocator);
                return null;
            };
        }
    };
    var command_name = argv[0];
    var managed = std.mem.concatWithSentinel(allocator, u8, &.{ extensions.server_bin, command_name }, 0) catch {
        deinitClient(client, allocator);
        return null;
    };
    defer allocator.free(managed);
    const bare_command = std.mem.indexOfScalar(u8, command_name, '/') == null and
        std.mem.indexOfScalar(u8, command_name, '\\') == null;
    if (bare_command and pathAccessible(managed, true)) {
        argv[0] = managed;
        command_name = managed;
    } else if (builtin_python and std.mem.eql(u8, command_name, "pyright-langserver")) {
        allocator.free(managed);
        managed = std.mem.concatWithSentinel(
            allocator,
            u8,
            &.{ project_root, if (std.mem.endsWith(u8, project_root, "/")) "" else "/", "tools/lsp/node_modules/.bin/pyright-langserver" },
            0,
        ) catch {
            deinitClient(client, allocator);
            return null;
        };
        if (pathAccessible(managed, true)) {
            argv[0] = managed;
            command_name = managed;
        }
    }
    if (builtin_python) if (python_environment) |environment| {
        client.configurePython(environment.interpreter) catch {
            deinitClient(client, allocator);
            return null;
        };
    };
    if (lifecycle) |worker| {
        client.command = language.server;
        client.initialize() catch {
            deinitClient(client, allocator);
            return null;
        };
        worker.start(client, argv) catch {
            deinitClient(client, allocator);
            return null;
        };
        return null; // The lifecycle worker returns ownership when spawn completes.
    }
    client.spawn(argv) catch |err| {
        std.debug.print(
            "nitro: {s} language server unavailable ({s}); install {s} or configure editor.language\n",
            .{ language.name, @errorName(err), command_name },
        );
        deinitClient(client, allocator);
        return null;
    };
    client.initialize() catch |err| {
        std.debug.print("nitro: {s} language server initialization could not be queued ({s})\n", .{
            language.name,
            @errorName(err),
        });
        deinitClient(client, allocator);
        return null;
    };
    // Keep the configured language declaration as the reuse identity; the
    // actual selected executable is deliberately an owned environment detail.
    client.command = language.server;
    std.debug.print("nitro: {s} language server starting via {s}\n", .{ language.name, command_name });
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
        const tail = std.fmt.bufPrint(buf[end..], " lsp_diag_spans={d} lsp_diag_frames={d} lsp_completion={d}/{d} items={d} visible_frames={d} accepted={}", .{
            stats.lsp_diag_spans,
            stats.lsp_diag_frames,
            stats.lsp_completion_responses,
            stats.lsp_completion_requests,
            stats.lsp_completion_items,
            stats.lsp_completion_visible_frames,
            stats.lsp_completion_accepted,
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
        if (stats.ai_provider) |provider| {
            const tail2 = std.fmt.bufPrint(
                buf[end..],
                " ai_provider={s} ai_model={s}",
                .{ provider, stats.ai_model orelse "default" },
            ) catch return buf[0..end];
            end += tail2.len;
        }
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
    provider: ai_protocol.Provider,
    model: []const u8,
    base_url: ?[]const u8,
) !i64 {
    const document = try editor.buffer.bytes(allocator);
    defer allocator.free(document);
    const id = try client.requestCompletion(
        provider,
        model,
        base_url,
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

fn requestsDefinition(line: []const u8, instruction: []const u8) bool {
    const wanted = std.mem.trim(u8, instruction, " \t");
    if (!std.ascii.startsWithIgnoreCase(wanted, "implement ") and !std.ascii.startsWithIgnoreCase(wanted, "define ")) return false;
    if (std.ascii.findIgnoreCase(wanted, "function") == null or std.ascii.findIgnoreCase(wanted, "rewrite") != null or
        std.ascii.findIgnoreCase(wanted, "replace") != null) return false;
    const source = std.mem.trimStart(u8, line, " \t");
    return std.mem.indexOfScalar(u8, source, '(') != null and !std.mem.startsWith(u8, source, "def ") and
        !std.mem.startsWith(u8, source, "async def ") and std.mem.indexOfScalar(u8, source, '{') == null;
}

fn missingCodeFileSite(document: []const u8, before: usize, python: bool) usize {
    var file: usize = 0;
    while (file < before) {
        const end = std.mem.indexOfScalarPos(u8, document, file, '\n') orelse break;
        const text = std.mem.trim(u8, document[file..end], " \t\r");
        if (text.len != 0 and !(if (python) std.mem.startsWith(u8, text, "#") else std.mem.startsWith(u8, text, "//") or std.mem.startsWith(u8, text, "#include") or std.mem.startsWith(u8, text, "#pragma once"))) break;
        file = end + 1;
    }
    return file;
}

fn missingCodeSites(document: []const u8, line: ByteRange, syntax: []const highlight_mod.SyntaxSpan, python: bool) streaming_mod.InsertionSites {
    const file = missingCodeFileSite(document, line.start, python);
    var outer: ?usize = null;
    for (syntax) |span| {
        if (span.kind != .definition or span.start >= line.start or span.end <= line.start) continue;
        outer = @min(outer orelse span.start, span.start);
    }
    return .{
        .local = line.start,
        .outer = if (outer) |start| currentLineRange(document, start).start else if (python) line.start else file,
        .file = file,
    };
}

const syntax_repair_instruction = "Fix only the syntax errors in the marked source, such as missing punctuation, delimiters, or indentation. Preserve the existing logic, names, signatures, comments, and formatting wherever possible. Use the surrounding source to locate the errors, and return the original target unchanged if no syntax fix belongs there.";

fn bodyEditMode(prefix_len: ?usize) ai_client_mod.BodyEdit {
    return if (prefix_len) |len| if (len == 0) .local else .with_file_scope else .none;
}

fn syntaxRepairRange(document: []const u8, cursor: usize, syntax: []const highlight_mod.SyntaxSpan) ?ByteRange {
    const line = currentLineRange(document, cursor);
    // Include a caret in the leading indentation of a definition's header.
    const code_start = line.end - std.mem.trimStart(u8, document[line.start..line.end], " \t").len;
    const at = @max(cursor, code_start);
    var enclosing: ?highlight_mod.SyntaxSpan = null;
    for (syntax) |span| {
        if (span.kind != .definition or at < span.start or at >= span.end) continue;
        if (enclosing == null or span.end - span.start <= enclosing.?.end - enclosing.?.start) enclosing = span;
    }

    // The model returns the entire replacement under a bounded token budget.
    // Keep compact groups together and use the nearest error for wide groups.
    const max_repair_bytes = 1200;
    var combined: ?ByteRange = null;
    var nearest: ?ByteRange = null;
    var nearest_distance: usize = std.math.maxInt(usize);
    for (syntax) |span| {
        if (span.kind != .missing and span.kind != .error_node) continue;
        if (enclosing) |scope| {
            if (span.start < scope.start or span.end > scope.end) continue;
        } else if (span.start > line.end or @max(span.start + 1, span.end) <= line.start) continue;
        const first = currentLineRange(document, span.start);
        const last = currentLineRange(document, @max(span.start, span.end -| 1));
        var target = ByteRange{ .start = first.start, .end = last.end };
        if (target.end - target.start > max_repair_bytes) target = first;
        if (enclosing) |scope| {
            target.start = @max(target.start, scope.start);
            target.end = @min(target.end, scope.end);
        }
        if (target.end - target.start > max_repair_bytes) continue;
        if (target.end > target.start and document[target.end - 1] == '\r') target.end -= 1;
        const distance = @max(target.start -| cursor, cursor -| target.end);
        if (distance < nearest_distance) {
            nearest_distance = distance;
            nearest = target;
        }
        combined = if (combined) |range|
            .{ .start = @min(range.start, target.start), .end = @max(range.end, target.end) }
        else
            target;
    }
    const range = combined orelse return null;
    return if (range.end - range.start <= max_repair_bytes) range else nearest;
}

/// Queues a live edit and arms its staged stream. Returns true when M-i
/// chose a syntax repair so refinement can refer to the same instruction.
fn issueEdit(
    allocator: std.mem.Allocator,
    client: *ai_client_mod.Client,
    controller: *streaming_mod.Controller,
    ghost: *ghost_mod.Ghost,
    editor: *state_mod.EditorState,
    provider: ai_protocol.Provider,
    model: []const u8,
    base_url: ?[]const u8,
    instruction: []const u8,
    syntax: []const highlight_mod.SyntaxSpan,
    python: bool,
    c_family: bool,
    implement_missing: bool,
) !bool {
    const document = try editor.buffer.bytes(allocator);
    defer allocator.free(document);
    const repair = if (implement_missing) syntaxRepairRange(document, editor.cursor, syntax) else null;
    const range = repair orelse currentLineRange(document, editor.cursor);
    const line = document[range.start..range.end];
    const definition = requestsDefinition(line, instruction);
    if (repair == null and (implement_missing or definition)) {
        if (std.mem.trim(u8, line, " \t\r").len == 0) return error.NoStatement;
        const sites = missingCodeSites(document, range, syntax, python);
        const id = try client.requestMissingCode(provider, model, base_url, document, .{ .start = range.start, .end = range.end }, instruction, .{ .local = sites.local, .outer = sites.outer, .file = sites.file });
        errdefer client.cancel(id);
        try controller.beginInsertion(id, sites, if (definition and !python) sites.outer else sites.local, .{ .start = range.start, .end = range.end });
        controller.reject_function_macros = c_family;
        if (ghost.cancel()) |ghost_id| client.cancel(ghost_id);
        return false;
    }
    var target = range;
    var local_prefix_len: ?usize = null;
    if (repair == null and c_family and std.mem.trim(u8, instruction, " \t\r\n").len != 0 and
        std.mem.trim(u8, line, " \t\r").len == 0 and brace_indent.insideCBlock(document[0..range.start]))
    {
        // A short contiguous target can cover a file-scope insertion and
        // the blank line in one transaction. The intervening source is fixed.
        const sites = missingCodeSites(document, range, syntax, false);
        const file_site = if (range.start - sites.file <= 1200) sites.file else sites.outer;
        if (range.start - file_site <= 1200 and !brace_indent.insideCBlock(document[0..file_site])) target.start = file_site;
        if (target.end > range.start and document[target.end - 1] == '\r') target.end -= 1;
        local_prefix_len = range.start - target.start;
    }
    const id = try client.requestEditWithInstruction(
        provider,
        model,
        base_url,
        document,
        target.start,
        target.end,
        if (repair != null) syntax_repair_instruction else instruction,
        bodyEditMode(local_prefix_len),
    );
    errdefer client.cancel(id);
    try controller.begin(id, target.start, target.end);
    controller.local_prefix_len = local_prefix_len;
    controller.reject_function_macros = repair != null and c_family;
    if (ghost.cancel()) |ghost_id| client.cancel(ghost_id);
    return repair != null;
}

/// Preferred auto-detected provider: the subscription logins first (ChatGPT
/// via Codex, Claude via Claude Code), then API-key providers. `llama_cpp` is
/// never auto-selected: an unconfigured localhost server would fail every
/// request with a connection error the user did not ask for.
fn autoProvider(authenticated: []const ai_protocol.Provider) ?ai_protocol.Provider {
    const preference = [_]ai_protocol.Provider{ .chatgpt, .anthropic, .openai, .openrouter };
    for (preference) |wanted| {
        for (authenticated) |available| {
            if (available == wanted) return wanted;
        }
    }
    return null;
}

fn providerAuthenticated(authenticated: []const ai_protocol.Provider, wanted: ai_protocol.Provider) bool {
    for (authenticated) |available| {
        if (available == wanted) return true;
    }
    return false;
}

/// Why Ctrl+E cannot open its instruction box right now, or null when it
/// can. A sidecar that is still starting is allowed: submitting queues the
/// edit until the handshake lands.
fn editUnavailable(ai_client: ?*ai_client_mod.Client, ai_provider: ?ai_protocol.Provider, demo: bool) ?[]const u8 {
    if (demo) return "AI edit is owned by the offline demo in this run";
    const client = ai_client orelse return "AI edit unavailable — the AI sidecar is not running (--no-ai or a failed start)";
    if (!client.server_alive) return "AI edit unavailable — the AI sidecar exited";
    if (client.ready and ai_provider == null) return "AI edit unavailable — sign in with nitro login chatgpt|claude (Codex and Claude Code logins are reused)";
    return null;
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

fn paneKindIndex(kind: panes_mod.PaneKind) usize {
    return switch (kind) {
        .editor => 0,
        .terminal => 1,
        .file_tree => 2,
        .chat => 3,
    };
}

fn paneFontPx(slot: *const WorkspaceChrome, kind: panes_mod.PaneKind, base: f32) f32 {
    const value = slot.pane_font_px[paneKindIndex(kind)];
    return if (value > 0 and std.math.isFinite(value)) value else base;
}

fn paneLayoutFontPx(slot: *const WorkspaceChrome, kind: panes_mod.PaneKind, base: f32) u32 {
    return @max(1, @as(u32, @intFromFloat(@round(paneFontPx(slot, kind, base)))));
}

fn chromeFontPx(slot: *const WorkspaceChrome, base: f32) f32 {
    return if (slot.chrome_font_px > 0 and std.math.isFinite(slot.chrome_font_px))
        slot.chrome_font_px
    else
        base;
}

fn chromeLayoutFontPx(slot: *const WorkspaceChrome, base: f32) u32 {
    return @max(1, @as(u32, @intFromFloat(@round(chromeFontPx(slot, base)))));
}

fn currentPaneKind(
    terminal: *const terminal_mod.Terminal,
    file_tree: *const file_tree_mod.FileTree,
    pane_tree: *const panes_mod.PaneTree,
) panes_mod.PaneKind {
    if (terminal.focused) return .terminal;
    if (file_tree.focused) return .file_tree;
    return pane_tree.activeKind();
}

/// Startup is a new keyboard-focus decision, not a continuation of whichever
/// surface owned input when the directory last closed. Panels can be visible
/// independently of pane-tree leaves, so choose their actual input owner here.
fn focusStartup(pane_tree: *panes_mod.PaneTree, terminal: *terminal_mod.Terminal, file_tree: *file_tree_mod.FileTree, chat_visible: bool) panes_mod.PaneKind {
    terminal.focused = false;
    file_tree.focused = false;
    if (pane_tree.focusInitialKind(.editor)) return .editor;
    if (chat_visible) {
        _ = pane_tree.focusInitialKind(.chat);
        return .chat;
    }
    if (terminal.isVisible()) {
        _ = pane_tree.focusInitialKind(.terminal);
        terminal.focused = true;
        return .terminal;
    }
    if (file_tree.isVisible()) {
        _ = pane_tree.focusInitialKind(.file_tree);
        file_tree.focused = true;
        return .file_tree;
    }
    return pane_tree.activeKind();
}

// Fullscreen projects the owned surfaces without changing saved visibility or sizes.
fn treeShown(pane_tree: *const panes_mod.PaneTree, tree: *const file_tree_mod.FileTree) bool {
    return !pane_tree.isFullscreen() and tree.isVisible();
}

fn terminalShown(pane_tree: *const panes_mod.PaneTree, terminal: *const terminal_mod.Terminal) bool {
    return terminal.isVisible() and (!pane_tree.isFullscreen() or terminal.focused);
}

const terminal_output_inset_px: f32 = 12;

fn terminalOutputHeight(height: f32) f32 {
    return @max(0, height - terminal_output_inset_px);
}

fn terminalToggleFontPx(chrome_px: u32) u32 {
    return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(chrome_px)) * 0.78))));
}

/// Fullscreen hides other surfaces, and a tab at the terminal's top edge
/// would cover the performance strip there. M-f leaves the mode.
fn terminalToggleShown(pane_tree: *const panes_mod.PaneTree) bool {
    return !pane_tree.isFullscreen();
}

/// A tab attached to the terminal edge, or the status bar when collapsed.
/// It overlays only its own small rectangle instead of reserving a header row.
fn terminalToggleRect(size: [2]u32, chrome_px: u32, terminal_height: f32) batcher_mod.Rect {
    const font_px = terminalToggleFontPx(chrome_px);
    const width: f32 = @floatFromInt(size[0]);
    const edge = statusBarTopPx(size[1], chrome_px) - terminal_height;
    const w = @min(@max(0, width - 16), @as(f32, @floatFromInt(font_px)) * 10 + 20);
    const h = lineHeight(font_px) + 4;
    return .{ .x = @max(0, width - w - 8), .y = @max(0, edge - h), .w = w, .h = h };
}

fn chatShown(pane_tree: *const panes_mod.PaneTree, visible: bool) bool {
    return !pane_tree.isFullscreen() and visible;
}

fn chatCloseRect(size: [2]u32, top: f32, font_px: u32) batcher_mod.Rect {
    const row_h = lineHeight(font_px);
    return .{ .x = @as(f32, @floatFromInt(size[0])) - row_h - 6, .y = top, .w = row_h, .h = row_h };
}

// Keep saved sizes usable in smaller windows without losing the requested size.
fn fitPanelSize(requested: f32, minimum: f32, available: f32, reserve: f32) f32 {
    const maximum = @max(0, available - reserve);
    return std.math.clamp(requested, @min(minimum, maximum), maximum);
}

fn terminalHeight(slot: *const WorkspaceChrome, pane_tree: *const panes_mod.PaneTree, terminal: *const terminal_mod.Terminal, size: [2]u32, chrome_px: u32, metrics: bool) f32 {
    if (pane_tree.isFullscreen()) return if (terminalShown(pane_tree, terminal)) @max(0, statusBarTopPx(size[1], chrome_px) - sidebarTopPx(chrome_px, metrics)) else 0;
    return fitPanelSize(slot.terminal_height_px, 96, statusBarTopPx(size[1], chrome_px) - documentTopPx(chrome_px, metrics, false), 96);
}

fn chatWidth(slot: *const WorkspaceChrome, width: u32, tree_width: f32) f32 {
    return fitPanelSize(slot.chat_width_px, 160, @as(f32, @floatFromInt(width)) - tree_width, 160);
}

fn treeListRect(size: [2]u32, chrome_px: u32, metrics: bool, terminal_height: f32, width: f32, tree_px: u32) surface_scroll.Rect {
    const row_h = tree_style.rowHeight(tree_px);
    const top = sidebarTopPx(chrome_px, metrics) + tree_style.header_rows * row_h;
    const bottom = statusBarTopPx(size[1], chrome_px) - terminal_height - row_h;
    return .{ .x = 0, .y = top, .w = width, .h = @max(0, bottom - top) };
}

fn revealTreeSelection(tree: *const file_tree_mod.FileTree, slot: *WorkspaceChrome, base: f32, height: f32) void {
    const selected = tree.selectedId() orelse return;
    if (tree.root() == selected) {
        slot.tree_scroll.spring.retarget(0);
        return;
    }
    var rows = tree.visibleChildren();
    var row: usize = 0;
    while (rows.next()) |id| : (row += 1) {
        if (id == selected) {
            slot.tree_scroll.reveal(row, tree_style.rowHeight(paneLayoutFontPx(slot, .file_tree, base)), height);
            break;
        }
    }
}

fn chatColumns(font_px: f32, width: f32) usize {
    return @max(1, @as(usize, @intFromFloat(@floor(@max(0, width - 30) / @max(1, font_px * 0.62)))) -| 5);
}

fn chatRowCount(agent: *const agent_chat_mod.Interaction, columns: usize) usize {
    var count: usize = 0;
    for (0..agent.historyCount()) |index| {
        const turn = agent.historyAt(index) orelse break;
        var rows = surface_scroll.Rows{ .text = turn.content, .columns = columns };
        while (rows.next() != null) count += 1;
    }
    if (agent.streamedText().len > 0) {
        var rows = surface_scroll.Rows{ .text = agent.streamedText(), .columns = columns };
        while (rows.next() != null) count += 1;
    }
    return count;
}

fn drawChatRows(arena: std.mem.Allocator, batcher: *batcher_mod.Batcher, font: *outline_mod.Font, text: []const u8, prefix: []const u8, columns: usize, x: f32, y: *f32, row_h: f32, baseline: f32, top: f32, bottom: f32, color: [4]u8) !void {
    var rows = surface_scroll.Rows{ .text = text, .columns = columns };
    var first = true;
    while (rows.next()) |row| {
        if (y.* >= bottom) break;
        if (y.* + row_h > top) {
            var row_x = x;
            if (first) row_x += try drawText(arena, batcher, font, prefix, x, y.* + baseline, color);
            _ = try drawText(arena, batcher, font, row, row_x, y.* + baseline, color);
        }
        y.* += row_h;
        first = false;
    }
}

pub const FocusState = struct {
    pane_kind: panes_mod.PaneKind = .editor,
    terminal: bool = false,
    tree_visible: bool = false,
    tree: bool = false,
    picker: bool = false,
    find: bool = false,
    remote_prompt: bool = false,
    create_prompt: bool = false,
    agent_prompt: bool = false,
    edit_prompt: bool = false,
    close_prompt: bool = false,
    language_prompt: bool = false,
};

/// One predicate shared by caret, IME, completion and idle scheduling. Input
/// routing already gives these surfaces priority over the document; rendering
/// must tell the same truth or a blinking caret advertises a pane that cannot
/// receive text.
pub fn documentFocused(state: FocusState) bool {
    return state.pane_kind == .editor and
        !state.terminal and
        !(state.tree_visible and state.tree) and
        !state.picker and
        !state.find and
        !state.remote_prompt and
        !state.create_prompt and
        !state.agent_prompt and
        !state.edit_prompt and
        !state.close_prompt and
        !state.language_prompt;
}

fn completionResponseCurrent(response_id: i64, request_id: i64, request_generation: u64, request_cursor: usize, generation: u64, cursor: usize, owned: bool) bool {
    return owned and request_id != 0 and response_id == request_id and
        request_generation == generation and request_cursor == cursor;
}

test "late completion responses cannot reclaim dismissed moved or unfocused input" {
    try testing.expect(completionResponseCurrent(7, 7, 3, 4, 3, 4, true));
    try testing.expect(!completionResponseCurrent(7, 0, 3, 4, 3, 4, true));
    try testing.expect(!completionResponseCurrent(7, 8, 3, 4, 3, 4, true));
    try testing.expect(!completionResponseCurrent(7, 7, 3, 4, 4, 4, true));
    try testing.expect(!completionResponseCurrent(7, 7, 3, 4, 3, 5, true));
    for ([_]FocusState{
        .{ .terminal = true },
        .{ .tree_visible = true, .tree = true },
        .{ .picker = true },
        .{ .find = true },
        .{ .create_prompt = true },
        .{ .remote_prompt = true },
        .{ .agent_prompt = true },
        .{ .edit_prompt = true },
        .{ .close_prompt = true },
        .{ .pane_kind = .chat },
    }) |focus| try testing.expect(!completionResponseCurrent(7, 7, 3, 4, 3, 4, documentFocused(focus)));
    try testing.expect(!completionResponseCurrent(7, 7, 3, 4, 3, 4, false)); // Vim normal/preview ownership
}

fn moveCompletionForEvent(menu: *lsp_completion_mod.Menu, event: harness_mod.InputEvent, generation: u64, cursor: usize) bool {
    if (!menu.validAt(generation, cursor)) return false;
    const delta: isize = switch (event) {
        .picker_next => 1,
        .terminal_control => |control| switch (control) {
            16 => -1,
            14 => 1,
            else => return false,
        },
        else => return false,
    };
    menu.move(delta);
    return true;
}

fn completionDismissesForEvent(event: harness_mod.InputEvent) bool {
    return switch (event) {
        .completion_dismiss, .cursor_up, .cursor_down, .cursor_left, .cursor_right, .cursor_home, .cursor_end, .cursor_up_select, .cursor_down_select, .cursor_left_select, .cursor_right_select, .cursor_home_select, .cursor_end_select, .word_previous, .word_next, .cursor_add_up, .cursor_add_down, .cursor_remove => true,
        else => false,
    };
}

test "completion dismissal includes shifted movement but not menu navigation" {
    for ([_]harness_mod.InputEvent{
        .completion_dismiss, .cursor_left,         .cursor_right,     .cursor_up,          .cursor_down,        .cursor_home,       .cursor_end,
        .cursor_left_select, .cursor_right_select, .cursor_up_select, .cursor_down_select, .cursor_home_select, .cursor_end_select,
    }) |event| try testing.expect(completionDismissesForEvent(event));
    try testing.expect(!completionDismissesForEvent(.picker_next));
    try testing.expect(!completionDismissesForEvent(.{ .terminal_control = 16 }));
    try testing.expect(!completionDismissesForEvent(.completion_request));
}

fn applyLspCompletion(editor: *state_mod.EditorState, range: lsp_completion_mod.Replacement, inserted: []const u8) !void {
    const start = @min(range.start, editor.buffer.length());
    const end = @min(@max(range.end, start), editor.buffer.length());
    const redo_cursor = start + inserted.len;
    const ops = [_]commands_mod.EditOp{
        .{ .delete = .{ .start = start, .end = end } },
        .{ .insert = .{ .at = start, .text = inserted } },
    };
    try editor.applyTransaction(.{ .ops = if (start < end) &ops else ops[1..], .label = "LSP completion" }, .{
        .undo_cursor = editor.cursor,
        .redo_cursor = redo_cursor,
    });
    try editor.cursorTo(redo_cursor);
}

test "owned completion navigation preserves request seam and acceptance is one undo step" {
    const a = testing.allocator;
    for ([_]bool{ false, true }) |previous| {
        var editor = state_mod.EditorState.init(a);
        defer editor.deinit();
        try editor.insertText("impot");
        try editor.cursorTo(4);
        const generation = editor.history.generation();
        var menu = lsp_completion_mod.Menu.init(a);
        defer menu.deinit();
        const items = try a.alloc(lsp_mod.protocol.CompletionItem, 2);
        items[0] = .{ .label = try a.dupe(u8, "import") };
        items[1] = .{ .label = try a.dupe(u8, "impose") };
        menu.adopt(items, generation, editor.cursor, 0);
        try testing.expect(moveCompletionForEvent(&menu, .picker_next, generation, editor.cursor));
        if (previous) try testing.expect(moveCompletionForEvent(&menu, .{ .terminal_control = 16 }, generation, editor.cursor));
        try testing.expectEqual(generation, editor.history.generation());
        try testing.expectEqual(@as(usize, 4), editor.cursor);
        try testing.expect(menu.validAt(generation, editor.cursor));
        try testing.expect(!moveCompletionForEvent(&menu, .newline, generation, editor.cursor));
        const range = lsp_completion_mod.replacement("impot", 0, editor.cursor, .{ .start = 0, .end = 4 });
        try applyLspCompletion(&editor, range, lsp_completion_mod.insertionText(menu.selectedItem().?));
        menu.clear(); // transaction must own inserted text before menu releases it
        const text = try editor.buffer.bytes(a);
        defer a.free(text);
        try testing.expectEqualStrings(if (previous) "import" else "impose", text);
        try testing.expectEqual(@as(usize, 6), editor.cursor);
        try testing.expect(try editor.undo());
        const undone = try editor.buffer.bytes(a);
        defer a.free(undone);
        try testing.expectEqualStrings("impot", undone);
        try testing.expectEqual(@as(usize, 4), editor.cursor);
        try testing.expect(try editor.redo());
        try testing.expectEqual(@as(usize, 6), editor.cursor);
    }
}

/// Incremental `/`/`?` search: puts the caret on the match for the pattern
/// typed so far, or back at the search origin when nothing matches or the
/// search line was left.
fn followIncrementalSearch(allocator: std.mem.Allocator, h: *harness_mod.Harness, modal: *const modal_mod.Modal) !void {
    const text = try h.editor().buffer.bytes(allocator);
    defer allocator.free(text);
    const target = modal.incrementalTarget(text) orelse @min(modal.search_origin, text.len);
    if (target == h.editor().cursor) return;
    try h.editor().cursorTo(target);
    try h.refreshDisplay();
}

/// Direct structured edits (Python Enter, formatter/Lua transactions, etc.)
/// intentionally bypass the harness event queue. Reconcile the render snapshot
/// once after dispatch so one direct mutation cannot remain invisible until a
/// later queued key happens to rebuild it.
pub fn refreshDisplayIfStale(harness: *harness_mod.Harness) !bool {
    if (harness.display().generation == harness.editor().history.generation()) return false;
    try harness.refreshDisplay();
    return true;
}

fn showBufferPicker(
    allocator: std.mem.Allocator,
    picker: *picker_mod.Picker,
    buffers: *const buffers_mod.Buffers,
    members: *const WorkspaceBuffers,
    workspace: usize,
) !void {
    var entries: std.ArrayList(picker_mod.Entry) = .empty;
    defer entries.deinit(allocator);
    for (buffers.items.items, 0..) |buffer, i| {
        if (!bufferInWorkspace(members, buffer.tab_slot, workspace)) continue;
        const detail: []const u8 = if (buffer.modified) "[+]" else "open";
        try entries.append(allocator, .{
            .text = buffer.path orelse "[untitled]",
            .detail = detail,
            .id = @intCast(i),
        });
    }
    try picker.show(.buffers, entries.items);
}

fn recordShellCommand(allocator: std.mem.Allocator, history: *std.ArrayList([]u8), command: []const u8) !void {
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyCommand;
    var index: usize = 0;
    while (index < history.items.len) : (index += 1) {
        if (std.mem.eql(u8, history.items[index], trimmed)) {
            allocator.free(history.orderedRemove(index));
            break;
        }
    }
    try history.append(allocator, try allocator.dupe(u8, trimmed));
    if (history.items.len > 128) allocator.free(history.orderedRemove(0));
}

fn showShellCommandPicker(
    allocator: std.mem.Allocator,
    picker: *picker_mod.Picker,
    history: *const std.ArrayList([]u8),
) !void {
    var entries: std.ArrayList(picker_mod.Entry) = .empty;
    defer entries.deinit(allocator);
    var index = history.items.len;
    while (index > 0) {
        index -= 1;
        try entries.append(allocator, .{ .text = history.items[index], .detail = "shell" });
    }
    try picker.show(.shell_commands, entries.items);
}

fn ensureTerminalProcess(terminal: *terminal_mod.Terminal, cwd: []const u8) !void {
    const tab = terminal.activeTab() orelse return;
    if (tab.process != null) return;
    const tab_id = tab.id;
    const adapter = terminal.adapter orelse return error.AdapterUnavailable;
    const process = try adapter.spawnFn(adapter.ctx, .{ .title = tab.title(), .cwd = cwd });
    terminal.attachProcess(tab_id, process) catch {
        adapter.closeFn(adapter.ctx, process);
        return error.TerminalAttachFailed;
    };
}

fn terminalStartFailureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.AdapterUnavailable => "terminal adapter unavailable",
        error.TooManyProcesses => "terminal process limit reached",
        error.TerminalAttachFailed => "could not attach terminal",
        else => "could not start terminal",
    };
}

fn startShellCommand(terminal: *terminal_mod.Terminal, command: []const u8, cwd: []const u8) !void {
    _ = try terminal.openProcessTab(.{
        .title = "shell command",
        .command = command,
        .cwd = cwd,
        .shell_command = true,
    });
    terminal.visible = true;
    terminal.focused = false;
}

fn shellCommandFailureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.TooManyTabs => "terminal tab limit reached — close a terminal tab",
        error.TooManyProcesses => "terminal process limit reached",
        error.InvalidCwd => "shell working directory is unavailable",
        error.CommandTooLarge => "shell command is too long",
        else => "could not start shell command",
    };
}

/// Which workspaces show each buffer, keyed by its stable tab slot: bit N is
/// workspace N. A buffer joins the workspace it is activated in, so one file
/// opened from two workspaces appears in both; a fresh workspace has none.
const WorkspaceBuffers = std.AutoHashMap(usize, u16);

fn workspaceBit(workspace: usize) u16 {
    return @as(u16, 1) << @intCast(workspace);
}

fn bufferInWorkspace(members: *const WorkspaceBuffers, slot: usize, workspace: usize) bool {
    const mask = members.get(slot) orelse return false;
    return mask & workspaceBit(workspace) != 0;
}

fn noteWorkspaceBuffer(members: *WorkspaceBuffers, slot: usize, workspace: usize) !void {
    const entry = try members.getOrPut(slot);
    if (!entry.found_existing) entry.value_ptr.* = 0;
    entry.value_ptr.* |= workspaceBit(workspace);
}

/// A parked buffer belonging to `workspace`: `preferred` when it is one,
/// otherwise the first in tab order.
fn workspaceBufferIndex(buffers: *const buffers_mod.Buffers, members: *const WorkspaceBuffers, workspace: usize, preferred: ?usize) ?usize {
    if (preferred) |slot| if (inactiveBufferIndexForSlot(buffers, slot)) |index| {
        if (bufferInWorkspace(members, slot, workspace)) return index;
    };
    for (buffers.items.items, 0..) |buffer, index| {
        if (bufferInWorkspace(members, buffer.tab_slot, workspace)) return index;
    }
    return null;
}

fn workspaceBufferCount(buffers: *const buffers_mod.Buffers, members: *const WorkspaceBuffers, workspace: usize) usize {
    var count: usize = 0;
    for (buffers.items.items) |buffer| {
        if (bufferInWorkspace(members, buffer.tab_slot, workspace)) count += 1;
    }
    return count;
}

/// The parked buffer `workspace` falls back to when its active buffer goes
/// away: one of its own, else a new empty scratch buffer parked for it.
fn workspaceFallbackIndex(
    allocator: std.mem.Allocator,
    io: std.Io,
    extensions: *extensions_mod.Runtime,
    buffers: *buffers_mod.Buffers,
    members: *WorkspaceBuffers,
    next_slot: *usize,
    workspace: usize,
) !usize {
    if (workspaceBufferIndex(buffers, members, workspace, null)) |index| return index;
    try buffers.items.ensureUnusedCapacity(allocator, 1);
    try members.ensureUnusedCapacity(1);
    var state = @import("state.zig").EditorState.init(allocator);
    errdefer state.deinit();
    const syntax = try createSyntax(allocator, io, extensions, "");
    const slot = next_slot.*;
    next_slot.* += 1;
    buffers.insertByTabSlot(.{ .path = null, .state = state, .highlight = syntax, .journal = null, .modified = false, .tab_slot = slot });
    members.putAssumeCapacity(slot, workspaceBit(workspace));
    return inactiveBufferIndexForSlot(buffers, slot).?;
}

test "workspace buffer membership is per slot and per workspace" {
    var members = WorkspaceBuffers.init(testing.allocator);
    defer members.deinit();
    try noteWorkspaceBuffer(&members, 4, 0);
    try noteWorkspaceBuffer(&members, 4, 2);
    try testing.expect(bufferInWorkspace(&members, 4, 0));
    try testing.expect(bufferInWorkspace(&members, 4, 2));
    try testing.expect(!bufferInWorkspace(&members, 4, 1));
    try testing.expect(!bufferInWorkspace(&members, 5, 0));
}

fn inactiveBufferIndexForSlot(buffers: *const buffers_mod.Buffers, slot: usize) ?usize {
    for (buffers.items.items, 0..) |buffer, index| {
        if (buffer.tab_slot == slot) return index;
    }
    return null;
}

// Buffer switches move EditorState values between the harness and the tab
// store. The proposal's rope anchors move with that state. Rebind the
// staging pool after a switch or any operation that can move parked tabs.
fn bindEditStaging(staging: *staging_mod.Staging, slot: ?usize, active: usize, h: *harness_mod.Harness, buffers: *buffers_mod.Buffers) void {
    staging.editor = if (slot) |owner|
        if (owner == active) h.editor() else &buffers.items.items[inactiveBufferIndexForSlot(buffers, owner).?].state
    else
        h.editor();
}

fn terminalGlobalEvent(event: harness_mod.InputEvent) bool {
    return switch (event) {
        // These commands belong to Nitro, even while the PTY owns ordinary
        // text. Keeping them outside the terminal is what makes a terminal
        // an editor pane rather than a keyboard trap.
        .picker_files,
        .picker_buffers,
        .buffer_history_previous,
        .buffer_history_next,
        .palette,
        .quit,
        .toggle_modal,
        .toggle_line_numbers,
        .format_buffer,
        .file_tree_toggle,
        .tree_create_file,
        .tree_create_directory,
        .tree_navigate_back,
        .tree_navigate_forward,
        .tree_open_directory,
        .workspace_switch,
        .workspace_picker,
        .run_shell_command,
        .run_last_shell_command,
        .terminal_toggle,
        .terminal_new_tab,
        .buffer_close,
        .font_increase,
        .font_decrease,
        .font_reset,
        .font_increase_all,
        .font_decrease_all,
        .font_reset_all,
        .pane_fullscreen,
        .pane_split_vertical,
        .pane_split_horizontal,
        .pane_close,
        .pane_focus_left,
        .pane_focus_down,
        .pane_focus_up,
        .pane_focus_right,
        .pane_swap_left,
        .pane_swap_down,
        .pane_swap_up,
        .pane_swap_right,
        => true,
        else => false,
    };
}

/// Some global commands need the current terminal identity while they are
/// handled: zoom must know that the terminal is the active pane, and a direct
/// workspace switch must save that workspace's terminal focus before loading
/// the destination slot. Neither command is forwarded to the PTY.
fn terminalGlobalEventKeepsFocus(event: harness_mod.InputEvent) bool {
    return switch (event) {
        .workspace_switch,
        .pane_fullscreen,
        .font_increase,
        .font_decrease,
        .font_reset,
        .font_increase_all,
        .font_decrease_all,
        .font_reset_all,
        => true,
        else => false,
    };
}

const WindowsSystemTime = extern struct {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    milliseconds: u16,
};
extern "kernel32" fn GetLocalTime(system_time: *WindowsSystemTime) callconv(.winapi) void;

fn localClockLabel(buf: []u8) []const u8 {
    if (@import("builtin").os.tag == .windows) {
        var local: WindowsSystemTime = undefined;
        GetLocalTime(&local);
        return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ local.hour, local.minute }) catch "--:--";
    }
    var raw: time_c.time_t = time_c.time(null);
    var local: time_c.struct_tm = undefined;
    if (time_c.localtime_r(&raw, &local) == null) return "--:--";
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(local.tm_hour)),
        @as(u32, @intCast(local.tm_min)),
    }) catch "--:--";
}

fn sdlWindow(p: *const platform_mod.Platform) *platform_mod.c.SDL_Window {
    return @ptrCast(@alignCast(p.window()));
}
fn createTreeEntryNamed(io: std.Io, tree: *file_tree_mod.FileTree, directory: bool, name: []const u8, path_buf: []u8) ![]const u8 {
    const selected_id = tree.selectedId() orelse tree.root() orelse return error.NoTreeRoot;
    const selected = tree.node(selected_id) orelse return error.NoTreeRoot;
    const parent = if (selected.kind == .directory)
        selected.path
    else
        std.fs.path.dirname(selected.path) orelse ".";
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, "..") or
        std.mem.indexOfScalar(u8, trimmed, '/') != null or std.mem.indexOfScalar(u8, trimmed, '\\') != null)
        return error.InvalidName;
    const path = if (std.mem.eql(u8, parent, "."))
        std.fmt.bufPrint(path_buf, "./{s}", .{trimmed}) catch return error.NameTooLong
    else
        std.fmt.bufPrint(path_buf, "{s}/{s}", .{ parent, trimmed }) catch return error.NameTooLong;
    if (directory) {
        try std.Io.Dir.cwd().createDir(io, path, .default_dir);
    } else {
        var file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
        file.close(io);
    }
    return path;
}

/// Creates the exact non-matching query accepted from the file picker. An
/// exclusive create makes a concurrent file appearing after the scan safe:
/// PathAlreadyExists is still a successful open request.
fn createPickerFile(io: std.Io, path: []const u8) !void {
    var file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| {
        if (err == error.PathAlreadyExists) return;
        return err;
    };
    file.close(io);
}

test "a missing file-picker query creates an empty file" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory_len = try tmp.dir.realPath(testing.io, &directory);
    const path = try std.mem.concat(a, u8, &.{ directory[0..directory_len], "/created.py" });
    defer a.free(path);

    try createPickerFile(testing.io, path);
    const stat = try std.Io.Dir.cwd().statFile(testing.io, path, .{});
    try testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    try testing.expectEqual(@as(u64, 0), stat.size);

    // A scan/result race is still an open request, not a creation error.
    try createPickerFile(testing.io, path);
    const second_stat = try std.Io.Dir.cwd().statFile(testing.io, path, .{});
    try testing.expectEqual(@as(u64, 0), second_stat.size);
}

/// Starts one asynchronous tree refresh for the history's current directory.
/// The old model stays visible while the new scan arrives, and only the
/// matching refresh id is allowed to replace it. Picker scanning is separate,
/// so changing directories never corrupts Ctrl-P's cache.
fn restartTreeRefresh(
    tree: *file_tree_mod.FileTree,
    scan: *tree_scan_mod.Scanner,
    history: *const TreeHistory,
    refresh_active: *bool,
) !void {
    try scan.request(tree, history.current());
    refresh_active.* = true;
}

/// Current display refresh for frame pacing and the photon estimate. The
/// window may have no output yet while it is first being mapped.
fn displayRefreshHz(p: *const platform_mod.Platform) ?f32 {
    const win = sdlWindow(p);
    const display_id = platform_mod.c.SDL_GetDisplayForWindow(win);
    const mode = platform_mod.c.SDL_GetCurrentDisplayMode(display_id) orelse
        return null;
    if (mode.*.refresh_rate > 0) return mode.*.refresh_rate;
    return null;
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
            } else if (std.ascii.eqlIgnoreCase(name, "alt") or std.ascii.eqlIgnoreCase(name, "meta")) {
                modifiers |= platform_mod.c.SDL_KMOD_ALT;
            } else if (std.ascii.eqlIgnoreCase(name, "shift")) {
                modifiers |= platform_mod.c.SDL_KMOD_SHIFT;
            } else {
                const owned = try allocator.dupeSentinel(u8, name, 0);
                defer allocator.free(owned);
                key = platform_mod.c.SDL_GetKeyFromName(owned);
            }
        }
        if (key == 0) {
            std.debug.print("nitro: keybind \"{s}\" names no key this system knows\n", .{binding.keys});
            continue;
        }
        const valid_vim_mode = std.mem.eql(u8, binding.vim_mode, "any") or
            std.mem.eql(u8, binding.vim_mode, "normal") or
            std.mem.eql(u8, binding.vim_mode, "insert") or
            std.mem.eql(u8, binding.vim_mode, "visual") or
            std.mem.eql(u8, binding.vim_mode, "visual_line") or
            std.mem.eql(u8, binding.vim_mode, "visual_block") or
            std.mem.eql(u8, binding.vim_mode, "command_line");
        if (!valid_vim_mode) {
            std.debug.print("nitro: keybind \"{s}\" names unknown Vim mode \"{s}\"\n", .{ binding.keys, binding.vim_mode });
            continue;
        }
        if (!std.mem.eql(u8, binding.language, "any") and
            !std.mem.eql(u8, binding.language, "plain_text"))
        {
            var language_found = false;
            for (extensions.languages.items) |language| {
                if (std.mem.eql(u8, language.name, binding.language)) language_found = true;
            }
            if (!language_found) {
                std.debug.print("nitro: keybind \"{s}\" names unknown language \"{s}\"\n", .{ binding.keys, binding.language });
                continue;
            }
        }
        var event = extensions_mod.action(binding.command);
        for (extensions.names.items, 0..) |name, i| {
            if (std.mem.eql(u8, name, binding.command)) event = .{ .extension_command = i };
        }
        if (event) |input| {
            try bindings.append(allocator, .{
                .key = key,
                .modifiers = modifiers,
                .event = input,
                .vim_mode = binding.vim_mode,
                .language = binding.language,
            });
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

/// Reopens identities through the ordinary buffer-open path. Source bytes
/// come from disk/WAL; session metadata never contains document edits.
fn restoreSessionBuffers(template: OpenRequest, saved: session_mod.Session, explicit_file: bool) !void {
    var request = template;
    const allocator = request.allocator;
    var highest_slot: usize = 0;
    var scratch_saved = false;
    var initial_saved: ?session_mod.SavedBuffer = null;
    for (saved.buffers) |buffer| {
        if (buffer.path == null) scratch_saved = true;
        if (buffer.tab_slot != std.math.maxInt(usize)) highest_slot = @max(highest_slot, buffer.tab_slot + 1);
        if (buffer.path) |path| {
            if (request.open_path.*) |current| {
                if (std.mem.eql(u8, path, current)) initial_saved = buffer;
            }
        } else if (request.open_path.* == null) initial_saved = buffer;
    }
    request.active_slot.* = if (initial_saved) |buffer| buffer.tab_slot else if (request.open_path.* == null) std.math.maxInt(usize) else highest_slot;
    request.next_slot.* = highest_slot + @intFromBool(initial_saved == null and request.open_path.* != null);
    const target_slot = if (explicit_file) request.active_slot.* else saved.active_tab_slot;
    if (initial_saved) |buffer| try request.harness.editor().cursorTo(buffer.cursor);
    if (scratch_saved and request.open_path.* != null) {
        try request.buffers.items.ensureUnusedCapacity(allocator, 1);
        const syntax = try createSyntax(allocator, request.io, request.extensions, "");
        request.buffers.insertByTabSlot(.{
            .path = null,
            .state = state_mod.EditorState.init(allocator),
            .highlight = syntax,
            .journal = null,
            .modified = false,
            .tab_slot = std.math.maxInt(usize),
        });
    }
    for (saved.buffers) |buffer| {
        const path = buffer.path orelse continue;
        const stat = std.Io.Dir.cwd().statFile(request.io, path, .{}) catch {
            std.debug.print("nitro session: skipping unavailable file: {s}\n", .{path});
            continue;
        };
        if (stat.kind != .file) continue;
        request.path = path;
        if (try openFileInSession(request) == .failed) {
            std.debug.print("nitro session: could not reopen file: {s}\n", .{path});
            continue;
        }
        request.active_slot.* = buffer.tab_slot;
        try request.harness.editor().cursorTo(buffer.cursor);
    }
    if (request.active_slot.* != target_slot) {
        for (request.buffers.items.items, 0..) |buffer, index| {
            if (buffer.tab_slot != target_slot) continue;
            // An indexed scratch buffer ignores the filename after probing.
            request.path = buffer.path orelse request.open_path.* orelse break;
            request.buffer_index = index;
            _ = try openFileInSession(request);
            break;
        }
    }
    if (!scratch_saved and request.open_path.* != null) {
        for (request.buffers.items.items, 0..) |buffer, index| {
            if (buffer.path != null) continue;
            var extra = request.buffers.items.orderedRemove(index);
            extra.highlight.destroy();
            extra.state.deinit();
            break;
        }
    }
    try request.harness.refreshDisplay();
}

fn saveDirectorySession(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    directory: []const u8,
    layouts: *const panes_mod.WorkspaceLayouts,
    slots: *const [panes_mod.max_workspaces]WorkspaceChrome,
    buffers: *const buffers_mod.Buffers,
    active_path: ?[]const u8,
    active_slot: usize,
    cursor: usize,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var saved = session_mod.Session{
        .directory = directory,
        .active_workspace = layouts.active,
        .active_tab_slot = active_slot,
    };
    for (layouts.slots, slots, 0..) |maybe_tree, slot, index| {
        const tree = maybe_tree orelse continue;
        saved.workspaces[index] = .{
            .layout = try tree.exportLayout(a),
            .pane_font_px = slot.pane_font_px,
            .chrome_font_px = slot.chrome_font_px,
            .tree_visible = slot.tree_visible,
            .tree_focused = slot.tree_focused,
            .tree_width_px = slot.tree_width_px,
            .tree_width_manual = slot.tree_width_manual,
            .terminal_visible = slot.terminal_visible,
            .terminal_focused = slot.terminal_focused,
            .terminal_height_px = slot.terminal_height_px,
            .chat_width_px = slot.chat_width_px,
        };
    }
    const entries = try a.alloc(session_mod.SavedBuffer, buffers.items.items.len + 1);
    entries[0] = .{
        .path = active_path,
        .tab_slot = if (active_path != null) active_slot else std.math.maxInt(usize),
        .cursor = if (active_path != null) cursor else 0,
    };
    saved.active_tab_slot = entries[0].tab_slot;
    var count: usize = 1;
    var scratch_saved = active_path == null;
    for (buffers.items.items) |buffer| {
        if (buffer.path == null and scratch_saved) continue;
        if (buffer.path == null) scratch_saved = true;
        entries[count] = .{
            .path = buffer.path,
            .tab_slot = if (buffer.path != null) buffer.tab_slot else std.math.maxInt(usize),
            .cursor = if (buffer.path != null) buffer.state.cursor else 0,
        };
        count += 1;
    }
    std.mem.sort(session_mod.SavedBuffer, entries[0..count], {}, struct {
        fn lessThan(_: void, left: session_mod.SavedBuffer, right: session_mod.SavedBuffer) bool {
            return left.tab_slot < right.tab_slot;
        }
    }.lessThan);
    saved.buffers = entries[0..count];
    try session_mod.save(a, io, path, saved);
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, requested_options: RunOptions) !RunStats {
    var extensions = try extensions_mod.Runtime.init(allocator);
    defer extensions.deinit();
    var options = requested_options;
    // Resolve the initial view and file once, before the frame loop. Later
    // file switches already use absolute paths in openFileInSession.
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var cwd_dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer cwd_dir.close(io);
    const cwd_len = try cwd_dir.realPath(io, &cwd_buffer);
    const initial_cwd = cwd_buffer[0..cwd_len];
    const session_path = if (options.session and options.persist_ui and options.max_frames == null)
        session_mod.sessionPath(allocator, io, initial_cwd) catch |err| blk: {
            std.debug.print("nitro session: config path: {s}\n", .{@errorName(err)});
            break :blk null;
        }
    else
        null;
    defer if (session_path) |path| allocator.free(path);
    var saved_session = if (session_path) |path|
        session_mod.load(allocator, io, path, initial_cwd) catch |err| blk: {
            std.debug.print("nitro session: ignoring unreadable metadata: {s}\n", .{@errorName(err)});
            break :blk null;
        }
    else
        null;
    defer if (saved_session) |*saved| saved.deinit();
    const initial_file_path = if (options.file_path) |path| try std.fs.path.resolve(allocator, &.{ initial_cwd, path }) else null;
    defer if (initial_file_path) |path| allocator.free(path);
    options.file_path = initial_file_path;
    if (options.file_path == null) if (saved_session) |saved| {
        for (saved.value.buffers) |buffer| {
            if (buffer.tab_slot != saved.value.active_tab_slot) continue;
            if (buffer.path) |path| {
                const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch break;
                if (stat.kind == .file) options.file_path = path;
            }
            break;
        }
    };
    if (extensions.font_size) |size| {
        if (options.font_px == (RunOptions{}).font_px) options.font_px = size;
    }
    if (options.font_path == null) options.font_path = extensions.font_path;
    if (extensions.text_sharpen) |sharpen| {
        if (options.text_sharpen == (RunOptions{}).text_sharpen) options.text_sharpen = sharpen;
    }
    var preferences: ?*ui_preferences.Store = null;
    if (options.persist_ui and (options.max_frames == null or options.ui_state_path != null)) {
        const path = if (options.ui_state_path) |path| try allocator.dupe(u8, path) else try ui_preferences.defaultPath(allocator);
        defer allocator.free(path);
        preferences = ui_preferences.Store.create(allocator, io, path) catch |err| blk: {
            std.debug.print("nitro: UI preferences unavailable: {s}\n", .{@errorName(err)});
            break :blk null;
        };
    }
    defer if (preferences) |store| store.destroy();
    // -- long-lived setup --------------------------------------------------
    var platform = try platform_mod.Platform.init(allocator, options.window_size);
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
    var italic_font = try font.italicVariant(allocator);
    defer italic_font.deinit();
    const merged_curves = try allocator.alloc(outline_mod.Curve, font.curves.len + italic_font.curves.len);
    @memcpy(merged_curves[0..font.curves.len], font.curves);
    @memcpy(merged_curves[font.curves.len..], italic_font.curves);
    allocator.free(font.curves);
    font.curves = merged_curves;
    const document_worker = try document_mod.Worker.create(allocator, io);
    defer document_worker.destroy();
    document_worker.fonts = .{ .regular = font, .italic = italic_font };
    var document_result: ?document_mod.Result = null;
    defer if (document_result) |*result| result.deinit(allocator);
    var document_key: ?[5]u64 = null;
    var document_request_id: u64 = 0;
    var notebook_session = try notebook_session_mod.Session.init(allocator, io);
    defer notebook_session.deinit();
    const notebook_worker = try notebook_view_mod.Worker.create(allocator, io);
    defer notebook_worker.destroy();
    var notebook_result: ?notebook_view_mod.Result = null;
    defer if (notebook_result) |*result| result.deinit(allocator);
    notebook_worker.fonts = .{ .regular = font, .italic = italic_font };
    const notebook_canvas = try allocator.create(notebook_canvas_mod.Model);
    notebook_canvas.* = .{};
    defer allocator.destroy(notebook_canvas);
    var notebook_requested: ?[5]u64 = null;
    var notebook_output_scroll: f32 = 0;
    var notebook_output_scroll_x: f32 = 0;
    var notebook_output_spring = spring_mod.Spring.init(0, .{});
    var notebook_output_x_spring = spring_mod.Spring.init(0, .{});
    var notebook_notice: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
    var document_height: f32 = 0;
    var document_max_horizontal: f32 = 0;
    var document_spring = spring_mod.Spring.init(0, .{});
    var document_x_spring = spring_mod.Spring.init(0, .{});
    // The exact (possibly fractional) size the outlines are scaled to;
    // `layout_font_px` is the editor pane's rounded twin. Shared chrome has a
    // workspace-owned scale: pane zoom cannot resize it, while workspace-wide
    // zoom changes it together with every pane.
    const initial_font_px = @as(f32, @floatFromInt(options.font_px)) * options.zoom;
    // Every workspace owns a distinct pane tree. The first workspace starts
    // with the default editor/chat/file layout; later workspaces deep-clone
    // whichever layout was active on their first visit.
    var workspace_slots: [panes_mod.max_workspaces]WorkspaceChrome = .{ .{}, .{}, .{}, .{}, .{}, .{}, .{}, .{}, .{} };
    var workspace_layouts = try panes_mod.WorkspaceLayouts.init(allocator);
    defer workspace_layouts.deinit();
    var pane_tree = workspace_layouts.current();
    try pane_tree.split(.vertical, .chat);
    _ = try pane_tree.focusDirection(.left);
    try pane_tree.split(.vertical, .file_tree);
    _ = try pane_tree.focusDirection(.left);
    // -- live Chez Scheme client -----------------------------------------
    // Spawned lazily on the first scheme command. One pending request (the
    // latest wins) and one rendered result anchored to its form's last line;
    // any document edit drops the result via the generation guard.
    var scheme_client: ?*scheme_mod.Client = null;
    const SchemePending = struct { id: i64, line: usize };
    var scheme_pending: ?SchemePending = null;
    const SchemeResultState = struct { generation: u64, line: usize, ok: bool, text: []u8 };
    var scheme_result: ?SchemeResultState = null;
    var scheme_result_spring = spring_mod.Spring.init(0, .{});
    var clojure_client: ?*clojure_mod.Client = null;
    const ClojurePending = struct { id: i64, line: usize };
    var clojure_pending: ?ClojurePending = null;
    const ClojureResultState = struct { generation: u64, line: usize, ok: bool, text: []u8 };
    var clojure_result: ?ClojureResultState = null;
    var clojure_result_spring = spring_mod.Spring.init(0, .{});
    defer {
        if (scheme_client) |sc| sc.deinit();
        if (scheme_result) |r| allocator.free(r.text);
        if (clojure_client) |cc| cc.deinit();
        if (clojure_result) |r| allocator.free(r.text);
    }
    var file_tree = file_tree_mod.FileTree.init(allocator);
    defer file_tree.deinit();
    var tree_context = tree_context_mod.Menu{};
    const desktop_launcher = try tree_context_mod.Launcher.create(allocator, io, options.child_environ);
    defer desktop_launcher.destroy();
    var tree_history = try TreeHistory.init(allocator, initial_cwd);
    defer tree_history.deinit();
    var tree_refresh_active = false;
    var file_tree_width_px: f32 = file_tree_panel_width_px;
    var tree_control_hovered: u8 = 0;
    var list_wheel_remainder: [2]f32 = .{ 0, 0 };
    var last_tree_click_path: [file_tree_mod.max_path_bytes]u8 = undefined;
    var last_tree_click_len: usize = 0;
    var last_tree_click_ns: u64 = 0;

    const project_root = projectRootForPath(options.file_path orelse ".");
    var terminal = try terminal_mod.Terminal.init(allocator, .{});
    defer terminal.deinit();
    var terminal_runtime = terminal_runtime_mod.Runtime.init(allocator);
    defer terminal_runtime.deinit();
    terminal.setAdapter(terminal_runtime.adapter());
    _ = terminal.openTab("terminal") catch {};
    workspace_slots[0] = .{
        .initialized = true,
        .tree_visible = file_tree.isVisible(),
        .tree_focused = file_tree.focused,
        .terminal_tab = terminal.activeTabId(),
        .terminal_visible = terminal.isVisible(),
        .terminal_focused = terminal.isFocused(),
        .pane_font_px = .{ initial_font_px, initial_font_px, initial_font_px, initial_font_px },
        .chrome_font_px = initial_font_px,
        .tree_width_px = file_tree_width_px,
    };
    var active_workspace: usize = 0;
    if (preferences) |store| {
        for (&workspace_slots, store.loaded.workspaces) |*slot, saved| restoreWorkspacePreferences(slot, saved, initial_font_px, !options.zoom_explicit);
        active_workspace = store.loaded.active_workspace;
        if (!workspace_slots[active_workspace].initialized) workspace_slots[active_workspace] = workspace_slots[0];
        pane_tree = try workspace_layouts.switchTo(active_workspace);
        const slot = workspace_slots[active_workspace];
        file_tree.setVisible(slot.tree_visible);
        file_tree_width_px = if (slot.tree_width_px > 0) slot.tree_width_px else file_tree_width_px;
    }
    if (saved_session) |saved| {
        for (saved.value.workspaces, 0..) |maybe_slot, index| {
            const slot = maybe_slot orelse continue;
            const restored = try allocator.create(panes_mod.PaneTree);
            errdefer allocator.destroy(restored);
            restored.* = try panes_mod.PaneTree.fromSaved(allocator, slot.layout);
            if (workspace_layouts.slots[index]) |old| {
                old.deinit();
                allocator.destroy(old);
            }
            workspace_layouts.slots[index] = restored;
            workspace_slots[index] = .{
                .initialized = true,
                .pane_font_px = if (options.zoom_explicit) @splat(initial_font_px) else slot.pane_font_px,
                .chrome_font_px = if (options.zoom_explicit) initial_font_px else slot.chrome_font_px,
                .tree_visible = slot.tree_visible,
                .tree_focused = slot.tree_focused,
                .tree_width_px = slot.tree_width_px,
                .tree_width_manual = slot.tree_width_manual,
                .terminal_tab = terminal.activeTabId(),
                .terminal_visible = slot.terminal_visible,
                .terminal_focused = slot.terminal_focused,
                .terminal_height_px = slot.terminal_height_px,
                .chat_width_px = slot.chat_width_px,
            };
        }
        active_workspace = saved.value.active_workspace;
        workspace_layouts.active = active_workspace;
        pane_tree = workspace_layouts.current();
        const slot = workspace_slots[active_workspace];
        file_tree.setVisible(slot.tree_visible);
        file_tree.focused = slot.tree_focused;
        file_tree_width_px = slot.tree_width_px;
        terminal.visible = slot.terminal_visible;
        terminal.focused = slot.terminal_focused;
    }
    if (saved_session != null) {
        for (workspace_slots) |slot| {
            if (!slot.terminal_visible) continue;
            ensureTerminalProcess(&terminal, initial_cwd) catch |err| {
                std.debug.print("nitro session: terminal: {s}\n", .{terminalStartFailureMessage(err)});
            };
            break;
        }
    }
    var chrome_layout_font_px = chromeLayoutFontPx(&workspace_slots[active_workspace], initial_font_px);
    var project_context = try project_context_mod.ProjectContext.init(allocator, project_root, .{});
    defer project_context.deinit();
    var context_scan = project_context.beginScan();
    _ = context_scan.finish();

    var agent = try agent_chat_mod.Interaction.init(allocator);
    defer agent.deinit();
    var agent_prompt_open = false;
    var agent_request_id: i64 = 0;
    var agent_document_generation: u64 = 0;
    var agent_prompt_surface: agent_chat_mod.Surface = .@"inline";
    var agent_workspace = agent_workspace_mod.Workspace.init();
    defer agent_workspace.deinit();
    var workspace_seen_edit_revision: u64 = 0;

    var remote_history: RemoteHistory = .{ .allocator = allocator };
    defer remote_history.deinit();
    var remote_workspace: ?remote_workspace_mod.Workspace = null;
    if (environmentValue("NITRO_REMOTE_TARGET")) |target_text| {
        if (remote_workspace_mod.parseTarget(allocator, target_text)) |target| {
            remote_history.record(target.kind(), target_text) catch {};
            remote_workspace = remote_workspace_mod.Workspace.init(allocator, target);
        } else |_| {}
    }
    defer if (remote_workspace) |*workspace| workspace.deinit();
    var remote_callback_context: u8 = 0;
    var remote_runtime: ?remote_runtime_mod.Runtime = null;
    if (remote_workspace) |*workspace| {
        remote_runtime = remote_runtime_mod.Runtime.init(allocator, workspace, .{
            .context = @ptrCast(&remote_callback_context),
            .executeFn = remoteWorkerExecute,
        });
        remote_runtime.?.start() catch {
            remote_runtime = null;
        };
    }
    defer if (remote_runtime) |*runtime| runtime.deinit();
    var remote_connect_prompt: RemoteConnectPrompt = .{};
    var create_prompt: CreatePrompt = .{};
    var shell_history: std.ArrayList([]u8) = .empty;
    defer {
        for (shell_history.items) |command| allocator.free(command);
        shell_history.deinit(allocator);
    }

    var python_tooling = python_tools_mod.Runtime.init(allocator, io, options.child_environ);
    defer python_tooling.deinit();
    var go_tooling = try go_tools_mod.Runtime.init(allocator, io, options.child_environ);
    defer go_tooling.deinit();
    // Grammars no distribution packages build in the background on first use.
    var grammar_tooling = try grammar_tools_mod.Runtime.init(allocator, io, options.child_environ);
    defer grammar_tooling.deinit();
    // One worker coordinates first-open language checks and installs; Python,
    // Go and the Zig grammar keep their dedicated workers.
    var language_support = try language_support_mod.Runtime.init(
        allocator,
        io,
        options.child_environ,
        &python_tooling,
        &go_tooling,
        &grammar_tooling,
    );
    defer language_support.deinit();
    // The install card stays up while a missing grammar builds; its bar
    // eases toward the installer's current stage.
    var grammar_card_shown = false;
    var grammar_card_stage: u8 = 0;
    var grammar_card_spring = spring_mod.Spring.init(0, .{ .frequency_hz = 3 });
    var go_tooling_status: go_tools_mod.Status = .idle;
    var python_environment: ?python_env_mod.Environment = null;
    defer if (python_environment) |*environment| environment.deinit();
    {
        // Filesystem observations happen once during setup; the frame loop
        // consumes only the owned discovery result.
        const has_uv_lock = observedProjectEntry(allocator, io, project_root, "uv.lock");
        const has_pyproject = observedProjectEntry(allocator, io, project_root, "pyproject.toml");
        const has_dot_venv = observedProjectEntry(allocator, io, project_root, ".venv");
        const has_venv = observedProjectEntry(allocator, io, project_root, "venv");
        var uv_python_path: ?[]u8 = null;
        defer if (uv_python_path) |path| allocator.free(path);
        if ((has_uv_lock or has_pyproject) and has_dot_venv) {
            uv_python_path = std.fs.path.join(allocator, &.{ project_root, ".venv", "bin", "python" }) catch null;
        }
        const python_input: python_env_mod.DiscoveryInput = .{
            .project_root = project_root,
            .has_uv_lock = has_uv_lock,
            .has_pyproject = has_pyproject,
            .has_dot_venv = has_dot_venv,
            .has_venv = has_venv,
            .explicit_interpreter = environmentValue("NITRO_PYTHON"),
            .uv_python = if (uv_python_path) |path| .{ .exit_code = 0, .stdout = path } else null,
            .global_python = .{ .exit_code = 0, .stdout = "python3" },
            .pyright_path = environmentValue("NITRO_PYRIGHT"),
            .pylsp_path = environmentValue("NITRO_PYLSP"),
        };
        python_environment = python_env_mod.discover(allocator, python_input) catch null;
    }
    var python_modules = python_modules_mod.Runtime.init(
        allocator,
        io,
        options.child_environ,
        if (python_environment) |environment| environment.interpreter else "python3",
        project_root,
    );
    defer python_modules.deinit();
    var python_modules_observed_ready = false;
    font.setPixelHeight(paneFontPx(&workspace_slots[active_workspace], .editor, initial_font_px));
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
    // Overlay picker (M-q files, M-x commands). Its directory scan runs
    // on a worker thread for the whole session and streams into the picker
    // through per-frame `poll` chunks, so M-q never blocks on a tree
    // walk; the scan state doubles as the session's file cache.
    var picker = picker_mod.Picker.init(allocator);
    defer picker.deinit();
    var scan = try picker_mod.FileScan.create(allocator, io, ".", true);
    defer scan.destroy();
    var tree_scan = try tree_scan_mod.Scanner.create(allocator, io);
    defer tree_scan.destroy();
    try restartTreeRefresh(&file_tree, tree_scan, &tree_history, &tree_refresh_active);
    // Project-wide text search (M-c). Same worker discipline as `scan`:
    // the walk and per-file matching run off the frame thread and stream
    // in through per-frame `poll` chunks.
    var search_scan = try picker_mod.SearchScan.create(allocator, io, ".", true);
    defer search_scan.destroy();
    // Last query the search scan was started with, so a keystroke only
    // restarts the worker when the query actually changed.
    var search_seen: std.ArrayList(u8) = .empty;
    defer search_seen.deinit(allocator);
    // Non-modal find bar (Ctrl+F). State lives in `find.zig` like the
    // picker's does; the runner owns bindings, cursor jumps and drawing.
    var find = find_mod.Find.init(allocator);
    defer find.deinit();
    // Transient one-line message shown in the status bar (a refused switch, a
    // command that did something invisible). Cleared by the next keystroke.
    var status_message: []const u8 = "";
    var status_seen: ?u64 = null;
    var status_deadline_ns: u64 = 0;
    var status_select_drag = false;
    var status_copied = false;
    var status_selection_start: usize = 0;
    var status_selection_end: usize = 0;
    const initial_binary_kind = if (options.file_path) |path|
        probeBinary(io, path) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        }
    else
        null;
    // Path of the document actually in the buffer. Starts as the session's
    // --file and follows a picker-opened file, so the status bar never names
    // a file the buffer no longer holds. Owned when it differs from options.
    var open_path: ?[]const u8 = if (initial_binary_kind == null) options.file_path else null;
    var open_path_owned: ?[]u8 = null;
    defer if (open_path_owned) |owned| allocator.free(owned);
    var active_preview = false;
    var tree_preview_open = false;
    // The initial untitled editor sits after real files. Real files receive
    // monotonic slots; switching only changes which slot is active.
    var active_tab_slot: usize = if (open_path != null) 0 else std.math.maxInt(usize);
    var next_tab_slot: usize = if (open_path != null) 1 else 0;
    var buffer_history = try BufferHistory.init(allocator, active_tab_slot);
    defer buffer_history.deinit();
    var picker_accepts: u64 = 0;
    var palette_runs: u64 = 0;
    var files_opened: u64 = 0;
    var quit_command = false;
    var modal = modal_mod.Modal.init(allocator);
    defer modal.deinit();
    const modal_default = if (extensions.vim_configured) extensions.vim else options.modal;
    modal.enabled = if (options.modal_explicit) options.modal else modal_default;
    if (!options.modal_explicit) if (preferences) |store| {
        if (store.loaded.modal_default == modal_default) if (store.loaded.modal) |enabled| {
            modal.enabled = enabled;
        };
    };
    // Line-number gutter: ui.json remembers an M-x toggle; until one happens
    // the `editor.settings.line_numbers` default decides.
    var line_numbers_pref: ?bool = if (preferences) |store| store.loaded.line_numbers else null;
    var line_numbers = line_numbers_pref orelse extensions.line_numbers;
    // Last drawn gutter width; mouse hit testing runs before the frame that
    // recomputes it, so it reads the geometry actually on screen.
    var line_gutter_px: f32 = 0;
    // What the view highlights. Recomputed after every modal key from the
    // same text the engine saw, so the highlight is byte-for-byte the range
    // an operator would consume — a selection that draws one span and deletes
    // another is worse than none.
    var visual_span: ?modal_mod.Effect.Range = null;
    // Visual-block mode keeps independent line ranges; unlike the ordinary
    // selection span, these are already resolved for the document being shown.
    var visual_block_anchor: ?modal_mod.Point = null;
    var visual_blocks: []const modal_mod.Effect.Range = &.{};
    const script_actions: ?[]const ScriptAction = if (options.script) |spec|
        try parseScript(allocator, spec, bindings.items)
    else
        null;
    defer if (script_actions) |actions| allocator.free(actions);
    var script_cursor: usize = 0;

    // -- per-session state -------------------------------------------------
    var vsync_hz = displayRefreshHz(&platform) orelse default_refresh_hz;
    var scroll_top: usize = 0;
    var scroll_spring = spring_mod.Spring.init(0, .{});
    // Wheel input owns a fractional pixel target. `scroll_top` remains the
    // integer cursor-follow bookkeeping value, while this target lets a
    // trackpad or high-resolution wheel glide through partial rows.
    var scroll_target_px: f32 = 0;
    var follow_cursor = true;
    // Half-page scrolling acts during event handling, before this frame's
    // layout, so it moves by the rows the previous frame showed.
    var half_page_rows: usize = 1;
    var half_page_line_h_px: f32 = 0;
    var center_cursor_requested = false;
    // A navigation jump (definition, tag, reference, symbol, search hit):
    // layout centers the landing line in the same frame and starts a brief
    // highlight on it so the eye finds where it arrived.
    var jump_requested = false;
    var jump_flash_line: usize = 0;
    var jump_flash_ns: u64 = 0;
    // Explorer type-to-find: the query typed while the tree owns focus and
    // the selection it started from, restored by Escape.
    var tree_find_buf: [128]u8 = undefined;
    var tree_find_len: usize = 0;
    var tree_find_origin: ?file_tree_mod.NodeId = null;
    // Hover highlighting: where the pointer rests over the document, since
    // when, and the word whose visible occurrences are lit after the delay.
    // The lit word belongs to the pointer, not to the text under it: only
    // pointer motion re-evaluates it (`hover_moved`), so wheel scrolling,
    // which slides other text under a still pointer, keeps the highlight.
    var hover_point: ?harness_mod.MousePoint = null;
    // The previous document press, for double-click detection that does not
    // depend on the platform's click count.
    var last_doc_press: harness_mod.MousePoint = .{ .x = -1000, .y = -1000 };
    var last_doc_press_ns: u64 = 0;
    var hover_since_ns: u64 = 0;
    var hover_moved = false;
    var hover_word_buf: [128]u8 = undefined;
    var hover_word_len: usize = 0;
    // Last drawn workspace chip pitch; 0 while the compact bar is shown.
    var workspace_chip_step: f32 = 0;
    var mouse_drag_active = false;
    var mouse_drag_moved = false;
    var mouse_anchor_start: usize = 0;
    var mouse_anchor_end: usize = 0;
    var mouse_press: harness_mod.MousePoint = .{ .x = 0, .y = 0 };
    var mouse_press_line: usize = 0;
    var mouse_drag_initial_mode: modal_mod.Mode = .normal;
    const ResizePane = enum { tree, terminal, chat };
    var pane_resize_drag: ?ResizePane = null;
    var pane_resize_offset: f32 = 0;
    var terminal_height_px: f32 = 184;
    var chat_width_px: f32 = 320;
    var cursor_x_spring = spring_mod.Spring.init(0, .{});
    var cursor_y_spring = spring_mod.Spring.init(0, .{});
    // Horizontal scroll of source text, following the caret past either
    // edge of the text area (document pixels from the line start).
    var scroll_x_target_px: f32 = 0;
    var scroll_x_spring = spring_mod.Spring.init(0, .{});
    // Caret/scroll motion animates within one document only. A different
    // buffer (tab, Explorer, picker, workspace) presents at its targets.
    var presented_document: u64 = presentedDocumentId(active_tab_slot, open_path);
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
    var edit_controller = streaming_mod.Controller.init(allocator, &staging, if (options.edit_demo == null) 75 else 0);
    defer edit_controller.deinit();
    // Ghost storage is fully reserved before the loop. Its spring and preview
    // are presentation-only; acceptance calls EditorState.insertText.
    var ghost = try ghost_mod.Ghost.init(allocator);
    defer ghost.deinit();
    // Syntax highlighter (Phase 3): owns the tree-sitter parser + worker
    // thread. The frame thread only observes mutations, feeds the request
    // ring, and drains token results — it never parses (decision #12).
    var highlight = try createSyntax(allocator, io, &extensions, if (initial_binary_kind == null) options.file_path orelse "" else "");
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
    // `read_only` remains in the runner summary for compatibility, but every
    // file-backed buffer is writable in memory. Save-time contention is
    // reported by `Journal.flush` instead of changing this state.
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
    var close_prompt_open = false;
    var close_prompt_choice: ClosePromptChoice = .yes;
    var close_prompt_kind: ClosePromptKind = .quit;
    var language_prompt_open = false;
    var language_prompt_choice: LanguagePromptChoice = .yes;
    var language_prompt_name_buf: [64]u8 = undefined;
    var language_prompt_name_len: usize = 0;
    var language_status_buf: [160]u8 = undefined;
    var language_display_buf: [32]u8 = undefined;
    var close_save_then_quit = false;
    // Buffer kill (Meta+Shift+K) with unsaved work: Yes saves and closes
    // after the save lands, No closes immediately through a forced
    // `.buffer_close`. See `applyBufferCloseChoice`.
    var buffer_close_after_save = false;
    var buffer_close_force = false;
    var save_requested = false;
    var explicit_saves: u64 = 0;
    var unsaved_close_discards: u64 = 0;
    var save_warning_reported = false;

    if (document_mod.kind(open_path) == .pdf) {
        read_only = true;
    } else if (initial_binary_kind) |format| {
        const notice = try binaryNotice(allocator, io, options.file_path.?, format);
        defer allocator.free(notice);
        try h.editor().insertText(notice);
        h.editor().sealHistory();
        try h.editor().cursorTo(0);
        try h.refreshDisplay();
        highlight.provideFullSource(try allocator.dupe(u8, notice));
        read_only = true;
    } else if (options.file_path) |path| {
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
        // The file's own text is the floor undo stops at.
        h.editor().sealHistory();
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

        // Journals are writable in memory even when another Nitro session is
        // active. The save-time lock is acquired by `flush`, not by `create`.
        journal = try persistence_mod.Journal.create(
            allocator,
            io,
            path,
            loaded.base_hash,
            true,
        );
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

    // LSP client (Phase 3): attached for every configured language when a
    // server binary can be spawned. Everything below runs through the
    // client's non-blocking API; the frame thread never waits on the server.
    const lsp_debounce_ns: u64 = 300 * std.time.ns_per_ms;
    // Keep server traffic responsive, but wait longer before showing the
    // resulting underlines. This gives a user time to finish a short edit
    // without a diagnostic flashing under the character they just typed.
    const lsp_diagnostic_delay_ns: u64 = 650 * std.time.ns_per_ms;
    // How often the open file's identity is re-checked. Fast enough that an
    // agent's write lands while the user is still looking at it, slow enough
    // that the syscall never shows up in a frame budget.
    const external_check_ns: u64 = 250 * std.time.ns_per_ms;
    const lsp_lifecycle = try lsp_mod.lifecycle.Lifecycle.create(allocator);
    defer lsp_lifecycle.destroy();
    var lsp_client: ?*lsp_mod.client.Client = null;
    var navigation_mode: NavigationMode = .lsp;
    const tags_worker = try tags_mod.Worker.create(allocator, io, project_root, "ctags");
    defer tags_worker.destroy();
    _ = tags_worker.request(.load);
    var tag_index: ?tags_mod.Index = null;
    defer if (tag_index) |*index| index.deinit();
    var tag_outcome: tags_mod.Outcome = .missing;
    var tag_pending: usize = 1;
    var tag_status_buf: [128]u8 = undefined;
    var lsp_language: ?[]const u8 = null;
    var lsp_phase: LspPhase = .initializing;
    // Editor generation of the last sync issued to the server; the view
    // renders diagnostics only when their snapshot generation matches the
    // current display generation (risk #6, view side).
    var lsp_synced_gen: u64 = 0;
    var lsp_dirty_since_ns: u64 = 0;
    var lsp_dirty_gen: u64 = 0;
    var lsp_snapshot_version: i64 = -1;
    var lsp_snapshot_revision: u64 = 0;
    var diag_spans: []DiagSpan = &.{};
    var diag_gen: u64 = 0;
    var diag_slot: usize = active_tab_slot;
    var lsp_diag_frames: u64 = 0;
    var lsp_completion_requests: u64 = 0;
    var lsp_completion_responses: u64 = 0;
    var lsp_completion_items: usize = 0;
    var lsp_completion_visible_frames: u64 = 0;
    var lsp_completion_accepted = false;
    var definition_request_id: i64 = 0;
    var definition_request_generation: u64 = 0;
    var references_request_id: i64 = 0;
    var references_request_generation: u64 = 0;
    var reference_locations: []lsp_mod.protocol.Location = &.{};
    // M-s: the pending documentSymbol request and the byte offsets of the
    // listed symbols, resolved while the document matched the response.
    var symbols_request_id: i64 = 0;
    var symbols_request_generation: u64 = 0;
    var symbol_offsets: std.ArrayList(usize) = .empty;
    defer symbol_offsets.deinit(allocator);
    var lsp_completion = lsp_completion_mod.Menu.init(allocator);
    const lsp_completion_idle_ns: u64 = 100 * std.time.ns_per_ms;
    var lsp_completion_due_ns: u64 = 0;
    var lsp_completion_due_generation: u64 = std.math.maxInt(u64);
    var lsp_completion_due_cursor: usize = std.math.maxInt(usize);
    var lsp_completion_request_id: i64 = 0;
    var lsp_completion_request_generation: u64 = 0;
    var lsp_completion_request_cursor: usize = 0;
    var lsp_completion_empty_retries: u8 = 0;
    var lsp_completion_suppress_generation: u64 = std.math.maxInt(u64);
    var lsp_restart_requested = false;
    defer freeDiagnosticSpans(allocator, diag_spans);
    defer {
        for (reference_locations) |*location| location.deinit(allocator);
        if (reference_locations.len != 0) allocator.free(reference_locations);
    }
    defer lsp_completion.deinit();
    defer if (lsp_client) |client| deinitClient(client, allocator);
    if (saved_session) |saved| {
        try restoreSessionBuffers(.{
            .allocator = allocator,
            .io = io,
            .path = "",
            .harness = &h,
            .highlight = &highlight,
            .buffers = &buffers,
            .active_slot = &active_tab_slot,
            .next_slot = &next_tab_slot,
            .extensions = &extensions,
            .journal = &journal,
            .unsaved = &unsaved,
            .lsp = &lsp_client,
            .lsp_language = &lsp_language,
            .lsp_phase = &lsp_phase,
            .navigation_mode = .tags,
            .read_only = &read_only,
            .source_stamp = &source_stamp,
            .open_path = &open_path,
            .open_path_owned = &open_path_owned,
        }, saved.value, requested_options.file_path != null);
        journal_noted_gen = h.editor().history.generation();
        const restored_history = try BufferHistory.init(allocator, active_tab_slot);
        buffer_history.deinit();
        buffer_history = restored_history;
    }
    // Membership is session-local: everything open at startup, including
    // restored buffers, belongs to the starting workspace.
    var workspace_buffers = WorkspaceBuffers.init(allocator);
    defer workspace_buffers.deinit();
    // Each workspace's active buffer when it was last left.
    var workspace_active_slots: [panes_mod.max_workspaces]?usize = @splat(null);
    try noteWorkspaceBuffer(&workspace_buffers, active_tab_slot, active_workspace);
    for (buffers.items.items) |buffer| try noteWorkspaceBuffer(&workspace_buffers, buffer.tab_slot, active_workspace);
    if (open_path) |path| {
        // Session restore opens buffers in tags mode so it never spawns a
        // server per restored file, which leaves the phase at .failed. The
        // initialize handler and the deferred Python/Go starts only proceed
        // from .initializing, so the real startup must reset it.
        lsp_phase = .initializing;
        lsp_language = if (extensions.language(path)) |language| language.name else null;
        // Opening a file may use installed tools, never grant install permission.
        lsp_client = startLanguageServer(
            allocator,
            io,
            &extensions,
            path,
            project_root,
            if (python_environment) |*environment| environment else null,
            lsp_lifecycle,
            &go_tooling,
        );
        if (lsp_client == null and !lsp_lifecycle.pending) lsp_phase = .failed;
    }
    // Lisp-family files prewarm their evaluator before the frame loop.
    // Process creation never lands in the first M-e input latency sample.
    if (open_path) |path| {
        if (extensions.language(path)) |language| {
            if (std.mem.eql(u8, language.name, "scheme")) {
                _ = ensureSchemeClient(
                    allocator,
                    options.child_environ,
                    &scheme_client,
                    &status_message,
                );
            } else if (std.mem.eql(u8, language.name, "clojure")) {
                _ = ensureClojureClient(
                    allocator,
                    options.child_environ,
                    &clojure_client,
                    &status_message,
                );
            }
        }
    }
    // AI sidecar (Phase 4). Interactive sessions start it so Ctrl+E and
    // Ctrl+Space work with whichever login is already present: Nitro's own
    // browser login, Codex CLI, or Claude Code. Deterministic `--frames` runs
    // keep the old explicit-only behavior so captures stay reproducible and
    // cheap. The child pipes are owned by a worker; the frame thread touches
    // only fixed SPSC events. A dead sidecar disables AI for this session.
    var ai_client: ?*ai_client_mod.Client = null;
    defer if (ai_client) |c| deinitAiClient(c, allocator);
    // A base URL without a provider means an OpenAI-compatible local or
    // self-hosted server, which is the llama.cpp dialect.
    const ai_forced: ?ai_protocol.Provider = options.ai_provider orelse
        (if (options.ai_base_url != null) ai_protocol.Provider.llama_cpp else null);
    const ai_enabled = !options.ai_disabled and
        (options.max_frames == null or ai_forced != null or
            options.ai_model != null or options.ai_base_url != null);
    var ai_provider: ?ai_protocol.Provider = ai_forced;
    // A model chosen in the inline row points into model_names below; the
    // empty slice still means "let the sidecar pick this provider's default".
    var ai_model: []const u8 = options.ai_model orelse "";
    if (ai_enabled) {
        const client = try allocator.create(ai_client_mod.Client);
        client.* = ai_client_mod.Client.init(allocator);
        client.child_environ = options.child_environ;
        const bundled_path = if (options.sidecar_path == null) try ai_client_mod.bundledSidecarPath(allocator, io) else null;
        defer if (bundled_path) |path| allocator.free(path);
        if (client.spawn(&.{options.sidecar_path orelse bundled_path.?})) |_| {
            ai_client = client;
        } else |err| {
            client.deinit();
            allocator.destroy(client);
            // Auto-start is best-effort background convenience: a missing
            // daemon must not nag users who never asked for AI. An explicit
            // request says why it did not happen.
            const ai_requested = ai_forced != null or options.ai_model != null or options.ai_base_url != null;
            if (ai_requested) {
                std.debug.print(
                    "nitro: AI sidecar could not start ({s}); AI actions are unavailable this session\n",
                    .{@errorName(err)},
                );
                status_message = "AI unavailable — the sidecar could not start";
            }
        }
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
        highlight.preparePreview() catch {};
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
    var edit_submit_refinement = false;
    var edit_implement_missing = false;
    // Ctrl+E's inline instruction box. `edit_prompt_requested` is set by the
    // key or the palette and opened after the event batch, so both entry
    // points share the same availability checks.
    var edit_prompt_open = false;
    var edit_prompt_requested = false;
    var edit_prompt: EditPrompt = .{};
    var edit_prompt_layout: ?EditPromptLayout = null;
    var edit_dock: ?batcher_mod.Rect = null;
    var edit_model_menu = false;
    var edit_model_custom = false;
    var model_prompt: EditPrompt = .{};
    var custom_model: [ai_client_mod.max_model_name]u8 = undefined;
    var edit_instruction: [edit_prompt_capacity]u8 = undefined;
    var edit_instruction_len: usize = 0;
    var edit_previous_instruction: [edit_prompt_capacity]u8 = undefined;
    var edit_previous_instruction_len: usize = 0;
    var edit_refinement_id: ?i64 = null;
    // Model row under the instruction field. Names are copied out of the
    // handshake event because the SPSC slot is reused after `.ready`.
    var model_names: [ai_client_mod.max_model_choices][ai_client_mod.max_model_name]u8 = undefined;
    var model_name_lens: [ai_client_mod.max_model_choices]u8 = undefined;
    var model_count: usize = 0;
    var model_selected: usize = 0;
    // Keep an edit queued while the sidecar connects or while M-i waits for
    // an exact parse of the typed source.
    var edit_pending_ready = false;
    var edit_syntax_deadline: u64 = 0;
    var edit_input_preview: ?struct {
        range: rope_mod.Range,
        original_end: usize,
        document: Document,
        generation: u64,
        rows: ReviewRows,
    } = null;
    // Both currencies protect a request queued before the sidecar handshake.
    var edit_observed_generation = h.editor().history.generation();
    var edit_observed_cursor = h.editor().cursor;
    var edit_follow_output = false;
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
    // The top metrics strip is for tests and captures: scripted/benchmark
    // runs (--frames) draw it, interactive sessions give the rows back to
    // the document. The same numbers are printed to stderr at exit either way.
    const metrics_shown = options.max_frames != null;
    var edit_tab_slot: ?usize = if (options.edit_demo != null) active_tab_slot else null;

    _ = focusStartup(pane_tree, &terminal, &file_tree, workspace_slots[active_workspace].chat_visible);
    workspace_slots[active_workspace].tree_focused = file_tree.focused;
    workspace_slots[active_workspace].terminal_focused = terminal.focused;
    frame: while (true) {
        if (options.max_frames) |cap| {
            if (frames >= cap) break;
        }
        chrome_layout_font_px = chromeLayoutFontPx(&workspace_slots[active_workspace], initial_font_px);
        const active_language = if (open_path) |path| extensions.language(path) else null;
        font.tab_columns = if (active_language) |language| language.tab_width else extensions.tab_width;
        const frame_start = nowNs(io);
        if (tags_worker.poll()) |result| {
            tag_pending -|= 1;
            tag_outcome = result.outcome;
            if (result.index) |next| {
                if (picker.open and picker.kind == .tags) picker.hide();
                if (tag_index) |old| tags_worker.retire(old);
                tag_index = next;
                if (result.operation == .generate) {
                    status_message = std.fmt.bufPrint(&tag_status_buf, "tags generated: {d} symbols", .{next.records.len}) catch "tags generated";
                    status_seen = null;
                }
            } else if (result.operation == .generate) {
                status_message = switch (result.outcome) {
                    .ctags_missing => "ctags is not installed or not on PATH",
                    .too_large => "tags file exceeds the 1 GiB limit",
                    else => "ctags generation failed",
                };
            }
        }
        syncToastLifecycle(&status_message, &status_seen, &status_deadline_ns, &status_select_drag, &status_copied, &status_selection_start, &status_selection_end, frame_start);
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
                    .text => |text| try events.append(allocator, .{ .insert_text = text }),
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
                try events.append(allocator, .{ .insert_text = demo[demo_frames .. demo_frames + len] });
                demo_frames += len;
            }
        }
        platform.bindings_enabled = !tree_context.opened and !picker.open and !find.isOpen() and remote_connect_prompt.kind == null and create_prompt.kind == null;
        platform.pointer_hover = tree_context.opened;
        platform.binding_mode = if (modal.enabled) @tagName(modal.mode) else "insert";
        platform.binding_language = if (active_language) |language| language.name else "plain_text";
        const pumped = platform.pump(&events, &text_buf);
        const animation_now = nowNs(io);
        const animation_dt = animationDeltaSeconds(previous_animation_ns, animation_now);
        previous_animation_ns = animation_now;
        // The first query can precede the window's Wayland output assignment.
        // Requery when SDL tells us it was shown or its display/mode changed.
        // No display-mode query runs on ordinary animation frames.
        if (pumped.display_changed) {
            if (displayRefreshHz(&platform)) |observed_hz| {
                if (observed_hz != vsync_hz) {
                    vsync_hz = observed_hz;
                    next_frame_target_ns = 0;
                }
            }
        }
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
        var new_wheel_motion = false;
        var event_index = pre;
        while (event_index < events.items.len) : (event_index += 1) {
            // A structure-aware edit must see all earlier events from this
            // SDL batch (e.g. typing a colon and immediately pressing Enter).
            _ = try h.run();
            if (notebook_mod.isNotebook(open_path) and notebook_canvas.enabled and (notebook_canvas.last_buffer != notebookBufferId(active_tab_slot, open_path) or notebook_canvas.generation != h.editor().history.generation())) {
                const current = h.display();
                const id = notebookBufferId(active_tab_slot, open_path);
                const cache: ?*const notebook_view_mod.Result = if (notebook_result) |*result| if (result.buffer_id == id) result else null else null;
                notebook_canvas.generation = current.generation;
                notebook_canvas.rebuild(current.lines, notebookVisibleLines(current.lines, open_path, true), notebook_canvas.rect, lineHeight(layout_font_px), cache, h.editor().notebook_markdown_edit, current.cursor_line, id);
            }
            var event = events.items[event_index];
            const clipboard_paste = event == .clipboard_paste;
            var clipboard_text: ?[:0]u8 = null;
            defer if (clipboard_text) |text| platform_mod.c.SDL_free(text.ptr);
            if (clipboard_paste and !close_prompt_open and !language_prompt_open and !tree_context.opened) {
                clipboard_text = platform.getClipboardText() catch {
                    status_message = "Could not read clipboard";
                    continue;
                };
                if (clipboard_text.?.len == 0) continue;
                event = .{ .insert_text = clipboard_text.? };
            }
            if (event == .terminal_control and event.terminal_control == 3 and !terminal.focused)
                event = .clipboard_copy;
            const event_size = platform.pixelSize();
            terminal_height_px = terminalHeight(&workspace_slots[active_workspace], pane_tree, &terminal, event_size, chrome_layout_font_px, metrics_shown);
            chat_width_px = chatWidth(&workspace_slots[active_workspace], event_size[0], if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0);
            if (event == .notebook_run_cell or event == .notebook_run_advance) {
                const in_notebook = documentFocused(.{
                    .pane_kind = pane_tree.activeKind(),
                    .terminal = terminal.focused,
                    .tree_visible = treeShown(pane_tree, &file_tree),
                    .tree = file_tree.focused,
                    .find = find.isOpen(),
                    .agent_prompt = agent_prompt_open,
                    .edit_prompt = edit_prompt_open,
                    .language_prompt = language_prompt_open,
                }) and !picker.open and !close_prompt_open and !language_prompt_open and modal.mode != .command_line and try notebookMode(allocator, h.editor(), open_path);
                if (!in_notebook) {
                    if (event == .notebook_run_advance or terminal.focused) event = .newline else continue;
                }
            }
            syncToastLifecycle(&status_message, &status_seen, &status_deadline_ns, &status_select_drag, &status_copied, &status_selection_start, &status_selection_end, frame_start);
            const completion_tab_before = active_tab_slot;
            const completion_workspace_before = active_workspace;
            const completion_pane_before = pane_tree.activeId();
            const edit_here = edit_controller.active() and edit_tab_slot == active_tab_slot;
            defer {
                // Includes early continues from overlays and focus transfers.
                const input_kind = document_mod.kind(open_path);
                const owns_completion = input_kind != .pdf and !(input_kind == .markdown and h.editor().markdown_preview) and
                    (!modal.enabled or modal.mode == .insert) and documentFocused(.{
                    .pane_kind = pane_tree.activeKind(),
                    .terminal = terminal.focused,
                    .tree_visible = treeShown(pane_tree, &file_tree),
                    .tree = file_tree.focused,
                    .picker = picker.open,
                    .find = find.isOpen(),
                    .remote_prompt = remote_connect_prompt.kind != null,
                    .create_prompt = create_prompt.kind != null,
                    .agent_prompt = agent_prompt_open,
                    .edit_prompt = edit_prompt_open,
                    .close_prompt = close_prompt_open,
                    .language_prompt = language_prompt_open,
                });
                if (!owns_completion or completion_tab_before != active_tab_slot or
                    completion_workspace_before != active_workspace or completion_pane_before != pane_tree.activeId())
                {
                    lsp_completion.clear();
                    lsp_completion_request_id = 0;
                    lsp_completion_due_generation = std.math.maxInt(u64);
                    lsp_completion_suppress_generation = h.editor().history.generation();
                    manual_completion = false;
                }
                if (completion_workspace_before != active_workspace) {
                    agent_prompt_open = false;
                    workspace_slots[active_workspace].chat_visible = false;
                }
                if (edit_controller.active()) {
                    if (completion_tab_before != active_tab_slot or completion_workspace_before != active_workspace or
                        completion_pane_before != pane_tree.activeId())
                    {
                        edit_follow_output = false;
                        if (edit_here) {
                            edit_prompt_open = false;
                            edit_prompt_layout = null;
                            edit_model_menu = false;
                            edit_model_custom = false;
                        }
                    }
                    if (completion_tab_before != active_tab_slot) {
                        edit_input_preview = null;
                        edit_dock = null;
                    }
                    bindEditStaging(&staging, edit_tab_slot, active_tab_slot, &h, &buffers);
                }
                if (edit_pending_ready and (completion_tab_before != active_tab_slot or
                    completion_workspace_before != active_workspace or completion_pane_before != pane_tree.activeId()))
                {
                    edit_pending_ready = false;
                    edit_instruction_len = 0;
                }
            }
            // Release capture before any overlay or surface can consume the
            // event. Native release includes final motion; lost-release/focus
            // recovery cancels capture without inventing a drag endpoint.
            if (event == .mouse_button_up and event.mouse_button_up.button == platform_mod.c.SDL_BUTTON_LEFT) {
                if (mouse_drag_active and mouse_drag_moved and h.editor().selectionRange() == null and modal.enabled) modal.mode = mouse_drag_initial_mode;
                mouse_drag_active = false;
                pane_resize_drag = null;
                if (status_select_drag) {
                    const start = @min(status_selection_start, status_selection_end);
                    const end = @max(status_selection_start, status_selection_end);
                    if (end > start) _ = platform.setClipboardText(status_message[start..end]);
                    status_select_drag = false;
                }
                continue;
            }
            if (event == .mouse_button_down and event.mouse_button_down.button == platform_mod.c.SDL_BUTTON_LEFT) {
                mouse_drag_active = false;
                mouse_drag_moved = false;
                pane_resize_drag = null;
                status_select_drag = false;
            }
            if (chatShown(pane_tree, workspace_slots[active_workspace].chat_visible) and
                event == .mouse_button_down and event.mouse_button_down.button == platform_mod.c.SDL_BUTTON_LEFT)
            {
                const mouse = event.mouse_button_down;
                const scale = windowScale(&platform);
                const top = if (notebook_canvas.enabled) notebook_canvas.bodyRect().y else documentTopPx(chrome_layout_font_px, metrics_shown, false);
                const chat_px = paneLayoutFontPx(&workspace_slots[active_workspace], .chat, initial_font_px);
                if (pointInRect(mouse.x * scale, mouse.y * scale, chatCloseRect(event_size, top, chat_px))) {
                    workspace_slots[active_workspace].chat_visible = false;
                    agent_prompt_open = false;
                    agent.clearPrompt();
                    if (pane_tree.activeKind() == .chat) _ = pane_tree.focusInitialKind(.editor);
                    continue;
                }
            }
            if (edit_prompt_open and event == .mouse_button_down and event.mouse_button_down.button == platform_mod.c.SDL_BUTTON_LEFT) {
                if (edit_prompt_layout) |layout| {
                    const scale = windowScale(&platform);
                    const mouse = event.mouse_button_down;
                    const x = mouse.x * scale;
                    const y = mouse.y * scale;
                    const on_terminal_tab = terminalToggleShown(pane_tree) and pointInRect(x, y, terminalToggleRect(event_size, chrome_layout_font_px, if (terminalShown(pane_tree, &terminal)) terminal_height_px else 0));
                    const inside = !on_terminal_tab and pointInRect(x, y, layout.panel);
                    edit_prompt_open = inside;
                    edit_follow_output = inside;
                    if (!inside) {
                        edit_model_menu = false;
                        edit_model_custom = false;
                    }
                }
            }
            // The inline prompt owns input before the pane dividers and document.
            if (edit_prompt_open and !(edit_controller.active() and event == .mouse_wheel)) {
                var submit_edit_prompt = false;
                const field = if (edit_model_custom) &model_prompt else &edit_prompt;
                switch (event) {
                    .insert_text => |text| {
                        if (!field.insert(text)) {
                            status_message = if (!std.unicode.utf8ValidateSlice(text))
                                "prompt must be valid UTF-8"
                            else
                                "prompt is too large";
                        }
                    },
                    .backspace => field.backspace(),
                    .delete_forward => field.delete(),
                    .cursor_left => field.left(),
                    .cursor_right => field.right(),
                    .cursor_home => field.home(),
                    .cursor_end => field.end(),
                    .cursor_up, .cursor_down => if (edit_model_menu or (!edit_model_custom and model_count > 1)) {
                        const count = model_count + @as(usize, @intFromBool(edit_model_menu));
                        model_selected = if (event == .cursor_down)
                            (model_selected + 1) % count
                        else
                            (model_selected + count - 1) % count;
                        if (!edit_model_menu) ai_model = model_names[model_selected][0..model_name_lens[model_selected]];
                    },
                    .newline, .edit_request => {
                        if (edit_model_menu and model_selected < model_count) {
                            ai_model = model_names[model_selected][0..model_name_lens[model_selected]];
                        } else if (edit_model_menu) {
                            model_prompt.open();
                            edit_model_custom = true;
                        } else {
                            submit_edit_prompt = true;
                        }
                        edit_model_menu = false;
                    },
                    .completion_accept => if (edit_controller.reviewing() and !edit_model_menu and !edit_model_custom) {
                        edit_prompt_open = false;
                        edit_prompt.close();
                        try events.insert(allocator, event_index + 1, .completion_accept);
                    },
                    .hunk_previous, .hunk_next, .hunk_accept, .hunk_reject => {
                        edit_prompt_open = false;
                        try events.insert(allocator, event_index + 1, event);
                    },
                    .completion_dismiss => {
                        if (edit_model_menu) {
                            edit_model_menu = false;
                        } else if (edit_model_custom) {
                            edit_model_custom = false;
                        } else {
                            edit_prompt_open = false;
                            edit_prompt.close();
                            edit_prompt_layout = null;
                            if (edit_refinement_id) |id| {
                                if (ai_client) |client| client.cancel(id);
                                edit_refinement_id = null;
                            }
                            if (edit_controller.active()) {
                                if (ai_client) |client| client.cancel(edit_controller.request_id);
                                edit_controller.cancel();
                                agent_workspace.setPhase(.cancelled);
                            }
                        }
                    },
                    .mouse_button_down => |mouse| {
                        if (mouse.button != platform_mod.c.SDL_BUTTON_LEFT) continue;
                        const layout = edit_prompt_layout orelse continue;
                        const scale = windowScale(&platform);
                        const x = mouse.x * scale;
                        const y = mouse.y * scale;
                        if (if (edit_model_menu) layout.modelAt(x, y) else null) |index| {
                            model_selected = index;
                            if (index == model_count) {
                                model_prompt.open();
                                edit_model_custom = true;
                            } else {
                                ai_model = model_names[index][0..model_name_lens[index]];
                            }
                            edit_model_menu = false;
                        } else if (!edit_model_custom and pointInRect(x, y, layout.model)) {
                            edit_model_menu = !edit_model_menu;
                            model_selected = model_count;
                            for (model_names[0..model_count], model_name_lens[0..model_count], 0..) |*name, len, index| {
                                if ((ai_model.len == 0 and index == 0) or std.mem.eql(u8, ai_model, name[0..len])) {
                                    model_selected = index;
                                    break;
                                }
                            }
                        } else {
                            submit_edit_prompt = pointInRect(x, y, layout.submit);
                            edit_model_menu = false;
                        }
                    },
                    else => {},
                }
                if (submit_edit_prompt and edit_model_custom) {
                    const model = std.mem.trim(u8, model_prompt.text(), " ");
                    if (model.len == 0 or model.len > custom_model.len) {
                        status_message = "Enter a model ID of 1–64 bytes";
                    } else {
                        @memcpy(custom_model[0..model.len], model);
                        ai_model = custom_model[0..model.len];
                        edit_model_custom = false;
                        status_message = "";
                    }
                } else if (submit_edit_prompt and (edit_refinement_id != null or (edit_controller.active() and !edit_controller.reviewing()))) {
                    status_message = "Wait for the current edit to finish";
                } else if (submit_edit_prompt and (!edit_controller.active() or std.mem.trim(u8, edit_prompt.text(), " ").len != 0)) {
                    // Copy now: the store may outlive this prompt if the
                    // sidecar handshake is still in flight.
                    edit_instruction_len = edit_prompt.len;
                    @memcpy(edit_instruction[0..edit_instruction_len], edit_prompt.text());
                    edit_prompt_open = false;
                    edit_prompt.close();
                    edit_prompt_layout = null;
                    edit_requested = true;
                    edit_submit_refinement = edit_controller.active();
                    edit_implement_missing = false;
                }
                continue;
            }
            // Ctrl-K/Ctrl-L open a bounded prompt owned by the interaction
            // model. Prompt keystrokes never reach EditorState.
            var context_action: ?tree_context_mod.Action = null;
            if (tree_context.opened) {
                switch (event) {
                    .mouse_motion => |mouse| {
                        const scale = windowScale(&platform);
                        tree_context.select(tree_context.rowAt(platform.pixelSize(), chrome_layout_font_px, mouse.x * scale, mouse.y * scale));
                        continue;
                    },
                    .mouse_button_up => continue,
                    .mouse_button_down => |mouse| {
                        if (mouse.button == platform_mod.c.SDL_BUTTON_LEFT) {
                            const scale = windowScale(&platform);
                            const px = mouse.x * scale;
                            const py = mouse.y * scale;
                            const rect = tree_context.rect(platform.pixelSize(), chrome_layout_font_px);
                            if (pointInRect(px, py, rect)) {
                                if (tree_context.rowAt(platform.pixelSize(), chrome_layout_font_px, px, py)) |row| context_action = tree_context.actions()[row];
                                if (context_action == null) continue;
                            }
                        }
                        tree_context.close();
                    },
                    .cursor_up, .cursor_down => {
                        tree_context.move(event == .cursor_down);
                        continue;
                    },
                    .newline, .completion_accept => {
                        if (tree_context.selected) |row| context_action = tree_context.actions()[row];
                        tree_context.close();
                        if (context_action == null) continue;
                    },
                    .completion_dismiss => {
                        tree_context.close();
                        continue;
                    },
                    else => tree_context.close(),
                }
            }
            if (context_action) |action| {
                switch (action) {
                    .copy_absolute => status_message = if (platform.setClipboardText(tree_context.path())) "Absolute path copied" else "Could not copy path",
                    .copy_relative => {
                        const relative = tree_context_mod.relativePath(allocator, initial_cwd, tree_context.path()) catch {
                            status_message = "Could not copy relative path";
                            continue;
                        };
                        defer allocator.free(relative);
                        status_message = if (platform.setClipboardText(relative)) "Relative path copied" else "Could not copy path";
                    },
                    .file_explorer, .terminal => {
                        status_message = if (desktop_launcher.request(action, tree_context.path())) "Opening folder…" else "Could not queue folder launch";
                    },
                    .delete => {
                        status_message = if (tree_context.deletable and desktop_launcher.request(action, tree_context.path())) "Moving to Trash…" else "Could not queue deletion";
                    },
                }
                continue;
            }
            if (event == .mouse_button_down and event.mouse_button_down.button == platform_mod.c.SDL_BUTTON_RIGHT) {
                tree_context.close();
                if (treeShown(pane_tree, &file_tree) and !picker.open and !close_prompt_open and !language_prompt_open and create_prompt.kind == null and remote_connect_prompt.kind == null and !agent_prompt_open) {
                    const scale = windowScale(&platform);
                    const px = event.mouse_button_down.x * scale;
                    const py = event.mouse_button_down.y * scale;
                    const size = platform.pixelSize();
                    const tree_font = paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px);
                    const row_h = tree_style.rowHeight(tree_font);
                    const list = treeListRect(size, chrome_layout_font_px, metrics_shown, if (terminalShown(pane_tree, &terminal)) terminal_height_px else 0, file_tree_width_px, tree_font);
                    if (pointInRect(px, py, list)) {
                        const row: usize = @intFromFloat(@max(0, @floor((py - list.y + workspace_slots[active_workspace].tree_scroll.spring.value) / row_h)));
                        if (file_tree.visibleChildAt(row)) |id| {
                            if (file_tree.node(id)) |node| {
                                file_tree.selected = id;
                                tree_context.open(node.path, node.kind == .directory, px, py);
                            }
                        } else if (file_tree.rootPath()) |root| tree_context.open(root, true, px, py);
                    } else if (px >= 0 and px < file_tree_width_px and py >= list.y - row_h and py < list.y) {
                        if (file_tree.rootPath()) |root| tree_context.open(root, true, px, py);
                    }
                    if (tree_context.opened) {
                        if (file_tree.rootPath()) |root| tree_context.deletable = !std.mem.eql(u8, root, tree_context.path());
                        mouse_drag_active = false;
                        pane_resize_drag = null;
                        status_select_drag = false;
                        terminal.focused = false;
                        file_tree.focused = true;
                        last_tree_click_len = 0;
                        lsp_completion.clear();
                    }
                }
                continue;
            }
            // The attached terminal tab owns clicks before the divider's
            // buffered drag target. Use the same command as M-m for focus,
            // process startup, and workspace visibility.
            if (event == .mouse_button_down and event.mouse_button_down.button == platform_mod.c.SDL_BUTTON_LEFT and
                !picker.open and !close_prompt_open and !language_prompt_open and create_prompt.kind == null and remote_connect_prompt.kind == null and !agent_prompt_open)
            {
                const mouse = event.mouse_button_down;
                const scale = windowScale(&platform);
                const height = if (terminalShown(pane_tree, &terminal)) terminal_height_px else 0;
                if (terminalToggleShown(pane_tree) and pointInRect(mouse.x * scale, mouse.y * scale, terminalToggleRect(event_size, chrome_layout_font_px, height)))
                    event = .terminal_toggle;
            }
            // Dividers own pointer gestures before terminal/prompt routing.
            // Resizing leaves keyboard focus and the current selection alone.
            if ((event == .mouse_button_down or event == .mouse_motion) and
                !pane_tree.isFullscreen() and !picker.open and !close_prompt_open and !language_prompt_open and create_prompt.kind == null and remote_connect_prompt.kind == null)
            {
                const size = event_size;
                const width: f32 = @floatFromInt(size[0]);
                const bottom = statusBarTopPx(size[1], chrome_layout_font_px);
                const top = documentTopPx(chrome_layout_font_px, metrics_shown, false);
                const terminal_top = bottom - if (terminal.isVisible()) terminal_height_px else @as(f32, 0);
                const tree_width = if (file_tree.isVisible()) file_tree_width_px else 0;
                const chat_visible = workspace_slots[active_workspace].chat_visible;
                if (event == .mouse_button_down and event.mouse_button_down.button == platform_mod.c.SDL_BUTTON_LEFT) {
                    const mouse = event.mouse_button_down;
                    const scale = windowScale(&platform);
                    const px = mouse.x * scale;
                    const py = mouse.y * scale;
                    if (terminal.isVisible() and px >= 0 and px < width and
                        py >= top and py < bottom and py >= terminal_top - divider_content_hit_px and py <= terminal_top + divider_content_hit_px)
                    {
                        pane_resize_drag = .terminal;
                        pane_resize_offset = py - terminal_top;
                    } else if (chat_visible and chat_width_px > 0 and py >= top and py < terminal_top and
                        @abs(px - (width - chat_width_px)) <= divider_content_hit_px)
                    {
                        pane_resize_drag = .chat;
                        pane_resize_offset = px - (width - chat_width_px);
                    } else if (file_tree.isVisible() and py >= sidebarTopPx(chrome_layout_font_px, metrics_shown) and py < terminal_top and
                        px >= tree_width - file_tree_divider_hit_px and px <= tree_width + divider_content_hit_px)
                    {
                        pane_resize_drag = .tree;
                        pane_resize_offset = px - tree_width;
                    }
                    if (pane_resize_drag != null) continue;
                } else if (event == .mouse_motion) {
                    if (pane_resize_drag) |pane| {
                        const scale = windowScale(&platform);
                        const mouse = event.mouse_motion;
                        const slot = &workspace_slots[active_workspace];
                        switch (pane) {
                            .tree => {
                                file_tree_width_px = clampFileTreeWidth(mouse.x * scale - pane_resize_offset);
                                slot.tree_width_px = file_tree_width_px;
                                slot.tree_width_manual = true;
                            },
                            .terminal => slot.terminal_height_px = fitPanelSize(bottom - mouse.y * scale + pane_resize_offset, 96, bottom - top, 96),
                            .chat => slot.chat_width_px = fitPanelSize(width - mouse.x * scale + pane_resize_offset, 160, width - tree_width, 160),
                        }
                        continue;
                    }
                } else if (event != .mouse_wheel) pane_resize_drag = null;
            } else pane_resize_drag = null;
            if (event == .mouse_wheel) {
                const wheel = event.mouse_wheel;
                const scale = windowScale(&platform);
                const px = wheel.mouse_x * scale;
                const py = wheel.mouse_y * scale;
                const size = platform.pixelSize();
                const viewport_w_now: f32 = @floatFromInt(size[0]);
                const bottom = statusBarTopPx(size[1], chrome_layout_font_px);
                const terminal_height: f32 = if (terminalShown(pane_tree, &terminal)) terminal_height_px else 0;
                const top = documentTopPx(chrome_layout_font_px, metrics_shown, picker.open);
                const doc_left = content_left_px + (if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0);
                const chat_visible = chatShown(pane_tree, workspace_slots[active_workspace].chat_visible);
                var viewports = surface_scroll.Viewports{
                    .document = .{ .x = doc_left, .y = top, .w = @max(0, viewport_w_now - doc_left), .h = @max(0, @min(bottom - terminal_height, if (edit_dock) |dock| dock.y else bottom) - top) },
                    .tree = if (treeShown(pane_tree, &file_tree)) .{ .x = 0, .y = sidebarTopPx(chrome_layout_font_px, metrics_shown), .w = file_tree_width_px, .h = @max(0, bottom - terminal_height - sidebarTopPx(chrome_layout_font_px, metrics_shown)) } else null,
                    .terminal = if (terminalShown(pane_tree, &terminal)) .{ .x = 0, .y = bottom - terminal_height, .w = viewport_w_now, .h = terminal_height } else null,
                    .chat = if (chat_visible) .{ .x = viewport_w_now - chat_width_px, .y = top, .w = chat_width_px, .h = @max(0, bottom - terminal_height - top) } else null,
                };
                if (picker.open) {
                    const rect = pickerPanelRect(viewport_w_now, doc_left, chrome_layout_font_px, contentTopPxShown(chrome_layout_font_px, metrics_shown), picker.window().count);
                    viewports.picker = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
                }
                if (language_prompt_open or (close_prompt_open and pointInRect(px, py, closePromptRect(viewport_w_now, @floatFromInt(size[1]), chrome_layout_font_px)))) continue;
                if (!picker.open and documentFocused(.{ .pane_kind = pane_tree.activeKind(), .terminal = terminal.focused, .tree_visible = file_tree.isVisible(), .tree = file_tree.focused, .find = find.isOpen(), .agent_prompt = agent_prompt_open, .edit_prompt = edit_prompt_open, .language_prompt = language_prompt_open }) and lsp_completion.visible()) {
                    const caret = renderedCaretAt(cursor_x_spring.value, cursor_y_spring.value, scroll_spring.value, if (notebook_canvas.enabled) notebook_canvas.textLeft() else doc_left + line_gutter_px - scroll_x_spring.value, if (notebook_canvas.enabled) notebook_canvas.bodyRect().y else top);
                    if (completionPanelLayout(viewport_w_now, doc_left, top, bottom - terminal_height, lineHeight(layout_font_px), caret, lsp_completion.items.len, lsp_completion.selected, lsp_completion.scroll)) |layout| viewports.completion = .{ .x = layout.rect.x, .y = layout.rect.y, .w = layout.rect.w, .h = layout.rect.h };
                }
                if (!notebook_mod.isNotebook(open_path) and !picker.open and !close_prompt_open and !language_prompt_open) if (notebook_result) |*result| {
                    if (result.buffer_id == notebookBufferId(active_tab_slot, open_path) and result.generation == h.editor().history.generation() and
                        (result.notebook or notebook_mod.isNotebook(open_path) or notebook_session.client != null))
                    {
                        const rect = notebookOutputRect(viewport_w_now - if (chat_visible) chat_width_px else 0, doc_left, top, @max(0, bottom - terminal_height - top));
                        if (pointInRect(px, py, rect)) if (result.at(h.editor().cursor)) |index| {
                            surface_scroll.tuneWheelSpring(&notebook_output_spring, wheel.y);
                            surface_scroll.tuneWheelSpring(&notebook_output_x_spring, wheel.x);
                            notebook_output_scroll = std.math.clamp(notebook_output_scroll - wheel.y * lineHeight(layout_font_px) * 3, 0, @max(0, notebookOutputHeight(result.cells[index], rect, lineHeight(layout_font_px)) - rect.h + lineHeight(layout_font_px) + 16));
                            notebook_output_scroll_x = @max(0, notebook_output_scroll_x - wheel.x * lineHeight(layout_font_px) * 3);
                            new_wheel_motion = new_wheel_motion or (notebook_output_spring.atRest() and notebook_output_x_spring.atRest());
                            continue;
                        };
                    }
                };
                switch (viewports.at(px, py)) {
                    .tree => {
                        new_wheel_motion = new_wheel_motion or workspace_slots[active_workspace].tree_scroll.spring.atRest();
                        const row_h = tree_style.rowHeight(paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px));
                        const list = treeListRect(size, chrome_layout_font_px, metrics_shown, terminal_height, file_tree_width_px, paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px));
                        workspace_slots[active_workspace].tree_scroll.wheel(wheel.y, row_h, @as(f32, @floatFromInt(file_tree.visibleChildCount())) * row_h, list.h);
                        file_tree.hovered_row = null;
                    },
                    .terminal => if (terminal.activeTab()) |tab| {
                        new_wheel_motion = new_wheel_motion or tab.scroll.spring.atRest();
                        const row_h = lineHeight(paneLayoutFontPx(&workspace_slots[active_workspace], .terminal, initial_font_px));
                        // This viewport follows the newest output at distance zero.
                        tab.scroll.wheel(-wheel.y, row_h, @as(f32, @floatFromInt(tab.scrollbackLineCount())) * row_h, terminalOutputHeight(terminal_height));
                    },
                    .chat => {
                        new_wheel_motion = new_wheel_motion or workspace_slots[active_workspace].chat_scroll.spring.atRest();
                        const row_h = lineHeight(paneLayoutFontPx(&workspace_slots[active_workspace], .chat, initial_font_px));
                        const columns = chatColumns(paneFontPx(&workspace_slots[active_workspace], .chat, initial_font_px), chat_width_px);
                        workspace_slots[active_workspace].chat_scroll.wheel(wheel.y, row_h, @as(f32, @floatFromInt(chatRowCount(&agent, columns))) * row_h, @max(0, viewports.chat.?.h - if (agent_prompt_open) row_h + 6 else @as(f32, 0)));
                    },
                    .picker => {
                        picker.scroll = surface_scroll.listWheel(picker.scroll, &list_wheel_remainder[0], wheel.y, picker.ranked.items.len, picker_mod.Picker.max_visible);
                        picker.hovered = null;
                    },
                    .completion => {
                        const selected = surface_scroll.listWheel(lsp_completion.selected, &list_wheel_remainder[1], wheel.y, lsp_completion.items.len, 1);
                        lsp_completion.select(selected);
                    },
                    .document => {
                        if (document_mod.kind(open_path) == .pdf or h.editor().markdown_preview) {
                            new_wheel_motion = new_wheel_motion or (document_spring.atRest() and document_x_spring.atRest());
                            surface_scroll.tuneWheelSpring(&document_spring, wheel.y);
                            surface_scroll.tuneWheelSpring(&document_x_spring, wheel.x);
                            h.editor().document_scroll = std.math.clamp(h.editor().document_scroll - wheel.y * lineHeight(layout_font_px) * 3, 0, @max(0, document_height - viewports.document.h));
                            h.editor().document_scroll_x = std.math.clamp(h.editor().document_scroll_x - wheel.x * lineHeight(layout_font_px) * 3, 0, document_max_horizontal);
                        } else {
                            new_wheel_motion = new_wheel_motion or scroll_spring.atRest();
                            surface_scroll.tuneWheelSpring(&scroll_spring, wheel.y);
                            scroll_target_px = if (notebook_canvas.enabled and notebook_canvas.last_buffer == notebookBufferId(active_tab_slot, open_path))
                                std.math.clamp(scroll_target_px - wheel.y * lineHeight(layout_font_px) * 3, 0, @max(0, notebook_canvas.height - notebook_canvas.bodyRect().h))
                            else
                                wheelScrollTarget(scroll_target_px, wheel.y, lineHeight(layout_font_px), viewports.document.h, if (edit_controller.active() and edit_input_preview != null) edit_input_preview.?.rows.rowCount(edit_input_preview.?.document.lines.len) else h.display().lines.len);
                            scroll_top = @intFromFloat(@floor(scroll_target_px / lineHeight(layout_font_px)));
                            follow_cursor = false;
                            if (edit_controller.active()) edit_follow_output = false;
                        }
                    },
                    .none => {},
                }
                continue;
            }
            // A wheel gesture intentionally releases cursor-follow until the
            // next real editor action. Otherwise a cursor parked at line 0
            // would immediately cancel every downward wheel tick.
            switch (event) {
                .mouse_wheel, .mouse_motion, .mouse_button_up => {},
                else => follow_cursor = true,
            }
            // While following a proposal, Escape cancels it. After returning
            // to source input, Escape belongs to the editor or its overlays.
            if (event == .completion_dismiss and edit_here and !picker.open and
                !close_prompt_open and !language_prompt_open and !agent_prompt_open and !find.isOpen() and
                (edit_follow_output or options.edit_demo != null) and
                !terminal.focused and !file_tree.focused and create_prompt.kind == null and remote_connect_prompt.kind == null)
            {
                if (ai_client) |client| client.cancel(edit_controller.request_id);
                if (edit_refinement_id) |id| {
                    if (ai_client) |client| client.cancel(id);
                    edit_refinement_id = null;
                }
                edit_prompt.close();
                edit_controller.cancel();
                agent_workspace.setPhase(.cancelled);
                continue;
            }
            if (edit_here and options.edit_demo == null and
                (!edit_controller.reviewing() or edit_refinement_id != null))
            {
                switch (event) {
                    .mouse_motion, .mouse_button_up => {},
                    else => edit_follow_output = false,
                }
            }
            // A connection tile opens a bounded target prompt below the tiles.
            // It owns text input until submitted or dismissed, so neither the
            // modal engine nor the document can consume target bytes.
            if (remote_connect_prompt.kind) |prompt_kind| {
                var route_outside_click = false;
                switch (event) {
                    .insert_text => |text| remote_connect_prompt.append(text),
                    .backspace => remote_connect_prompt.backspace(),
                    .mouse_button_down => |mouse| {
                        const scale = windowScale(&platform);
                        const tree_font_px = paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px);
                        const row_h = tree_style.rowHeight(tree_font_px);
                        const row = remotePromptRowRect(sidebarTopPx(chrome_layout_font_px, metrics_shown), row_h, file_tree_width_px);
                        route_outside_click = !remotePromptConsumesClick(&remote_connect_prompt, &file_tree.focused, mouse.x * scale, mouse.y * scale, row);
                    },
                    .terminal_control => |control| switch (control) {
                        16 => _ = remote_connect_prompt.previousHistory(&remote_history), // Ctrl-P
                        14 => _ = remote_connect_prompt.nextHistory(&remote_history), // Ctrl-N
                        else => {},
                    },
                    .picker_next => _ = remote_connect_prompt.nextHistory(&remote_history), // Ctrl-N
                    .completion_dismiss => remote_connect_prompt.close(),
                    .newline => {
                        var target = remote_workspace_mod.parseTarget(allocator, remote_connect_prompt.text()) catch {
                            remote_connect_prompt.failed = true;
                            continue;
                        };
                        if (target.kind() != prompt_kind) {
                            target.deinit(allocator);
                            remote_connect_prompt.failed = true;
                            continue;
                        }
                        remote_history.record(prompt_kind, remote_connect_prompt.text()) catch {};
                        if (remote_runtime) |*runtime| runtime.deinit();
                        remote_runtime = null;
                        if (remote_workspace) |*workspace| workspace.deinit();
                        remote_workspace = remote_workspace_mod.Workspace.init(allocator, target);
                        if (remote_workspace) |*workspace| {
                            remote_runtime = remote_runtime_mod.Runtime.init(allocator, workspace, .{
                                .context = @ptrCast(&remote_callback_context),
                                .executeFn = remoteWorkerExecute,
                            });
                            remote_runtime.?.start() catch {
                                remote_runtime.?.deinit();
                                remote_runtime = null;
                                remote_connect_prompt.failed = true;
                                continue;
                            };
                            _ = workspace.connect() catch {
                                remote_connect_prompt.failed = true;
                                continue;
                            };
                        }
                        remote_connect_prompt.close();
                    },
                    else => {},
                }
                if (!route_outside_click) continue;
            }
            if (create_prompt.kind != null) {
                switch (event) {
                    .insert_text => |text| create_prompt.insert(text),
                    .backspace => create_prompt.backspace(),
                    .delete_forward => create_prompt.delete(),
                    .cursor_left => create_prompt.left(),
                    .cursor_right => create_prompt.right(),
                    .cursor_home => create_prompt.home(),
                    .cursor_end => create_prompt.end(),
                    .terminal_control => |control| switch (control) {
                        1 => create_prompt.home(), // Ctrl-A
                        2 => create_prompt.left(), // Ctrl-B
                        4 => create_prompt.delete(), // Ctrl-D
                        5 => create_prompt.end(), // Ctrl-E
                        6 => create_prompt.right(), // Ctrl-F
                        else => {},
                    },
                    .completion_dismiss => create_prompt.close(),
                    .mouse_button_down => |mouse| {
                        if (mouse.button != platform_mod.c.SDL_BUTTON_LEFT) continue;
                        const scale = windowScale(&platform);
                        const px = mouse.x * scale;
                        const py = mouse.y * scale;
                        const size = platform.pixelSize();
                        const rect = closePromptRect(@floatFromInt(size[0]), @floatFromInt(size[1]), chrome_layout_font_px);
                        if (px < rect.x or px > rect.x + rect.w) continue;
                        const line_h = lineHeight(chrome_layout_font_px);
                        const input_y = rect.y + picker_pad_px + line_h;
                        if (py >= input_y and py < input_y + line_h) {
                            font.setPixelHeight(@floatFromInt(chrome_layout_font_px));
                            const cps = try shape.decode(allocator, create_prompt.text()[0..create_prompt.cursor]);
                            defer allocator.free(cps);
                            const before_w = try shape.runWidth(&font, cps, &.{});
                            const scroll = @max(0, before_w - (rect.w - 2 * picker_pad_px) + cursor_width_px);
                            create_prompt.cursor = try byteOffsetAtX(&font, create_prompt.text(), px - rect.x - picker_pad_px + scroll);
                        } else if (py >= input_y + line_h and py < input_y + 2 * line_h) {
                            try events.append(allocator, .newline);
                        } else if (py >= input_y + 2 * line_h and py < input_y + 3 * line_h) create_prompt.close();
                    },
                    .newline => {
                        const kind = create_prompt.kind.?;
                        if (create_prompt.text().len == 0) {
                            create_prompt.failed = true;
                            status_message = "enter a name";
                            continue;
                        }
                        if (kind == .file and (staged_edit != null or (edit_here and options.edit_demo != null))) {
                            status_message = "finish or dismiss the proposed edit before creating a file";
                            continue;
                        }
                        var created_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                        const created_path = createTreeEntryNamed(io, &file_tree, kind == .directory, create_prompt.text(), &created_path_buf) catch |err| {
                            create_prompt.failed = true;
                            status_message = if (err == error.PathAlreadyExists)
                                "name already exists"
                            else if (err == error.InvalidName)
                                "use a single filename"
                            else
                                "could not create tree entry";
                            continue;
                        };
                        create_prompt.close();
                        if (kind == .file) {
                            // Creation expresses editing intent. Use the shared
                            // file-open path, with a pinned tab from the start.
                            tree_preview_open = false;
                            try picker.show(.files, &.{.{ .text = created_path }});
                            try events.insert(allocator, event_index + 1, .newline);
                            file_tree.focused = false;
                            terminal.focused = false;
                        }
                        restartTreeRefresh(
                            &file_tree,
                            tree_scan,
                            &tree_history,
                            &tree_refresh_active,
                        ) catch {
                            status_message = "entry created; tree refresh failed";
                            continue;
                        };
                        status_message = if (kind == .directory) "directory created" else "file created";
                    },
                    else => {},
                }
                continue;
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
                    .terminal_control => |control| switch (control) {
                        16 => picker.move(-1), // Ctrl-P / readline previous
                        14 => picker.move(1), // Ctrl-N / readline next
                        else => {},
                    },
                    .completion_accept => {
                        if (picker.kind == .shell_commands and picker.selectedEntry() != null) try picker.pick();
                    },
                    .completion_dismiss, .palette => picker.hide(),
                    .newline => {
                        var chosen = picker.selectedEntry();
                        const kind = picker.kind;
                        if (kind == .shell_commands) {
                            if (chosen) |entry| {
                                if (!std.mem.eql(u8, picker.query.items, entry.text)) {
                                    // Pick, don't run: load the entry for editing. Enter again
                                    // (the query then equals the entry) submits it.
                                    try picker.pick();
                                    continue;
                                }
                            }
                        }
                        // M-q doubles as a quick-create path: when the user
                        // typed a non-empty filename that has no picker
                        // match, keep that exact query and open it through
                        // the normal file-switch path below.
                        const create_path = if (chosen == null and (kind == .files or kind == .shell_commands) and picker.query.items.len != 0)
                            picker.query.items
                        else
                            null;
                        if (create_path) |path| chosen = .{ .text = path };
                        picker.hide();
                        if (chosen) |entry| {
                            picker_accepts += 1;
                            switch (kind) {
                                .workspaces => {
                                    const target = @as(usize, entry.id);
                                    if (target < workspace_slots.len and target != active_workspace) {
                                        workspace_slots[active_workspace].initialized = true;
                                        workspace_slots[active_workspace].tree_visible = file_tree.isVisible();
                                        workspace_slots[active_workspace].tree_focused = file_tree.focused;
                                        workspace_slots[active_workspace].terminal_tab = terminal.activeTabId();
                                        workspace_slots[active_workspace].terminal_visible = terminal.isVisible();
                                        workspace_slots[active_workspace].terminal_focused = terminal.isFocused();
                                        workspace_slots[active_workspace].tree_width_px = file_tree_width_px;

                                        if (!workspace_slots[target].initialized) {
                                            workspace_slots[target] = workspace_slots[active_workspace];
                                        }
                                        pane_tree = try workspace_layouts.switchTo(target);
                                        active_workspace = target;
                                        chrome_layout_font_px = chromeLayoutFontPx(&workspace_slots[active_workspace], initial_font_px);
                                        const slot = workspace_slots[target];
                                        file_tree.setVisible(slot.tree_visible);
                                        file_tree.focused = slot.tree_focused;
                                        file_tree_width_px = if (slot.tree_width_px > 0) slot.tree_width_px else file_tree_width_px;
                                        if (slot.terminal_tab) |tab| terminal.selectTab(tab) catch {};
                                        terminal.visible = slot.terminal_visible;
                                        terminal.focused = slot.terminal_focused;
                                        status_message = "workspace switched";
                                    }
                                },
                                .files, .buffers => {
                                    // Accepting a file is an editor-focus
                                    // transition, even when the picker was
                                    // opened while the tree owned input. In
                                    // particular, quick-creating a missing
                                    // filename must be immediately writable.
                                    file_tree.focused = false;
                                    const preview_open = kind == .files and tree_preview_open and create_path == null;
                                    tree_preview_open = false;
                                    if (staged_edit != null or (edit_here and options.edit_demo != null)) {
                                        status_message = "finish or dismiss the proposed edit before switching files";
                                        continue;
                                    }
                                    if (kind == .files) {
                                        if (create_path) |path| {
                                            createPickerFile(io, path) catch {
                                                status_message = "could not create that file";
                                                continue;
                                            };
                                        }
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
                                        .lsp_lifecycle = lsp_lifecycle,
                                        .navigation_mode = navigation_mode,
                                        .lsp_language = &lsp_language,
                                        .lsp_phase = &lsp_phase,
                                        .read_only = &read_only,
                                        .source_stamp = &source_stamp,
                                        .open_path = &open_path,
                                        .open_path_owned = &open_path_owned,
                                        .preview = preview_open,
                                        .active_preview = &active_preview,
                                        .active_slot = &active_tab_slot,
                                        .next_slot = &next_tab_slot,
                                        .project_root = project_root,
                                        .python_environment = if (python_environment) |*environment| environment else null,
                                        .go_tools = &go_tooling,
                                        .status_message = &status_message,
                                    });
                                    switch (outcome) {
                                        .opened => {
                                            if (!active_preview) try buffer_history.visit(active_tab_slot);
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
                                        },
                                        .already_open => if (!active_preview) try buffer_history.visit(active_tab_slot),
                                        .failed => status_message = "could not open that file",
                                    }
                                },
                                .shell_commands => {
                                    recordShellCommand(allocator, &shell_history, entry.text) catch {
                                        status_message = "shell command is empty or too long";
                                        continue;
                                    };
                                    startShellCommand(&terminal, entry.text, project_root) catch |err| {
                                        status_message = shellCommandFailureMessage(err);
                                        continue;
                                    };
                                    status_message = "shell command started";
                                },
                                .search => {
                                    // Accepting a search hit opens its file at the matched line; the flow mirrors the files case exactly.
                                    if (entry.id >= search_scan.hits.items.len) continue;
                                    if (staged_edit != null or (edit_here and options.edit_demo != null)) {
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
                                        .path = search_scan.hits.items[entry.id].path,
                                        .buffer_index = null,
                                        .harness = &h,
                                        .highlight = &highlight,
                                        .buffers = &buffers,
                                        .extensions = &extensions,
                                        .journal = &journal,
                                        .unsaved = &unsaved,
                                        .lsp = &lsp_client,
                                        .lsp_lifecycle = lsp_lifecycle,
                                        .navigation_mode = navigation_mode,
                                        .lsp_language = &lsp_language,
                                        .lsp_phase = &lsp_phase,
                                        .read_only = &read_only,
                                        .source_stamp = &source_stamp,
                                        .open_path = &open_path,
                                        .open_path_owned = &open_path_owned,
                                        .active_preview = &active_preview,
                                        .active_slot = &active_tab_slot,
                                        .next_slot = &next_tab_slot,
                                        .project_root = project_root,
                                        .python_environment = if (python_environment) |*environment| environment else null,
                                        .go_tools = &go_tooling,
                                        .status_message = &status_message,
                                    });
                                    switch (outcome) {
                                        .opened => {
                                            try buffer_history.visit(active_tab_slot);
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
                                        },
                                        .already_open => {},
                                        .failed => status_message = "could not open that file",
                                    }
                                    const hit = search_scan.hits.items[entry.id];
                                    const bytes = try h.editor().buffer.bytes(allocator);
                                    defer allocator.free(bytes);
                                    var offset: usize = 0;
                                    var line_seen: usize = 0;
                                    while (line_seen < hit.line - 1 and offset < bytes.len) : (offset += 1) {
                                        if (bytes[offset] == '\n') line_seen += 1;
                                    }
                                    try h.editor().cursorTo(offset);
                                    h.editor().clearSelection();
                                    follow_cursor = true;
                                    jump_requested = true;
                                    try h.refreshDisplay();
                                },
                                .tags => {
                                    const index = if (tag_index) |*loaded| loaded else continue;
                                    if (entry.id >= index.records.len) continue;
                                    if (staged_edit != null or (edit_here and options.edit_demo != null)) {
                                        status_message = "finish or dismiss the proposed edit before switching files";
                                        continue;
                                    }
                                    const tag = index.entry(entry.id);
                                    const tag_path = try index.path(allocator, entry.id);
                                    defer allocator.free(tag_path);
                                    while (try h.step()) {}
                                    unsaved = unsaved or h.editor().history.generation() != journal_noted_gen;
                                    if (ghost.cancel()) |id| if (ai_client) |client| client.cancel(id);
                                    lsp_completion.clear();
                                    lsp_completion_request_id = 0;
                                    const outcome = try openFileInSession(.{
                                        .allocator = allocator,
                                        .io = io,
                                        .path = tag_path,
                                        .harness = &h,
                                        .highlight = &highlight,
                                        .buffers = &buffers,
                                        .extensions = &extensions,
                                        .journal = &journal,
                                        .unsaved = &unsaved,
                                        .lsp = &lsp_client,
                                        .lsp_lifecycle = lsp_lifecycle,
                                        .navigation_mode = navigation_mode,
                                        .lsp_language = &lsp_language,
                                        .lsp_phase = &lsp_phase,
                                        .read_only = &read_only,
                                        .source_stamp = &source_stamp,
                                        .open_path = &open_path,
                                        .open_path_owned = &open_path_owned,
                                        .active_preview = &active_preview,
                                        .active_slot = &active_tab_slot,
                                        .next_slot = &next_tab_slot,
                                        .project_root = project_root,
                                        .python_environment = if (python_environment) |*environment| environment else null,
                                        .go_tools = &go_tooling,
                                        .status_message = &status_message,
                                    });
                                    if (outcome == .failed) {
                                        status_message = "tag target could not be opened";
                                        continue;
                                    }
                                    try buffer_history.visit(active_tab_slot);
                                    if (outcome == .opened) {
                                        files_opened += 1;
                                        lsp_snapshot_version = -1;
                                        try extensions.invoke("file_opened", true, &h, open_path, &events, allocator);
                                        visual_span = null;
                                        _ = modal.escape(.{ .text = "", .cursor = 0 });
                                        scroll_top = 0;
                                        scroll_target_px = 0;
                                        scroll_spring.snap(0);
                                        journal_noted_gen = h.editor().history.generation();
                                        lsp_synced_gen = journal_noted_gen;
                                        lsp_dirty_gen = journal_noted_gen;
                                        diag_gen = 0;
                                    }
                                    const bytes = try h.editor().buffer.bytes(allocator);
                                    defer allocator.free(bytes);
                                    const offset = tags_mod.locate(tag, bytes);
                                    try h.editor().cursorTo(offset);
                                    h.editor().clearSelection();
                                    follow_cursor = true;
                                    jump_requested = true;
                                    try h.refreshDisplay();
                                    status_message = "tag definition opened";
                                },
                                .symbols => {
                                    if (entry.id >= symbol_offsets.items.len) continue;
                                    try h.editor().cursorTo(@min(symbol_offsets.items[entry.id], h.editor().buffer.length()));
                                    h.editor().clearSelection();
                                    if (modal.enabled and modal.mode != .insert) modal.mode = .normal;
                                    follow_cursor = true;
                                    jump_requested = true;
                                    try h.refreshDisplay();
                                },
                                .references => {
                                    if (entry.id >= reference_locations.len) continue;
                                    if (staged_edit != null or (edit_here and options.edit_demo != null)) {
                                        status_message = "finish or dismiss the proposed edit before switching files";
                                        continue;
                                    }
                                    const location = reference_locations[entry.id];
                                    const target_path = filePathFromUri(allocator, location.uri) catch {
                                        status_message = "reference URI is invalid";
                                        continue;
                                    } orelse {
                                        status_message = "reference is not a local file";
                                        continue;
                                    };
                                    defer allocator.free(target_path);
                                    while (try h.step()) {}
                                    unsaved = unsaved or h.editor().history.generation() != journal_noted_gen;
                                    if (ghost.cancel()) |id| {
                                        if (ai_client) |client| client.cancel(id);
                                    }
                                    lsp_completion.clear();
                                    lsp_completion_request_id = 0;
                                    const outcome = try openFileInSession(.{
                                        .allocator = allocator,
                                        .io = io,
                                        .path = target_path,
                                        .buffer_index = null,
                                        .harness = &h,
                                        .highlight = &highlight,
                                        .buffers = &buffers,
                                        .extensions = &extensions,
                                        .journal = &journal,
                                        .unsaved = &unsaved,
                                        .lsp = &lsp_client,
                                        .lsp_lifecycle = lsp_lifecycle,
                                        .navigation_mode = navigation_mode,
                                        .lsp_language = &lsp_language,
                                        .lsp_phase = &lsp_phase,
                                        .read_only = &read_only,
                                        .source_stamp = &source_stamp,
                                        .open_path = &open_path,
                                        .open_path_owned = &open_path_owned,
                                        .active_preview = &active_preview,
                                        .active_slot = &active_tab_slot,
                                        .next_slot = &next_tab_slot,
                                        .project_root = project_root,
                                        .python_environment = if (python_environment) |*environment| environment else null,
                                        .go_tools = &go_tooling,
                                        .status_message = &status_message,
                                    });
                                    switch (outcome) {
                                        .opened, .already_open => {
                                            try buffer_history.visit(active_tab_slot);
                                            if (outcome == .opened) {
                                                files_opened += 1;
                                                lsp_snapshot_version = -1;
                                                try extensions.invoke("file_opened", true, &h, open_path, &events, allocator);
                                                visual_span = null;
                                                _ = modal.escape(.{ .text = "", .cursor = 0 });
                                                close_confirm_gen = null;
                                                scroll_top = 0;
                                                scroll_target_px = 0;
                                                scroll_spring.snap(0);
                                                journal_noted_gen = h.editor().history.generation();
                                                lsp_synced_gen = journal_noted_gen;
                                                lsp_dirty_gen = journal_noted_gen;
                                                diag_gen = 0;
                                            }
                                            const bytes = try h.editor().buffer.bytes(allocator);
                                            defer allocator.free(bytes);
                                            var index = try lsp_mod.position.LineIndex.init(allocator, bytes);
                                            defer index.deinit();
                                            const offset = lsp_mod.position.positionToByte(bytes, &index, location.range.start);
                                            try h.editor().cursorTo(offset);
                                            h.editor().clearSelection();
                                            follow_cursor = true;
                                            jump_requested = true;
                                            try h.refreshDisplay();
                                            status_message = "reference opened";
                                        },
                                        .failed => status_message = "reference file could not be opened",
                                    }
                                },
                                .languages => {
                                    if (entry.id >= extensions.languages.items.len) continue;
                                    const language = extensions.languages.items[entry.id];
                                    if (language_support.install(language.name, true)) {
                                        status_message = std.fmt.bufPrint(&language_status_buf, "installing {s} language support", .{
                                            languageDisplayName(language.name, &language_display_buf),
                                        }) catch "installing language support";
                                    } else {
                                        status_message = "a language support install is already running";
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
                                    const action: palette_mod.Action = @fromBackingInt(@intCast(entry.id));
                                    try events.append(allocator, palette_mod.inputEvent(action));
                                },
                            }
                        }
                    },
                    .mouse_button_up => {},
                    .mouse_button_down => |mouse| {
                        if (mouse.button == platform_mod.c.SDL_BUTTON_LEFT) {
                            const scale = windowScale(&platform);
                            const px = mouse.x * scale;
                            const py = mouse.y * scale;
                            const px_size_now = platform.pixelSize();
                            const doc_left = content_left_px +
                                (if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0);
                            const viewport_w_now: f32 = @floatFromInt(px_size_now[0]);
                            const panel = pickerPanelRect(viewport_w_now, doc_left, chrome_layout_font_px, contentTopPxShown(chrome_layout_font_px, metrics_shown), picker.window().count);
                            if (px >= panel.x and px <= panel.x + panel.w and py >= panel.y and py <= panel.y + panel.h) {
                                if (pickerRowAt(panel, chrome_layout_font_px, py)) |row| {
                                    const view_now = picker.window();
                                    if (row < view_now.count) {
                                        picker.selected = view_now.first + row;
                                        try events.append(allocator, .newline);
                                    }
                                }
                            }
                        }
                    },
                    .mouse_motion => |mouse| {
                        const scale = windowScale(&platform);
                        const px = mouse.x * scale;
                        const py = mouse.y * scale;
                        const px_size_now = platform.pixelSize();
                        const viewport_w_now: f32 = @floatFromInt(px_size_now[0]);
                        const doc_left = content_left_px +
                            (if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0);
                        const panel = pickerPanelRect(viewport_w_now, doc_left, chrome_layout_font_px, contentTopPxShown(chrome_layout_font_px, metrics_shown), picker.window().count);
                        if (px >= panel.x and px <= panel.x + panel.w and py >= panel.y and py <= panel.y + panel.h) {
                            picker.hovered = if (pickerRowAt(panel, chrome_layout_font_px, py)) |row|
                                (if (row < picker.window().count) picker.window().first + row else null)
                            else
                                null;
                        } else picker.hovered = null;
                    },
                    .mouse_wheel => {},
                    else => {},
                }
                if (picker.kind == .search and !std.mem.eql(u8, picker.query.items, search_seen.items)) {
                    search_seen.clearRetainingCapacity();
                    try search_seen.appendSlice(allocator, picker.query.items);
                    search_scan.search(picker.query.items);
                }
                continue;
            }
            if (language_prompt_open) {
                switch (event) {
                    .insert_text => |text| for (text) |ch| switch (ch) {
                        'y', 'Y' => language_prompt_choice = .yes,
                        'n', 'N' => language_prompt_choice = .no,
                        'd', 'D', 'x', 'X' => language_prompt_choice = .never,
                        else => {},
                    },
                    .cursor_left, .cursor_up => language_prompt_choice = switch (language_prompt_choice) {
                        .yes => .never,
                        .no => .yes,
                        .never => .no,
                    },
                    .cursor_right, .cursor_down => language_prompt_choice = switch (language_prompt_choice) {
                        .yes => .no,
                        .no => .never,
                        .never => .yes,
                    },
                    .completion_dismiss => {
                        language_prompt_open = false;
                        language_support.decline(language_prompt_name_buf[0..language_prompt_name_len], false);
                        status_message = "language support skipped";
                    },
                    .newline => {
                        language_prompt_open = false;
                        const name = language_prompt_name_buf[0..language_prompt_name_len];
                        if (language_prompt_choice == .yes) {
                            if (!language_support.install(name, true)) {
                                status_message = "a language support install is already running";
                                continue;
                            }
                            status_message = std.fmt.bufPrint(&language_status_buf, "installing {s} language support", .{
                                languageDisplayName(name, &language_display_buf),
                            }) catch "installing language support";
                        } else {
                            language_support.decline(name, language_prompt_choice == .never);
                            status_message = if (language_prompt_choice == .never)
                                "language support disabled for this language"
                            else
                                "language support skipped";
                        }
                    },
                    .mouse_button_down => |mouse| {
                        if (mouse.button == platform_mod.c.SDL_BUTTON_LEFT) {
                            const scale = windowScale(&platform);
                            const px = mouse.x * scale;
                            const py = mouse.y * scale;
                            const layout = languagePromptLayout(
                                @floatFromInt(platform.pixelSize()[0]),
                                @floatFromInt(platform.pixelSize()[1]),
                                chrome_layout_font_px,
                            );
                            if (languagePromptChoiceAt(layout, px, py)) |choice| {
                                language_prompt_choice = choice;
                                try events.append(allocator, .newline);
                            }
                        }
                    },
                    else => {},
                }
                continue;
            }
            if (close_prompt_open) {
                switch (event) {
                    .insert_text => |text| for (text) |ch| switch (ch) {
                        'y', 'Y', 'h', 'H' => close_prompt_choice = .yes,
                        'n', 'N', 'l', 'L' => close_prompt_choice = .no,
                        else => {},
                    },
                    .cursor_left, .cursor_up => close_prompt_choice = .yes,
                    .cursor_right, .cursor_down => close_prompt_choice = .no,
                    .completion_dismiss => close_prompt_open = false,
                    .newline => {
                        close_prompt_open = false;
                        if (close_prompt_kind == .buffer_close) {
                            try applyBufferCloseChoice(
                                close_prompt_choice,
                                journal,
                                &save_requested,
                                &buffer_close_after_save,
                                &buffer_close_force,
                                &events,
                                allocator,
                                &status_message,
                            );
                        } else if (close_prompt_choice == .yes) {
                            if (journal != null) {
                                save_requested = true;
                                close_save_then_quit = true;
                                quit_command = true;
                            } else {
                                status_message = "this buffer cannot be saved";
                            }
                        } else {
                            close_save_then_quit = false;
                            close_confirm_gen = h.editor().history.generation();
                            quit_command = true;
                        }
                    },
                    .mouse_button_down => |mouse| {
                        if (mouse.button == platform_mod.c.SDL_BUTTON_LEFT) {
                            const scale = windowScale(&platform);
                            const px = mouse.x * scale;
                            const py = mouse.y * scale;
                            const rect = closePromptRect(
                                @floatFromInt(platform.pixelSize()[0]),
                                @floatFromInt(platform.pixelSize()[1]),
                                chrome_layout_font_px,
                            );
                            if (closePromptChoiceAt(rect, chrome_layout_font_px, px, py)) |choice| {
                                close_prompt_choice = choice;
                                close_prompt_open = false;
                                if (close_prompt_kind == .buffer_close) {
                                    try applyBufferCloseChoice(
                                        choice,
                                        journal,
                                        &save_requested,
                                        &buffer_close_after_save,
                                        &buffer_close_force,
                                        &events,
                                        allocator,
                                        &status_message,
                                    );
                                } else if (choice == .yes) {
                                    if (journal != null) {
                                        save_requested = true;
                                        close_save_then_quit = true;
                                        quit_command = true;
                                    } else {
                                        status_message = "this buffer cannot be saved";
                                    }
                                } else {
                                    close_save_then_quit = false;
                                    close_confirm_gen = h.editor().history.generation();
                                    quit_command = true;
                                }
                            }
                        }
                    },
                    else => {},
                }
                continue;
            }
            if (terminal.focused and terminalGlobalEvent(event) and
                !terminalGlobalEventKeepsFocus(event))
            {
                terminal.focused = false;
            }
            if (terminal.focused and terminal.activeTabId() != null) {
                var forwarded = true;
                switch (event) {
                    .clipboard_copy => {},
                    .insert_text => |text| terminal.enqueueInputActive(text) catch {
                        status_message = "terminal input unavailable";
                    },
                    .terminal_control => |control| {
                        const byte = [_]u8{control};
                        terminal.enqueueInputActive(&byte) catch {
                            status_message = "terminal input unavailable";
                        };
                    },
                    .backspace => terminal.enqueueInputActive("\x7f") catch {
                        status_message = "terminal input unavailable";
                    },
                    .delete_forward => terminal.enqueueInputActive("\x1b[3~") catch {
                        status_message = "terminal input unavailable";
                    },
                    .newline, .notebook_run_cell, .notebook_run_advance => terminal.enqueueInputActive("\r") catch {
                        status_message = "terminal input unavailable";
                    },
                    .cursor_left, .cursor_left_select => terminal.enqueueInputActive("\x1b[D") catch {
                        status_message = "terminal input unavailable";
                    },
                    .cursor_right, .cursor_right_select => terminal.enqueueInputActive("\x1b[C") catch {
                        status_message = "terminal input unavailable";
                    },
                    .cursor_up, .cursor_up_select => terminal.enqueueInputActive("\x1b[A") catch {
                        status_message = "terminal input unavailable";
                    },
                    .cursor_down, .cursor_down_select => terminal.enqueueInputActive("\x1b[B") catch {
                        status_message = "terminal input unavailable";
                    },
                    .cursor_home, .cursor_home_select => terminal.enqueueInputActive("\x1b[H") catch {
                        status_message = "terminal input unavailable";
                    },
                    .cursor_end, .cursor_end_select => terminal.enqueueInputActive("\x1b[F") catch {
                        status_message = "terminal input unavailable";
                    },
                    .completion_accept => terminal.enqueueInputActive("\t") catch {
                        status_message = "terminal input unavailable";
                    },
                    .completion_dismiss => terminal.enqueueInputActive("\x1b") catch {
                        status_message = "terminal input unavailable";
                    },
                    .completion_request => terminal.enqueueInputActive("\x00") catch {
                        status_message = "terminal input unavailable";
                    },
                    .undo, .modal_visual_block => terminal.enqueueInputActive("\x1a") catch {
                        status_message = "terminal input unavailable";
                    },
                    .redo => terminal.enqueueInputActive("\x12") catch {
                        status_message = "terminal input unavailable";
                    },
                    .save => terminal.enqueueInputActive("\x13") catch {
                        status_message = "terminal input unavailable";
                    },
                    .edit_request => terminal.enqueueInputActive("\x05") catch {
                        status_message = "terminal input unavailable";
                    },
                    .agent_inline_request => terminal.enqueueInputActive("\x0b") catch {
                        status_message = "terminal input unavailable";
                    },
                    .chat_request => terminal.enqueueInputActive("\x0c") catch {
                        status_message = "terminal input unavailable";
                    },
                    .find_open => terminal.enqueueInputActive("\x06") catch {
                        status_message = "terminal input unavailable";
                    },
                    .picker_next => terminal.enqueueInputActive("\x0e") catch {
                        status_message = "terminal input unavailable";
                    },
                    .palette => terminal.enqueueInputActive("\x18") catch {
                        status_message = "terminal input unavailable";
                    },
                    .picker_files => terminal.enqueueInputActive("\x10") catch {
                        status_message = "terminal input unavailable";
                    },
                    .picker_buffers, .file_tree_toggle => terminal.enqueueInputActive("\x02") catch {
                        status_message = "terminal input unavailable";
                    },
                    // Meta shell editing chords overlap with editor commands;
                    // these are only reached while the terminal is focused.
                    .scheme_eval_buffer => terminal.enqueueInputActive("\x1bb") catch {
                        status_message = "terminal input unavailable";
                    },
                    .scheme_describe => terminal.enqueueInputActive("\x1bd") catch {
                        status_message = "terminal input unavailable";
                    },
                    // Alt+Backspace is hunk rejection in the editor, but a
                    // focused terminal needs backward-word erase. Send the
                    // readline control directly: this is understood by bash,
                    // zsh, fish, and sh-compatible interactive shells, and
                    // avoids shells that treat an ESC-prefixed DEL as a
                    // literal Meta sequence when input arrives from a PTY.
                    .hunk_reject => terminal.enqueueInputActive("\x17") catch {
                        status_message = "terminal input unavailable";
                    },
                    else => forwarded = false,
                }
                if (forwarded) continue;
            }
            // A visible, focused file tree owns navigation and editing keys.
            // The document must not keep receiving text behind the sidebar.
            if (treeShown(pane_tree, &file_tree) and file_tree.focused) {
                switch (event) {
                    .cursor_up => {
                        if (tree_find_len == 0 or !file_tree.selectMatch(tree_find_buf[0..tree_find_len], .backward, true))
                            _ = file_tree.handleKey(.up);
                        revealTreeSelection(&file_tree, &workspace_slots[active_workspace], initial_font_px, treeListRect(platform.pixelSize(), chrome_layout_font_px, metrics_shown, if (terminal.isVisible()) terminal_height_px else 0, file_tree_width_px, paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px)).h);
                        continue;
                    },
                    .cursor_down => {
                        if (tree_find_len == 0 or !file_tree.selectMatch(tree_find_buf[0..tree_find_len], .forward, true))
                            _ = file_tree.handleKey(.down);
                        revealTreeSelection(&file_tree, &workspace_slots[active_workspace], initial_font_px, treeListRect(platform.pixelSize(), chrome_layout_font_px, metrics_shown, if (terminal.isVisible()) terminal_height_px else 0, file_tree_width_px, paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px)).h);
                        continue;
                    },
                    .cursor_left => {
                        _ = file_tree.handleKey(.left);
                        revealTreeSelection(&file_tree, &workspace_slots[active_workspace], initial_font_px, treeListRect(platform.pixelSize(), chrome_layout_font_px, metrics_shown, if (terminal.isVisible()) terminal_height_px else 0, file_tree_width_px, paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px)).h);
                        continue;
                    },
                    .cursor_right => {
                        _ = file_tree.handleKey(.right);
                        revealTreeSelection(&file_tree, &workspace_slots[active_workspace], initial_font_px, treeListRect(platform.pixelSize(), chrome_layout_font_px, metrics_shown, if (terminal.isVisible()) terminal_height_px else 0, file_tree_width_px, paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px)).h);
                        continue;
                    },
                    .cursor_home => {
                        _ = file_tree.handleKey(.home);
                        revealTreeSelection(&file_tree, &workspace_slots[active_workspace], initial_font_px, treeListRect(platform.pixelSize(), chrome_layout_font_px, metrics_shown, if (terminal.isVisible()) terminal_height_px else 0, file_tree_width_px, paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px)).h);
                        continue;
                    },
                    .cursor_end => {
                        _ = file_tree.handleKey(.end);
                        revealTreeSelection(&file_tree, &workspace_slots[active_workspace], initial_font_px, treeListRect(platform.pixelSize(), chrome_layout_font_px, metrics_shown, if (terminal.isVisible()) terminal_height_px else 0, file_tree_width_px, paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px)).h);
                        continue;
                    },
                    // Typing finds: the query selects the next visible row
                    // whose name contains it; arrows step between matches,
                    // Escape restores the selection it started from.
                    .insert_text => |text| {
                        if (text.len == 0 or tree_find_len + text.len > tree_find_buf.len) continue;
                        if (std.mem.indexOfAny(u8, text, "\x00\x01\x02\x03\x04\x05\x06\x07\x08\t\n\x0b\x0c\r\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1a\x1b\x1c\x1d\x1e\x1f\x7f") != null) continue;
                        if (tree_find_len == 0) tree_find_origin = file_tree.selectedId();
                        @memcpy(tree_find_buf[tree_find_len..][0..text.len], text);
                        tree_find_len += text.len;
                        if (file_tree.selectMatch(tree_find_buf[0..tree_find_len], .forward, false))
                            revealTreeSelection(&file_tree, &workspace_slots[active_workspace], initial_font_px, treeListRect(platform.pixelSize(), chrome_layout_font_px, metrics_shown, if (terminal.isVisible()) terminal_height_px else 0, file_tree_width_px, paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px)).h);
                        continue;
                    },
                    .backspace => {
                        if (tree_find_len == 0) continue;
                        tree_find_len -= 1;
                        while (tree_find_len > 0 and tree_find_buf[tree_find_len] & 0xc0 == 0x80) tree_find_len -= 1;
                        // Re-search the shorter query from where finding began.
                        file_tree.selected = tree_find_origin;
                        if (tree_find_len > 0) _ = file_tree.selectMatch(tree_find_buf[0..tree_find_len], .forward, false);
                        revealTreeSelection(&file_tree, &workspace_slots[active_workspace], initial_font_px, treeListRect(platform.pixelSize(), chrome_layout_font_px, metrics_shown, if (terminal.isVisible()) terminal_height_px else 0, file_tree_width_px, paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px)).h);
                        continue;
                    },
                    .completion_dismiss => if (tree_find_len > 0) {
                        tree_find_len = 0;
                        file_tree.selected = tree_find_origin;
                        revealTreeSelection(&file_tree, &workspace_slots[active_workspace], initial_font_px, treeListRect(platform.pixelSize(), chrome_layout_font_px, metrics_shown, if (terminal.isVisible()) terminal_height_px else 0, file_tree_width_px, paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px)).h);
                        continue;
                    },
                    // Enter opens the selected file or toggles a directory,
                    // ending any find.
                    .newline => {
                        tree_find_len = 0;
                        const selected_id = file_tree.selectedId() orelse continue;
                        const selected = file_tree.node(selected_id) orelse continue;
                        if (selected.kind == .directory) {
                            _ = file_tree.toggleExpanded(selected_id);
                        } else {
                            tree_preview_open = false;
                            try picker.show(.files, &[_]picker_mod.Entry{.{ .text = selected.path }});
                            try events.insert(allocator, event_index + 1, .newline);
                        }
                        continue;
                    },
                    .delete_forward, .cursor_left_select, .cursor_right_select, .cursor_up_select, .cursor_down_select, .cursor_home_select, .cursor_end_select, .cursor_add_up, .cursor_add_down, .cursor_remove => continue,
                    .file_tree_toggle => {
                        file_tree.toggleVisibility();
                        status_message = "file tree hidden";
                        continue;
                    },
                    else => {},
                }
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
            if (agent_prompt_open and event != .chat_request and event != .edit_request and event != .agent_inline_request) {
                switch (event) {
                    .insert_text => |text| agent.insertPrompt(text) catch |err| {
                        status_message = if (err == error.PromptTooLarge) "prompt is too large" else "prompt must be valid UTF-8";
                    },
                    .backspace => agent.backspacePrompt(),
                    .cursor_left => agent.movePromptLeft(),
                    .cursor_right => agent.movePromptRight(),
                    .completion_dismiss => {
                        agent_prompt_open = false;
                        agent.clearPrompt();
                        workspace_slots[active_workspace].chat_visible = false;
                    },
                    .newline => {
                        const prompt = agent.prompt();
                        if (prompt.len == 0) {
                            status_message = "enter a prompt first";
                            continue;
                        }
                        const document = try h.editor().buffer.bytes(allocator);
                        defer allocator.free(document);
                        const line_range = currentLineRange(document, h.editor().cursor);
                        const is_inline = agent_prompt_surface == .@"inline";
                        const target = agent_chat_mod.LineTarget.init(
                            h.display().cursor_line,
                            line_range.start,
                            line_range.end,
                            .replace,
                        );
                        if (is_inline) {
                            agent.beginInline(0, h.editor().history.generation(), target, prompt) catch {
                                status_message = "inline prompt rejected";
                                continue;
                            };
                        } else {
                            agent.beginChat(0, h.editor().history.generation(), prompt) catch {
                                status_message = "chat prompt rejected";
                                continue;
                            };
                        }
                        const workspace_target = agent_workspace_mod.TargetSummary{
                            .line = target.line,
                            .start = target.start,
                            .end = target.end,
                        };
                        const workspace_context = agent_workspace_mod.ContextSummary{
                            .root = project_context.generationId(),
                            .cache_files = project_context.cachedFileCount(),
                            .cache_bytes = project_context.cachedByteCount(),
                        };
                        agent_workspace.beginRequest(
                            0,
                            if (is_inline) .@"inline" else .chat,
                            .waiting,
                            h.editor().history.generation(),
                            workspace_context.root,
                            prompt.len,
                            workspace_target,
                            workspace_context,
                        );
                        agent_prompt_open = false;
                        if (ai_client) |client| {
                            if (client.ready and client.server_alive and ai_provider != null) {
                                const id = client.requestCompletion(
                                    ai_provider.?,
                                    ai_model,
                                    options.ai_base_url,
                                    document,
                                    h.editor().cursor,
                                ) catch {
                                    _ = agent.cancel();
                                    agent_workspace.setPhase(.failed);
                                    status_message = "AI request could not be queued";
                                    continue;
                                };
                                agent_request_id = id;
                                agent_document_generation = h.editor().history.generation();
                                _ = agent.cancel();
                                if (is_inline) {
                                    agent.beginInline(id, agent_document_generation, target, prompt) catch {};
                                } else {
                                    agent.beginChat(id, agent_document_generation, prompt) catch {};
                                }
                                agent_workspace.beginRequest(
                                    id,
                                    if (is_inline) .@"inline" else .chat,
                                    .streaming,
                                    agent_document_generation,
                                    workspace_context.root,
                                    prompt.len,
                                    workspace_target,
                                    workspace_context,
                                );
                                status_message = "AI response streaming…";
                            } else {
                                _ = agent.cancel();
                                agent_workspace.setPhase(.failed);
                                status_message = "AI sidecar is not configured";
                            }
                        } else {
                            _ = agent.cancel();
                            agent_workspace.setPhase(.failed);
                            status_message = "AI sidecar is not configured";
                        }
                    },
                    else => {},
                }
                continue;
            }
            if (event == .clipboard_copy) {
                const text = try h.editor().buffer.bytes(allocator);
                defer allocator.free(text);
                if (modal.enabled and modal.selecting()) {
                    const effect = try modal.key(.{
                        .text = text,
                        .cursor = h.editor().cursor,
                        .anchor = h.editor().selection_anchor,
                        .block_anchor = visual_block_anchor,
                    }, 'y');
                    try applyModalEffect(&h, effect, .{
                        .save = &save_requested,
                        .quit = &quit_command,
                        .confirm_discard = &close_confirm_gen,
                        .status_message = &status_message,
                        .clipboard = &platform,
                        .modal = &modal,
                    });
                    visual_span = null;
                    visual_blocks = &.{};
                    visual_block_anchor = null;
                } else {
                    const range = h.editor().selectionRange() orelse continue;
                    if (!platform.setClipboardText(text[range.start..range.end])) status_message = "Could not copy to clipboard";
                }
                continue;
            }
            const accept_inline_edit = event == .completion_accept and edit_here and edit_controller.reviewing() and
                (options.edit_demo != null or edit_follow_output);
            if (accept_inline_edit) {
                if (edit_refinement_id != null) continue;
                event = .hunk_accept;
            }
            const visual_input_kind = document_mod.kind(open_path);
            if (visual_input_kind == .pdf or (visual_input_kind == .markdown and h.editor().markdown_preview)) {
                const preview_max = @max(0.0, document_height - contentHeightAtTopPx(@floatFromInt(platform.pixelSize()[1]), documentTopPx(chrome_layout_font_px, metrics_shown, picker.open), chrome_layout_font_px));
                switch (event) {
                    .insert_text => |text| {
                        if (text.len == 1 and (text[0] == 'j' or text[0] == 'k'))
                            h.editor().document_scroll = std.math.clamp(h.editor().document_scroll + (if (text[0] == 'j') @as(f32, 1) else @as(f32, -1)) * lineHeight(layout_font_px) * 3, 0, preview_max);
                        force_redraw = true;
                        continue;
                    },
                    .cursor_up, .cursor_down => {
                        h.editor().document_scroll = std.math.clamp(h.editor().document_scroll + (if (event == .cursor_down) @as(f32, 1) else @as(f32, -1)) * lineHeight(layout_font_px) * 3, 0, preview_max);
                        force_redraw = true;
                        continue;
                    },
                    .scroll_half_page_down, .scroll_half_page_up => {
                        const half = @as(f32, @floatFromInt(half_page_rows / 2)) * half_page_line_h_px;
                        h.editor().document_scroll = std.math.clamp(h.editor().document_scroll + (if (event == .scroll_half_page_down) half else -half), 0, preview_max);
                        force_redraw = true;
                        continue;
                    },
                    .cursor_left, .cursor_right => {
                        if (visual_input_kind == .pdf) h.editor().document_scroll_x = std.math.clamp(h.editor().document_scroll_x + (if (event == .cursor_right) @as(f32, 1) else @as(f32, -1)) * lineHeight(layout_font_px) * 3, 0, document_max_horizontal);
                        force_redraw = true;
                        continue;
                    },
                    .edit_request, .implement_missing, .agent_inline_request, .scheme_expand_form, .modal_visual_block, .cursor_add_up, .cursor_add_down, .cursor_remove, .extension_command, .backspace, .delete_forward, .newline, .undo, .redo, .completion_accept, .hunk_accept, .hunk_reject => continue,
                    .terminal_control => |control| {
                        if ((control == 4 or control == 21) and modal.enabled and modal.mode != .insert)
                            try events.insert(allocator, event_index + 1, if (control == 4) .scroll_half_page_down else .scroll_half_page_up);
                        continue;
                    },
                    else => {},
                }
            }
            if (notebook_mod.isNotebook(open_path) and notebook_canvas.enabled and notebook_canvas.count == 0) {
                switch (event) {
                    .insert_text => |bytes| {
                        if (!clipboard_paste and modal.enabled and modal.mode != .insert) {
                            if (bytes.len == 1 and std.mem.indexOfScalar(u8, "iIaA", bytes[0]) != null) modal.mode = .insert;
                            continue;
                        }
                        _ = try notebook_session_mod.editCommand(allocator, h.editor(), .notebook_insert_code);
                        try h.refreshDisplay();
                    },
                    .newline, .completion_accept => {
                        _ = try notebook_session_mod.editCommand(allocator, h.editor(), .notebook_insert_code);
                        try h.refreshDisplay();
                        if (modal.enabled) modal.mode = .insert;
                        continue;
                    },
                    .backspace, .delete_forward => continue,
                    else => {},
                }
            }
            if (notebook_mod.isNotebook(open_path) and notebook_canvas.enabled and event == .insert_text and (clipboard_paste or !modal.enabled or modal.mode == .insert)) {
                if (notebook_canvas.cellAtLine(h.display().cursor_line)) |index| {
                    if (notebook_canvas.cells[index].kind == .markdown) h.editor().notebook_markdown_edit = index;
                }
            }
            if (event == .notebook_run_cell or event == .notebook_run_advance or event == .notebook_run_all or event == .notebook_run_through or event == .notebook_pin_baseline or event == .notebook_clear_baseline or event == .notebook_inspect_data or event == .notebook_restore_baseline or
                event == .notebook_interrupt or event == .notebook_restart or event == .notebook_clear_outputs or
                event == .notebook_export_python or event == .notebook_export_ipynb or
                event == .notebook_next_cell or event == .notebook_previous_cell or
                event == .notebook_insert_code or event == .notebook_insert_markdown)
            {
                if (read_only or open_path == null or !isPythonPath(open_path.?)) {
                    status_message = "Notebook commands require an editable Python or ipynb buffer";
                    continue;
                }
                const opt_in = switch (event) {
                    .notebook_export_python, .notebook_export_ipynb, .notebook_insert_code, .notebook_insert_markdown => true,
                    .notebook_run_cell, .notebook_run_advance => true, // gated at keyboard dispatch
                    else => false,
                };
                if (!opt_in and !try notebookMode(allocator, h.editor(), open_path)) {
                    status_message = "Open a notebook or a Python file with cell markers";
                    continue;
                }
                if (notebook_session.switchBuffer(notebookBufferId(active_tab_slot, open_path)) catch {
                    status_message = "Notebook cleanup queue busy; retry command";
                    continue;
                }) status_message = "Notebook kernel stopped on buffer switch";
                switch (event) {
                    .notebook_run_cell, .notebook_run_advance, .notebook_run_all, .notebook_run_through => {
                        notebook_session.run(h.editor(), notebookBufferId(active_tab_slot, open_path), event == .notebook_run_all, event == .notebook_run_advance, event == .notebook_run_through, if (python_environment) |env| env.interpreter else "python3", if (python_environment) |env| env.project_root else initial_cwd, options.child_environ) catch |err| {
                            status_message = if (err == error.KernelBusy) "Notebook kernel is busy — interrupt or wait" else "Could not run notebook cell";
                            continue;
                        };
                        status_message = if (notebook_session.busy()) "Notebook kernel busy" else "Notebook markdown/raw cell advanced without execution";
                    },
                    .notebook_inspect_data => {
                        if (!notebook_mod.isNotebook(open_path)) {
                            status_message = "Open an ipynb buffer to inspect its native data lens";
                            continue;
                        }
                        const source = try h.editor().buffer.bytes(allocator);
                        defer allocator.free(source);
                        const cells = try notebook_mod.parseCells(allocator, source);
                        defer notebook_mod.freeCells(allocator, cells);
                        if (notebook_mod.cellAt(cells, h.editor().cursor)) |i| {
                            h.editor().notebook_lens_cell = if (h.editor().notebook_lens_cell == i) null else i;
                            h.editor().notebook_lens_object = 0;
                            status_message = "Data lens toggled; run the cell to refresh its snapshot";
                        }
                    },
                    .notebook_interrupt => {
                        notebook_session.interrupt() catch {
                            status_message = "No running notebook kernel";
                            continue;
                        };
                        status_message = "Notebook interrupt requested";
                    },
                    .notebook_restart => {
                        notebook_session.restart() catch {
                            status_message = "No running notebook kernel";
                            continue;
                        };
                        status_message = "Notebook kernel restarted; variables cleared";
                    },
                    .notebook_export_python, .notebook_export_ipynb => {
                        if (notebook_worker.busy) {
                            status_message = "Notebook output worker busy — retry export";
                            continue;
                        }
                        const path = open_path.?;
                        const extension = std.fs.path.extension(path);
                        const target = try std.fmt.allocPrint(allocator, "{s}{s}", .{ path[0 .. path.len - extension.len], if (event == .notebook_export_python) ".py" else ".ipynb" });
                        var snapshot = h.editor().buffer.contentSnapshot();
                        if (!notebook_worker.submit(.{ .buffer_id = notebookBufferId(active_tab_slot, open_path), .generation = h.editor().history.generation(), .snapshot = snapshot, .path = target })) {
                            snapshot.deinit();
                            allocator.free(target);
                            status_message = "Notebook export worker unavailable";
                        } else status_message = "Exporting current unsaved notebook source…";
                    },
                    else => {
                        if ((event == .notebook_pin_baseline or event == .notebook_clear_baseline or event == .notebook_restore_baseline) and notebook_session.busy()) {
                            status_message = "Wait for execution to finish before changing a baseline";
                            continue;
                        }
                        _ = notebook_session_mod.editCommand(allocator, h.editor(), event) catch |err| {
                            status_message = if (err == error.NoBaselineOutputs) "Run this cell before pinning a baseline" else if (err == error.NoBaseline) "Pin a result before restoring its source" else "Notebook cell command failed; source preserved";
                            continue;
                        };
                    },
                }
                _ = try refreshDisplayIfStale(&h);
                if (modal.enabled and (event == .notebook_insert_code or event == .notebook_insert_markdown)) modal.mode = .insert;
                notebook_output_scroll = 0;
                notebook_output_scroll_x = 0;
                follow_cursor = true;
                lsp_completion.clear();
                continue;
            }
            // Overlays and terminal routing win; owned menu navigation must
            // not enter a document mutation or modal dispatch path.
            if ((!modal.enabled or modal.mode == .insert) and
                moveCompletionForEvent(&lsp_completion, event, h.editor().history.generation(), h.editor().cursor)) continue;
            if (clipboard_paste and modal.enabled and modal.mode != .insert and modal.mode != .command_line) {
                const text = try h.editor().buffer.bytes(allocator);
                defer allocator.free(text);
                const view: modal_mod.View = .{ .text = text, .cursor = h.editor().cursor, .anchor = h.editor().selection_anchor };
                if (modal.highlightRange(view)) |range| {
                    h.editor().setSelectionAnchor(range.start);
                    try h.editor().cursorTo(range.end);
                }
                _ = modal.escape(view);
                visual_span = null;
                visual_blocks = &.{};
                visual_block_anchor = null;
            }
            if (notebook_mod.isNotebook(open_path) and (event == .cursor_add_up or event == .cursor_add_down)) {
                status_message = "Secondary carets are not supported in notebook cells";
                continue;
            }
            if (notebook_canvas.enabled and notebook_mod.isNotebook(open_path) and notebook_canvas.last_buffer == notebookBufferId(active_tab_slot, open_path) and notebook_canvas.generation == h.editor().history.generation()) {
                const current = h.display();
                if (try notebook_canvas_mod.routeInput(notebook_canvas, h.editor(), event, current.lines, current.line_offsets, current.cursor_line)) {
                    try h.refreshDisplay();
                    continue;
                }
            }
            h.editor().tabs_for_indent = !clipboard_paste;
            if (!clipboard_paste and (!modal.enabled or modal.mode == .insert) and event == .insert_text and
                event.insert_text.len == 1 and std.mem.indexOfScalar(u8, "})]", event.insert_text[0]) != null)
            closer: {
                const path = open_path orelse break :closer;
                const language = extensions.language(path) orelse break :closer;
                const dialect = brace_indent.Dialect.fromLanguage(language.name) orelse break :closer;
                _ = try refreshDisplayIfStale(&h);
                const current = h.display();
                const source_start = if (notebook_mod.isNotebook(path)) start: {
                    if (!notebook_canvas.enabled) break :closer;
                    const index = notebook_canvas.cellAtLine(current.cursor_line) orelse break :closer;
                    if (notebook_canvas.cells[index].kind != .code) break :closer;
                    const bounds = notebook_canvas.editBounds(current.lines, current.line_offsets, current.cursor_line) orelse break :closer;
                    break :start bounds.start;
                } else 0;
                if (try indentTypedCloser(h.editor(), current.text, source_start, dialect, event.insert_text)) {
                    if (ghost.cancel()) |id| if (ai_client) |client| client.cancel(id);
                    try h.refreshDisplay();
                    continue;
                }
            }
            if (open_path != null and isPythonPath(open_path.?)) {
                const edits_indent = switch (event) {
                    .newline, .completion_accept, .backspace, .delete_forward => true,
                    .insert_text => |bytes| !modal.enabled or modal.mode == .insert or
                        (modal.mode == .normal and bytes.len == 1 and std.mem.indexOfScalar(u8, "oO><", bytes[0]) != null),
                    else => false,
                };
                if (edits_indent and !(event == .completion_accept and lsp_completion.validAt(h.editor().history.generation(), h.editor().cursor))) {
                    if (!notebook_mod.isNotebook(open_path)) {
                        try normalizePythonIndentation(h.editor(), 0, h.editor().buffer.length());
                    } else if (notebook_canvas.enabled and notebook_canvas.last_buffer == notebookBufferId(active_tab_slot, open_path)) {
                        const current = h.display();
                        const cell = notebook_canvas.cellAtLine(current.cursor_line);
                        if (cell != null and notebook_canvas.cells[cell.?].kind == .code) {
                            if (notebook_canvas.editBounds(current.lines, current.line_offsets, current.cursor_line)) |bounds| {
                                try normalizePythonIndentation(h.editor(), bounds.start, bounds.end);
                                _ = try refreshDisplayIfStale(&h);
                            }
                        }
                    }
                }
            }
            // Escape and caret navigation dismiss suggestions for this
            // document generation. Escape also reaches Vim's modal exit.
            if (completionDismissesForEvent(event)) {
                lsp_completion.clear();
                lsp_completion_request_id = 0;
                lsp_completion_suppress_generation = h.editor().history.generation();
                lsp_completion_due_generation = std.math.maxInt(u64);
                manual_completion = false;
            }
            // Modal editing owns the keyboard in every mode but insert,
            // where only Escape is special. The picker and the find bar
            // above win over both: an open overlay is the innermost thing
            // focused.
            if (modal.enabled and (!clipboard_paste or modal.mode == .command_line) and (modal.mode != .insert or event == .completion_dismiss)) {
                const requests: ModalRequests = .{
                    .save = &save_requested,
                    .quit = &quit_command,
                    .confirm_discard = &close_confirm_gen,
                    .status_message = &status_message,
                    .clipboard = &platform,
                    .modal = &modal,
                    .edit_bounds = if (notebook_canvas.enabled and notebook_mod.isNotebook(open_path) and notebook_canvas.last_buffer == notebookBufferId(active_tab_slot, open_path)) notebook_canvas.editBounds(h.display().lines, h.display().line_offsets, h.display().cursor_line) else null,
                };
                var consumed = true;
                switch (event) {
                    .modal_visual_block => {
                        const text = try h.editor().buffer.bytes(allocator);
                        defer allocator.free(text);
                        if (modal.mode != .visual_block) {
                            const display_now = h.display();
                            visual_block_anchor = .{
                                .line = display_now.cursor_line,
                                .column = display_now.cursor_col,
                            };
                        }
                        const effect = try modal.key(
                            .{
                                .text = text,
                                .cursor = h.editor().cursor,
                                .anchor = h.editor().selection_anchor,
                                .block_anchor = visual_block_anchor,
                            },
                            0x16,
                        );
                        try applyModalEffect(&h, effect, requests);
                        visual_span = modal.highlightRange(.{
                            .text = text,
                            .cursor = h.editor().cursor,
                            .anchor = h.editor().selection_anchor,
                            .block_anchor = visual_block_anchor,
                        });
                        if (modal.mode == .visual_block) {
                            visual_blocks = modal.blockRanges(.{
                                .text = text,
                                .cursor = h.editor().cursor,
                                .anchor = h.editor().selection_anchor,
                                .block_anchor = visual_block_anchor,
                            });
                        } else {
                            visual_blocks = &.{};
                            visual_block_anchor = null;
                        }
                    },
                    .insert_text => |bytes| {
                        // Re-read the document per key: a motion does not
                        // change it, but an operator does, and the next key
                        // must see the result.
                        for (bytes) |ch| {
                            const text = try h.editor().buffer.bytes(allocator);
                            defer allocator.free(text);
                            const paste = if (modal.readsClipboard(ch)) platform.getClipboardText() catch {
                                status_message = "Could not read clipboard";
                                continue;
                            } else null;
                            defer if (paste) |value| platform_mod.c.SDL_free(value.ptr);
                            var effect = try modal.key(
                                .{
                                    .text = text,
                                    .cursor = h.editor().cursor,
                                    .anchor = h.editor().selection_anchor,
                                    .block_anchor = visual_block_anchor,
                                    .clipboard_text = paste,
                                },
                                ch,
                            );
                            var open_buf: [257]u8 = undefined;
                            if (effect == .open and std.mem.eql(u8, effect.open.text, "\n")) {
                                const language = if (open_path) |path| extensions.language(path) else null;
                                const language_name = if (open_path != null and isPythonPath(open_path.?)) "python" else if (language) |lang| lang.name else null;
                                effect.open.text = modalOpenText(text, h.editor().cursor, ch == 'O', language_name, highlight.syntax(h.editor().history.generation()), &open_buf);
                            }
                            try applyModalEffect(&h, effect, requests);
                            if (modal.searching()) {
                                try followIncrementalSearch(allocator, &h, &modal);
                                follow_cursor = true;
                            }
                            if (effect == .goto_definition) try events.insert(allocator, event_index + 1, .goto_definition);
                            if (effect == .scroll_center) try events.insert(allocator, event_index + 1, .scroll_center);
                            if (effect == .open and ch == 'O') try h.editor().cursorTo(effect.open.at + effect.open.text.len - 1);
                            visual_span = modal.highlightRange(.{
                                .text = text,
                                .cursor = h.editor().cursor,
                                .anchor = h.editor().selection_anchor,
                                .block_anchor = visual_block_anchor,
                            });
                            if (modal.mode == .visual_block) {
                                visual_blocks = modal.blockRanges(.{
                                    .text = text,
                                    .cursor = h.editor().cursor,
                                    .anchor = h.editor().selection_anchor,
                                    .block_anchor = visual_block_anchor,
                                });
                            } else {
                                visual_blocks = &.{};
                                visual_block_anchor = null;
                            }
                        }
                    },
                    .completion_dismiss => {
                        const text = try h.editor().buffer.bytes(allocator);
                        defer allocator.free(text);
                        const effect = modal.escape(.{
                            .text = text,
                            .cursor = h.editor().cursor,
                            .anchor = h.editor().selection_anchor,
                            .block_anchor = visual_block_anchor,
                        });
                        try applyModalEffect(&h, effect, requests);
                        visual_span = null;
                        visual_blocks = &.{};
                        visual_block_anchor = null;
                    },
                    .backspace => {
                        const was_searching = modal.searching();
                        if (!modal.commandBackspace()) {
                            // Normal-mode backspace is `h`, as in vim.
                            try h.push(.cursor_left);
                        } else if (was_searching) {
                            // A shorter pattern re-finds from the origin;
                            // backspacing out of the search line returns there.
                            try followIncrementalSearch(allocator, &h, &modal);
                            follow_cursor = true;
                        }
                    },
                    .newline => {
                        if (modal.mode == .command_line) {
                            const command = std.mem.trim(u8, modal.commandText(), " \t");
                            if (std.mem.eql(u8, command, "bn") or std.mem.eql(u8, command, "bnext") or std.mem.eql(u8, command, "bp") or std.mem.eql(u8, command, "bprevious")) {
                                const previous = command[1] == 'p';
                                _ = modal.commandSubmit();
                                const parked = workspaceBufferCount(&buffers, &workspace_buffers, active_workspace);
                                if (parked > 0) {
                                    try events.append(allocator, .picker_buffers);
                                    if (previous) for (1..parked) |_| {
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
                            try applyModalEffect(&h, try modal.submit(.{
                                .text = text,
                                .cursor = h.editor().cursor,
                                .anchor = h.editor().selection_anchor,
                                .block_anchor = visual_block_anchor,
                            }), requests);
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
                    if (mouse.button != platform_mod.c.SDL_BUTTON_LEFT) continue;
                    const scale = windowScale(&platform);
                    const px = mouse.x * scale;
                    const py = mouse.y * scale;
                    if (!picker.open and !close_prompt_open and !language_prompt_open and py >= statusBarTopPx(platform.pixelSize()[1], chrome_layout_font_px)) {
                        if (workspaceChipAt(px, workspace_chip_step, workspace_slots.len)) |slot|
                            try events.insert(allocator, event_index + 1, .{ .workspace_switch = slot });
                        continue;
                    }
                    if (status_message.len != 0 and !picker.open and !close_prompt_open and !language_prompt_open) {
                        const viewport_w_now: f32 = @floatFromInt(platform.pixelSize()[0]);
                        const estimated_text_width = @as(f32, @floatFromInt(status_message.len)) * @as(f32, @floatFromInt(chrome_layout_font_px)) * 0.62;
                        const top = if (notebook_canvas.enabled and notebook_canvas.count != 0) notebook_canvas.bodyRect().y else contentTopPxShown(chrome_layout_font_px, metrics_shown);
                        const rect = toastRect(viewport_w_now, chrome_layout_font_px, estimated_text_width, top);
                        if (px >= rect.x and px <= rect.x + rect.w and
                            py >= rect.y and py <= rect.y + rect.h)
                        {
                            if (px >= rect.copy_x) {
                                status_copied = platform.setClipboardText(status_message);
                            } else {
                                status_select_drag = true;
                                status_selection_start = statusByteAtX(status_message, px, rect.text_x, rect.text_w);
                                status_selection_end = status_selection_start;
                            }
                            continue;
                        }
                    }
                    if (!terminal.focused and !picker.open and lsp_completion.visible()) {
                        const current_px = platform.pixelSize();
                        const completion_content_left = if (notebook_canvas.enabled) notebook_canvas.textLeft() else content_left_px + line_gutter_px +
                            (if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0);
                        const completion_content_top = if (notebook_canvas.enabled) notebook_canvas.bodyRect().y else documentTopPx(chrome_layout_font_px, metrics_shown, false);
                        const completion_content_bottom = statusBarTopPx(current_px[1], chrome_layout_font_px) -
                            if (terminalShown(pane_tree, &terminal)) terminal_height_px else 0;
                        const completion_font_px = paneLayoutFontPx(
                            &workspace_slots[active_workspace],
                            .editor,
                            initial_font_px,
                        );
                        const completion_caret = renderedCaretAt(
                            cursor_x_spring.value,
                            cursor_y_spring.value,
                            scroll_spring.value,
                            completion_content_left,
                            completion_content_top,
                        );
                        if (completionPanelLayout(
                            @floatFromInt(current_px[0]),
                            completion_content_left,
                            completion_content_top,
                            completion_content_bottom,
                            lineHeight(completion_font_px),
                            completion_caret,
                            lsp_completion.items.len,
                            lsp_completion.selected,
                            lsp_completion.scroll,
                        )) |layout| {
                            if (layout.rowAt(px, py)) |row| {
                                lsp_completion.select(row);
                                try events.insert(allocator, event_index + 1, .completion_accept);
                                continue;
                            }
                            if (layout.contains(px, py)) continue;
                        }
                    }
                    lsp_completion.clear();
                    lsp_completion_request_id = 0;
                    lsp_completion_suppress_generation = h.editor().history.generation();
                    const terminal_top = statusBarTopPx(platform.pixelSize()[1], chrome_layout_font_px) - terminal_height_px;
                    if (terminalShown(pane_tree, &terminal) and py >= terminal_top and
                        py < statusBarTopPx(platform.pixelSize()[1], chrome_layout_font_px))
                    {
                        terminal.focused = true;
                        file_tree.focused = false;
                        continue;
                    }
                    // A click anywhere above the terminal returns keyboard
                    // focus to Nitro. The PTY remains visible, but no longer
                    // captures editor shortcuts or document typing.
                    terminal.focused = false;
                    if (modal.mode == .command_line or
                        ghost.visible() or (!edit_controller.active() and staging.live().len != 0)) continue;
                    const tree_top = sidebarTopPx(chrome_layout_font_px, metrics_shown);
                    const document_top = documentTopPx(chrome_layout_font_px, metrics_shown, picker.open);
                    const tabs_doc_left = content_left_px + (if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0);
                    if (!notebook_mod.isNotebook(open_path)) if (notebook_result) |*result| {
                        if (result.buffer_id == notebookBufferId(active_tab_slot, open_path) and result.generation == h.editor().history.generation() and
                            (result.notebook or notebook_mod.isNotebook(open_path) or notebook_session.client != null))
                        {
                            const size = platform.pixelSize();
                            const chat_shown = chatShown(pane_tree, workspace_slots[active_workspace].chat_visible);
                            const rect = notebookOutputRect(@as(f32, @floatFromInt(size[0])) - if (chat_shown) chat_width_px else 0, tabs_doc_left, document_top, @max(0, statusBarTopPx(size[1], chrome_layout_font_px) - document_top - if (terminalShown(pane_tree, &terminal)) terminal_height_px else 0));
                            if (pointInRect(px, py, rect)) {
                                mouse_drag_active = false;
                                continue;
                            }
                        }
                    };
                    if (notebook_canvas.enabled and notebook_canvas.last_buffer == notebookBufferId(active_tab_slot, open_path) and notebook_mod.isNotebook(open_path)) {
                        const action = notebook_canvas.actionAt(px, py, scroll_spring.value);
                        if (action != .none) {
                            file_tree.focused = false;
                            mouse_drag_active = false;
                            if ((action == .interrupt and !notebook_session.busy()) or
                                (action == .restart and notebook_session.client == null) or
                                (action == .run_all and notebook_session.busy())) continue;
                            if (action == .copy) {
                                const cell = notebook_canvas.cells[action.copy];
                                if (cell.output) |output_index| if (notebook_result) |*result| {
                                    if (result.buffer_id == notebookBufferId(active_tab_slot, open_path) and result.generation == h.editor().history.generation()) {
                                        if (platform.setClipboardText(result.cells[output_index].text)) {
                                            notebook_canvas.copied_output = cell.identity;
                                        } else status_message = "Could not copy notebook output";
                                    }
                                };
                                continue;
                            }
                            const cell_index: ?usize = switch (action) {
                                .run, .edit, .select => |index| index,
                                else => null,
                            };
                            if (cell_index) |index| if (index < notebook_canvas.count) {
                                const cell = notebook_canvas.cells[index];
                                const current = h.display();
                                if (cell.body < current.lines.len) {
                                    const prefix_len = notebook_canvas.prefix(cell.body, current.lines[cell.body]);
                                    try h.editor().cursorTo(current.line_offsets[cell.body] + prefix_len);
                                    h.editor().clearSelection();
                                    if (action == .edit) {
                                        h.editor().notebook_markdown_edit = if (h.editor().notebook_markdown_edit == index) null else index;
                                        if (modal.enabled) modal.mode = if (h.editor().notebook_markdown_edit != null) .insert else .normal;
                                    }
                                    try h.refreshDisplay();
                                }
                            };
                            const command: ?harness_mod.InputEvent = switch (action) {
                                .run => .notebook_run_cell,
                                .run_all => .notebook_run_all,
                                .interrupt => .notebook_interrupt,
                                .restart => .notebook_restart,
                                .insert_code => .notebook_insert_code,
                                .insert_markdown => .notebook_insert_markdown,
                                .clear => .notebook_clear_outputs,
                                else => null,
                            };
                            if (command) |next| try events.insert(allocator, event_index + 1, next);
                            continue;
                        }
                    }
                    const doc_kind = document_mod.kind(open_path);
                    const control = documentControlRect(@floatFromInt(platform.pixelSize()[0]), document_top, chrome_layout_font_px, doc_kind);
                    if (doc_kind != .source and pointInRect(px, py, control)) {
                        file_tree.focused = false;
                        mouse_drag_active = false;
                        if (doc_kind == .markdown) {
                            h.editor().markdown_preview = px >= control.x + control.w * 0.4;
                            lsp_completion.clear();
                            _ = ghost.cancel();
                        } else {
                            const cell = control.w / 5;
                            const action: u32 = @intFromFloat((px - control.x) / cell);
                            switch (action) {
                                0 => {
                                    h.editor().pdf_page -|= 1;
                                    h.editor().pdf_page = @max(1, h.editor().pdf_page);
                                    h.editor().document_scroll = 0;
                                },
                                1 => {
                                    h.editor().pdf_zoom = @max(0.5, h.editor().pdf_zoom / 1.25);
                                },
                                3 => {
                                    h.editor().pdf_zoom = @min(4, h.editor().pdf_zoom * 1.25);
                                },
                                4 => {
                                    h.editor().pdf_page = @min(h.editor().pdf_pages, h.editor().pdf_page + 1);
                                    h.editor().document_scroll = 0;
                                },
                                else => {},
                            }
                        }
                        force_redraw = true;
                        continue;
                    }
                    // Tabs are forgiving targets: the band reaches up through
                    // the top padding and a little into the document, and each
                    // tab owns half of the gap on either side of it.
                    if (py >= tree_top - top_pad_px and py < document_top + top_tab_hit_slop_px and px >= tabs_doc_left) {
                        var tab_x = tabs_doc_left + top_tab_gap_px;
                        const active_name = if (open_path) |path| std.fs.path.basename(path) else "[scratch]";
                        var inactive_index: usize = 0;
                        var drawn_tabs: usize = 0;
                        var active_drawn = false;
                        const total_tabs = buffers.items.items.len + 1;
                        // Position among the workspace's own parked buffers,
                        // which is their order in the buffer picker.
                        var picker_index: usize = 0;
                        var shown_tabs: usize = 0;
                        while (drawn_tabs < total_tabs) : (drawn_tabs += 1) {
                            const draw_active = !active_drawn and
                                (inactive_index >= buffers.items.items.len or
                                    active_tab_slot < buffers.items.items[inactive_index].tab_slot);
                            if (!draw_active and !bufferInWorkspace(&workspace_buffers, buffers.items.items[inactive_index].tab_slot, active_workspace)) {
                                inactive_index += 1;
                                continue;
                            }
                            const name = if (draw_active)
                                active_name
                            else if (buffers.items.items[inactive_index].path) |path|
                                std.fs.path.basename(path)
                            else
                                "[scratch]";
                            const width = topTabWidthPx(name, chrome_layout_font_px);
                            const claim_left = if (shown_tabs == 0) tabs_doc_left else tab_x - top_tab_gap_px / 2;
                            if (px >= claim_left and px < tab_x + width + top_tab_gap_px / 2) {
                                if (!draw_active) {
                                    try events.append(allocator, .picker_buffers);
                                    for (0..picker_index) |_| try events.append(allocator, .cursor_down);
                                    try events.append(allocator, .newline);
                                }
                                break;
                            }
                            tab_x += width + top_tab_gap_px;
                            shown_tabs += 1;
                            if (draw_active) {
                                active_drawn = true;
                            } else {
                                inactive_index += 1;
                                picker_index += 1;
                            }
                        }
                        continue;
                    }
                    if (treeShown(pane_tree, &file_tree) and px < content_left_px + file_tree_width_px and py >= tree_top) {
                        file_tree.focused = true;
                        const tree_top_now = tree_top;
                        const tree_list_bottom = statusBarTopPx(platform.pixelSize()[1], chrome_layout_font_px) -
                            if (terminal.isVisible()) terminal_height_px else 0;
                        if (py >= tree_list_bottom) continue;
                        const tree_layout_font_px = paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px);
                        const tree_line_height = tree_style.rowHeight(tree_layout_font_px);
                        const tile_top = tree_top_now + tree_line_height;
                        if (py >= tile_top and py < tile_top + tree_line_height) {
                            const kind: remote_workspace_mod.Kind = if (px < content_left_px + file_tree_width_px * 0.5) .ssh else .docker;
                            var initial_buf: [remote_workspace_mod.max_request_path]u8 = undefined;
                            const history_initial = remote_history.latest(kind);
                            const initial = if (history_initial) |last|
                                last
                            else if (remote_workspace) |*workspace|
                                if (workspace.target.kind() == kind)
                                    workspace.displayName(&initial_buf) catch if (kind == .ssh) "ssh://" else "docker://"
                                else if (kind == .ssh) "ssh://" else "docker://"
                            else if (kind == .ssh) "ssh://" else "docker://";
                            remote_connect_prompt.open(kind, initial, if (history_initial != null) remote_history.latestIndex(kind) else null);
                            continue;
                        }
                        // One merged actions row: history navigation comes
                        // first, then file and directory creation. Quadrant
                        // hits forgive imprecise clicks; icons are drawn
                        // inside their quadrant.
                        const actions_top = tree_top_now + 2 * tree_line_height;
                        if (py >= actions_top and py < actions_top + tree_line_height) {
                            if (remote_connect_prompt.kind == null) {
                                const quarter_w = file_tree_width_px * 0.25;
                                const rel_x = px - content_left_px;
                                const action: harness_mod.InputEvent = if (rel_x < quarter_w)
                                    .tree_navigate_back
                                else if (rel_x < 2 * quarter_w)
                                    .tree_navigate_forward
                                else if (rel_x < 3 * quarter_w)
                                    .tree_create_file
                                else
                                    .tree_create_directory;
                                try events.append(allocator, action);
                            }
                            continue;
                        }
                        if (py >= tree_list_bottom - tree_line_height) continue;
                        const list_top = tree_top_now + tree_style.header_rows * tree_line_height;
                        if (py < list_top) continue;
                        const row = @as(usize, @intFromFloat(@floor((py - list_top + workspace_slots[active_workspace].tree_scroll.spring.value) / tree_line_height)));
                        if (file_tree.visibleChildAt(row)) |node_id| {
                            if (file_tree.node(node_id)) |node| {
                                file_tree.selected = node_id;
                                if (node.kind == .directory) {
                                    const disclosure_end = tree_style.indent(file_tree.depth(node_id), tree_style.iconScale(@floatFromInt(tree_layout_font_px))) + 14 * tree_style.iconScale(@floatFromInt(tree_layout_font_px));
                                    if (treeDoubleClick(mouse.clicks, frame_start -| last_tree_click_ns) and px > disclosure_end and std.mem.eql(u8, last_tree_click_path[0..last_tree_click_len], node.path)) {
                                        // Handle this before another queued click changes selection.
                                        try events.insert(allocator, event_index + 1, .tree_open_directory);
                                        last_tree_click_len = 0;
                                    } else {
                                        _ = file_tree.toggleExpanded(node_id);
                                        @memcpy(last_tree_click_path[0..node.path.len], node.path);
                                        last_tree_click_len = node.path.len;
                                        last_tree_click_ns = frame_start;
                                    }
                                } else {
                                    tree_preview_open = mouse.clicks < 2;
                                    const entry = picker_mod.Entry{ .text = node.path };
                                    try picker.show(.files, &[_]picker_mod.Entry{entry});
                                    try events.append(allocator, .newline);
                                }
                            }
                        }
                        continue;
                    }
                    file_tree.focused = false;
                    const current_display = h.display();
                    const current_px = platform.pixelSize();
                    const current_top = documentTopPx(chrome_layout_font_px, metrics_shown, picker.open);
                    const doc_left = content_left_px +
                        (if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0);
                    const current_content_h = if (edit_dock) |dock| @max(0, dock.y - current_top) else contentHeightAtTopPx(@floatFromInt(current_px[1]), current_top, chrome_layout_font_px);
                    const native_notebook = notebook_canvas.enabled and notebook_canvas.last_buffer == notebookBufferId(active_tab_slot, open_path) and notebook_mod.isNotebook(open_path);
                    if (edit_here) {
                        edit_follow_output = false;
                        if (edit_input_preview) |preview| if (preview.generation == h.editor().history.generation()) {
                            const row = documentLineAtTop(py, scroll_spring.value, layout_font_px, preview.rows.rowCount(preview.document.lines.len), current_content_h, current_top) orelse continue;
                            const line = preview.rows.lineAtRow(row) orelse continue;
                            const hit = try documentHitAtMouseX(&font, paneFontPx(&workspace_slots[active_workspace], .editor, initial_font_px), preview.document.lines[line], mouse.x, scale, doc_left + line_gutter_px - scroll_x_spring.value);
                            const at = preview.document.starts[line] + hit.caret;
                            const offset = if (at <= preview.range.start) at else if (at >= preview.range.end)
                                preview.original_end + at - preview.range.end
                            else
                                @min(preview.original_end, at);
                            h.editor().clearSelection();
                            try h.editor().cursorTo(offset);
                            try h.refreshDisplay();
                            continue;
                        };
                    }
                    const line = (if (native_notebook) notebook_canvas.lineAt(py, scroll_spring.value) else documentLineAtTop(
                        py,
                        scroll_spring.value,
                        layout_font_px,
                        current_display.lines.len,
                        current_content_h,
                        current_top,
                    )) orelse continue;
                    if (line >= current_display.lines.len) continue;
                    const prefix_len = if (native_notebook) notebook_canvas.prefix(line, current_display.lines[line]) else 0;
                    const hit = try documentHitAtMouseX(&font, paneFontPx(&workspace_slots[active_workspace], .editor, initial_font_px), current_display.lines[line][prefix_len..], mouse.x, scale, if (native_notebook) notebook_canvas.textLeft() else doc_left + line_gutter_px - scroll_x_spring.value);
                    const offset = current_display.line_offsets[line] + prefix_len + hit.caret;
                    try h.editor().cursorTo(offset);
                    h.editor().clearSelection();
                    if (modal.mode == .visual or modal.mode == .visual_line or modal.mode == .visual_block) modal.mode = .normal;
                    visual_blocks = &.{};
                    visual_block_anchor = null;
                    try h.refreshDisplay();
                    mouse_anchor_start = current_display.line_offsets[line] + prefix_len + hit.cell_start;
                    mouse_anchor_end = current_display.line_offsets[line] + prefix_len + hit.cell_end;
                    mouse_press = .{ .x = mouse.x, .y = mouse.y };
                    mouse_press_line = line;
                    mouse_drag_initial_mode = modal.mode;
                    mouse_drag_active = true;
                    mouse_drag_moved = false;
                    visual_span = null;
                    // Double-click selects the word under the pointer, as a
                    // visual selection in modal editing (the caret sits on
                    // its last character, which visual mode includes).
                    const double_click = documentDoubleClick(mouse.clicks, frame_start -| last_doc_press_ns, last_doc_press, .{ .x = mouse.x, .y = mouse.y });
                    last_doc_press = .{ .x = mouse.x, .y = mouse.y };
                    last_doc_press_ns = if (double_click) 0 else frame_start;
                    if (double_click) if (wordContaining(current_display.lines[line], prefix_len + hit.cell_start)) |word| {
                        const word_start = current_display.line_offsets[line] + word.start;
                        const word_end = current_display.line_offsets[line] + word.end;
                        h.editor().setSelectionAnchor(word_start);
                        try h.editor().cursorTo(if (modal.enabled) word_end - 1 else word_end);
                        if (modal.enabled) modal.mode = .visual;
                        try h.refreshDisplay();
                        mouse_drag_active = false;
                    };
                },
                .mouse_motion => |mouse| {
                    if (hover_point == null or hover_point.?.x != mouse.x or hover_point.?.y != mouse.y) {
                        hover_point = .{ .x = mouse.x, .y = mouse.y };
                        hover_since_ns = frame_start;
                        hover_moved = true;
                    }
                    if (status_select_drag) {
                        const scale = windowScale(&platform);
                        const px = mouse.x * scale;
                        const viewport_w_now: f32 = @floatFromInt(platform.pixelSize()[0]);
                        const estimated_text_width = @as(f32, @floatFromInt(status_message.len)) * @as(f32, @floatFromInt(chrome_layout_font_px)) * 0.62;
                        const top = if (notebook_canvas.enabled and notebook_canvas.count != 0) notebook_canvas.bodyRect().y else contentTopPxShown(chrome_layout_font_px, metrics_shown);
                        const rect = toastRect(viewport_w_now, chrome_layout_font_px, estimated_text_width, top);
                        status_selection_end = statusByteAtX(status_message, px, rect.text_x, rect.text_w);
                        continue;
                    }
                    {
                        const scale = windowScale(&platform);
                        const px = mouse.x * scale;
                        const py = mouse.y * scale;
                        const tree_top = sidebarTopPx(chrome_layout_font_px, metrics_shown);
                        const tree_bottom = statusBarTopPx(platform.pixelSize()[1], chrome_layout_font_px) -
                            if (terminal.isVisible()) terminal_height_px else 0;
                        const tree_layout_font_px = paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px);
                        const tree_line_height = tree_style.rowHeight(tree_layout_font_px);
                        const list_top = tree_top + tree_style.header_rows * tree_line_height;
                        const list_bottom = tree_bottom - tree_line_height;
                        tree_control_hovered = 0;
                        if (treeShown(pane_tree, &file_tree) and px >= content_left_px and px < content_left_px + file_tree_width_px) {
                            if (py >= tree_top + tree_line_height and py < tree_top + 2 * tree_line_height) {
                                tree_control_hovered = if (px - content_left_px < file_tree_width_px * 0.5) 1 else 2;
                            } else if (remote_connect_prompt.kind == null and py >= tree_top + 2 * tree_line_height and py < tree_top + 3 * tree_line_height) {
                                tree_control_hovered = 3 + @as(u8, @intFromFloat((px - content_left_px) / (file_tree_width_px * 0.25)));
                            }
                        }
                        if (treeShown(pane_tree, &file_tree) and px < content_left_px + file_tree_width_px and
                            py >= list_top and py < list_bottom)
                        {
                            const row = @as(usize, @intFromFloat(@floor((py - list_top + workspace_slots[active_workspace].tree_scroll.spring.value) / tree_line_height)));
                            file_tree.hovered_row = if (file_tree.visibleChildAt(row)) |_| row else null;
                        } else file_tree.hovered_row = null;
                    }
                    if (!mouse_drag_active) continue;
                    const scale = windowScale(&platform);
                    const py = mouse.y * scale;
                    const current_display = h.display();
                    const current_px = platform.pixelSize();
                    const current_top = documentTopPx(chrome_layout_font_px, metrics_shown, picker.open);
                    const current_content_h = if (edit_dock) |dock| @max(0, dock.y - current_top) else contentHeightAtTopPx(@floatFromInt(current_px[1]), current_top, chrome_layout_font_px);
                    const doc_left = content_left_px +
                        (if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0);
                    const native_notebook = notebook_canvas.enabled and notebook_canvas.last_buffer == notebookBufferId(active_tab_slot, open_path) and notebook_mod.isNotebook(open_path);
                    const line = (if (native_notebook) notebook_canvas.lineAt(py, scroll_spring.value) else documentLineAtTop(
                        py,
                        scroll_spring.value,
                        layout_font_px,
                        current_display.lines.len,
                        current_content_h,
                        current_top,
                    )) orelse continue;
                    if (line >= current_display.lines.len) continue;
                    const prefix_len = if (native_notebook) notebook_canvas.prefix(line, current_display.lines[line]) else 0;
                    const current: harness_mod.MousePoint = .{ .x = mouse.x, .y = mouse.y };
                    if (!mouse_drag_moved and !mouseDragThresholdPassed(mouse_press, current)) continue;
                    const hit = try documentHitAtMouseX(&font, paneFontPx(&workspace_slots[active_workspace], .editor, initial_font_px), current_display.lines[line][prefix_len..], mouse.x, scale, if (native_notebook) notebook_canvas.textLeft() else doc_left + line_gutter_px - scroll_x_spring.value);
                    const offset = current_display.line_offsets[line] + prefix_len + hit.caret;
                    const anchor = mouseDragAnchor(mouse_anchor_start, mouse_anchor_end, mouse_press, mouse_press_line, current, line);
                    if (offset == anchor) {
                        if (mouse_drag_moved and (h.editor().selection_anchor != null or h.editor().cursor != offset)) {
                            h.editor().clearSelection();
                            try h.editor().cursorTo(offset);
                            try h.refreshDisplay();
                            visual_span = null;
                        }
                    } else if (h.editor().selection_anchor != anchor or h.editor().cursor != offset) {
                        h.editor().setSelectionAnchor(anchor);
                        mouse_drag_moved = true;
                        if (modal.enabled) modal.mode = .visual;
                        try h.editor().cursorTo(offset);
                        try h.refreshDisplay();
                        visual_span = null;
                    }
                },
                .mouse_button_up => {},
                .mouse_wheel => unreachable,
                .palette => {
                    // Overlays are exclusive: the palette replaces the bar.
                    find.close();
                    const entries = try allocator.alloc(picker_mod.Entry, palette_mod.commands.len + extensions.names.items.len);
                    defer allocator.free(entries);
                    for (palette_mod.commands, 0..) |command, i| {
                        entries[i] = .{
                            .text = command.name,
                            .detail = command.binding,
                            .id = @backingInt(command.action),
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
                    try showBufferPicker(allocator, &picker, &buffers, &workspace_buffers, active_workspace);
                },
                .buffer_history_previous, .buffer_history_next => {
                    find.close();
                    const is_previous = event == .buffer_history_previous;
                    // History is shared; steps skip other workspaces' buffers.
                    var target_slot: ?usize = null;
                    while (if (is_previous) buffer_history.previous() else buffer_history.next()) |candidate| {
                        if (bufferInWorkspace(&workspace_buffers, candidate, active_workspace)) {
                            target_slot = candidate;
                            break;
                        }
                    }
                    const slot = target_slot orelse {
                        status_message = if (is_previous) "no previous buffer" else "no next buffer";
                        continue;
                    };
                    const target_index = inactiveBufferIndexForSlot(&buffers, slot) orelse {
                        status_message = "buffer history entry is no longer open";
                        continue;
                    };
                    try showBufferPicker(allocator, &picker, &buffers, &workspace_buffers, active_workspace);
                    if (!picker.selectId(@intCast(target_index))) {
                        status_message = "buffer history entry is unavailable";
                        continue;
                    }
                    // Accept on the next pass through the same picker branch;
                    // this keeps M-o/M-i behavior identical to M-w + Enter.
                    try events.append(allocator, .newline);
                },
                .picker_files => {
                    find.close();
                    // A failed scan retries on the next open; a scan in
                    // flight or a completed cache is never restarted — the
                    // old synchronous cache's semantics.
                    scan.retry();
                    // Show every path already delivered, even if the worker
                    // has not reached its final marker yet. Later chunks
                    // append below, so opening mid-scan cannot lose a prefix.
                    const paths = scan.paths();
                    const entries = try allocator.alloc(picker_mod.Entry, paths.len);
                    defer allocator.free(entries);
                    for (paths, 0..) |path, i| entries[i] = .{ .text = path };
                    try picker.show(.files, entries);
                },
                .run_shell_command => {
                    find.close();
                    try showShellCommandPicker(allocator, &picker, &shell_history);
                },
                .run_last_shell_command => {
                    if (shell_history.items.len == 0) {
                        status_message = "no previous shell command";
                        continue;
                    }
                    const command = shell_history.items[shell_history.items.len - 1];
                    startShellCommand(&terminal, command, project_root) catch |err| {
                        status_message = shellCommandFailureMessage(err);
                        continue;
                    };
                    status_message = "last shell command started";
                },
                .search_open => {
                    find.close();
                    try picker.show(.search, &.{});
                    search_seen.clearRetainingCapacity();
                    search_scan.search("");
                },
                .find_open => {
                    // Toggle, like the picker's M-q: open with a fresh
                    // query, or close and keep the current match selected.
                    if (find.isOpen()) {
                        find.close();
                    } else {
                        file_tree.focused = false;
                        find.open();
                    }
                },
                .agent_inline_request => {
                    // The inline request is the same instruction box Ctrl+E
                    // opens in the document: one prompt, one edit pipeline.
                    edit_prompt_requested = true;
                },
                .chat_request => {
                    file_tree.focused = false;
                    const visible = &workspace_slots[active_workspace].chat_visible;
                    visible.* = !visible.*;
                    agent_prompt_surface = .chat;
                    agent_prompt_open = visible.*;
                    agent.clearPrompt();
                    status_message = "";
                },
                .file_tree_toggle => {
                    file_tree.toggleVisibility();
                    status_message = if (file_tree.isVisible()) "file tree shown" else "file tree hidden";
                },
                .tree_navigate_back => {
                    if (!tree_history.back()) continue;
                    restartTreeRefresh(
                        &file_tree,
                        tree_scan,
                        &tree_history,
                        &tree_refresh_active,
                    ) catch {
                        status_message = "could not open parent directory";
                        continue;
                    };
                    status_message = "loading directory…";
                },
                .tree_navigate_forward => {
                    if (!tree_history.forward()) continue;
                    restartTreeRefresh(
                        &file_tree,
                        tree_scan,
                        &tree_history,
                        &tree_refresh_active,
                    ) catch {
                        status_message = "could not reopen directory";
                        continue;
                    };
                    status_message = "loading directory…";
                },
                .tree_open_directory => {
                    const selected_id = file_tree.selectedId() orelse continue;
                    const selected = file_tree.node(selected_id) orelse continue;
                    if (selected.kind != .directory) continue;
                    try tree_history.push(selected.path);
                    restartTreeRefresh(
                        &file_tree,
                        tree_scan,
                        &tree_history,
                        &tree_refresh_active,
                    ) catch {
                        status_message = "could not open directory";
                        continue;
                    };
                    status_message = "loading directory…";
                },
                .tree_create_file, .tree_create_directory => {
                    const directory = event == .tree_create_directory;
                    create_prompt.open(if (directory) .directory else .file);
                },
                .terminal_toggle => {
                    ensureTerminalProcess(&terminal, project_root) catch |err| {
                        status_message = terminalStartFailureMessage(err);
                        continue;
                    };
                    terminal.toggleVisibility();
                },
                .terminal_new_tab => {
                    _ = terminal.openProcessTab(.{ .title = "terminal", .cwd = project_root }) catch terminal.openTab("terminal") catch |err| {
                        status_message = if (err == error.TooManyTabs) "terminal tab limit reached" else "could not open terminal tab";
                    };
                    terminal.visible = true;
                    terminal.focused = true;
                },
                .terminal_select_tab => |ordinal| {
                    terminal.selectTabOrdinal(ordinal) catch {
                        status_message = "terminal tab does not exist";
                    };
                },
                .workspace_switch => |target| {
                    if (target >= workspace_slots.len or target == active_workspace) continue;
                    try noteWorkspaceBuffer(&workspace_buffers, active_tab_slot, active_workspace);
                    workspace_active_slots[active_workspace] = active_tab_slot;
                    workspace_slots[active_workspace].initialized = true;
                    workspace_slots[active_workspace].tree_visible = file_tree.isVisible();
                    workspace_slots[active_workspace].tree_focused = file_tree.focused;
                    workspace_slots[active_workspace].terminal_tab = terminal.activeTabId();
                    workspace_slots[active_workspace].terminal_visible = terminal.isVisible();
                    workspace_slots[active_workspace].terminal_focused = terminal.isFocused();
                    workspace_slots[active_workspace].tree_width_px = file_tree_width_px;

                    if (!workspace_slots[target].initialized) {
                        workspace_slots[target] = workspace_slots[active_workspace];
                    }
                    pane_tree = try workspace_layouts.switchTo(target);
                    active_workspace = target;
                    chrome_layout_font_px = chromeLayoutFontPx(&workspace_slots[active_workspace], initial_font_px);
                    const slot = workspace_slots[target];
                    file_tree.setVisible(slot.tree_visible);
                    file_tree.focused = slot.tree_focused;
                    file_tree_width_px = if (slot.tree_width_px > 0) slot.tree_width_px else file_tree_width_px;
                    if (slot.terminal_tab) |tab| terminal.selectTab(tab) catch {};
                    terminal.visible = slot.terminal_visible;
                    terminal.focused = slot.terminal_focused;
                    status_message = "workspace switched";
                    // Show the target's own buffer: the one it last had
                    // active, else any of its buffers, else (a fresh
                    // workspace) an empty scratch buffer. Activation goes
                    // through the buffer picker exactly like M-w + Enter.
                    if (!bufferInWorkspace(&workspace_buffers, active_tab_slot, target)) {
                        const index = workspaceBufferIndex(&buffers, &workspace_buffers, target, workspace_active_slots[target]) orelse
                            try workspaceFallbackIndex(allocator, io, &extensions, &buffers, &workspace_buffers, &next_tab_slot, target);
                        try showBufferPicker(allocator, &picker, &buffers, &workspace_buffers, target);
                        if (picker.selectId(@intCast(index))) {
                            try events.insert(allocator, event_index + 1, .newline);
                        } else picker.hide();
                    }
                },
                .workspace_picker => {
                    var entries: [9]picker_mod.Entry = undefined;
                    for (&entries, 0..) |*entry, i| {
                        var name: [16]u8 = undefined;
                        const text = std.fmt.bufPrint(&name, "workspace {d}", .{i + 1}) catch "workspace";
                        entry.* = .{ .text = text, .detail = if (i == active_workspace) "current" else "", .id = @intCast(i) };
                    }
                    try picker.show(.workspaces, &entries);
                },
                .buffer_close => {
                    const force = buffer_close_force;
                    buffer_close_force = false;
                    if (terminal.focused or terminalShown(pane_tree, &terminal)) {
                        if (terminal.activeTabId()) |tab| {
                            terminal.closeTab(tab) catch {
                                status_message = "cannot close terminal tab";
                            };
                        }
                    } else if (unsaved and !force) {
                        // Killing a buffer with unsaved work asks first:
                        // Yes saves and closes, No closes discarding.
                        close_prompt_open = true;
                        close_prompt_choice = .yes;
                        close_prompt_kind = .buffer_close;
                    } else {
                        if (edit_here) {
                            if (ai_client) |client| {
                                client.cancel(edit_controller.request_id);
                                if (edit_refinement_id) |id| client.cancel(id);
                            }
                            edit_refinement_id = null;
                            edit_controller.cancel();
                        }
                        // Closing a clean preview intentionally removes it;
                        // make the ordinary close path park-then-destroy it.
                        active_preview = false;
                        try closeActiveBuffer(.{
                            // `path` is overwritten by closeActiveBuffer.
                            .allocator = allocator,
                            .io = io,
                            .path = "",
                            .buffer_index = 0,
                            .harness = &h,
                            .highlight = &highlight,
                            .buffers = &buffers,
                            .extensions = &extensions,
                            .journal = &journal,
                            .unsaved = &unsaved,
                            .lsp = &lsp_client,
                            .lsp_lifecycle = lsp_lifecycle,
                            .navigation_mode = navigation_mode,
                            .lsp_language = &lsp_language,
                            .lsp_phase = &lsp_phase,
                            .read_only = &read_only,
                            .source_stamp = &source_stamp,
                            .open_path = &open_path,
                            .open_path_owned = &open_path_owned,
                            .active_preview = &active_preview,
                            .active_slot = &active_tab_slot,
                            .next_slot = &next_tab_slot,
                            .project_root = project_root,
                            .python_environment = if (python_environment) |*environment| environment else null,
                            .go_tools = &go_tooling,
                            .status_message = &status_message,
                        }, active_tab_slot, try workspaceFallbackIndex(allocator, io, &extensions, &buffers, &workspace_buffers, &next_tab_slot, active_workspace), &buffer_history, &journal_noted_gen, &lsp_snapshot_version);
                    }
                },
                .scheme_eval_form, .scheme_eval_buffer, .scheme_expand_form, .scheme_describe => {
                    const clojure_mode = if (open_path) |path|
                        if (extensions.language(path)) |language|
                            std.mem.eql(u8, language.name, "clojure")
                        else
                            false
                    else
                        false;
                    const document = try h.editor().buffer.bytes(allocator);
                    defer allocator.free(document);
                    if (clojure_mode) {
                        const client = ensureClojureClient(allocator, options.child_environ, &clojure_client, &status_message) orelse continue;
                        switch (event) {
                            .scheme_eval_buffer => {
                                const id = client.eval(document) catch {
                                    status_message = "Clojure request failed";
                                    continue;
                                };
                                clojure_pending = .{
                                    .id = id,
                                    .line = if (document.len == 0) 0 else std.mem.countScalar(u8, document, '\n'),
                                };
                                status_message = "Clojure: evaluating buffer…";
                            },
                            .scheme_describe => {
                                const symbol = sexp_mod.symbolRangeAt(document, h.editor().cursor) orelse {
                                    status_message = "no Clojure symbol at cursor";
                                    continue;
                                };
                                const id = client.describe(document[symbol.start..symbol.end]) catch {
                                    status_message = "Clojure request failed";
                                    continue;
                                };
                                clojure_pending = .{
                                    .id = id,
                                    .line = std.mem.countScalar(u8, document[0..symbol.start], '\n'),
                                };
                                status_message = "Clojure: describing…";
                            },
                            .scheme_eval_form, .scheme_expand_form => {
                                const range = sexp_mod.formRangeAt(document, h.editor().cursor) orelse {
                                    status_message = "no Clojure form at cursor";
                                    continue;
                                };
                                const id = (if (event == .scheme_expand_form)
                                    client.expand(document[range.start..range.end])
                                else
                                    client.eval(document[range.start..range.end])) catch {
                                    status_message = "Clojure request failed";
                                    continue;
                                };
                                clojure_pending = .{
                                    .id = id,
                                    .line = std.mem.countScalar(u8, document[0..range.end], '\n'),
                                };
                                status_message = if (event == .scheme_expand_form)
                                    "Clojure: expanding form…"
                                else
                                    "Clojure: evaluating form…";
                            },
                            else => unreachable,
                        }
                    } else {
                        const client = ensureSchemeClient(allocator, options.child_environ, &scheme_client, &status_message) orelse continue;
                        switch (event) {
                            .scheme_eval_buffer => {
                                const id = client.eval(document) catch {
                                    status_message = "scheme request failed";
                                    continue;
                                };
                                scheme_pending = .{
                                    .id = id,
                                    .line = if (document.len == 0) 0 else std.mem.countScalar(u8, document, '\n'),
                                };
                                status_message = "scheme: evaluating buffer…";
                            },
                            .scheme_describe => {
                                const symbol = sexp_mod.symbolRangeAt(document, h.editor().cursor) orelse {
                                    status_message = "no symbol at cursor";
                                    continue;
                                };
                                const id = client.describe(document[symbol.start..symbol.end]) catch {
                                    status_message = "scheme request failed";
                                    continue;
                                };
                                scheme_pending = .{
                                    .id = id,
                                    .line = std.mem.countScalar(u8, document[0..symbol.start], '\n'),
                                };
                                status_message = "scheme: describing…";
                            },
                            .scheme_eval_form, .scheme_expand_form => {
                                const range = sexp_mod.formRangeAt(document, h.editor().cursor) orelse {
                                    status_message = "no scheme form at cursor";
                                    continue;
                                };
                                const id = (if (event == .scheme_expand_form)
                                    client.expand(document[range.start..range.end])
                                else
                                    client.eval(document[range.start..range.end])) catch {
                                    status_message = "scheme request failed";
                                    continue;
                                };
                                scheme_pending = .{
                                    .id = id,
                                    .line = std.mem.countScalar(u8, document[0..range.end], '\n'),
                                };
                                status_message = if (event == .scheme_expand_form)
                                    "scheme: expanding form…"
                                else
                                    "scheme: evaluating form…";
                            },
                            else => unreachable,
                        }
                    }
                },
                .scheme_repl => {
                    const clojure_mode = if (open_path) |path|
                        if (extensions.language(path)) |language|
                            std.mem.eql(u8, language.name, "clojure")
                        else
                            false
                    else
                        false;
                    const title = if (clojure_mode) "Clojure REPL" else "scheme REPL";
                    const interpreter = (if (clojure_mode)
                        clojure_mod.findInterpreter(allocator)
                    else
                        scheme_mod.findInterpreter(allocator)) catch {
                        status_message = if (clojure_mode) "no Babashka runtime found" else "no Chez Scheme runtime found";
                        continue;
                    };
                    defer allocator.free(interpreter);
                    const command = (if (clojure_mode)
                        std.fmt.allocPrint(allocator, "\"{s}\" repl", .{interpreter})
                    else
                        std.fmt.allocPrint(allocator, "\"{s}\"", .{interpreter})) catch {
                        status_message = "could not open Lisp REPL";
                        continue;
                    };
                    defer allocator.free(command);
                    _ = terminal.openProcessTab(.{ .title = title, .command = command, .cwd = project_root }) catch terminal.openTab(title) catch |err| {
                        status_message = if (err == error.TooManyTabs) "terminal tab limit reached" else "could not open Lisp REPL";
                        continue;
                    };
                    terminal.visible = true;
                    terminal.focused = true;
                },
                .pane_fullscreen => {
                    pane_tree.toggleFullscreen() catch {
                        status_message = "pane layout unavailable";
                    };
                },
                .pane_split_vertical => {
                    pane_tree.split(.vertical, .editor) catch {
                        status_message = "pane limit reached";
                    };
                },
                .pane_split_horizontal => {
                    pane_tree.split(.horizontal, .editor) catch {
                        status_message = "pane limit reached";
                    };
                },
                .pane_close => {
                    pane_tree.close() catch {
                        status_message = "cannot close the last pane";
                    };
                },
                .pane_focus_left => {
                    _ = pane_tree.focusDirection(.left) catch {
                        status_message = "pane focus unavailable";
                    };
                },
                .pane_focus_down => {
                    _ = pane_tree.focusDirection(.down) catch {
                        status_message = "pane focus unavailable";
                    };
                },
                .pane_focus_up => {
                    _ = pane_tree.focusDirection(.up) catch {
                        status_message = "pane focus unavailable";
                    };
                },
                .pane_focus_right => {
                    _ = pane_tree.focusDirection(.right) catch {
                        status_message = "pane focus unavailable";
                    };
                },
                .pane_swap_left => {
                    _ = pane_tree.swapDirection(.left) catch {
                        status_message = "pane swap unavailable";
                    };
                },
                .pane_swap_down => {
                    _ = pane_tree.swapDirection(.down) catch {
                        status_message = "pane swap unavailable";
                    };
                },
                .pane_swap_up => {
                    _ = pane_tree.swapDirection(.up) catch {
                        status_message = "pane swap unavailable";
                    };
                },
                .pane_swap_right => {
                    _ = pane_tree.swapDirection(.right) catch {
                        status_message = "pane swap unavailable";
                    };
                },
                .cursor_up => {
                    if (ghost.cancel()) |id| if (ai_client) |client| client.cancel(id);
                    try h.push(event);
                },
                .cursor_down => {
                    if (ghost.cancel()) |id| if (ai_client) |client| client.cancel(id);
                    try h.push(event);
                },
                .picker_next => {},
                .backspace => {
                    if (open_path) |path| {
                        if (isPythonPath(path) and (!modal.enabled or modal.mode == .insert) and
                            try h.editor().deleteIndentUnit()) continue;
                    }
                    try h.push(.backspace);
                },
                .terminal_control => |control| switch (control) {
                    23 => if (!modal.enabled or modal.mode == .insert) try h.editor().deletePreviousWord(),
                    // Vim Ctrl+D / Ctrl+U outside insert mode.
                    4, 21 => if (modal.enabled and modal.mode != .insert)
                        try events.insert(allocator, event_index + 1, if (control == 4) .scroll_half_page_down else .scroll_half_page_up),
                    else => {},
                },
                .scroll_half_page_down, .scroll_half_page_up => {
                    if (ghost.cancel()) |id| if (ai_client) |client| client.cancel(id);
                    const rows: isize = @intCast(@max(1, half_page_rows / 2));
                    const delta = if (event == .scroll_half_page_down) rows else -rows;
                    const before = h.display().cursor_line;
                    if (!modal.selecting()) h.editor().clearSelection();
                    try h.editor().moveCursorLine(delta);
                    try h.refreshDisplay();
                    // The view moves by the lines the caret actually moved,
                    // so the caret keeps its row unless a document edge stops it.
                    const moved = @as(f32, @floatFromInt(h.display().cursor_line)) - @as(f32, @floatFromInt(before));
                    scroll_target_px = @max(0, scroll_target_px + moved * half_page_line_h_px);
                    // Same rate as the caret, so it keeps its screen row.
                    scroll_spring.angular_frequency = caret_omega;
                    follow_cursor = true;
                },
                .scroll_center => center_cursor_requested = true,
                .completion_request => manual_completion = true,
                .tags_mode => {
                    if (navigation_mode != .tags) {
                        navigation_mode = .tags;
                        lsp_restart_requested = true;
                        lsp_completion.clear();
                        lsp_completion_request_id = 0;
                        diag_gen = 0;
                        lsp_snapshot_version = -1;
                        status_message = "TAGS mode — LSP disabled";
                    }
                    if (tag_index == null and tag_pending == 0 and tags_worker.request(.load)) tag_pending += 1;
                },
                .lsp_mode => {
                    if (navigation_mode != .lsp) {
                        navigation_mode = .lsp;
                        lsp_restart_requested = true;
                        status_message = "LSP mode — tags navigation disabled";
                    }
                },
                .install_language_support => {
                    if (open_path) |path| {
                        const language = extensions.language(path) orelse {
                            status_message = "no language support is configured for this file type";
                            continue;
                        };
                        if (language_support.isReady(language.name)) {
                            status_message = std.fmt.bufPrint(&language_status_buf, "{s} language support is already installed", .{
                                languageDisplayName(language.name, &language_display_buf),
                            }) catch "language support is already installed";
                        } else if (language_support.install(language.name, true)) {
                            status_message = std.fmt.bufPrint(&language_status_buf, "installing {s} language support", .{
                                languageDisplayName(language.name, &language_display_buf),
                            }) catch "installing language support";
                        } else {
                            status_message = "a language support install is already running";
                        }
                        continue;
                    }
                    const entries = try allocator.alloc(picker_mod.Entry, extensions.languages.items.len);
                    defer allocator.free(entries);
                    const labels = try allocator.alloc([64]u8, extensions.languages.items.len);
                    defer allocator.free(labels);
                    for (extensions.languages.items, 0..) |language, i| {
                        entries[i] = .{
                            .text = languageDisplayName(language.name, &labels[i]),
                            .detail = if (language.server.len > 0) language.server[0] else "evaluator",
                            .id = @intCast(i),
                        };
                    }
                    try picker.show(.languages, entries);
                    status_message = "choose a language to install support for";
                },
                .tags_generate, .tags_reload => {
                    const command = std.meta.activeTag(event);
                    const accepted = tags_worker.request(if (command == .tags_generate) .generate else .load);
                    if (accepted) tag_pending += 1;
                    status_message = if (!accepted)
                        "tags worker is busy"
                    else if (command == .tags_generate)
                        "generating tags…"
                    else
                        "loading tags…";
                },
                .tags_status => {
                    status_message = if (tag_pending != 0)
                        "tags index loading…"
                    else if (tag_index) |index|
                        std.fmt.bufPrint(&tag_status_buf, "tags: {d} symbols; {s} mode", .{ index.records.len, @tagName(navigation_mode) }) catch "tags ready"
                    else switch (tag_outcome) {
                        .missing => "no tags file — run “tags generate”",
                        .too_large => "tags file exceeds the 1 GiB limit",
                        else => "tags index unavailable — run “tags generate”",
                    };
                    status_seen = null;
                },
                .tags_find, .goto_definition => {
                    const command = std.meta.activeTag(event);
                    if (command == .tags_find or navigation_mode == .tags) {
                        const index = if (tag_index) |*loaded| loaded else {
                            // A tags file written after startup (or after a failed load) is picked up here.
                            if (tag_pending == 0 and tags_worker.request(.load)) tag_pending += 1;
                            status_message = if (tag_pending != 0) "tags index loading…" else "no tags index — run “tags generate”";
                            continue;
                        };
                        const source = try h.editor().buffer.bytes(allocator);
                        defer allocator.free(source);
                        const range = wordRangeAt(source, h.editor().cursor) orelse {
                            status_message = "no symbol at cursor";
                            continue;
                        };
                        const matches = index.matches(source[range.start..range.end]);
                        if (matches.start == matches.end) {
                            status_message = "symbol not found in tags";
                            continue;
                        }
                        var tag_entries: std.ArrayList(picker_mod.Entry) = .empty;
                        defer tag_entries.deinit(allocator);
                        var label_arena = std.heap.ArenaAllocator.init(allocator);
                        defer label_arena.deinit();
                        for (matches.start..matches.end) |i| {
                            const match = index.entry(i);
                            const label = if (match.line) |line|
                                try std.fmt.allocPrint(label_arena.allocator(), "{s} — {s}:{d}", .{ match.name, match.path, line })
                            else
                                try std.fmt.allocPrint(label_arena.allocator(), "{s} — {s}", .{ match.name, match.path });
                            try tag_entries.append(allocator, .{ .text = label, .detail = match.kind, .id = @intCast(i) });
                        }
                        try picker.show(.tags, tag_entries.items);
                        const single = matches.end - matches.start == 1;
                        if (single and command == .goto_definition)
                            try events.insert(allocator, event_index + 1, .newline);
                        status_message = if (single) "tag found" else "multiple tag definitions — choose one";
                        continue;
                    }
                    if (lsp_client) |client| {
                        if (lsp_phase == .ready and client.server_alive) {
                            const current_gen = h.editor().history.generation();
                            if (current_gen != lsp_synced_gen) {
                                const text = try h.editor().buffer.bytes(allocator);
                                defer allocator.free(text);
                                try client.changeDocument(text);
                                lsp_synced_gen = current_gen;
                            }
                            const position = lsp_mod.position.byteToPosition(
                                client.doc,
                                &client.index,
                                h.editor().cursor,
                            );
                            definition_request_id = client.definition(position) catch {
                                status_message = "definition request unavailable";
                                continue;
                            };
                            definition_request_generation = h.editor().history.generation();
                            status_message = "looking up definition…";
                        } else {
                            status_message = "language server is not ready";
                        }
                    } else {
                        status_message = "no language server for this file";
                    }
                },
                .lsp_symbols => {
                    if (navigation_mode == .tags) {
                        status_message = "symbols come from the language server; switch to LSP mode";
                        continue;
                    }
                    const client = lsp_client orelse {
                        status_message = "no language server for this file";
                        continue;
                    };
                    if (lsp_phase != .ready or !client.server_alive) {
                        status_message = "language server is not ready";
                        continue;
                    }
                    const current_gen = h.editor().history.generation();
                    if (current_gen != lsp_synced_gen) {
                        const text = try h.editor().buffer.bytes(allocator);
                        defer allocator.free(text);
                        try client.changeDocument(text);
                        lsp_synced_gen = current_gen;
                    }
                    symbols_request_id = client.documentSymbols() catch {
                        status_message = "symbols request unavailable";
                        continue;
                    };
                    symbols_request_generation = current_gen;
                    status_message = "listing symbols…";
                },
                .find_references => {
                    if (navigation_mode == .tags) {
                        status_message = "ctags indexes definitions only; switch to LSP mode for references";
                        continue;
                    }
                    if (lsp_client) |client| {
                        if (lsp_phase == .ready and client.server_alive) {
                            const current_gen = h.editor().history.generation();
                            if (current_gen != lsp_synced_gen) {
                                const text = try h.editor().buffer.bytes(allocator);
                                defer allocator.free(text);
                                try client.changeDocument(text);
                                lsp_synced_gen = current_gen;
                            }
                            const position = lsp_mod.position.byteToPosition(
                                client.doc,
                                &client.index,
                                h.editor().cursor,
                            );
                            references_request_id = client.references(position) catch {
                                status_message = "references request unavailable";
                                continue;
                            };
                            references_request_generation = h.editor().history.generation();
                            status_message = "looking up references…";
                        } else {
                            status_message = "language server is not ready";
                        }
                    } else {
                        status_message = "no language server for this file";
                    }
                },
                .lsp_status => {
                    if (navigation_mode == .tags) {
                        status_message = "LSP disabled in tags mode";
                        continue;
                    }
                    if (open_path) |path| if (usesGoTools(&extensions, path)) {
                        if (go_tooling.status() == .installing or go_tooling.status() == .checking) {
                            status_message = if (lsp_phase == .ready) "LSP ready — installing Go tools…" else "Setting up Go tools…";
                            continue;
                        }
                    };
                    status_message = if (lsp_client) |client|
                        if (!client.server_alive)
                            "LSP stopped"
                        else switch (lsp_phase) {
                            .initializing => "LSP starting",
                            .ready => "LSP ready",
                            .failed => "LSP failed",
                        }
                    else if (lsp_language != null)
                        "LSP server unavailable — run “lsp restart” after installing it"
                    else
                        "No LSP configured for this file";
                },
                .lsp_restart => {
                    if (navigation_mode == .tags) {
                        status_message = "switch to LSP mode to restart its server";
                        continue;
                    }
                    lsp_restart_requested = true;
                    status_message = if (lsp_language != null)
                        "LSP restarting"
                    else
                        "No LSP configured for this file";
                },
                .newline => {
                    lsp_completion.clear();
                    lsp_completion_request_id = 0;
                    if (ghost.cancel()) |id| {
                        if (ai_client) |client| client.cancel(id);
                    }
                    const text = try h.editor().buffer.bytes(allocator);
                    defer allocator.free(text);
                    if (open_path) |path| {
                        if (extensions.language(path)) |language| {
                            if (std.mem.eql(u8, language.name, "python")) {
                                const leading = python_indent.prefix(text, h.editor().cursor);
                                if (h.editor().cursor < leading.end) {
                                    // Split before the whole prefix; never strand part of an
                                    // indent on either line when Enter is pressed inside it.
                                    const ops = [_]commands_mod.EditOp{.{ .insert = .{ .at = leading.start, .text = "\n" } }};
                                    try h.editor().applyTransaction(.{ .ops = &ops, .label = "newline" }, .{ .undo_cursor = h.editor().cursor, .redo_cursor = leading.end + 1 });
                                    try h.editor().cursorTo(leading.end + 1);
                                    continue;
                                }
                                var newline_buf: [257]u8 = undefined;
                                try h.editor().insertText(pythonStructuredNewline(
                                    text,
                                    h.editor().cursor,
                                    &newline_buf,
                                    highlight.syntax(h.editor().history.generation()),
                                ));
                                continue;
                            }
                        }
                    }
                    const dialect = if (open_path) |path| if (extensions.language(path)) |language|
                        brace_indent.Dialect.fromLanguage(language.name)
                    else
                        null else null;
                    if (dialect != null and dialect.? != .python and
                        h.editor().cursors.items.len == 1 and h.editor().selectionRange() == null)
                    {
                        const leading = brace_indent.prefix(text, h.editor().cursor);
                        if (h.editor().cursor < leading.end) {
                            const ops = [_]commands_mod.EditOp{.{ .insert = .{ .at = leading.start, .text = "\n" } }};
                            try h.editor().applyTransaction(.{ .ops = &ops, .label = "newline" }, .{ .undo_cursor = h.editor().cursor, .redo_cursor = leading.end + 1 });
                            try h.editor().cursorTo(leading.end + 1);
                        } else {
                            var newline_buf: [257]u8 = undefined;
                            try h.editor().insertText(brace_indent.openText(dialect.?, text, h.editor().cursor, false, &newline_buf));
                        }
                        continue;
                    }
                    try h.editor().newline();
                },
                .completion_accept => {
                    if (agent.hasApply()) {
                        const apply = agent.applyAction().?;
                        if (apply.context.document_generation == h.editor().history.generation()) {
                            const ops = [_]commands_mod.EditOp{
                                .{ .delete = .{ .start = apply.target.start, .end = apply.target.end } },
                                .{ .insert = .{ .at = apply.target.start, .text = apply.text } },
                            };
                            try h.editor().applyTransaction(
                                .{ .ops = &ops, .label = "inline AI edit" },
                                .{ .undo_cursor = h.editor().cursor, .redo_cursor = @intCast(apply.target.start) },
                            );
                            try h.editor().cursorTo(apply.target.start + apply.text.len);
                            agent.acknowledgeApply();
                            try h.refreshDisplay();
                            status_message = "inline AI edit applied";
                        } else {
                            status_message = "inline AI result is stale";
                            agent.acknowledgeApply();
                        }
                        continue;
                    }
                    if (lsp_completion.validAt(h.editor().history.generation(), h.editor().cursor)) {
                        const item = lsp_completion.selectedItem().?;
                        const inserted = lsp_completion_mod.insertionText(item);
                        var server_range: ?lsp_completion_mod.Replacement = null;
                        if (item.text_edit) |edit| if (lsp_client) |client| {
                            server_range = .{
                                .start = lsp_mod.position.positionToByte(client.doc, &client.index, edit.range.start),
                                .end = lsp_mod.position.positionToByte(client.doc, &client.index, edit.range.end),
                                .is_insert_replace = edit.is_insert_replace,
                            };
                        };
                        const current = h.display();
                        const range = lsp_completion_mod.replacement(current.lines[current.cursor_line], current.line_offsets[current.cursor_line], h.editor().cursor, server_range);
                        try applyLspCompletion(h.editor(), range, inserted);
                        lsp_completion_accepted = true;
                        lsp_completion.clear();
                        lsp_completion_request_id = 0;
                        lsp_completion_suppress_generation = h.editor().history.generation();
                        manual_completion = false;
                        try h.refreshDisplay();
                        continue;
                    }
                    const request = ghost.activeRequest();
                    if (try ghost.accept(h.editor())) {
                        ghost_accepted = true;
                        if (request) |id| if (ai_client) |client| client.cancel(id);
                        try h.refreshDisplay();
                    } else if (!modal.enabled or modal.mode == .insert) {
                        try h.push(.{ .insert_text = "\t" });
                    }
                },
                .completion_dismiss => {
                    lsp_completion.clear();
                    lsp_completion_request_id = 0;
                    if (agent_prompt_open) {
                        agent_prompt_open = false;
                        agent.clearPrompt();
                    } else if (agent.activeRequestId() != null) {
                        agent_workspace.setPhase(.cancelled);
                        if (agent.cancel()) |id| if (ai_client) |client| client.cancel(id);
                    }
                    if (ghost.cancel()) |id| {
                        if (ai_client) |client| client.cancel(id);
                    }
                    edit_pending_ready = false;
                    edit_requested = false;
                    edit_instruction_len = 0;
                },
                .word_previous, .word_next => {
                    if (try jumpWordOccurrence(&h, allocator, if (event == .word_previous) -1 else 1)) |message| status_message = message;
                },
                .edit_request => edit_prompt_requested = true,
                .implement_missing => {
                    if (open_path == null or read_only or notebook_mod.isNotebook(open_path) or extensions.language(open_path.?) == null) {
                        status_message = "Open a source file to implement missing code";
                        continue;
                    }
                    if (edit_controller.active() or edit_pending_ready) {
                        status_message = "Finish or dismiss the current edit first";
                        continue;
                    }
                    if (editUnavailable(ai_client, ai_provider, options.stream_demo != null or options.edit_demo != null)) |message| {
                        status_message = message;
                        continue;
                    }
                    workspace_slots[active_workspace].chat_visible = false;
                    agent_prompt_open = false;
                    const instruction = "Implement the missing code required by this statement.";
                    @memcpy(edit_instruction[0..instruction.len], instruction);
                    edit_instruction_len = instruction.len;
                    edit_requested = true;
                    edit_submit_refinement = false;
                    edit_implement_missing = true;
                    edit_syntax_deadline = frame_start + 75 * std.time.ns_per_ms;
                },
                .save => save_requested = true,
                .format_buffer => {
                    if (open_path) |path| {
                        if (read_only) {
                            status_message = "this document is read-only";
                        } else {
                            status_message = switch (formatBeforeSave(allocator, io, &h, path, options.child_environ, &extensions)) {
                                .formatted => "buffer formatted — Ctrl+S saves",
                                .unchanged => "buffer already formatted",
                                .unsupported => "no formatter configured for this file type",
                                .unavailable => "formatter unavailable — install clang-format, ruff/black, or rustfmt",
                                .failed => "formatter failed — buffer retained",
                            };
                        }
                    } else status_message = "open a file to select its formatter";
                },
                .quit => quit_command = true,
                .toggle_modal => {
                    modal.enabled = !modal.enabled;
                    modal.mode = .normal;
                    status_message = if (modal.enabled)
                        "modal editing on — Escape for normal mode"
                    else
                        "modal editing off";
                },
                .toggle_line_numbers => {
                    line_numbers = !line_numbers;
                    line_numbers_pref = line_numbers;
                    status_message = if (line_numbers) "line numbers on" else "line numbers off";
                },
                // Pane-local zoom. The analytic path scales exact outlines on
                // the GPU, so this is a scale change and nothing else: no
                // atlas rebake, no re-upload, no glyph cache to invalidate.
                .font_increase, .font_decrease, .font_reset, .font_increase_all, .font_decrease_all, .font_reset_all => {
                    const all = switch (event) {
                        .font_increase_all, .font_decrease_all, .font_reset_all => true,
                        else => false,
                    };
                    const direction: i32 = switch (event) {
                        .font_increase, .font_increase_all => 1,
                        .font_decrease, .font_decrease_all => -1,
                        else => 0,
                    };
                    if (all) {
                        for (&workspace_slots[active_workspace].pane_font_px) |*value| {
                            const current = if (value.* > 0 and std.math.isFinite(value.*)) value.* else initial_font_px;
                            value.* = if (direction == 0) initial_font_px else steppedFontPx(current, direction);
                        }
                        const current_chrome = chromeFontPx(&workspace_slots[active_workspace], initial_font_px);
                        workspace_slots[active_workspace].chrome_font_px = if (direction == 0)
                            initial_font_px
                        else
                            steppedFontPx(current_chrome, direction);
                        chrome_layout_font_px = chromeLayoutFontPx(&workspace_slots[active_workspace], initial_font_px);
                    } else {
                        const kind = currentPaneKind(&terminal, &file_tree, pane_tree);
                        const index = paneKindIndex(kind);
                        const current = paneFontPx(&workspace_slots[active_workspace], kind, initial_font_px);
                        workspace_slots[active_workspace].pane_font_px[index] = if (direction == 0)
                            initial_font_px
                        else
                            steppedFontPx(current, direction);
                    }
                    if (!workspace_slots[active_workspace].tree_width_manual) {
                        file_tree_width_px = autoFileTreeWidth(&file_tree, paneFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px));
                        workspace_slots[active_workspace].tree_width_px = file_tree_width_px;
                    }
                },
                .hunk_previous => if (edit_here) edit_controller.navigate(-1),
                .hunk_next => if (edit_here) edit_controller.navigate(1),
                .hunk_accept, .hunk_reject => {
                    if (edit_here and edit_controller.reviewing()) {
                        if (edit_refinement_id != null) continue;
                        const decision: streaming_mod.Decision =
                            if (event == .hunk_accept) .accepted else .rejected;
                        const resolution = if (accept_inline_edit)
                            try edit_controller.acceptRemaining()
                        else
                            try edit_controller.decideSelected(decision);
                        switch (resolution) {
                            .committed => {
                                edit_committed = true;
                                try h.refreshDisplay();
                            },
                            .unchanged => try h.refreshDisplay(),
                            .discarded => if (edit_controller.local_prefix_len != null) {
                                status_message = "Edit could not be applied inside the current block";
                            },
                            .pending => {},
                        }
                        agent_workspace.recordReview(
                            edit_controller.hunkCount(),
                            edit_controller.acceptedCount(),
                            edit_controller.rejectedCount(),
                        );
                        agent_workspace.setPhase(if (edit_controller.active()) .review else .complete);
                    } else if (event == .hunk_reject and (!modal.enabled or modal.mode == .insert)) {
                        try h.editor().deletePreviousWord();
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
                    if (clipboard_paste) _ = try h.run();
                },
            }
        }
        _ = try h.run();
        _ = try refreshDisplayIfStale(&h);
        const source_lines_now = notebookVisibleLines(h.display().lines, open_path, if (notebook_result) |result| result.notebook and result.buffer_id == notebookBufferId(active_tab_slot, open_path) else false);
        if (source_lines_now < h.display().lines.len and h.display().cursor_line >= source_lines_now) {
            var source_end: usize = 0;
            for (h.display().lines[0..source_lines_now]) |line| source_end += line.len + 1;
            try h.editor().cursorTo(source_end -| 1);
            try h.refreshDisplay();
        }
        if (notebook_session.poll(h.editor(), notebookBufferId(active_tab_slot, open_path), if (python_environment) |env| env.interpreter else "python3", if (python_environment) |env| env.project_root else initial_cwd, options.child_environ) catch "Notebook cleanup/output processing unavailable; source preserved") |message| status_message = message;
        _ = try refreshDisplayIfStale(&h);
        if (notebook_worker.poll()) |out| {
            var result = out;
            if (result.export_done) {
                status_message = std.fmt.bufPrint(&notebook_notice, "{s}: {s}", .{ result.message, result.path }) catch result.message;
                result.deinit(allocator);
            } else if (result.buffer_id == notebookBufferId(active_tab_slot, open_path) and result.generation == h.editor().history.generation()) {
                if (notebook_result) |*old| old.deinit(allocator);
                notebook_result = result;
                notebook_session.revision +%= 1;
            } else result.deinit(allocator);
        }
        // Publish the tree and its automatic width before deriving any document
        // geometry or idle fingerprint, so both sides resize in the same frame.
        // This worker follows the tree root, independently of the picker scan.
        if (file_tree.revision != tree_scan.requested_revision) {
            try restartTreeRefresh(&file_tree, tree_scan, &tree_history, &tree_refresh_active);
        }
        const tree_root_changed = if (file_tree.rootPath()) |root| !std.mem.eql(u8, root, tree_history.current()) else false;
        if (tree_scan.poll(&file_tree)) |success| {
            tree_refresh_active = false;
            if (success) {
                if (tree_root_changed) {
                    for (&workspace_slots) |*slot| slot.tree_scroll.spring.snap(0);
                    file_tree.hovered_row = null;
                }
                if (std.mem.eql(u8, status_message, "loading directory…")) status_message = "";
                if (!workspace_slots[active_workspace].tree_width_manual) {
                    file_tree_width_px = autoFileTreeWidth(&file_tree, paneFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px));
                    workspace_slots[active_workspace].tree_width_px = file_tree_width_px;
                }
            } else {
                status_message = "could not read directory; previous tree retained";
                if (file_tree.rootPath()) |root| {
                    for (tree_history.paths.items, 0..) |path, i| {
                        if (std.mem.eql(u8, root, path)) {
                            tree_history.index = i;
                            break;
                        }
                    }
                }
            }
        }
        const notebook_size = platform.pixelSize();
        terminal_height_px = terminalHeight(&workspace_slots[active_workspace], pane_tree, &terminal, notebook_size, chrome_layout_font_px, metrics_shown);
        chat_width_px = chatWidth(&workspace_slots[active_workspace], notebook_size[0], if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0);
        const notebook_chat_visible = chatShown(pane_tree, workspace_slots[active_workspace].chat_visible);
        const notebook_available: f32 = @as(f32, @floatFromInt(notebook_size[0])) - content_left_px - (if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0) - (if (notebook_chat_visible) chat_width_px else 0);
        const notebook_row = lineHeight(layout_font_px);
        const notebook_card_width = @max(1, @min(notebook_available - 2 * @min(notebook_row * 0.8, notebook_available * 0.04), notebook_row * 48));
        const notebook_markdown_width = @max(1, notebook_card_width - notebook_row * 2.5) + 24;
        if (preferences) |store| {
            var current_preferences = currentUIPreferences(&workspace_slots, active_workspace, &file_tree, file_tree_width_px, initial_font_px, modal.enabled, modal_default);
            current_preferences.line_numbers = line_numbers_pref;
            store.submit(current_preferences);
            if (store.failed.swap(false, .acq_rel)) status_message = "UI preferences could not be saved";
        }
        const notebook_font = paneFontPx(&workspace_slots[active_workspace], .editor, initial_font_px);
        const notebook_key = [5]u64{ notebookBufferId(active_tab_slot, open_path), h.editor().history.generation(), notebook_session.live_revision, @as(u32, @bitCast(notebook_markdown_width)), @as(u32, @bitCast(notebook_font)) };
        if (notebook_result) |*result| if (result.buffer_id != notebook_key[0]) {
            result.deinit(allocator);
            notebook_result = null;
            notebook_output_scroll = 0;
            notebook_output_scroll_x = 0;
            notebook_output_spring.snap(0);
            notebook_output_x_spring.snap(0);
        };
        if (open_path != null and isPythonPath(open_path.?) and !notebook_worker.busy and
            (notebook_requested == null or !std.mem.eql(u64, &notebook_requested.?, &notebook_key)))
        {
            var snapshot = h.editor().buffer.contentSnapshot();
            var request = notebook_view_mod.Request{ .buffer_id = notebook_key[0], .generation = notebook_key[1], .revision = notebook_key[2], .snapshot = snapshot, .width = notebook_markdown_width, .font_px = notebook_font };
            if (notebook_session.live) |live| if (live.generation == notebook_key[1]) {
                request.live_json = try allocator.dupe(u8, live.json);
                request.live_index = live.index;
                request.live_count = live.count;
            };
            if (notebook_worker.submit(request)) notebook_requested = notebook_key else {
                snapshot.deinit();
                allocator.free(request.live_json);
            }
        }
        if (terminal.activeTabId()) |terminal_id| {
            // A shell can emit several chunks for one input event. Read a
            // bounded burst, then discard the raw transport copy: rendering
            // uses the sanitized scrollback and leaving this queue full would
            // stall the PTY permanently after 16 KiB.
            var terminal_drain: [terminal_mod.pump_bytes]u8 = undefined;
            var terminal_reads: usize = 0;
            while (terminal_reads < 8) : (terminal_reads += 1) {
                const pumped_terminal = terminal.pump(terminal_id) catch break;
                while (true) {
                    const drained = terminal.drainOutput(terminal_id, &terminal_drain) catch 0;
                    if (drained == 0) break;
                }
                if (pumped_terminal.read != .bytes) break;
            }
        }
        if (remote_runtime != null) {
            if (remote_workspace) |*workspace| {
                while (workspace.pollResponse() catch null) |response| {
                    status_message = if (response.kind == .failed) "remote worker request failed" else "remote worker request complete";
                }
            }
        }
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
        // A user working elsewhere keeps the caret and keyboard. The
        // controller rebases unrelated edits and rejects changed targets.
        if (agent.invalidate(completion_generation)) |id| {
            if (ai_client) |client| client.cancel(id);
        }
        if (edit_controller.active() and edit_tab_slot == active_tab_slot) {
            if (edit_observed_generation != completion_generation or edit_observed_cursor != completion_cursor) {
                edit_follow_output = false;
            }
            if (!edit_controller.refreshDocument()) {
                if (ai_client) |client| client.cancel(edit_controller.request_id);
                if (edit_refinement_id) |id| {
                    if (ai_client) |client| client.cancel(id);
                    edit_refinement_id = null;
                }
                edit_controller.cancel();
                edit_prompt_open = false;
                edit_prompt.close();
                edit_prompt_layout = null;
                status_message = "AI proposal discarded because its source changed";
                agent_workspace.setPhase(.cancelled);
            }
        }
        if (edit_pending_ready and (edit_observed_generation != completion_generation or edit_observed_cursor != completion_cursor)) {
            edit_pending_ready = false;
            edit_instruction_len = 0;
        }
        edit_observed_cursor = completion_cursor;
        edit_observed_generation = completion_generation;

        // Ctrl+E (and Ctrl+K) open the inline instruction box under the
        // cursor's line. Opening is delayed to here so both entry points run
        // the same availability checks; the box itself owns the keyboard.
        if (edit_prompt_requested) {
            edit_prompt_requested = false;
            if (editUnavailable(ai_client, ai_provider, options.stream_demo != null or options.edit_demo != null)) |message| {
                status_message = message;
            } else if (!edit_prompt_open) {
                if (edit_pending_ready) {
                    status_message = "Wait for the current edit";
                } else if (edit_controller.active() and edit_tab_slot != active_tab_slot) {
                    status_message = "One AI edit is active in another tab";
                } else if (edit_controller.active() and !edit_controller.reviewing()) {
                    status_message = "AI edit is still streaming";
                } else {
                    workspace_slots[active_workspace].chat_visible = false;
                    agent_prompt_open = false;
                    edit_model_menu = false;
                    edit_model_custom = false;
                    if (!edit_controller.active()) edit_prompt.open();
                    edit_follow_output = edit_controller.active();
                    edit_prompt_open = true;
                    // The box's placeholder already explains the keys; a
                    // toast here would cover the code the user is looking at.
                    status_message = "";
                }
            }
        }

        // Submission trigger: one live AI edit for the cursor's current line,
        // carrying whatever the user typed (empty means plain rewrite). The
        // scripted --stream demo and the offline --edit smoke own the pipeline
        // exclusively, and issuing cancels any ghost so staged text and ghost
        // never render together.
        const checking_syntax = edit_implement_missing and (edit_requested or edit_pending_ready) and frame_start < edit_syntax_deadline;
        if (checking_syntax) highlight.collect(completion_generation);
        const waiting_for_syntax = checking_syntax and highlight.exactSyntax(completion_generation) == null;
        if (edit_pending_ready and ai_client.?.ready and !waiting_for_syntax) {
            edit_pending_ready = false;
            edit_requested = true;
        }
        if (edit_requested) {
            edit_requested = false;
            const instruction = edit_instruction[0..edit_instruction_len];
            if (ai_client == null) {
                status_message = "AI edit unavailable — the AI sidecar is not running (--no-ai or a failed start)";
                edit_instruction_len = 0;
            } else if (options.stream_demo != null or options.edit_demo != null) {
                status_message = "AI edit is owned by the offline demo in this run";
                edit_instruction_len = 0;
            } else if (!ai_client.?.server_alive) {
                status_message = "AI edit unavailable — the AI sidecar exited";
                edit_instruction_len = 0;
            } else if (!ai_client.?.ready) {
                edit_pending_ready = true;
                status_message = "AI edit queued — waiting for the AI sidecar";
            } else if (ai_provider == null) {
                status_message = "AI edit unavailable — sign in with nitro login chatgpt|claude (Codex/Claude Code logins are reused)";
                edit_instruction_len = 0;
            } else if (waiting_for_syntax) {
                edit_pending_ready = true;
            } else if (edit_submit_refinement) {
                refine: {
                    const proposal = edit_controller.refinement() catch {
                        status_message = "The original edit is no longer available";
                        break :refine;
                    };
                    const document = try h.editor().buffer.bytes(allocator);
                    defer allocator.free(document);
                    edit_refinement_id = ai_client.?.requestEditRefinement(
                        ai_provider.?,
                        ai_model,
                        options.ai_base_url,
                        document,
                        .{ .start = proposal.start, .end = proposal.end },
                        proposal.text,
                        edit_previous_instruction[0..edit_previous_instruction_len],
                        instruction,
                        bodyEditMode(edit_controller.local_prefix_len),
                    ) catch {
                        status_message = "Refinement could not be queued";
                        break :refine;
                    };
                }
            } else {
                staging.editor = h.editor();
                if (issueEdit(
                    allocator,
                    ai_client.?,
                    &edit_controller,
                    &ghost,
                    h.editor(),
                    ai_provider.?,
                    ai_model,
                    options.ai_base_url,
                    instruction,
                    highlight.syntax(h.editor().history.generation()),
                    open_path != null and isPythonPath(open_path.?),
                    if (open_path) |path| if (extensions.language(path)) |language|
                        brace_indent.Dialect.fromLanguage(language.name) == .cpp
                    else
                        false else false,
                    edit_implement_missing,
                )) |syntax_repair| {
                    edit_tab_slot = active_tab_slot;
                    active_preview = false;
                    const previous_instruction = if (syntax_repair) syntax_repair_instruction else instruction;
                    @memcpy(edit_previous_instruction[0..previous_instruction.len], previous_instruction);
                    edit_previous_instruction_len = previous_instruction.len;
                    edit_instruction_len = 0;
                    highlight.preparePreview() catch {};
                    if (edit_controller.local_prefix_len != null) highlight.prepareCEditCheck() catch {};
                    if (agent.cancel()) |id| ai_client.?.cancel(id);
                    agent_workspace.beginRequest(
                        edit_controller.request_id,
                        .@"inline",
                        .streaming,
                        h.editor().history.generation(),
                        project_context.generationId(),
                        0,
                        .{ .line = h.display().cursor_line, .start = h.editor().cursor, .end = h.editor().cursor },
                        .{
                            .root = project_context.generationId(),
                            .cache_files = project_context.cachedFileCount(),
                            .cache_bytes = project_context.cachedByteCount(),
                        },
                    );
                    workspace_seen_edit_revision = edit_controller.revisions;
                    // The issue frame's currencies are the fresh edit's baseline;
                    // do not let this frame's comparison cancel it.
                    edit_observed_generation = h.editor().history.generation();
                    edit_observed_cursor = h.editor().cursor;
                    edit_follow_output = true;
                } else |err| {
                    editWarn(&edit_warning_reported, err);
                    status_message = if (err == error.NoStatement) "Place the caret on the statement" else "AI edit could not be queued";
                    edit_instruction_len = 0;
                }
            }
        }

        if (ai_client) |client| {
            while (client.nextEvent()) |event| {
                if (edit_refinement_id) |id| refine: {
                    switch (event) {
                        .chunk => |chunk| if (chunk.id != id) break :refine,
                        .done => |done| {
                            if (done.id != id) break :refine;
                            if (done.finish_reason == .cancelled) {
                                edit_refinement_id = null;
                                continue;
                            }
                        },
                        .failure => |failure| {
                            if (failure.id != id) break :refine;
                            edit_refinement_id = null;
                            status_message = "Refinement failed";
                            continue;
                        },
                        .sidecar_exited => {
                            edit_refinement_id = null;
                            status_message = "AI sidecar exited";
                            continue;
                        },
                        .ready => break :refine,
                    }
                    edit_refinement_id = null;
                    edit_controller.restart(id) catch {
                        client.cancel(id);
                        status_message = "Could not start refinement";
                        continue;
                    };
                    @memcpy(edit_previous_instruction[0..edit_instruction_len], edit_instruction[0..edit_instruction_len]);
                    edit_previous_instruction_len = edit_instruction_len;
                    edit_instruction_len = 0;
                }
                switch (event) {
                    .ready => |ready| {
                        // Credentials resolved at sidecar startup; choose the
                        // provider once instead of requiring a CLI flag. An
                        // auto-detected session stays quiet when nothing is
                        // signed in: only an invoked AI action explains it.
                        const authenticated = ready.providers();
                        if (ai_forced) |explicit| {
                            if (providerAuthenticated(authenticated, explicit)) {
                                ai_provider = explicit;
                            } else {
                                ai_provider = null;
                                status_message = "AI provider is not signed in — nitro login chatgpt|claude";
                            }
                        } else {
                            ai_provider = autoProvider(authenticated);
                        }
                        // Inline model row: the sidecar announced the
                        // provider's selectable models, default first. Copy
                        // them out of the reused ring slot; keep an explicit
                        // --ai-model visible even when it was not announced.
                        model_count = 0;
                        model_selected = 0;
                        if (ai_provider) |provider| {
                            for (ready.modelChoices()) |choice| {
                                if (choice.provider != provider) continue;
                                const name = choice.text();
                                if (name.len == 0) continue;
                                @memcpy(model_names[model_count][0..name.len], name);
                                model_name_lens[model_count] = @intCast(name.len);
                                if (std.mem.eql(u8, ai_model, name)) model_selected = model_count;
                                model_count += 1;
                            }
                        }
                        if (ai_model.len != 0 and ai_model.len <= ai_client_mod.max_model_name and
                            (model_count == 0 or !std.mem.eql(u8, ai_model, model_names[model_selected][0..model_name_lens[model_selected]])))
                        {
                            model_selected = @min(model_count, model_names.len - 1);
                            @memcpy(model_names[model_selected][0..ai_model.len], ai_model);
                            model_name_lens[model_selected] = @intCast(ai_model.len);
                            model_count = model_selected + 1;
                        }
                    },
                    .chunk => |chunk| {
                        if (agent.activeRequestId()) |request_id| {
                            if (request_id == chunk.id and agent_document_generation == completion_generation) {
                                _ = agent.appendChunk(chunk.id, chunk.seq, completion_generation, chunk.text()) catch false;
                                agent_workspace.setPhase(.streaming);
                                agent_workspace.setStreamLength(agent.streamedText().len);
                                continue;
                            }
                        }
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
                        if (agent.activeRequestId()) |request_id| {
                            if (request_id == done.id and agent_document_generation == completion_generation) {
                                _ = agent.complete(done.id, completion_generation) catch {};
                                status_message = if (agent.isChat()) "chat response complete" else "inline response ready — press Tab to apply";
                                agent_workspace.setPhase(.complete);
                                continue;
                            }
                        }
                        if (edit_controller.active() and done.id == edit_controller.request_id) {
                            if (done.finish_reason == .cancelled) {
                                edit_controller.cancel();
                            } else if (done.finish_reason == .length and edit_controller.local_prefix_len != null) {
                                edit_controller.cancel();
                                status_message = "Incomplete edit discarded";
                            } else {
                                _ = edit_controller.finish(done.id) catch |err| {
                                    edit_controller.cancel();
                                    if (err == error.FunctionMacroInsertion) {
                                        status_message = "Macro discarded. Update the existing function with Ctrl+E.";
                                    } else if (err == error.EditLeavesBlock) {
                                        status_message = "Edit discarded because its generated code did not fit the target";
                                    }
                                    continue;
                                };
                                if (edit_controller.skip_output) {
                                    status_message = "No insertion proposed. Use Ctrl+E to edit existing code.";
                                    edit_controller.cancel();
                                }
                            }
                        } else if (done.finish_reason == .cancelled) {
                            _ = ghost.cancel();
                        } else {
                            _ = ghost.finish(done.id, completion_generation, completion_cursor);
                        }
                    },
                    .failure, .sidecar_exited => {
                        if (event == .sidecar_exited) {
                            edit_pending_ready = false;
                            edit_instruction_len = 0;
                        }
                        if (agent.activeRequestId() != null) {
                            _ = agent.cancel();
                            agent_workspace.setPhase(.failed);
                        }
                        if (edit_controller.active()) {
                            edit_controller.cancel();
                            agent_workspace.setPhase(.failed);
                        }
                        _ = ghost.cancel();
                        status_message = "AI response failed";
                    },
                }
            }
            if (edit_controller.active() and edit_controller.revisions != workspace_seen_edit_revision) {
                agent_workspace.recordRevision(
                    workspace_seen_edit_revision,
                    edit_controller.revisions,
                    edit_controller.hunkCount(),
                );
                workspace_seen_edit_revision = edit_controller.revisions;
                agent_workspace.setPhase(if (edit_controller.reviewing()) .review else .streaming);
            }
            const may_request = options.stream_demo == null and
                (lsp_client == null or lsp_phase != .ready) and
                !edit_prompt_open and !edit_requested and !edit_pending_ready and
                !edit_controller.active() and client.ready and client.server_alive and
                ai_provider != null;
            const idle_due = frame_start -| completion_dirty_ns >= completion_idle_ns and
                (completion_requested_generation != completion_generation or
                    completion_requested_cursor != completion_cursor);
            // Automatic ghost suggestions need an explicit AI choice; an
            // auto-detected login only serves the actions the user invokes.
            const auto_ghost = options.ai_provider != null or options.ai_model != null;
            if (may_request and (manual_completion or (auto_ghost and !ghost.active() and idle_due))) {
                if (issueCompletion(allocator, client, &ghost, h.editor(), ai_provider.?, ai_model, options.ai_base_url)) |_| {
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
        if (scheme_client) |sc| scheme_events: while (sc.nextEvent()) |event| {
            switch (event) {
                .ready => {},
                .exited => {
                    status_message = "scheme interpreter exited";
                    sc.deinit();
                    scheme_client = null;
                    scheme_pending = null;
                    break :scheme_events;
                },
                .result => |res| {
                    if (scheme_pending) |pending| {
                        if (pending.id == res.id) {
                            if (scheme_result) |old| allocator.free(old.text);
                            scheme_result = .{
                                .generation = h.editor().history.generation(),
                                .line = pending.line,
                                .ok = res.ok,
                                .text = res.value,
                            };
                            scheme_result_spring.snap(0);
                            scheme_result_spring.retarget(1);
                            status_message = if (res.output.len > 0)
                                "scheme output captured"
                            else if (res.ok)
                                "scheme evaluation complete"
                            else
                                "scheme evaluation failed";
                            if (res.output.len > 0) allocator.free(res.output);
                            scheme_pending = null;
                            continue;
                        }
                    }
                    scheme_mod.freeResult(allocator, &res);
                },
            }
        };
        if (clojure_client) |cc| clojure_events: while (cc.nextEvent()) |event| {
            switch (event) {
                .ready => {},
                .exited => {
                    status_message = "Clojure interpreter exited";
                    cc.deinit();
                    clojure_client = null;
                    clojure_pending = null;
                    break :clojure_events;
                },
                .result => |res| {
                    if (clojure_pending) |pending| {
                        if (pending.id == res.id) {
                            if (clojure_result) |old| allocator.free(old.text);
                            clojure_result = .{
                                .generation = h.editor().history.generation(),
                                .line = pending.line,
                                .ok = res.ok,
                                .text = res.value,
                            };
                            clojure_result_spring.snap(0);
                            clojure_result_spring.retarget(1);
                            status_message = if (res.output.len > 0)
                                "Clojure output captured"
                            else if (res.ok)
                                "Clojure evaluation complete"
                            else
                                "Clojure evaluation failed";
                            if (res.output.len > 0) allocator.free(res.output);
                            clojure_pending = null;
                            continue;
                        }
                    }
                    clojure_mod.freeResult(allocator, &res);
                },
            }
        };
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
        if (edit_tab_slot == active_tab_slot) {
            if (edit_controller.pendingCEditCheck()) |fragments| {
                switch (highlight.checkCEdit(edit_controller.request_id, fragments.file_scope, fragments.body)) {
                    .pending => {},
                    .valid => edit_controller.local_syntax_checked = true,
                    .invalid => {
                        edit_controller.cancel();
                        status_message = "Edit discarded because it added invalid C/C++ syntax";
                        agent_workspace.setPhase(.failed);
                    },
                }
            }
        }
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
        if (if (document_mod.kind(open_path) == .pdf) null else open_path) |watched| {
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
                const busy = staged_edit != null or (edit_controller.active() and edit_tab_slot == active_tab_slot);
                if (moved and !busy) {
                    const previous_stamp = source_stamp;
                    source_stamp = current;
                    if (ghost.cancel()) |id| {
                        if (ai_client) |client| client.cancel(id);
                    }
                    switch (adoptExternalChange(allocator, io, &h, highlight, journal, watched)) {
                        .reloaded => {
                            visual_span = null;
                            journal_noted_gen = h.editor().history.generation();
                            unsaved = false;
                            status_message = "file changed on disk — reloaded (Ctrl+Z restores your version)";
                            external_reloads += 1;
                        },
                        .unchanged => {},
                        .failed => {
                            source_stamp = previous_stamp;
                            status_message = "the file changed on disk but could not be re-read";
                        },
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
        if (do_save and journal != null) {
            if (open_path) |path| switch (formatBeforeSave(allocator, io, &h, path, options.child_environ, &extensions)) {
                .formatted => status_message = "formatted before save",
                .unavailable => status_message = missingFormatterMessage(path),
                .failed => status_message = failedFormatterMessage(path),
                .unchanged, .unsupported => {},
            };
        }
        if (quit_requested and options.max_frames == null and
            (unsaved or buffers.modified()) and !close_save_then_quit and
            close_confirm_gen == null)
        {
            quit_requested = false;
            close_prompt_open = true;
            close_prompt_choice = .yes;
            close_prompt_kind = .quit;
            close_confirm_gen = null;
        }
        const active_generation = h.editor().history.generation();
        if (active_generation != journal_noted_gen) {
            if (active_preview) {
                active_preview = false;
                try buffer_history.visit(active_tab_slot);
            }
            if (journal) |j| j.note(&h.editor().buffer, active_generation);
            journal_noted_gen = active_generation;
            unsaved = true;
        }
        if (do_save and journal == null) {
            quit_requested = false;
            status_message = "this buffer has no file path";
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
                    if (buffer_close_after_save) {
                        // The save landed, so the close needs no decision.
                        // Run it here: an event appended after the queue was
                        // drained would sit below the next frame's `pre`
                        // index and never dispatch.
                        buffer_close_after_save = false;
                        if (edit_controller.active() and edit_tab_slot == active_tab_slot) {
                            if (ai_client) |client| {
                                client.cancel(edit_controller.request_id);
                                if (edit_refinement_id) |id| client.cancel(id);
                            }
                            edit_refinement_id = null;
                            edit_controller.cancel();
                        }
                        defer if (edit_controller.active()) bindEditStaging(&staging, edit_tab_slot, active_tab_slot, &h, &buffers);
                        try closeActiveBuffer(.{
                            // `path` is overwritten by closeActiveBuffer.
                            .allocator = allocator,
                            .io = io,
                            .path = "",
                            .buffer_index = 0,
                            .harness = &h,
                            .highlight = &highlight,
                            .buffers = &buffers,
                            .extensions = &extensions,
                            .journal = &journal,
                            .unsaved = &unsaved,
                            .lsp = &lsp_client,
                            .lsp_lifecycle = lsp_lifecycle,
                            .navigation_mode = navigation_mode,
                            .lsp_language = &lsp_language,
                            .lsp_phase = &lsp_phase,
                            .read_only = &read_only,
                            .source_stamp = &source_stamp,
                            .open_path = &open_path,
                            .open_path_owned = &open_path_owned,
                            .active_preview = &active_preview,
                            .active_slot = &active_tab_slot,
                            .next_slot = &next_tab_slot,
                            .project_root = project_root,
                            .python_environment = if (python_environment) |*environment| environment else null,
                            .go_tools = &go_tooling,
                            .status_message = &status_message,
                        }, active_tab_slot, try workspaceFallbackIndex(allocator, io, &extensions, &buffers, &workspace_buffers, &next_tab_slot, active_workspace), &buffer_history, &journal_noted_gen, &lsp_snapshot_version);
                        continue :frame;
                    }
                } else |err| {
                    quit_requested = false;
                    close_save_then_quit = false;
                    buffer_close_after_save = false;
                    status_message = if (err == error.AlreadyOpenElsewhere)
                        "save conflict — another nitro session is saving; try again"
                    else
                        "save failed — buffer remains open";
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
        // A save with no journal is only possible for a memory-only session
        // with no file path.

        // Schedule persistence before any later platform/render failure can
        // abort this frame after an accepted editor mutation.
        if (pumped.resized) {
            renderer.recreate() catch |err| switch (err) {
                error.DeviceLost => try recoverOutlines(&renderer, &font),
                else => return err,
            };
        }

        // A pane-local zoom changes only the active document pane's font
        // metrics for this frame. Shared chrome uses its workspace-wide scale
        // below and therefore changes only on Shift+Ctrl zoom.
        const editor_font_px = paneFontPx(&workspace_slots[active_workspace], .editor, initial_font_px);
        font.setPixelHeight(editor_font_px);
        layout_font_px = paneLayoutFontPx(&workspace_slots[active_workspace], .editor, initial_font_px);

        const document_kind = document_mod.kind(open_path);
        const document_visual = document_kind == .pdf or
            (document_kind == .markdown and h.editor().markdown_preview);
        const document_width = @as(f32, @floatFromInt(platform.pixelSize()[0])) - content_left_px - (if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0);
        const requested_key = [5]u64{ active_tab_slot, h.editor().history.generation(), h.editor().pdf_page, if (document_kind == .markdown) @as(u32, @bitCast(document_width)) else 0, if (document_kind == .markdown) @as(u32, @bitCast(editor_font_px)) else 0 };
        if (document_key != null and !std.meta.eql(document_key.?, requested_key)) {
            if (document_result) |*result| result.deinit(allocator);
            document_result = null;
            document_height = 0;
            document_spring.snap(h.editor().document_scroll);
            document_x_spring.snap(h.editor().document_scroll_x);
            document_key = null;
            force_redraw = true;
        }
        if (document_worker.poll()) |received| {
            var result = received;
            if (result.snapshot) |*snapshot| snapshot.deinit();
            result.snapshot = null;
            if (document_key != null and std.meta.eql(document_key.?, requested_key) and result.id == document_request_id) {
                if (document_result) |*previous| previous.deinit(allocator);
                document_result = result;
                if (result.page) |page| h.editor().pdf_pages = page.pages;
            } else result.deinit(allocator);
            force_redraw = true;
        }
        if (document_visual and document_key == null and !document_worker.busy) {
            document_request_id +%= 1;
            var request = document_mod.Request{ .id = document_request_id, .page = h.editor().pdf_page, .width = document_width, .font_px = editor_font_px };
            if (document_kind == .markdown) request.snapshot = h.editor().buffer.contentSnapshot() else if (open_path) |path| {
                if (path.len < request.path.len) {
                    @memcpy(request.path[0..path.len], path);
                    request.path_len = path.len;
                }
            }
            if (document_worker.submit(request)) document_key = requested_key else if (request.snapshot) |*snapshot| snapshot.deinit();
        }

        // -- 3.1 highlight worker feed ---------------------------------------
        // The first-open prompt (or "install language support") starts the
        // managed Zig grammar; once it lands, every open Zig buffer reparses.
        if (grammar_tooling.progress()) |progress| {
            grammar_card_shown = true;
            grammar_card_stage = progress.stage;
            grammar_card_spring.retarget(grammarCardFraction(progress.stage));
        } else if (grammar_card_shown) {
            grammar_card_shown = false;
            grammar_card_spring.snap(0);
            status_message = switch (grammar_tooling.status()) {
                .ready => "Zig language support installed",
                else => "Zig language support install failed; see ~/.local/share/nitro/tree-sitter/zig-install.log",
            };
        }
        grammar_card_spring.step(animation_dt);
        if (grammar_tooling.takeReload()) {
            if (open_path) |path| if (grammar_tools_mod.handles(path)) {
                const syntax = try createSyntax(allocator, io, &extensions, path);
                highlight.destroy();
                highlight = syntax;
                highlight.observe(h.editor());
                highlight.provideFullSource(try h.editor().buffer.bytes(allocator));
            };
            for (buffers.items.items) |*buffer| if (buffer.path) |path| if (grammar_tools_mod.handles(path)) {
                const syntax = try createSyntax(allocator, io, &extensions, path);
                syntax.provideFullSource(try buffer.state.buffer.bytes(allocator));
                buffer.highlight.destroy();
                buffer.highlight = syntax;
            };
        }
        // -- 3.2 lazy language support --------------------------------------
        // The check runs only in an interactive session: scripted runs and
        // golden captures must not change shape with what is installed on the
        // host. "install language support" remains available to them.
        if (options.max_frames == null and !language_prompt_open) {
            if (open_path) |path| if (extensions.language(path)) |language| {
                language_support.observe(language.name);
            };
        }
        if (language_support.poll()) |support| {
            const installed = support.status == .ready;
            if (installed) {
                status_message = std.fmt.bufPrint(&language_status_buf, "{s} language support installed", .{
                    languageDisplayName(support.language, &language_display_buf),
                }) catch "language support installed";
                // A grammar that just appeared must repaint open buffers of
                // that language; the LSP may also need a fresh start.
                if (open_path) |path| if (extensions.language(path)) |language| if (std.mem.eql(u8, language.name, support.language)) {
                    const syntax = try createSyntax(allocator, io, &extensions, path);
                    highlight.destroy();
                    highlight = syntax;
                    highlight.observe(h.editor());
                    highlight.provideFullSource(try h.editor().buffer.bytes(allocator));
                    lsp_restart_requested = true;
                };
                for (buffers.items.items) |*buffer| if (buffer.path) |path| if (extensions.language(path)) |language| if (std.mem.eql(u8, language.name, support.language)) {
                    const syntax = try createSyntax(allocator, io, &extensions, path);
                    syntax.provideFullSource(try buffer.state.buffer.bytes(allocator));
                    buffer.highlight.destroy();
                    buffer.highlight = syntax;
                };
            } else if ((support.explicit or support.status == .system or support.status == .failed) and support.status != .missing) {
                if (support.message.len != 0 and support.message.len <= language_status_buf.len) {
                    @memcpy(language_status_buf[0..support.message.len], support.message);
                    status_message = language_status_buf[0..support.message.len];
                } else {
                    status_message = "language support install failed";
                }
            }
        }
        if (options.max_frames == null and !language_prompt_open and !close_prompt_open and
            !picker.open and create_prompt.kind == null and remote_connect_prompt.kind == null and
            !agent_prompt_open)
        {
            if (language_support.takePrompt()) |name| {
                language_prompt_choice = .yes;
                language_prompt_name_len = @min(name.len, language_prompt_name_buf.len);
                @memcpy(language_prompt_name_buf[0..language_prompt_name_len], name[0..language_prompt_name_len]);
                language_prompt_open = true;
            }
        }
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
        // Whatever this frame left active belongs to the current workspace.
        try noteWorkspaceBuffer(&workspace_buffers, active_tab_slot, active_workspace);
        var display = h.display();
        const visible_source_lines = notebookVisibleLines(display.lines, open_path, if (notebook_result) |result| result.notebook and result.buffer_id == notebookBufferId(active_tab_slot, open_path) else false);
        const px_size = platform.pixelSize();
        const document_top = documentTopPx(chrome_layout_font_px, metrics_shown, picker.open);
        const document_left = content_left_px + (if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0);
        const shown_terminal_h = if (terminalShown(pane_tree, &terminal)) terminal_height_px else 0;
        const document_h = @max(0, contentHeightAtTopPx(@floatFromInt(px_size[1]), document_top, chrome_layout_font_px) - shown_terminal_h);
        const line_h_px = lineHeight(layout_font_px);
        const edit_here = edit_controller.active() and edit_tab_slot == active_tab_slot;
        notebook_canvas.enabled = notebook_mod.isNotebook(open_path) and !edit_here and !ghost.visible() and staged_edit == null;
        // Line numbers sit in a gutter between the document's left edge and
        // its text: at least three digits wide so short files do not jump as
        // they grow, plus a gap before the code. Notebooks and visual
        // documents (PDF, Markdown preview) have no source lines to number.
        line_gutter_px = 0;
        if (line_numbers and !notebook_canvas.enabled and !document_visual) {
            var digits: usize = 1;
            var remaining = visible_source_lines;
            while (remaining >= 10) : (remaining /= 10) digits += 1;
            const digit_w = (try font.glyph('0')).advance;
            line_gutter_px = @as(f32, @floatFromInt(@max(digits, 3))) * digit_w + 2 * digit_w;
        }
        const dock_right = @as(f32, @floatFromInt(px_size[0])) - if (chatShown(pane_tree, workspace_slots[active_workspace].chat_visible)) chat_width_px else @as(f32, 0);
        const dock_bounds: batcher_mod.Rect = .{ .x = document_left, .y = document_top, .w = @max(0, dock_right - document_left), .h = document_h };
        const dock_left = document_left + 12;
        const dock_tab = if (terminalToggleShown(pane_tree)) terminalToggleRect(px_size, chrome_layout_font_px, shown_terminal_h) else null;
        const dock_column = if (edit_prompt_open or edit_here) (try font.glyph('0')).advance else 0;
        const dock_choices = if (edit_model_menu) model_count + 1 else 0;
        edit_prompt_layout = if (edit_prompt_open)
            EditPromptLayout.init(dock_bounds, dock_left, dock_tab, line_h_px, dock_column, dock_choices, model_selected, edit_controller.reviewing())
        else
            null;
        var edit_loading: ?[]const u8 = if (edit_prompt_open or options.edit_demo != null) null else if (edit_pending_ready)
            if (waiting_for_syntax and ai_client.?.ready) "Checking syntax…" else "Connecting…"
        else if (edit_here and edit_refinement_id != null)
            "Refining…"
        else if (edit_here and !edit_controller.reviewing())
            "Generating…"
        else
            null;
        edit_dock = if (edit_prompt_layout) |layout| layout.dock else null;
        if (edit_loading != null and dock_bounds.w > 0) {
            const progress_top = editDockBottom(dock_bounds, dock_tab, dock_left, @min(dock_bounds.w, 180)) - line_h_px - 12;
            if (progress_top >= document_top + line_h_px) edit_dock = editDockFromTop(dock_bounds, progress_top);
        }
        const clipped_document_h = if (edit_dock) |dock| dock.y - document_top else document_h;
        const notebook_cache: ?*const notebook_view_mod.Result = if (notebook_result) |*result| if (result.buffer_id == notebookBufferId(active_tab_slot, open_path)) result else null else null;
        notebook_canvas.generation = display.generation;
        if (notebook_canvas.enabled) notebook_canvas.rebuild(display.lines, visible_source_lines, .{ .x = document_left, .y = document_top, .w = @max(0, @as(f32, @floatFromInt(px_size[0])) - document_left - if (notebook_chat_visible) chat_width_px else 0), .h = clipped_document_h }, line_h_px, notebook_cache, h.editor().notebook_markdown_edit, display.cursor_line, notebookBufferId(active_tab_slot, open_path));
        if (notebook_canvas.enabled and notebook_canvas.count != 0) {
            const cell = notebook_canvas.cells[notebook_canvas.selected];
            if (display.cursor_line < cell.body and cell.body < display.lines.len) {
                const prefix_len = notebook_canvas.prefix(cell.body, display.lines[cell.body]);
                try h.editor().cursorTo(display.line_offsets[cell.body] + prefix_len);
                try h.refreshDisplay();
                display = h.display();
            }
        }
        const content_top_px = if (notebook_canvas.enabled) notebook_canvas.bodyRect().y else document_top;
        const content_left = if (notebook_canvas.enabled) notebook_canvas.textLeft() else document_left + line_gutter_px;
        var content_h_px = if (notebook_canvas.enabled) notebook_canvas.bodyRect().h else clipped_document_h;
        var visible_rows: usize = @max(1, @as(usize, @intFromFloat(@floor(content_h_px / line_h_px))));
        const scroll_source_lines = if (edit_here and edit_input_preview != null) edit_input_preview.?.rows.rowCount(edit_input_preview.?.document.lines.len) else visible_source_lines;
        const source_height = if (notebook_canvas.enabled) notebook_canvas.height else @as(f32, @floatFromInt(scroll_source_lines)) * line_h_px;
        const max_scroll_px = @max(0, source_height - content_h_px);
        const live_edit_preview = options.edit_demo == null and edit_here and edit_controller.hasPreview();
        const follow_edit_end = live_edit_preview and (edit_prompt_open or (!edit_controller.reviewing() and edit_follow_output));
        half_page_rows = visible_rows;
        half_page_line_h_px = line_h_px;
        if (notebook_canvas.enabled or document_visual or mouse_drag_active or picker.open) {
            hover_word_len = 0;
        } else if (hover_moved) if (hover_point) |point| {
            // The word now under the moved pointer (null over whitespace or
            // outside the text). Staying on the lit word keeps it lit;
            // reaching another word clears it until the pointer rests.
            var under: []const u8 = "";
            const scale = windowScale(&platform);
            if (point.x * scale >= content_left) {
                if (documentLineAtTop(point.y * scale, scroll_spring.value, layout_font_px, display.lines.len, content_h_px, content_top_px)) |line| {
                    const text = display.lines[line];
                    const hit = try documentHitAtMouseX(&font, paneFontPx(&workspace_slots[active_workspace], .editor, initial_font_px), text, point.x, scale, content_left - scroll_x_spring.value);
                    if (wordContaining(text, hit.cell_start)) |word| if (word.end - word.start <= hover_word_buf.len) {
                        under = text[word.start..word.end];
                    };
                }
            }
            if (hover_word_len != 0 and std.mem.eql(u8, under, hover_word_buf[0..hover_word_len])) {
                hover_moved = false;
            } else if (frame_start -| hover_since_ns >= hover_delay_ns) {
                hover_word_len = under.len;
                @memcpy(hover_word_buf[0..under.len], under);
                hover_moved = false;
            } else hover_word_len = 0;
        };
        if (jump_requested) {
            jump_requested = false;
            center_cursor_requested = true;
            jump_flash_line = display.cursor_line;
            jump_flash_ns = @max(frame_start, 1);
        }
        if (jump_flash_ns != 0 and frame_start -| jump_flash_ns >= jump_flash_duration_ns) jump_flash_ns = 0;
        if (center_cursor_requested) {
            center_cursor_requested = false;
            const caret_y = if (notebook_canvas.enabled) notebook_canvas.lineY(display.cursor_line) else @as(f32, @floatFromInt(display.cursor_line)) * line_h_px;
            // Whole-line target: cursor-follow below works in rows.
            scroll_target_px = @floor((caret_y + line_h_px * 0.5 - content_h_px * 0.5) / line_h_px) * line_h_px;
            scroll_spring.angular_frequency = caret_omega;
        }
        scroll_target_px = std.math.clamp(scroll_target_px, 0, max_scroll_px);
        const target_top: usize = @intFromFloat(@floor(scroll_target_px / line_h_px));
        if (follow_cursor and notebook_canvas.enabled) {
            const caret_y = notebook_canvas.lineY(display.cursor_line);
            const margin = @min(line_h_px * 2, content_h_px * 0.2);
            if (caret_y < scroll_target_px + margin) scroll_target_px = @max(0, caret_y - margin) else if (caret_y + line_h_px > scroll_target_px + content_h_px - margin) scroll_target_px = @min(max_scroll_px, caret_y + line_h_px - content_h_px + margin);
            scroll_top = @intFromFloat(@floor(scroll_target_px / line_h_px));
        } else if (follow_cursor and !live_edit_preview) {
            const followed_top = clampScroll(target_top, display.cursor_line, visible_rows, @max(1, visible_source_lines), scroll_margin_lines);
            scroll_top = followed_top;
            if (followed_top != target_top) {
                scroll_target_px = @as(f32, @floatFromInt(followed_top)) * line_h_px;
                scroll_spring.angular_frequency = keyboard_scroll_omega;
            }
        } else scroll_top = target_top;

        // -- 5. arena reset -> build the frame ------------------------------
        // Captured every frame, before the reset: the retained-capacity
        // watermark the arena enters this frame with. Comparing against it
        // after `batcher.finish()` attributes any growth to THIS frame —
        // including the first review/control frame, which a baseline seeded
        // only on control-draw frames could never observe.
        const frame_arena_capacity_before = frame_arena.queryCapacity();
        edit_input_preview = null;
        _ = frame_arena.reset(.retain_capacity);
        const arena = frame_arena.allocator();
        batcher.reset();

        // -- 3.2 background picker scan -------------------------------------
        // Drain whatever the worker merged this frame and append it to the
        // picker only while it is open. `show` copies the merged cache on
        // open, so a closed picker must not duplicate and rank every chunk
        // on the frame thread while the user works elsewhere.
        if (try scan.poll()) |fresh| {
            // The scanner owns the file-picker cache. A buffer or command
            // picker may be open at the same time the worker finishes a
            // chunk; feeding those paths into it would make M-w display files
            // and could later treat a file entry id as a buffer index.
            if (picker.open and picker.kind == .files) {
                const entries = try arena.alloc(picker_mod.Entry, fresh.len);
                for (fresh, 0..) |path, i| {
                    entries[i] = .{ .text = path };
                }
                try picker.appendEntries(entries);
            }
        }

        // Same streaming discipline for the search picker: worker chunks
        // merge into entries while M-c is open.
        if (picker.open and picker.kind == .search) {
            if (try search_scan.poll()) |fresh| {
                const first_index = search_scan.hits.items.len - fresh.len;
                const entries = try arena.alloc(picker_mod.Entry, fresh.len);
                for (fresh, 0..) |hit, i| {
                    entries[i] = .{
                        .text = try std.fmt.allocPrint(arena, "{s}:{d}: {s}", .{ hit.path, hit.line, hit.text }),
                        .id = @intCast(first_index + i),
                    };
                }
                try picker.appendEntries(entries);
            }
        }

        // Cursor targets are computed from the complete logical cursor line
        // before visible-line culling. X excludes the static content inset;
        // y and scroll remain in document pixel coordinates.
        const cursor_line_text = display.lines[display.cursor_line];
        const cursor_prefix_len = if (notebook_canvas.enabled) notebook_canvas.prefix(display.cursor_line, cursor_line_text) else 0;
        const prefix = cursor_line_text[@min(cursor_prefix_len, display.cursor_col)..@min(display.cursor_col, cursor_line_text.len)];
        var cursor_x_target: f32 = 0;
        const prefix_cps = try shape.decode(arena, prefix);
        cursor_x_target += try shape.runWidth(&font, prefix_cps, &.{});
        var cursor_y_target = if (notebook_canvas.enabled) notebook_canvas.lineY(display.cursor_line) else @as(f32, @floatFromInt(display.cursor_line)) * line_h_px;
        var cursor_display_line = display.cursor_line;
        // Horizontal follow: keep the caret (plus a few columns of context)
        // inside the text area when a line runs past its right edge.
        if (notebook_canvas.enabled or document_visual) {
            scroll_x_target_px = 0;
        } else {
            const chat_open = chatShown(pane_tree, workspace_slots[active_workspace].chat_visible);
            const text_right = @as(f32, @floatFromInt(px_size[0])) - if (chat_open) chat_width_px + 12 else 0;
            const column_w = (try font.glyph('0')).advance;
            scroll_x_target_px = horizontalFollow(scroll_x_target_px, cursor_x_target, column_w, text_right - content_left);
        }

        // Document source: while an edit is staged the frame renders its
        // arena-owned preview instead of the harness display list. The
        // The preview projects the caret and scrolling into the staged
        // document while editing and navigation use the committed buffer.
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
        var edit_tokens: []const highlight_mod.TokenSpan = &.{};
        var review_rows: ReviewRows = .{};
        var ghost_window: ?rope_mod.Range = null;
        if (edit_here) edit: {
            if (options.edit_demo == null and !edit_controller.hasPreview()) break :edit;
            // The controller's composite drives the visible lines: doomed
            // bytes stay inside the preview under collapse spans until
            // commit, arriving bytes expand beside them. Any frame-path
            // failure degrades to the plain display list — one stderr line
            // per session — never killing the editor (ghost warning pattern).
            const was_reviewing = edit_controller.reviewing();
            const preview = edit_controller.preview(arena) catch |err| {
                if (ai_client) |client| client.cancel(edit_controller.request_id);
                edit_controller.cancel();
                editWarn(&edit_warning_reported, err);
                break :edit;
            };
            const doc = try splitDocument(arena, preview.bytes);
            const output_line = doc.lineAt(preview.outputEnd());
            const focus_refinement = !was_reviewing and edit_controller.reviewing() and follow_edit_end and follow_cursor and documentFocused(.{
                .pane_kind = pane_tree.activeKind(),
                .terminal = terminal.focused,
                .tree_visible = file_tree.isVisible(),
                .tree = file_tree.focused,
                .picker = picker.open,
                .find = find.isOpen(),
                .remote_prompt = remote_connect_prompt.kind != null,
                .create_prompt = create_prompt.kind != null,
                .agent_prompt = agent_prompt_open,
                .close_prompt = close_prompt_open,
                .language_prompt = language_prompt_open,
            });
            if (!was_reviewing and (edit_controller.reviewing() or !edit_controller.active())) {
                edit_loading = null;
                if (focus_refinement) {
                    edit_prompt_layout = EditPromptLayout.init(dock_bounds, dock_left, dock_tab, line_h_px, dock_column, dock_choices, model_selected, true);
                    edit_prompt_open = edit_prompt_layout != null;
                    blink_reset_ns = frame_start;
                }
                edit_dock = if (edit_prompt_layout) |layout| layout.dock else null;
                content_h_px = if (edit_dock) |dock| dock.y - content_top_px else document_h;
                visible_rows = @max(1, @as(usize, @intFromFloat(@floor(content_h_px / line_h_px))));
                half_page_rows = visible_rows;
            }
            doc_lines = doc.lines;
            doc_starts = doc.starts;
            staged_window = preview.range;
            if (edit_controller.reviewing() and options.edit_demo == null and edit_loading == null and
                dock_right - content_left >= 19 * dock_column + 54 + 8)
            {
                review_rows.hint = output_line + 1;
            }
            edit_input_preview = .{ .range = preview.range, .original_end = preview.original_end, .document = doc, .generation = display.generation, .rows = review_rows };
            // On large documents, parse the edit and its neighboring lines
            // instead of copying the whole file to the preview worker.
            const context_bytes = 128 * 1024;
            const context_start = preview.range.start -| context_bytes;
            const syntax_start = if (context_start == 0) 0 else if (std.mem.indexOfScalar(u8, preview.bytes[context_start..preview.range.start], '\n')) |nl|
                context_start + nl + 1
            else
                preview.range.start;
            const context_end = @min(preview.bytes.len, preview.range.end + context_bytes);
            const syntax_end = if (context_end == preview.bytes.len) context_end else if (std.mem.lastIndexOfScalar(u8, preview.bytes[preview.range.end..context_end], '\n')) |nl|
                preview.range.end + nl + 1
            else
                preview.range.end;
            edit_tokens = highlight.previewTokens(edit_controller.request_id, preview.revision, preview.bytes[syntax_start..syntax_end], syntax_start, preview.deleted);
            if (h.editor().cursor >= preview.range.start) {
                var at = if (h.editor().cursor >= preview.original_end)
                    preview.range.end + h.editor().cursor - preview.original_end
                else
                    @min(h.editor().cursor, preview.range.end);
                while (at < preview.bytes.len and (preview.bytes[at] & 0xC0) == 0x80) at -= 1;
                const line = doc.lineAt(at);
                cursor_display_line = line;
                const glyphs = try shape.decode(arena, preview.bytes[doc.starts[line]..at]);
                cursor_x_target = try shape.runWidth(&font, glyphs, &.{});
            }
            const cursor_row = review_rows.rowForLine(cursor_display_line);
            cursor_y_target = @as(f32, @floatFromInt(cursor_row)) * line_h_px;
            if (follow_cursor and live_edit_preview) {
                if (follow_edit_end) {
                    const output_top = @as(f32, @floatFromInt(output_line)) * line_h_px;
                    const preview_height = @as(f32, @floatFromInt(review_rows.rowCount(doc.lines.len))) * line_h_px;
                    // Leave a pixel for the scroll spring to settle without
                    // clipping the review row against the dock separator.
                    const review_margin: f32 = if (review_rows.hint != null) 1 else 0;
                    const top_min = @max(0, @min(preview_height, output_top + line_h_px * 2) + review_margin - content_h_px);
                    scroll_target_px = std.math.clamp(scroll_target_px, @min(top_min, output_top), output_top);
                } else {
                    scroll_top = clampScroll(scroll_top, cursor_row, visible_rows, review_rows.rowCount(doc.lines.len), scroll_margin_lines);
                    scroll_target_px = @as(f32, @floatFromInt(scroll_top)) * line_h_px;
                }
            }
            edit_visible_frames += 1;
        } else if (staged_edit != null) {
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
        if (staged_window == null and ghost_window == null) {
            doc_lines = if (visible_source_lines == 0) &.{""} else doc_lines[0..@min(visible_source_lines, doc_lines.len)];
        }

        // -- 5.0 review scroll-follow ----------------------------------------
        // While review is active the selected hunk's inline controls must be
        // reachable: retarget the PRESENTATION scroll to the selected hunk's
        // composite line with the same margin policy as cursor-follow.
        // `scroll_top` feeds only `scroll_y_target` and the scroll spring, so
        // the cursor, editor history, display list and replay hashes stay
        // untouched; non-review frames keep the exact cursor-follow target
        // from step 4.
        if (edit_here and edit_controller.reviewing() and !edit_prompt_open and follow_cursor and (options.edit_demo != null or edit_follow_output)) {
            if (edit_controller.hunkAt(edit_controller.selected_hunk)) |hunk| {
                scroll_top = clampScroll(
                    scroll_top,
                    review_rows.rowForLine(hunk.line),
                    visible_rows,
                    review_rows.rowCount(doc_lines.len),
                    scroll_margin_lines,
                );
                scroll_target_px = @as(f32, @floatFromInt(scroll_top)) * line_h_px;
            }
        }
        const scroll_y_target = scroll_target_px;

        if (lsp_lifecycle.poll()) |started| {
            lsp_client = started.client;
            if (started.err) |err| {
                lsp_phase = .failed;
                status_message = "Language server could not start; editing continues";
                std.debug.print("nitro: language server startup failed ({s})\n", .{@errorName(err)});
            }
        }

        const go_status = go_tooling.status();
        if (go_status != go_tooling_status) {
            go_tooling_status = go_status;
            if (open_path) |path| if (usesGoTools(&extensions, path)) {
                status_message = switch (go_status) {
                    .idle => status_message,
                    .checking => "Checking Go tools…",
                    .installing => "Installing Go tools…",
                    .ready => "Go tools ready",
                    .failed => "Go tools setup failed — see nitro/go/install.log; install language support retries",
                };
            };
        }
        if (open_path) |path| if (navigation_mode == .lsp and usesGoTools(&extensions, path) and
            lsp_client == null and !lsp_lifecycle.pending and lsp_phase == .initializing)
        {
            if (go_tooling.serverPath() != null) {
                lsp_client = startLanguageServer(
                    allocator,
                    io,
                    &extensions,
                    path,
                    project_root,
                    if (python_environment) |*environment| environment else null,
                    lsp_lifecycle,
                    &go_tooling,
                );
                if (lsp_client == null and !lsp_lifecycle.pending) {
                    lsp_phase = .failed;
                    status_message = "Go tools ready, but gopls could not start";
                }
            } else if (go_status == .failed) {
                lsp_phase = .failed;
                status_message = "Go setup failed — check nitro/go/install.log; install language support retries";
            }
        };

        // Only an accepted language-support install starts this worker.
        // Already-installed servers start through the ordinary open/restart path.
        if (open_path) |path| if (navigation_mode == .lsp and isPythonPath(path) and lsp_client == null and !lsp_lifecycle.pending and lsp_phase == .initializing) {
            switch (python_tooling.status()) {
                .ready => {
                    lsp_client = startLanguageServer(
                        allocator,
                        io,
                        &extensions,
                        path,
                        project_root,
                        if (python_environment) |*environment| environment else null,
                        lsp_lifecycle,
                        &go_tooling,
                    );
                    if (lsp_client == null and !lsp_lifecycle.pending) {
                        lsp_phase = .failed;
                        status_message = "Python tools ready, but Pyright could not start";
                    } else {
                        lsp_language = if (extensions.language(path)) |language| language.name else null;
                    }
                },
                .failed => {
                    lsp_phase = .failed;
                    status_message = "Python tools install failed — need uv, npm, and network";
                },
                .installing => status_message = "installing Python tools…",
                .idle, .checking => {},
            }
        };

        // -- 5.1 LSP sync + diagnostics --------------------------------------
        // Everything here is non-blocking: poll() drains an SPSC ring,
        // changeDocument only queues a wire copy. The didChange debounce
        // waits for ~300ms of mutation silence after a generation bump so
        // clangd sees settled documents, not every keystroke.
        // A dead server (EOF, broken pipe, failed dispatch reply) stops all
        // syncing and polling for the rest of the run — no respawn attempts.
        if (navigation_mode == .lsp and lsp_client != null) lsp_sync: {
            const c = lsp_client.?;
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
                const completion_owned = !document_visual and (!modal.enabled or modal.mode == .insert) and documentFocused(.{
                    .pane_kind = pane_tree.activeKind(),
                    .terminal = terminal.focused,
                    .tree_visible = treeShown(pane_tree, &file_tree),
                    .tree = file_tree.focused,
                    .picker = picker.open,
                    .find = find.isOpen(),
                    .remote_prompt = remote_connect_prompt.kind != null,
                    .create_prompt = create_prompt.kind != null,
                    .agent_prompt = agent_prompt_open,
                    .edit_prompt = edit_prompt_open,
                    .close_prompt = close_prompt_open,
                    .language_prompt = language_prompt_open,
                });
                if (!completion_owned) {
                    lsp_completion.clear();
                    lsp_completion_request_id = 0;
                    lsp_completion_due_generation = std.math.maxInt(u64);
                    lsp_completion_suppress_generation = gen;
                }
                if (lsp_completion_request_id != 0 and
                    (lsp_completion_request_generation != gen or
                        lsp_completion_request_cursor != h.editor().cursor))
                {
                    lsp_completion_request_id = 0;
                    lsp_completion_empty_retries = 0;
                }
                if (lsp_completion.visible() and !lsp_completion.validAt(gen, h.editor().cursor)) {
                    lsp_completion.clear();
                    lsp_completion_request_id = 0;
                }
                // A single immutable-cache publication can enrich the current
                // response, never a dismissed, stale or unfocused popup.
                if (!python_modules_observed_ready and python_modules.status() == .ready) {
                    python_modules_observed_ready = true;
                    // owns_items survives an empty server response, but every
                    // dismissal releases it; late discovery cannot resurrect it.
                    if (completion_owned and lsp_completion.owns_items and
                        lsp_completion.generation == gen and lsp_completion.cursor == h.editor().cursor and
                        open_path != null and isPythonPath(open_path.?))
                    {
                        if (python_indent_mod.modulePrefix(c.doc, h.editor().cursor)) |start| {
                            const selected_label: ?[]const u8 = if (lsp_completion.selected > 0)
                                lsp_completion.selectedItem().?.label
                            else
                                null;
                            try lsp_completion.addModules(python_modules.names(), c.doc[start..h.editor().cursor]);
                            try lsp_completion.filterAndRank(c.doc[start..h.editor().cursor]);
                            // Existing matching labels remain owned through enrichment.
                            if (selected_label) |label| for (lsp_completion.items, 0..) |item, index| {
                                if (std.mem.eql(u8, item.label, label)) {
                                    lsp_completion.select(index);
                                    break;
                                }
                            };
                            lsp_completion_items = @max(lsp_completion_items, lsp_completion.items.len);
                        }
                    }
                }
                if (gen != lsp_synced_gen and gen != lsp_dirty_gen) {
                    lsp_dirty_gen = gen;
                    lsp_dirty_since_ns = frame_start;
                }
                if (lsp_phase == .ready and completion_owned) {
                    const current_display = h.display();
                    const cursor_line = current_display.cursor_line;
                    if (cursor_line < current_display.lines.len) {
                        const line = current_display.lines[cursor_line];
                        const cursor_col = @min(current_display.cursor_col, line.len);
                        const eligible = lsp_completion_mod.shouldAutoRequest(line, cursor_col);
                        if (!lsp_completion.visible() and
                            (lsp_completion_due_generation != gen or
                                lsp_completion_due_cursor != h.editor().cursor) and eligible)
                        {
                            if (lsp_completion_request_generation != gen or
                                lsp_completion_request_cursor != h.editor().cursor)
                            {
                                lsp_completion_empty_retries = 0;
                            }
                            lsp_completion_due_generation = gen;
                            lsp_completion_due_cursor = h.editor().cursor;
                            lsp_completion_due_ns = frame_start + lsp_completion_idle_ns;
                        } else if (!eligible) {
                            lsp_completion_due_generation = std.math.maxInt(u64);
                        }
                        const auto_due = !lsp_completion.visible() and eligible and
                            lsp_completion_due_generation == gen and
                            lsp_completion_due_cursor == h.editor().cursor and
                            frame_start >= lsp_completion_due_ns and
                            lsp_completion_suppress_generation != gen and
                            // Pyright acknowledges initialize before its
                            // first analysis pass is ready. Its first
                            // publishDiagnostics (including an empty list) is
                            // the non-blocking readiness signal that avoids an
                            // empty startup completion suppressing this seam.
                            (open_path == null or !isPythonPath(open_path.?) or c.latestDiagnostics() != null);
                        if ((manual_completion or auto_due) and lsp_completion_request_id == 0) {
                            // Completion needs the newest mirror before its
                            // position and textEdit ranges can be trusted. This
                            // one queued copy is on an input/idle deadline,
                            // never on a steady-state frame.
                            if (gen != lsp_synced_gen) {
                                const text = try h.editor().buffer.bytes(allocator);
                                defer allocator.free(text);
                                try c.changeDocument(text);
                                lsp_synced_gen = gen;
                            }
                            if (python_environment != null and open_path != null and isPythonPath(open_path.?) and
                                python_indent_mod.modulePrefix(c.doc, h.editor().cursor) != null)
                            {
                                python_modules.ensure();
                            }
                            lsp_completion_request_id = c.completion(h.editor().cursor) catch 0;
                            if (lsp_completion_request_id != 0) {
                                lsp_completion_requests += 1;
                                lsp_completion_request_generation = gen;
                                lsp_completion_request_cursor = h.editor().cursor;
                                lsp_completion_due_generation = std.math.maxInt(u64);
                            } else if (manual_completion) {
                                status_message = "completion request unavailable";
                            }
                        }
                    }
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
                        // point the client back at the real document after
                        // using the project-root marker for rootUri.
                        if (open_path) |path| {
                            const document_uri = fileUriFor(allocator, io, path) catch null;
                            if (document_uri) |owned_uri| {
                                defer allocator.free(owned_uri);
                                try c.setDocument(owned_uri, c.language_id);
                            }
                        }
                        const text = try h.editor().buffer.bytes(allocator);
                        defer allocator.free(text);
                        try c.openDocument(text);
                        lsp_synced_gen = gen;
                        lsp_phase = .ready;
                    } else if (resp.kind == .completion and
                        completionResponseCurrent(resp.id, lsp_completion_request_id, lsp_completion_request_generation, lsp_completion_request_cursor, gen, h.editor().cursor, completion_owned))
                    {
                        const items = resp.payload.completion;
                        lsp_completion_responses += 1;
                        resp.payload = .{ .completion = &.{} };
                        const current_display = h.display();
                        const cursor_line = current_display.cursor_line;
                        const line = current_display.lines[cursor_line];
                        const prefix_col = lsp_completion_mod.prefixStart(line, current_display.cursor_col);
                        const prefix_start = current_display.line_offsets[cursor_line] + prefix_col;
                        lsp_completion.adopt(items, gen, h.editor().cursor, prefix_start);
                        const module_context = open_path != null and isPythonPath(open_path.?) and
                            python_indent_mod.modulePrefix(c.doc, h.editor().cursor) != null;
                        if (module_context) try lsp_completion.addModules(
                            python_modules.names(),
                            line[prefix_col..current_display.cursor_col],
                        );
                        try lsp_completion.filterAndRank(line[prefix_col..current_display.cursor_col]);
                        lsp_completion_items = @max(lsp_completion_items, lsp_completion.items.len);
                        if (!lsp_completion.visible()) {
                            lsp_completion_empty_retries +|= 1;
                            if (lsp_completion_empty_retries >= 3) {
                                lsp_completion_suppress_generation = gen;
                            } else {
                                lsp_completion_due_generation = gen;
                                lsp_completion_due_cursor = h.editor().cursor;
                                lsp_completion_due_ns = frame_start + 250 * std.time.ns_per_ms;
                            }
                        } else {
                            lsp_completion_empty_retries = 0;
                        }
                        lsp_completion_request_id = 0;
                    } else if (resp.kind == .symbols and
                        resp.id == symbols_request_id and
                        symbols_request_generation == gen)
                    {
                        symbols_request_id = 0;
                        const symbols = resp.payload.symbols;
                        if (symbols.len == 0) {
                            status_message = "no symbols in this file";
                            continue;
                        }
                        symbol_offsets.clearRetainingCapacity();
                        try symbol_offsets.ensureTotalCapacity(allocator, symbols.len);
                        var entry_arena = std.heap.ArenaAllocator.init(allocator);
                        defer entry_arena.deinit();
                        var entries: std.ArrayList(picker_mod.Entry) = .empty;
                        defer entries.deinit(allocator);
                        for (symbols, 0..) |symbol, index| {
                            symbol_offsets.appendAssumeCapacity(lsp_mod.position.positionToByte(c.doc, &c.index, symbol.position));
                            const kind_name = lsp_mod.protocol.Symbol.kindName(symbol.kind);
                            const detail = if (symbol.container.len != 0)
                                try std.fmt.allocPrint(entry_arena.allocator(), "{s} in {s} :{d}", .{ kind_name, symbol.container, symbol.position.line + 1 })
                            else
                                try std.fmt.allocPrint(entry_arena.allocator(), "{s} :{d}", .{ kind_name, symbol.position.line + 1 });
                            try entries.append(allocator, .{ .text = symbol.name, .detail = detail, .id = @intCast(index) });
                        }
                        try picker.show(.symbols, entries.items);
                        status_message = "";
                    } else if (resp.kind == .references and
                        resp.id == references_request_id and
                        references_request_generation == gen)
                    {
                        for (reference_locations) |*location| location.deinit(allocator);
                        if (reference_locations.len != 0) allocator.free(reference_locations);
                        reference_locations = resp.payload.references;
                        resp.payload = .{ .references = &.{} };
                        references_request_id = 0;
                        if (reference_locations.len == 0) {
                            status_message = "no references found";
                            continue;
                        }
                        var entry_arena = std.heap.ArenaAllocator.init(allocator);
                        defer entry_arena.deinit();
                        var entries: std.ArrayList(picker_mod.Entry) = .empty;
                        defer entries.deinit(allocator);
                        for (reference_locations, 0..) |location, index| {
                            const decoded = filePathFromUri(entry_arena.allocator(), location.uri) catch null;
                            const path = decoded orelse location.uri;
                            const label = try std.fmt.allocPrint(
                                entry_arena.allocator(),
                                "{s}:{d}:{d}",
                                .{ path, location.range.start.line + 1, location.range.start.character + 1 },
                            );
                            try entries.append(allocator, .{ .text = label, .id = @intCast(index) });
                        }
                        try picker.show(.references, entries.items);
                        status_message = "references found — Enter opens one";
                    } else if (resp.kind == .definition and
                        resp.id == definition_request_id and
                        definition_request_generation == gen)
                    {
                        const target = firstDefinition(&resp.payload.definition) orelse {
                            status_message = "no definition found";
                            continue;
                        };
                        const target_path = filePathFromUri(allocator, target.uri) catch {
                            status_message = "definition URI is invalid";
                            continue;
                        } orelse {
                            status_message = "definition is not a local file";
                            continue;
                        };
                        defer allocator.free(target_path);
                        const target_uri = fileUriFor(allocator, io, target_path) catch {
                            status_message = "definition path is unavailable";
                            continue;
                        };
                        defer allocator.free(target_uri);
                        if (std.mem.eql(u8, c.documentUri(), target_uri)) {
                            const offset = lsp_mod.position.positionToByte(c.doc, &c.index, target.start);
                            try h.editor().cursorTo(offset);
                            h.editor().clearSelection();
                            follow_cursor = true;
                            jump_requested = true;
                            try h.refreshDisplay();
                            status_message = "definition found";
                            definition_request_id = 0;
                            continue;
                        }
                        defer if (edit_controller.active()) bindEditStaging(&staging, edit_tab_slot, active_tab_slot, &h, &buffers);
                        const outcome = try openFileInSession(.{
                            .allocator = allocator,
                            .io = io,
                            .path = target_path,
                            .harness = &h,
                            .highlight = &highlight,
                            .buffers = &buffers,
                            .extensions = &extensions,
                            .journal = &journal,
                            .unsaved = &unsaved,
                            .lsp = &lsp_client,
                            .lsp_lifecycle = lsp_lifecycle,
                            .navigation_mode = navigation_mode,
                            .lsp_language = &lsp_language,
                            .lsp_phase = &lsp_phase,
                            .read_only = &read_only,
                            .source_stamp = &source_stamp,
                            .open_path = &open_path,
                            .open_path_owned = &open_path_owned,
                            .active_preview = &active_preview,
                            .active_slot = &active_tab_slot,
                            .next_slot = &next_tab_slot,
                            .project_root = project_root,
                            .python_environment = if (python_environment) |*environment| environment else null,
                            .go_tools = &go_tooling,
                            .status_message = &status_message,
                        });
                        switch (outcome) {
                            .opened, .already_open => {
                                try buffer_history.visit(active_tab_slot);
                                const text = try h.editor().buffer.bytes(allocator);
                                defer allocator.free(text);
                                var index = try lsp_mod.position.LineIndex.init(allocator, text);
                                defer index.deinit();
                                const offset = lsp_mod.position.positionToByte(text, &index, target.start);
                                try h.editor().cursorTo(offset);
                                h.editor().clearSelection();
                                follow_cursor = true;
                                jump_requested = true;
                                try h.refreshDisplay();
                                definition_request_id = 0;
                                status_message = "definition found";
                                // Opening may retire c; never drain the old document again.
                                if (outcome == .opened) {
                                    if (edit_controller.active()) {
                                        edit_follow_output = false;
                                        edit_prompt_open = false;
                                        edit_prompt_layout = null;
                                        edit_input_preview = null;
                                        continue :frame;
                                    }
                                    break :lsp_sync;
                                }
                            },
                            .failed => status_message = "definition file could not be opened",
                        }
                    }
                }
                while (c.nextFailure()) |failure_const| {
                    var failure = failure_const;
                    defer failure.deinit(allocator);
                    if (failure.kind == .initialize) {
                        lsp_phase = .failed;
                    } else if (failure.kind == .definition and
                        failure.id == definition_request_id and
                        definition_request_generation == h.editor().history.generation())
                    {
                        status_message = switch (failure.reason) {
                            .timeout => "definition lookup timed out",
                            .cancelled => "definition lookup cancelled",
                            .server_error => "language server rejected definition lookup",
                            .no_document, .overloaded => "definition request unavailable",
                        };
                        definition_request_id = 0;
                    } else if (failure.kind == .completion and
                        failure.id == lsp_completion_request_id)
                    {
                        lsp_completion_request_id = 0;
                        if (manual_completion) status_message = "completion request failed";
                    } else if (failure.kind == .symbols and failure.id == symbols_request_id) {
                        status_message = switch (failure.reason) {
                            .timeout => "symbols request timed out",
                            .cancelled => "symbols request cancelled",
                            .server_error => "language server rejected the symbols request",
                            .no_document, .overloaded => "symbols request unavailable",
                        };
                        symbols_request_id = 0;
                    } else if (failure.kind == .references and
                        failure.id == references_request_id and
                        references_request_generation == h.editor().history.generation())
                    {
                        status_message = switch (failure.reason) {
                            .timeout => "references lookup timed out",
                            .cancelled => "references lookup cancelled",
                            .server_error => "language server rejected references lookup",
                            .no_document, .overloaded => "references request unavailable",
                        };
                        references_request_id = 0;
                    }
                }
                // Snapshot new diagnostics into render-ready byte spans over the
                // Client accepted URI/version (including versionless servers);
                // revisions distinguish newer publications for the same version.
                // The view still gates on silence and the mirrored generation.
                if (c.latestDiagnostics()) |d| {
                    if (diagnosticSnapshotChanged(d.version, c.doc_version, lsp_snapshot_version, c.diagnostics_revision, lsp_snapshot_revision) and
                        frame_start -| lsp_dirty_since_ns >= lsp_diagnostic_delay_ns)
                    {
                        const spans = try presentedDiagnosticSpans(allocator, c.doc, &c.index, d.items, if (open_path) |path| isPythonPath(path) else false);
                        freeDiagnosticSpans(allocator, diag_spans);
                        diag_spans = spans;
                        diag_gen = lsp_synced_gen;
                        diag_slot = active_tab_slot;
                        lsp_snapshot_version = d.version orelse c.doc_version;
                        lsp_snapshot_revision = c.diagnostics_revision;
                    }
                }
            } // server_alive
        }
        clearForeignDiagnosticSnapshot(
            allocator,
            active_tab_slot,
            navigation_mode == .lsp and lsp_client != null,
            &diag_slot,
            &diag_spans,
            &lsp_snapshot_version,
            &lsp_snapshot_revision,
        );

        const document_has_focus = !document_visual and (!notebook_canvas.enabled or (notebook_canvas.count != 0 and !notebook_canvas.hidden(display.cursor_line))) and documentFocused(.{
            .pane_kind = pane_tree.activeKind(),
            .terminal = terminal.isFocused(),
            .tree_visible = treeShown(pane_tree, &file_tree),
            .tree = file_tree.focused,
            .picker = picker.open,
            .find = find.isOpen(),
            .remote_prompt = remote_connect_prompt.kind != null,
            .create_prompt = create_prompt.kind != null,
            .agent_prompt = agent_prompt_open,
            .edit_prompt = edit_prompt_open,
            .close_prompt = close_prompt_open,
            .language_prompt = language_prompt_open,
        });
        // A find ends when the tree loses keyboard focus.
        if (!file_tree.focused or !treeShown(pane_tree, &file_tree)) tree_find_len = 0;
        const sidebar_running = treeShown(pane_tree, &file_tree) and file_tree.focused and
            !terminal.isFocused() and !picker.open and !find.isOpen() and
            remote_connect_prompt.kind == null and create_prompt.kind == null and
            !agent_prompt_open and !close_prompt_open and !language_prompt_open;

        const tree_row_h = tree_style.rowHeight(paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px));
        const scroll_animation_dt = scrollAnimationDeltaSeconds(animation_dt, new_wheel_motion, vsync_hz);
        const tree_list = treeListRect(px_size, chrome_layout_font_px, metrics_shown, if (terminal.isVisible()) terminal_height_px else 0, file_tree_width_px, paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px));
        workspace_slots[active_workspace].tree_scroll.clamp(@as(f32, @floatFromInt(file_tree.visibleChildCount())) * tree_row_h, tree_list.h);
        workspace_slots[active_workspace].tree_scroll.step(scroll_animation_dt);
        const chat_row_h = lineHeight(paneLayoutFontPx(&workspace_slots[active_workspace], .chat, initial_font_px));
        workspace_slots[active_workspace].chat_scroll.clamp(@as(f32, @floatFromInt(chatRowCount(&agent, chatColumns(paneFontPx(&workspace_slots[active_workspace], .chat, initial_font_px), chat_width_px)))) * chat_row_h, @max(0, content_h_px - if (agent_prompt_open) chat_row_h + 6 else @as(f32, 0)));
        workspace_slots[active_workspace].chat_scroll.step(scroll_animation_dt);
        if (terminalShown(pane_tree, &terminal)) if (terminal.activeTab()) |tab| {
            const row_h = lineHeight(paneLayoutFontPx(&workspace_slots[active_workspace], .terminal, initial_font_px));
            tab.scroll.clamp(@as(f32, @floatFromInt(tab.scrollbackLineCount())) * row_h, terminalOutputHeight(terminal_height_px));
            tab.scroll.step(scroll_animation_dt);
        };
        const document_now = presentedDocumentId(active_tab_slot, open_path);
        if (document_now != presented_document) {
            presented_document = document_now;
            hover_word_len = 0;
            document_x_spring.snap(h.editor().document_scroll_x);
            document_spring.snap(h.editor().document_scroll);
            scroll_spring.snap(scroll_y_target);
            scroll_x_spring.snap(scroll_x_target_px);
            cursor_x_spring.snap(cursor_x_target);
            cursor_y_spring.snap(cursor_y_target);
        }
        document_x_spring.retarget(h.editor().document_scroll_x);
        document_x_spring.step(scroll_animation_dt);
        document_spring.retarget(h.editor().document_scroll);
        document_spring.step(scroll_animation_dt);
        scroll_spring.retarget(scroll_y_target);
        // While the keyboard scrolls the view, the caret's vertical spring
        // matches it so the caret stays on its line as the text glides.
        cursor_y_spring.angular_frequency = if (!scroll_spring.atRest() and scroll_spring.angular_frequency == keyboard_scroll_omega)
            keyboard_scroll_omega
        else
            caret_omega;
        cursor_x_spring.retarget(cursor_x_target);
        cursor_y_spring.retarget(cursor_y_target);
        scroll_spring.step(scroll_animation_dt);
        scroll_x_spring.retarget(scroll_x_target_px);
        scroll_x_spring.step(scroll_animation_dt);
        cursor_x_spring.step(animation_dt);
        cursor_y_spring.step(animation_dt);
        animator.step(animation_dt);
        ghost.step(animation_dt);
        // A scheme result is anchored to the document generation it was
        // evaluated against; any transaction drops it (compare, never assume).
        if (scheme_result) |r| {
            if (r.generation != h.editor().history.generation()) {
                allocator.free(r.text);
                scheme_result = null;
            }
        }
        if (clojure_result) |r| {
            if (r.generation != h.editor().history.generation()) {
                allocator.free(r.text);
                clojure_result = null;
            }
        }
        scheme_result_spring.step(animation_dt);
        if (notebook_canvas.enabled) notebook_canvas.step(animation_dt, if (notebook_session.pending) |pending| pending.index else null);
        notebook_output_spring.retarget(notebook_output_scroll);
        notebook_output_x_spring.retarget(notebook_output_scroll_x);
        notebook_output_spring.step(animation_dt);
        notebook_output_x_spring.step(animation_dt);
        clojure_result_spring.step(animation_dt);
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
        if (modal.mode != .visual_block) {
            visual_blocks = &.{};
            visual_block_anchor = null;
        }
        while (desktop_launcher.poll()) |result| {
            if (result.action == .delete) {
                status_message = if (result.ok) "Moved to Trash" else "Could not move to Trash — item retained; check Trash support and permissions";
                if (result.ok) file_tree.revision +%= 1;
            } else status_message = if (result.ok) "Folder opened" else "Could not open folder — check your file manager or terminal installation";
        }
        if (!treeShown(pane_tree, &file_tree) or picker.open or close_prompt_open or language_prompt_open or create_prompt.kind != null or remote_connect_prompt.kind != null) tree_context.close();
        const workspace_snapshot = agent_workspace.snapshot();
        const edit_model_name: []const u8 = if (ai_model.len != 0)
            ai_model
        else if (model_count > 0)
            model_names[0][0..model_name_lens[0]]
        else
            "default";
        const workspace_selected_sequence = if (workspace_snapshot.selected_entry) |entry| entry.sequence else 0;
        var state_scan_status_buf: [64]u8 = undefined;
        const hl_tokens_snapshot = if (edit_input_preview != null) edit_tokens else highlight.tokens() orelse &.{};
        // Event/async producers above can replace a toast after pre-input sync.
        syncToastLifecycle(&status_message, &status_seen, &status_deadline_ns, &status_select_drag, &status_copied, &status_selection_start, &status_selection_end, frame_start);
        const source_state_fingerprint = stateFingerprint(.{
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
            .visual_blocks = visual_blocks,
            .window_width = px_size[0],
            .window_height = px_size[1],
            .layout_font_px = layout_font_px,
            .zoom_bits = @bitCast(options.zoom),
            .pane_font_px = workspace_slots[active_workspace].pane_font_px,
            .chrome_font_px = workspace_slots[active_workspace].chrome_font_px,
            .scroll_value_bits = @bitCast(scroll_spring.value),
            .scroll_target_bits = @bitCast(scroll_spring.target),
            .cursor_x_value_bits = @bitCast(cursor_x_spring.value),
            .cursor_x_target_bits = @bitCast(cursor_x_spring.target),
            .cursor_y_value_bits = @bitCast(cursor_y_spring.value),
            .cursor_y_target_bits = @bitCast(cursor_y_spring.target),
            .blink_visible = blink_visible_now,
            .document_focused = document_has_focus,
            .composition = platform.composition().text,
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
            .lsp_snapshot_revision = lsp_snapshot_revision,
            .lsp_completion_revision = lsp_completion.revision,
            .picker_open = picker.open,
            .picker_kind = picker.kind,
            .picker_selected = picker.selected,
            .picker_hovered = if (picker.hovered) |hovered| hovered + 1 else 0,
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
            .close_prompt_open = close_prompt_open,
            .close_prompt_choice = close_prompt_choice,
            .close_prompt_kind = close_prompt_kind,
            .language_prompt_open = language_prompt_open,
            .language_prompt_choice = language_prompt_choice,
            .language_prompt_name = language_prompt_name_buf[0..language_prompt_name_len],
            .edit_prompt_open = edit_prompt_open,
            .edit_prompt_text = if (edit_model_custom) model_prompt.text() else edit_prompt.text(),
            .edit_prompt_cursor = if (edit_model_custom) model_prompt.cursor else edit_prompt.cursor,
            .edit_model_name = edit_model_name,
            .edit_model_choices = model_count,
            .edit_model_menu = edit_model_menu,
            .edit_model_custom = edit_model_custom,
            .chat_visible = notebook_chat_visible,
            .agent_prompt_open = agent_prompt_open,
            .agent_prompt_text = if (agent_prompt_open) agent.prompt() else "",
            .agent_prompt_cursor = if (agent_prompt_open) agent.promptCursor() else 0,
            .language_install_active = language_support.installing(),
            .language_install_name = language_support.activeLanguage() orelse "",
            .pane_count = pane_tree.paneCount(),
            .pane_active_id = pane_tree.activeId(),
            .pane_active_kind = pane_tree.activeKind(),
            .pane_fullscreen = pane_tree.isFullscreen(),
            .tree_selected = file_tree.selectedId() orelse 0,
            .tree_focused = file_tree.focused,
            .tree_hovered = if (file_tree.hovered_row) |hovered| hovered + 1 else 0,
            .tree_control_hovered = tree_control_hovered,
            .tree_context_revision = tree_context.revision,
            .tree_generation = file_tree.revision,
            .tree_loading = tree_refresh_active,
            .tree_visible = file_tree.isVisible(),
            .tree_view_path = tree_history.current(),
            .tree_history_index = tree_history.index,
            .tree_history_len = tree_history.paths.items.len,
            .tree_scan_generation = tree_scan.generation,
            .tree_width_px = file_tree_width_px,
            .tree_width_manual = workspace_slots[active_workspace].tree_width_manual,
            .terminal_height_px = terminal_height_px,
            .chat_width_px = chat_width_px,
            .terminal_visible = terminal.isVisible(),
            .terminal_focused = terminal.isFocused(),
            .terminal_active_tab = terminal.activeTabId() orelse 0,
            .terminal_tab_count = terminal.tabCount(),
            .terminal_scrollback_generation = if (terminal.activeTab()) |tab| tab.scrollbackGeneration() else 0,
            .active_workspace = active_workspace,
            .navigation_mode = navigation_mode,
            .agent_phase = agent.phase(),
            .agent_surface = agent.surface(),
            .agent_request_id = agent.activeRequestId() orelse 0,
            .agent_stream_len = agent.streamedText().len,
            .agent_history_count = agent.historyCount(),
            .agent_history_bytes = agent.historyBytes(),
            .clojure_alpha_bits = if (clojure_result != null) @bitCast(clojure_result_spring.value) else 0,
            .clojure_result_line = if (clojure_result) |result| result.line else 0,
            .clojure_result_ok = if (clojure_result) |result| result.ok else false,
            .clojure_result_text = if (clojure_result) |result| result.text else "",
            .workspace_phase = if (workspace_snapshot.request) |request| request.phase else .idle,
            .workspace_surface = if (workspace_snapshot.request) |request| request.surface else null,
            .workspace_request_id = if (workspace_snapshot.request) |request| request.id else 0,
            .workspace_timeline_count = workspace_snapshot.timeline_count,
            .workspace_timeline_index = workspace_snapshot.timeline_index,
            .workspace_selected_sequence = workspace_selected_sequence,
            .workspace_context_root = workspace_snapshot.context.root,
            .workspace_context_files = workspace_snapshot.context.cache_files,
            .workspace_context_bytes = workspace_snapshot.context.cache_bytes,
            .workspace_prompt_len = workspace_snapshot.prompt_len,
            .workspace_stream_len = workspace_snapshot.stream_len,
            .scheme_alpha_bits = if (scheme_result != null) @bitCast(scheme_result_spring.value) else 0,
            .scheme_result_line = if (scheme_result) |result| result.line else 0,
            .scheme_result_ok = if (scheme_result) |result| result.ok else false,
            .scheme_result_text = if (scheme_result) |result| result.text else "",
            .notebook_revision = notebook_session.revision,
            .notebook_cache_generation = if (notebook_result) |result| result.generation else 0,
            .notebook_canvas_fingerprint = if (notebook_canvas.enabled) notebook_canvas.fingerprint() else 0,
            .notebook_scroll_bits = @bitCast(notebook_output_spring.value),
            .notebook_scroll_x_bits = @bitCast(notebook_output_x_spring.value),
            .remote_prompt_kind = remote_connect_prompt.kind,
            .remote_prompt_text = remote_connect_prompt.text(),
            .remote_prompt_failed = remote_connect_prompt.failed,
            .create_prompt_kind = create_prompt.kind,
            .create_prompt_text = create_prompt.text(),
            .create_prompt_cursor = create_prompt.cursor,
            .create_prompt_failed = create_prompt.failed,
            .open_path = open_path orelse "",
            .status_message = status_message,
            .status_copied = status_copied,
            .unsaved = unsaved,
            .read_only = read_only,
            .journal_present = journal != null,
            .source_stamp = source_stamp,
        });
        const document_fields = [8]u64{ @as(u32, @bitCast(document_x_spring.value)), @as(u32, @bitCast(h.editor().document_scroll_x)), @intFromBool(document_visual), @as(u32, @bitCast(document_spring.value)), @as(u32, @bitCast(document_spring.target)), h.editor().pdf_page, @as(u32, @bitCast(h.editor().pdf_zoom)), if (document_result) |result| result.id else 0 };
        const surface_fields = [6]u32{
            @bitCast(workspace_slots[active_workspace].tree_scroll.spring.value),     @bitCast(workspace_slots[active_workspace].tree_scroll.spring.target),
            @bitCast(workspace_slots[active_workspace].chat_scroll.spring.value),     @bitCast(workspace_slots[active_workspace].chat_scroll.spring.target),
            if (terminal.activeTab()) |tab| @bitCast(tab.scroll.spring.value) else 0, if (terminal.activeTab()) |tab| @bitCast(tab.scroll.spring.target) else 0,
        };
        const state_fingerprint = source_state_fingerprint ^ std.hash.Wyhash.hash(0, std.mem.asBytes(&document_fields)) ^ std.hash.Wyhash.hash(1, std.mem.asBytes(&surface_fields)) ^
            std.hash.Wyhash.hash(2, hover_word_buf[0..hover_word_len]) ^
            std.hash.Wyhash.hash(4, std.mem.asBytes(&[2]u32{ @bitCast(scroll_x_spring.value), @bitCast(scroll_x_spring.target) })) ^
            (if (jump_flash_ns != 0) std.hash.Wyhash.hash(5, std.mem.asBytes(&[2]u64{ jump_flash_line, (frame_start -| jump_flash_ns) / (8 * std.time.ns_per_ms) })) else 0) ^
            (if (grammar_card_shown) std.hash.Wyhash.hash(3, std.mem.asBytes(&[3]u64{
                grammar_card_stage,
                @as(u32, @bitCast(grammar_card_spring.value)),
                frame_start / grammar_spinner_step_ns,
            })) else 0) ^
            (if (edit_loading != null and edit_dock != null) std.hash.Wyhash.hash(7, std.mem.asBytes(&[2]u64{
                frame_start / grammar_spinner_step_ns,
                std.hash.Wyhash.hash(0, edit_loading.?),
            })) else 0) ^
            (if (language_support.installing()) std.hash.Wyhash.hash(6, std.mem.asBytes(&[1]u64{
                frame_start / grammar_spinner_step_ns,
            })) else 0);

        // While a streamed edit animates, its per-run scale springs step
        // below the summary's reach; the gate stands down until the
        // controller settles instead of fingerprinting every run.
        const edit_animating = edit_here and !edit_controller.settled();
        const edit_polling = edit_requested or edit_pending_ready or
            (edit_prompt_open and ai_client != null and !ai_client.?.ready and ai_client.?.server_alive) or
            (edit_controller.active() and (edit_refinement_id != null or
                (edit_here and (!edit_controller.reviewing() or highlight.previewPending())) or !edit_controller.terminal));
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
                caret_blink and (document_has_focus or edit_prompt_open or terminal.isFocused() or remote_connect_prompt.kind != null),
            );
            if (lsp_lifecycle.pending or tree_refresh_active or document_worker.busy or notebook_worker.busy or notebook_session.busy()) platform.idle_wait_ms = @min(platform.idle_wait_ms, 16);
            if (edit_polling) platform.idle_wait_ms = @min(platform.idle_wait_ms, 16);
            // The install card's spinner and bar and a jump's fading
            // highlight keep animating.
            if (grammar_card_shown or language_support.installing() or jump_flash_ns != 0) platform.idle_wait_ms = @min(platform.idle_wait_ms, 16);
            // Wake when a resting pointer's hover delay elapses.
            if (hover_moved and nowNs(io) -| hover_since_ns < hover_delay_ns)
                platform.idle_wait_ms = @min(platform.idle_wait_ms, (hover_delay_ns - (nowNs(io) -| hover_since_ns)) / std.time.ns_per_ms + 1);
            continue;
        }

        const visible: LineRange = if (notebook_canvas.enabled) block: {
            const rows = notebook_canvas.visible(scroll_spring.value, doc_lines.len);
            break :block .{ .first = rows.first, .count = rows.count };
        } else review_rows.visibleLines(visibleLineRange(scroll_spring.value, review_rows.rowCount(doc_lines.len), content_h_px, line_h_px));
        const chrome_line_h_px = lineHeight(chrome_layout_font_px);
        const tabs_top = document_top - chrome_line_h_px;
        font.setPixelHeight(@floatFromInt(chrome_layout_font_px));
        batcher.quad(
            .{ .x = document_left, .y = tabs_top, .w = @as(f32, @floatFromInt(px_size[0])) - document_left, .h = chrome_line_h_px },
            status_bar_color,
        );
        const viewport_right: f32 = if (document_kind == .source) @floatFromInt(px_size[0]) else documentControlRect(@floatFromInt(px_size[0]), content_top_px, chrome_layout_font_px, document_kind).x - 8;
        const tab_baseline = tabs_top + baselineOffset(chrome_layout_font_px);
        var tab_x = document_left + top_tab_gap_px;
        const cell_px = topTabCellPx(chrome_layout_font_px);
        const active_tab_name = if (open_path) |path| std.fs.path.basename(path) else "[scratch]";
        var inactive_index: usize = 0;
        var drawn_tabs: usize = 0;
        var active_drawn = false;
        const total_tabs = buffers.items.items.len + 1;
        while (drawn_tabs < total_tabs) : (drawn_tabs += 1) {
            const draw_active = !active_drawn and
                (inactive_index >= buffers.items.items.len or
                    active_tab_slot < buffers.items.items[inactive_index].tab_slot);
            if (!draw_active and !bufferInWorkspace(&workspace_buffers, buffers.items.items[inactive_index].tab_slot, active_workspace)) {
                inactive_index += 1;
                continue;
            }
            const name = if (draw_active)
                active_tab_name
            else if (buffers.items.items[inactive_index].path) |path|
                std.fs.path.basename(path)
            else
                "[scratch]";
            const width = topTabWidthPx(name, chrome_layout_font_px);
            const more_after = drawn_tabs + 1 < total_tabs;
            const right_reserve: f32 = if (more_after) 28 else top_tab_gap_px;
            if (tab_x + width > viewport_right - right_reserve) {
                if (viewport_right - 20 > content_left) {
                    _ = try drawText(arena, &batcher, &font, "…", viewport_right - 20, tab_baseline, picker_detail_color);
                }
                break;
            }
            const truncated = @as(f32, @floatFromInt(name.len)) * cell_px +
                2 * top_tab_text_inset_px > top_tab_max_width_px;
            if (draw_active) {
                batcher.quad(.{ .x = tab_x, .y = tabs_top + 2, .w = width, .h = chrome_line_h_px - 4 }, picker_selected_color);
                batcher.quad(.{ .x = tab_x, .y = tabs_top + chrome_line_h_px - 2, .w = width, .h = 2 }, cursor_color);
            } else {
                batcher.quad(.{ .x = tab_x, .y = tabs_top + 2, .w = width, .h = chrome_line_h_px - 4 }, picker_panel_color);
                batcher.quad(.{ .x = tab_x + width - 1, .y = tabs_top + 4, .w = 1, .h = chrome_line_h_px - 8 }, picker_border_color);
            }
            const tab_modified = if (draw_active)
                unsaved
            else
                buffers.items.items[inactive_index].modified;
            const tab_color = if (draw_active)
                cursor_color
            else if (tab_modified)
                status_modified_color
            else
                text_color;
            if (truncated) {
                batcher.pushScissor(.{
                    .x = tab_x + top_tab_text_inset_px,
                    .y = tabs_top,
                    .w = width - 2 * top_tab_text_inset_px - cell_px,
                    .h = chrome_line_h_px,
                });
                _ = try drawText(arena, &batcher, &font, name, tab_x + top_tab_text_inset_px, tab_baseline, tab_color);
                batcher.popScissor();
                _ = try drawText(arena, &batcher, &font, "…", tab_x + width - top_tab_text_inset_px - cell_px, tab_baseline, tab_color);
            } else {
                _ = try drawText(arena, &batcher, &font, name, tab_x + top_tab_text_inset_px, tab_baseline, tab_color);
            }
            tab_x += width + top_tab_gap_px;
            if (draw_active) {
                active_drawn = true;
            } else {
                inactive_index += 1;
            }
        }
        const doc_control = documentControlRect(@floatFromInt(px_size[0]), content_top_px, chrome_layout_font_px, document_kind);
        if (document_kind != .source) {
            batcher.quad(doc_control, .{ 39, 50, 68, 255 });
            if (document_kind == .markdown) {
                const raw_width = doc_control.w * 0.4;
                const preview = h.editor().markdown_preview;
                batcher.quad(.{
                    .x = doc_control.x + (if (preview) raw_width else @as(f32, 0)),
                    .y = doc_control.y,
                    .w = if (preview) doc_control.w - raw_width else raw_width,
                    .h = doc_control.h,
                }, .{ 60, 85, 120, 255 });
                batcher.quad(.{ .x = doc_control.x + raw_width, .y = doc_control.y + 4, .w = 1, .h = doc_control.h - 8 }, .{ 90, 105, 125, 255 });
                _ = try drawText(arena, &batcher, &font, "Raw", doc_control.x + 8, doc_control.y + baselineOffset(chrome_layout_font_px), if (preview) .{ 155, 165, 180, 255 } else cursor_color);
                _ = try drawText(arena, &batcher, &font, "Preview", doc_control.x + raw_width + 8, doc_control.y + baselineOffset(chrome_layout_font_px), if (preview) cursor_color else .{ 155, 165, 180, 255 });
            } else {
                const cell = doc_control.w / 5;
                var label_buf: [32]u8 = undefined;
                const labels = [5][]const u8{ "‹", "−", std.fmt.bufPrint(&label_buf, "{d}/{d}", .{ h.editor().pdf_page, h.editor().pdf_pages }) catch "PDF", "+", "›" };
                for (labels, 0..) |label, i| _ = try drawText(arena, &batcher, &font, label, doc_control.x + @as(f32, @floatFromInt(i)) * cell + 8, doc_control.y + baselineOffset(chrome_layout_font_px), cursor_color);
            }
        }
        font.setPixelHeight(editor_font_px);
        const notebook_chat_shown = chatShown(pane_tree, workspace_slots[active_workspace].chat_visible);
        const notebook_rect: ?batcher_mod.Rect = if (notebook_canvas.enabled) null else if (notebook_result) |result|
            if (result.buffer_id == notebookBufferId(active_tab_slot, open_path) and result.generation == display.generation and
                (result.notebook or notebook_mod.isNotebook(open_path) or notebook_session.client != null))
                notebookOutputRect(@as(f32, @floatFromInt(px_size[0])) - if (notebook_chat_shown) chat_width_px else 0, content_left, content_top_px, content_h_px)
            else
                null
        else
            null;
        if (notebook_canvas.enabled) try notebook_canvas_mod.draw(notebook_canvas, arena, &batcher, &font, notebook_cache, scroll_spring.value, editor_font_px, if (notebook_session.pending) |pending| pending.index else null, documentFocused(.{ .pane_kind = pane_tree.activeKind(), .terminal = terminal.focused, .tree_visible = file_tree.isVisible(), .tree = file_tree.focused, .picker = picker.open, .find = find.isOpen(), .remote_prompt = remote_connect_prompt.kind != null, .create_prompt = create_prompt.kind != null, .agent_prompt = agent_prompt_open, .edit_prompt = edit_prompt_open, .close_prompt = close_prompt_open, .language_prompt = language_prompt_open }));
        // Source text scrolled sideways starts left of its area; the gutter
        // is drawn first, outside the text clip, so text never covers it.
        const text_left = if (notebook_canvas.enabled) content_left else content_left - scroll_x_spring.value;
        if (line_gutter_px > 0 and !notebook_canvas.enabled) {
            const digit_w = (try font.glyph('0')).advance;
            for (visible.first..visible.first + visible.count) |line_index| {
                // Right-aligned against the gap before the text; the
                // caret's line reads brighter so it can be found at a glance.
                var number_buf: [24]u8 = undefined;
                const number = std.fmt.bufPrint(&number_buf, "{d}", .{line_index + 1}) catch "";
                const number_x = content_left - 2 * digit_w - @as(f32, @floatFromInt(number.len)) * digit_w;
                const line_top = lineTopAt(content_top_px, review_rows.rowForLine(line_index), scroll_spring.value, layout_font_px);
                _ = try drawText(arena, &batcher, &font, number, number_x, line_top + baselineOffset(layout_font_px), if (line_index == cursor_display_line) status_text_color else line_number_color);
            }
        }
        batcher.pushScissor(.{
            .x = if (notebook_canvas.enabled or scroll_x_spring.value > 0) content_left else 0,
            .y = content_top_px,
            // Stop text 12px short of the AI pane so it never runs into the divider.
            .w = if (notebook_canvas.enabled) notebook_canvas.textWidth() else if (notebook_rect) |rect| rect.x else @as(f32, @floatFromInt(px_size[0])) - if (notebook_chat_shown) chat_width_px + 12 else 0,
            .h = content_h_px,
        });

        // Animated spans are read into stack arrays, so animation adds no
        // allocation at all to the frame path (perf rule #2). With no live
        // span every line passes an empty slice, which `layoutRun` shapes
        // exactly like the static `layoutLine` path.
        //
        const hl_tokens: []const highlight_mod.TokenSpan =
            if (edit_input_preview != null or (staged_window == null and ghost_window == null)) hl_tokens_snapshot else &.{};
        // Byte offset of the first visible line (display lines are
        // consecutive; each line's text excludes its '\n').
        var doc_line_start: usize = 0;
        for (doc_lines[0..visible.first]) |l| doc_line_start += l.len + 1;
        var drew_diag = false;
        var line_spans: [anim_mod.max_spans]anim_mod.Span = undefined;
        var shaped_spans: [anim_mod.max_spans]shape.Span = undefined;
        var visual_block_index: usize = 0;
        const syntax_spans = highlight.syntax(display.generation);
        const server_spans = if (diag_gen == display.generation) diag_spans else &.{};
        var visible_diagnostics: std.ArrayList(DiagSpan) = .empty;
        try visible_diagnostics.appendSlice(arena, server_spans);
        if (open_path != null and isPythonPath(open_path.?)) {
            for (syntax_spans) |span| {
                if (span.kind != .error_node and span.kind != .missing) continue;
                if (notebook_result) |*result| {
                    if (result.buffer_id == notebookBufferId(active_tab_slot, open_path) and result.generation == display.generation and !result.native(span.start)) continue;
                }
                try visible_diagnostics.append(arena, .{ .start = span.start, .end = span.end, .severity = 1 });
            }
        }
        if (!document_visual) {
            for (doc_lines[visible.first..][0..visible.count], visible.first..) |full_line, line_index| {
                const prefix_len = if (notebook_canvas.enabled) notebook_canvas.prefix(line_index, full_line) else 0;
                const line_start = doc_line_start + prefix_len;
                doc_line_start += full_line.len + 1;
                if (notebook_canvas.enabled and notebook_canvas.hidden(line_index)) continue;
                const line = full_line[prefix_len..];
                const rendered_line_top = content_top_px + (if (notebook_canvas.enabled) notebook_canvas.lineY(line_index) else @as(f32, @floatFromInt(review_rows.rowForLine(line_index))) * line_h_px) - scroll_spring.value;
                const baseline = rendered_line_top + baselineOffset(layout_font_px);
                const cps = try shape.decode(arena, line);
                // Per-codepoint syntax kinds for this line (frame-arena owned).
                const kinds = try highlight_mod.lineKinds(arena, hl_tokens, line, line_start);
                // Animated spans come from the live controller while its edit
                // renders (keyed springs, one per revealed codepoint plus one per
                // doomed run); otherwise from the scripted-demo animator.
                const span_count = if (edit_here)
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
                    text_left,
                    baseline,
                );
                // A jump's landing line, briefly lit behind its text.
                if (jump_flash_ns != 0 and line_index == jump_flash_line) {
                    const alpha = jumpFlashAlpha(frame_start -| jump_flash_ns);
                    const accent = tree_style.accent;
                    batcher.quad(.{ .x = content_left - 6, .y = rendered_line_top, .w = @as(f32, @floatFromInt(px_size[0])) - content_left + 6, .h = line_h_px }, .{ accent[0], accent[1], accent[2], @intFromFloat(70 * alpha) });
                }
                // Every visible whole-word occurrence of the hovered word.
                if (hover_word_len != 0) {
                    const word = hover_word_buf[0..hover_word_len];
                    var from: usize = 0;
                    while (nextWholeWord(line, word, from)) |at| : (from = at + word.len) {
                        const x0 = text_left + (shape.runWidth(&font, cps[0..codepointIndexOf(line, at)], &.{}) catch 0);
                        const x1 = text_left + (shape.runWidth(&font, cps[0..codepointIndexOf(line, at + word.len)], &.{}) catch 0);
                        if (x1 > x0) batcher.quad(.{ .x = x0, .y = rendered_line_top, .w = x1 - x0, .h = line_h_px }, hover_match_color);
                    }
                }
                // Selection highlight, drawn before this line's glyphs so the
                // text keeps its own colours on top of it. The selection is a
                // byte range over the whole document; this is its intersection
                // with the line, in pen coordinates.
                // The modal engine's range when one is live, otherwise the raw
                // anchor↔cursor span the editor holds.
                const active_selection: ?modal_mod.Effect.Range = if (visual_blocks.len != 0)
                    null
                else
                    (visual_span orelse
                        (if (display.selection) |raw|
                            modal_mod.Effect.Range{ .start = raw.start, .end = raw.end }
                        else
                            null));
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
                        const x0 = text_left + (shape.runWidth(&font, cps[0..first_cp], &.{}) catch 0);
                        var x1 = text_left + (shape.runWidth(&font, cps[0..last_cp], &.{}) catch 0);
                        if (selection.end > line_end_byte) {
                            if (font.glyph(' ')) |space| {
                                x1 += space.advance;
                            } else |_| {}
                        }
                        if (x1 > x0) batcher.quad(
                            .{
                                .x = x0,
                                .y = rendered_line_top,
                                .w = x1 - x0,
                                .h = line_h_px,
                            },
                            selection_color,
                        );
                    }
                }
                if (visual_blocks.len != 0) {
                    while (visual_block_index < visual_blocks.len and
                        visual_blocks[visual_block_index].end <= line_start) : (visual_block_index += 1)
                    {}
                    if (visual_block_index < visual_blocks.len) {
                        const selection = visual_blocks[visual_block_index];
                        const line_end_byte = line_start + line.len;
                        const first_cp = codepointIndexOf(line, selection.start -| line_start);
                        const last_cp = codepointIndexOf(line, @min(selection.end, line_end_byte) -| line_start);
                        const x0 = text_left + (shape.runWidth(&font, cps[0..first_cp], &.{}) catch 0);
                        const x1 = text_left + (shape.runWidth(&font, cps[0..last_cp], &.{}) catch 0);
                        if (x1 > x0) batcher.quad(
                            .{
                                .x = x0,
                                .y = rendered_line_top,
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
                    const review_decision = if (edit_here) edit_controller.decisionAt(absolute_byte) else null;
                    const is_staged = !(edit_here and edit_controller.reviewing()) and
                        i >= staged_cps.first and i - staged_cps.first < staged_cps.count;
                    const is_ghost = i >= ghost_cps.first and
                        i - ghost_cps.first < ghost_cps.count;
                    const effective_alpha = p.alpha * (if (is_ghost) ghost.opacity.value else 1.0);
                    if (!glyphVisible(p.scale_x, p.glyph.width, effective_alpha)) continue;
                    const syntax_color = if (i < kinds.len and kinds[i] != .none) tokenColor(kinds[i]) else null;
                    const base_color: [4]u8 = syntax_color orelse if (review_decision) |decision|
                        switch (decision) {
                            .unresolved => staged_color,
                            .accepted => .{ 0x89, 0xCA, 0x78, 255 },
                            .rejected => text_color,
                        }
                    else if (is_staged)
                        staged_color
                    else if (is_ghost)
                        ghost_color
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
                if (staged_window == null and ghost_window == null) {
                    // Paint errors last, regardless of the server's publication
                    // order: an overlapping warning must never hide a red error.
                    for ([_]u8{ 3, 2, 1 }) |severity| {
                        for (visible_diagnostics.items) |span| {
                            if (@min(@max(span.severity, 1), 3) != severity) continue;
                            if (span.start == span.end) {
                                if (!diagnosticPointOnLine(span.start, line_start, line.len)) continue;
                                const cp = cpIndexAtByte(line, span.start - line_start);
                                const x = if (cp < placed.len)
                                    placed[cp].x - placed[cp].glyph.bearing_x * placed[cp].scale_x
                                else if (placed.len > 0) blk: {
                                    const last = placed[placed.len - 1];
                                    break :blk last.x + (last.glyph.advance - last.glyph.bearing_x) * last.scale_x;
                                } else text_left;
                                batcher.quad(.{ .x = x, .y = rendered_line_top + line_h_px - 3, .w = @max(6, (try font.glyph(' ')).advance), .h = 2 }, severityColor(span.severity));
                                drew_diag = true;
                                continue;
                            }
                            if (span.end <= line_start or span.start >= line_start + line.len) continue;
                            const local_start = if (span.start > line_start) span.start - line_start else 0;
                            const local_end = @min(span.end -| line_start, line.len);
                            const cp0 = cpIndexAtByte(line, local_start);
                            const cp1 = cpIndexAtByte(line, local_end);
                            if (cp0 >= placed.len) continue;
                            const last = @min(@max(cp1, cp0 + 1), placed.len);
                            const first_glyph = placed[cp0];
                            const x0 = first_glyph.x - first_glyph.glyph.bearing_x * first_glyph.scale_x;
                            const end_glyph = placed[last - 1];
                            const x1 = end_glyph.x + (end_glyph.glyph.advance - end_glyph.glyph.bearing_x) * end_glyph.scale_x;
                            batcher.quad(
                                .{
                                    .x = x0,
                                    .y = rendered_line_top + line_h_px - 3,
                                    .w = @max(cursor_width_px, x1 - x0),
                                    .h = 2,
                                },
                                severityColor(span.severity),
                            );
                            drew_diag = true;
                        }
                    }
                    // Explanations live in the unused right side of the line,
                    // without covering source or changing caret geometry.
                    const evaluation_on_line = (if (scheme_result) |result| result.line == line_index and result.text.len != 0 else false) or
                        (if (clojure_result) |result| result.line == line_index and result.text.len != 0 else false);
                    if (if (evaluation_on_line) null else diagnosticNoteOnLine(server_spans, line_start, line.len)) |note| {
                        const scissor = batcher.activeScissor();
                        const pane_right = if (notebook_canvas.enabled) content_left + notebook_canvas.textWidth() else if (notebook_rect) |rect| rect.x else @as(f32, @floatFromInt(px_size[0])) - if (notebook_chat_shown) chat_width_px else 0;
                        const document_right = @min(pane_right, scissor.x + scissor.w);
                        const source_right = text_left + try shape.runWidth(&font, cps, &.{});
                        const em = paneFontPx(&workspace_slots[active_workspace], .editor, initial_font_px);
                        if (diagnosticNoteBounds(document_right, source_right, em)) |bounds| {
                            font.setPixelHeight(em * 0.85);
                            try drawLspDiagnosticNote(arena, &batcher, &font, note.message, bounds.left, bounds.right, rendered_line_top, line_h_px, baselineOffset(layout_font_px), scaledColor(severityColor(note.severity), 0.72));
                            font.setPixelHeight(em);
                        }
                    }
                }
                // Stateful Scheme evaluations stay attached to the source line
                // that produced them. The generation guard above removes stale
                // values as soon as the document changes.
                if (scheme_result) |result| {
                    if (result.line == line_index and result.text.len > 0) {
                        const first_line_end = std.mem.indexOfScalar(u8, result.text, '\n') orelse result.text.len;
                        const shown = result.text[0..@min(first_line_end, 512)];
                        const source_width = shape.runWidth(&font, cps, &.{}) catch 0;
                        _ = try drawText(
                            arena,
                            &batcher,
                            &font,
                            shown,
                            content_left + source_width + 12,
                            baseline,
                            scaledColor(
                                if (result.ok) ghost_color else status_modified_color,
                                scheme_result_spring.value,
                            ),
                        );
                    }
                }
                if (clojure_result) |result| {
                    if (result.line == line_index and result.text.len > 0) {
                        const first_line_end = std.mem.indexOfScalar(u8, result.text, '\n') orelse result.text.len;
                        const shown = result.text[0..@min(first_line_end, 512)];
                        const source_width = shape.runWidth(&font, cps, &.{}) catch 0;
                        _ = try drawText(
                            arena,
                            &batcher,
                            &font,
                            shown,
                            content_left + source_width + 12,
                            baseline,
                            scaledColor(
                                if (result.ok) ghost_color else status_modified_color,
                                clojure_result_spring.value,
                            ),
                        );
                    }
                }
            }
        }
        if (drew_diag) lsp_diag_frames += 1;

        // Secondary carets are committed-document geometry. A staged,
        // ghost, or review presentation has a different line map, so its
        // byte columns are intentionally not drawn until the presentation
        // returns to the committed display. The primary caret below retains
        // its spring/blink/IME behavior.
        if (document_has_focus and display.cursors.len > 1 and staged_window == null and
            ghost_window == null and !(edit_here and edit_controller.reviewing()))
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
                const secondary_prefix = if (notebook_canvas.enabled) notebook_canvas.prefix(cursor.line, cursor_line) else 0;
                if (notebook_canvas.enabled and notebook_canvas.hidden(cursor.line)) continue;
                const secondary_prefix_cps = try shape.decode(arena, cursor_line[@min(col, secondary_prefix)..col]);
                const x = text_left + (try shape.runWidth(&font, secondary_prefix_cps, &.{}));
                const secondary_cursor_width = caretWidth(
                    &font,
                    cursor_line,
                    col,
                    block_cursor,
                );
                batcher.quad(
                    .{
                        .x = x,
                        .y = content_top_px + (if (notebook_canvas.enabled) notebook_canvas.lineY(cursor.line) else @as(f32, @floatFromInt(cursor.line)) * line_h_px) - scroll_spring.value,
                        .w = secondary_cursor_width,
                        .h = line_h_px,
                    },
                    caret_color,
                );
            }
        }

        // Post-stream review controls are content-surface quads/text, aligned
        // to each hunk's first composite line. No widget tree or long-lived
        // frame state: labels/layout live in the retained frame arena.
        var drew_hunk_control = false;
        if (edit_here and edit_controller.reviewing() and (options.edit_demo != null or edit_controller.hunkCount() > 1)) {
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
                const label = if (edit_controller.hunkCount() == 1) "Tab accept  Esc discard" else std.fmt.bufPrint(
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
                const x = @max(content_left, control_right - label_width);
                control_right = x - 10;
                const y = lineTopAt(content_top_px, review_rows.rowForLine(hunk.line), scroll_spring.value, layout_font_px);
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
        const caret = renderedCaretAt(
            cursor_x_spring.value,
            cursor_y_spring.value,
            scroll_spring.value,
            text_left,
            content_top_px,
        );
        if (document_has_focus and blink_visible_now) {
            batcher.quad(
                .{ .x = caret.x, .y = caret.y, .w = primary_cursor_width, .h = line_h_px },
                caret_color,
            );
        }

        // -- 8. IME composition --------------------------------------------
        if (document_has_focus and platform.composition().text.len > 0) {
            const comp_cps = try shape.decode(arena, platform.composition().text);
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
        if (document_has_focus) {
            platform.setCaretArea(
                @intFromFloat(caret.x * scale),
                @intFromFloat(caret.y * scale),
                @intFromFloat(line_h_px * scale),
            );
        }
        if (document_visual) {
            const rect = batcher_mod.Rect{ .x = content_left, .y = content_top_px, .w = @as(f32, @floatFromInt(px_size[0])) - content_left, .h = content_h_px };
            if (document_result) |*result| {
                if (result.markdown) |*markdown| {
                    markdown_view.draw(&batcher, markdown, rect, document_spring.value);
                    document_height = markdown.height;
                } else if (result.page) |page| {
                    const page_w = @max(1, @min(rect.w - 48, @as(f32, @floatFromInt(page.width)))) * h.editor().pdf_zoom;
                    const page_h = page_w * @as(f32, @floatFromInt(page.height)) / @as(f32, @floatFromInt(page.width));
                    document_height = page_h + 48;
                    document_max_horizontal = @max(0, page_w - rect.w + 48);
                    h.editor().document_scroll_x = @min(h.editor().document_scroll_x, document_max_horizontal);
                    batcher.image(.{ .x = rect.x + @max(24, (rect.w - page_w) * 0.5) - document_x_spring.value, .y = rect.y + 24 - document_spring.value, .w = page_w, .h = page_h }, page.image(result.id));
                } else {
                    _ = try drawText(arena, &batcher, &font, result.message, rect.x + 24, rect.y + baselineOffset(layout_font_px) + 24, status_modified_color);
                }
                h.editor().document_scroll = @min(h.editor().document_scroll, @max(0, document_height - rect.h));
            } else {
                _ = try drawText(arena, &batcher, &font, "Loading document…", rect.x + 24, rect.y + baselineOffset(layout_font_px) + 24, status_text_color);
            }
        }
        batcher.popScissor();
        if (notebook_canvas.enabled) try notebook_canvas_mod.drawToolbar(notebook_canvas, arena, &batcher, &font, editor_font_px, notebook_session.busy(), notebook_session.client != null, if (python_environment) |env| env.interpreter else "python3");
        if (notebook_result) |*result| {
            if (result.buffer_id == notebookBufferId(active_tab_slot, open_path) and result.generation == h.editor().history.generation() and
                (result.notebook or notebook_mod.isNotebook(open_path) or notebook_session.client != null))
            {
                if (notebook_rect) |rect| try drawNotebookOutput(arena, &batcher, &font, result, h.editor().cursor, rect, layout_font_px, notebook_session.busy(), notebook_output_spring.value, notebook_output_x_spring.value);
            }
        }

        const refining = edit_here and edit_controller.reviewing() and options.edit_demo == null;
        if (edit_loading) |label| {
            if (edit_dock) |dock| try drawEditProgress(arena, &batcher, &font, dock, dock_left, layout_font_px, label, frame_start);
        } else if (edit_prompt_open or refining) {
            const hint_top = if (review_rows.hint) |row| lineTopAt(content_top_px, row, scroll_spring.value, layout_font_px) else content_top_px - line_h_px;
            const hint_visible = review_rows.hint != null and hint_top >= content_top_px and hint_top + line_h_px <= content_top_px + content_h_px;
            if (edit_prompt_layout) |layout| {
                drawEditDock(&batcher, layout.dock);
                try drawEditPrompt(arena, &batcher, &font, layout, if (edit_model_custom) &model_prompt else &edit_prompt, edit_model_name, model_names[0..model_count], model_name_lens[0..model_count], model_selected, layout_font_px, blink_visible_now and edit_prompt_open, edit_model_custom, refining);
                if (!hint_visible) if (layout.hint) |hint| {
                    batcher.pushScissor(hint);
                    try drawEditReviewHint(arena, &batcher, &font, hint, layout_font_px, true);
                    batcher.popScissor();
                    drew_hunk_control = true;
                };
            }
            if (hint_visible) {
                try drawEditReviewHint(arena, &batcher, &font, .{ .x = content_left, .y = hint_top, .w = dock_right - content_left, .h = line_h_px }, layout_font_px, edit_prompt_open);
                drew_hunk_control = true;
            }
        }

        // -- 9. LSP completion menu ----------------------------------------
        // Response storage is persistent and immutable; this frame only
        // shapes the visible eight rows into the retained frame arena.
        if (document_has_focus and lsp_completion.visible()) {
            lsp_completion_visible_frames += 1;
            const viewport_width: f32 = @floatFromInt(px_size[0]);
            const completion_bottom = statusBarTopPx(px_size[1], chrome_layout_font_px) -
                if (terminalShown(pane_tree, &terminal)) terminal_height_px else 0;
            if (completionPanelLayout(
                viewport_width,
                content_left,
                content_top_px,
                completion_bottom,
                line_h_px,
                caret,
                lsp_completion.items.len,
                lsp_completion.selected,
                lsp_completion.scroll,
            )) |layout| {
                const panel = layout.rect;
                batcher.quad(.{ .x = panel.x, .y = panel.y, .w = panel.w, .h = panel.h }, picker_border_color);
                batcher.quad(.{ .x = panel.x + 1, .y = panel.y + 1, .w = panel.w - 2, .h = panel.h - 2 }, picker_panel_color);
                batcher.pushScissor(.{ .x = panel.x + 2, .y = panel.y + 2, .w = panel.w - 4, .h = panel.h - 4 });
                var visible_index: usize = 0;
                while (visible_index < layout.shown) : (visible_index += 1) {
                    const item_index = layout.first + visible_index;
                    const row_y = panel.y + 4 + @as(f32, @floatFromInt(visible_index)) * line_h_px;
                    if (item_index == lsp_completion.selected) {
                        batcher.quad(.{ .x = panel.x + 3, .y = row_y, .w = panel.w - 6, .h = line_h_px }, picker_selected_color);
                    }
                    const item = lsp_completion.items[item_index];
                    if (item.detail) |detail| {
                        const detail_cps = try shape.decode(arena, detail);
                        const detail_width = try shape.runWidth(&font, detail_cps, &.{});
                        const detail_x = @max(panel.x + panel.w * 0.55, panel.x + panel.w - detail_width - 10);
                        const label_right = @max(panel.x + 12, detail_x - 8);
                        batcher.pushScissor(.{
                            .x = panel.x + 4,
                            .y = row_y,
                            .w = label_right - panel.x - 4,
                            .h = line_h_px,
                        });
                        _ = try drawText(
                            arena,
                            &batcher,
                            &font,
                            item.label,
                            panel.x + 10,
                            row_y + baselineOffset(layout_font_px),
                            text_color,
                        );
                        batcher.popScissor();
                        _ = try drawText(
                            arena,
                            &batcher,
                            &font,
                            detail,
                            detail_x,
                            row_y + baselineOffset(layout_font_px),
                            picker_detail_color,
                        );
                    } else {
                        _ = try drawText(
                            arena,
                            &batcher,
                            &font,
                            item.label,
                            panel.x + 10,
                            row_y + baselineOffset(layout_font_px),
                            text_color,
                        );
                    }
                }
                batcher.popScissor();
            }
        }

        // -- 9b. minimal status bar -----------------------------------------
        // Stable chrome only: workspace chips grow from the left, local time
        // is right-aligned, and the basename occupies the true center only
        // when it cannot collide with either edge group. Modal command input
        // temporarily occupies that same center slot.
        {
            font.setPixelHeight(@floatFromInt(chrome_layout_font_px));
            const bar_top = statusBarTopPx(px_size[1], chrome_layout_font_px);
            const bar_height = statusBarHeightPx(chrome_layout_font_px);
            const viewport_width: f32 = @floatFromInt(px_size[0]);
            batcher.quad(
                .{ .x = 0, .y = bar_top, .w = viewport_width, .h = bar_height },
                status_bar_color,
            );
            const baseline = bar_top + 2 + baselineOffset(chrome_layout_font_px);
            const workspace_start = workspace_chip_start;
            var clock_buf: [8]u8 = undefined;
            const clock = localClockLabel(&clock_buf);
            const mode_label = if (navigation_mode == .tags) "TAGS" else "LSP";
            var right_buf: [24]u8 = undefined;
            const right_label = std.fmt.bufPrint(&right_buf, "{s}  {s}", .{ mode_label, clock }) catch clock;
            const right_width = try shape.runWidth(&font, try shape.decode(arena, right_label), &.{});
            const full_workspace_step = @max(@as(f32, 24), @as(f32, @floatFromInt(chrome_layout_font_px)) * 1.55);
            const full_workspace_end = workspace_start + @as(f32, @floatFromInt(workspace_slots.len)) * full_workspace_step;
            const compact_workspace = full_workspace_end + 12 + right_width > viewport_width - 12;
            var workspace_end: f32 = workspace_start;
            workspace_chip_step = if (compact_workspace) 0 else full_workspace_step;
            if (compact_workspace) {
                // At large chrome scales the nine individual chips consume
                // the clock's space. Keep the first/current/last landmarks
                // and make the current workspace the only colored chip.
                const current_number = active_workspace + 1;
                if (active_workspace == 0 or active_workspace + 1 == workspace_slots.len) {
                    var one_buf: [2]u8 = undefined;
                    const one = std.fmt.bufPrint(&one_buf, "{d}", .{current_number}) catch "?";
                    if (active_workspace == 0) batcher.quad(.{ .x = workspace_start, .y = bar_top + 2, .w = 22, .h = bar_height - 4 }, picker_selected_color);
                    _ = try drawText(arena, &batcher, &font, one, workspace_start + 5, baseline, cursor_color);
                    workspace_end += @as(f32, @floatFromInt(one.len)) * @as(f32, @floatFromInt(chrome_layout_font_px)) * 0.62 + 10;
                } else {
                    var current_buf: [2]u8 = undefined;
                    const first = "1..";
                    const current = std.fmt.bufPrint(&current_buf, "{d}", .{current_number}) catch "?";
                    const last = "..9";
                    const first_w = @as(f32, @floatFromInt(first.len)) * @as(f32, @floatFromInt(chrome_layout_font_px)) * 0.62;
                    const current_w = @as(f32, @floatFromInt(current.len)) * @as(f32, @floatFromInt(chrome_layout_font_px)) * 0.62;
                    const compact_x = workspace_start + 4;
                    _ = try drawText(arena, &batcher, &font, first, compact_x, baseline, picker_detail_color);
                    batcher.quad(.{ .x = compact_x + first_w - 2, .y = bar_top + 2, .w = current_w + 7, .h = bar_height - 4 }, picker_selected_color);
                    _ = try drawText(arena, &batcher, &font, current, compact_x + first_w + 1, baseline, cursor_color);
                    _ = try drawText(arena, &batcher, &font, last, compact_x + first_w + current_w + 4, baseline, picker_detail_color);
                    workspace_end = compact_x + first_w + current_w + 4 + @as(f32, @floatFromInt(last.len)) * @as(f32, @floatFromInt(chrome_layout_font_px)) * 0.62;
                }
            } else {
                var workspace_i: usize = 0;
                while (workspace_i < workspace_slots.len) : (workspace_i += 1) {
                    const chip_x = workspace_start + @as(f32, @floatFromInt(workspace_i)) * full_workspace_step;
                    if (workspace_i == active_workspace) {
                        batcher.quad(.{ .x = chip_x, .y = bar_top + 2, .w = full_workspace_step - 4, .h = bar_height - 4 }, picker_selected_color);
                    }
                    var number_buf: [2]u8 = undefined;
                    const number = std.fmt.bufPrint(&number_buf, "{d}", .{workspace_i + 1}) catch "?";
                    _ = try drawText(arena, &batcher, &font, number, chip_x + (full_workspace_step - @as(f32, @floatFromInt(number.len)) * @as(f32, @floatFromInt(chrome_layout_font_px)) * 0.62) * 0.5, baseline, if (workspace_i == active_workspace) cursor_color else picker_detail_color);
                }
                workspace_end = full_workspace_end;
            }

            const right_x = @max(workspace_end + 12, viewport_width - 10 - right_width);
            _ = try drawText(arena, &batcher, &font, right_label, right_x, baseline, status_text_color);

            var command_buf: [256]u8 = undefined;
            const command_line: []const u8 = if (modal.mode == .command_line)
                std.fmt.bufPrint(&command_buf, "{s}{s}", .{
                    if (modal.search_direction) |forward| (if (forward) "/" else "?") else ":",
                    modal.commandText(),
                }) catch ":"
            else
                "";
            const basename = if (open_path) |path| std.fs.path.basename(path) else "[scratch]";
            const center_text = if (command_line.len != 0) command_line else basename;
            const center_cps = try shape.decode(arena, center_text);
            const center_width = try shape.runWidth(&font, center_cps, &.{});
            const center_x = (viewport_width - center_width) * 0.5;
            if (center_x >= workspace_end + 12 and center_x + center_width <= right_x - 12) {
                _ = try drawText(
                    arena,
                    &batcher,
                    &font,
                    center_text,
                    center_x,
                    baseline,
                    if (command_line.len != 0)
                        cursor_color
                    else if (unsaved)
                        status_modified_color
                    else
                        status_text_color,
                );
            }
        }
        // -- 9b-bis. bounded editor surfaces -------------------------------
        // Surface drawing is intentionally direct Batcher work: the models
        // own state, while the runner owns only these few panel rectangles.
        const viewport_w: f32 = @floatFromInt(px_size[0]);
        const left_panel_w: f32 = if (treeShown(pane_tree, &file_tree)) file_tree_width_px else 0;
        const workspace_visible = notebook_chat_shown;
        const right_panel_w: f32 = if (workspace_visible) chat_width_px else 0;
        const panel_top = content_top_px;
        const terminal_h: f32 = if (terminalShown(pane_tree, &terminal)) terminal_height_px else 0;
        const panel_bottom = statusBarTopPx(px_size[1], chrome_layout_font_px);
        if (left_panel_w > 0) {
            const tree_panel_top = tabs_top;
            const tree_h = panel_bottom - tree_panel_top - terminal_h;
            const tree_font_px = paneFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px);
            const tree_layout_font_px = paneLayoutFontPx(&workspace_slots[active_workspace], .file_tree, initial_font_px);
            const tree_line_h_px = tree_style.rowHeight(tree_layout_font_px);
            const label_baseline = baselineOffset(tree_layout_font_px) + 4;
            const icon_scale = tree_style.iconScale(tree_font_px);
            font.setPixelHeight(tree_font_px);
            batcher.pushScissor(.{ .x = 0, .y = tree_panel_top, .w = left_panel_w, .h = tree_h });
            batcher.quad(.{ .x = 0, .y = tree_panel_top, .w = left_panel_w, .h = tree_h }, tree_style.background);
            batcher.quad(.{ .x = left_panel_w - 8, .y = tree_panel_top, .w = 8, .h = tree_h }, tree_style.border);
            tree_style.rounded(&batcher, .{ .x = left_panel_w - 8, .y = tree_panel_top + @max(0, (tree_h - 36) * 0.5), .w = 8, .h = @min(36, tree_h) }, tree_style.muted);

            // Quiet title and a separate keycap establish the panel hierarchy.
            font.setPixelHeight(tree_font_px * 0.78);
            _ = try drawText(arena, &batcher, &font, if (remote_connect_prompt.kind != null) "CONNECT" else "EXPLORER", 16, tree_panel_top + label_baseline - 2, tree_style.muted);
            const panel_hint: []const u8 = if (remote_connect_prompt.kind != null) "C-P/C-N  Enter" else "M-e";
            const hint_cps = try shape.decode(arena, panel_hint);
            const hint_width = try shape.runWidth(&font, hint_cps, &.{});
            tree_style.rounded(&batcher, .{ .x = left_panel_w - hint_width - 24, .y = tree_panel_top + 7, .w = hint_width + 12, .h = tree_line_h_px - 14 }, tree_style.surface);
            _ = try drawText(arena, &batcher, &font, panel_hint, left_panel_w - hint_width - 18, tree_panel_top + label_baseline - 2, tree_style.muted);

            var configured_kind: ?remote_workspace_mod.Kind = null;
            var remote_failed = false;
            if (remote_workspace) |*workspace| {
                configured_kind = workspace.target.kind();
                remote_failed = workspace.state == .failed;
            }
            const connections_top = tree_panel_top + tree_line_h_px;
            const half_w = left_panel_w * 0.5;
            for ([_][]const u8{ "SSH", "Docker" }, 0..) |label, i| {
                const kind: remote_workspace_mod.Kind = if (i == 0) .ssh else .docker;
                const selected = remote_connect_prompt.kind == kind;
                const active = configured_kind == kind;
                const hovered = tree_control_hovered == i + 1;
                const x = @as(f32, @floatFromInt(i)) * half_w;
                const button = batcher_mod.Rect{ .x = x + 8, .y = connections_top + 4, .w = half_w - 16, .h = tree_line_h_px - 8 };
                const connection_fill = if (selected) tree_style.connection_selected else if (active) tree_style.connection_active else if (hovered) tree_style.connection_hover else tree_style.connection_surface;
                const connection_outline = if (selected) tree_style.focus_border else if (active or hovered) tree_style.connection_border else tree_style.border;
                tree_style.raisedButton(&batcher, button, connection_fill, connection_outline);
                const mark_scale = icon_scale * (if (kind == .docker) @as(f32, 0.7) else 1.05);
                const mark_width = tree_style.connectionMarkWidth(mark_scale);
                const mark_gap = 5 * icon_scale;
                const mark_y = connections_top + tree_line_h_px * 0.5;
                const label_cps = try shape.decode(arena, label);
                const label_w = try shape.runWidth(&font, label_cps, &.{});
                const group_w = mark_width + mark_gap + label_w;
                const group_x = button.x + (button.w - group_w) * 0.5;
                const mark_x = group_x + mark_width * 0.5;
                const mark_color = if (selected or active or hovered)
                    tree_style.accent
                else if (kind == .docker)
                    tree_style.docker_accent
                else
                    tree_style.muted;
                if (kind == .ssh)
                    tree_style.sshMark(&batcher, mark_x, mark_y, mark_scale, mark_color)
                else
                    tree_style.dockerMark(&batcher, mark_x, mark_y, mark_scale, mark_color);
                _ = try drawText(arena, &batcher, &font, label, group_x + mark_width + mark_gap, connections_top + label_baseline - 2, if (selected) tree_style.accent else cursor_color);
                if (active) tree_style.rounded(&batcher, .{ .x = button.x + button.w - 12, .y = mark_y - 3, .w = 6, .h = 6 }, if (remote_failed) status_modified_color else ime_color);
            }

            const actions_top = tree_panel_top + 2 * tree_line_h_px;
            if (remote_connect_prompt.kind != null) {
                const input_rect = remotePromptRect(tree_panel_top, tree_line_h_px, left_panel_w);
                tree_style.rounded(&batcher, input_rect, tree_style.selected);
                tree_style.outline(&batcher, input_rect, 1.5, tree_style.focus_border);
                const text_x = input_rect.x + 8;
                const text_right = input_rect.x + input_rect.w - 8;
                const text_available = @max(0, text_right - text_x - cursor_width_px - 2);
                const prompt_text = remote_connect_prompt.text();
                const codepoints = try shape.decode(arena, prompt_text);
                var visible_width = try shape.runWidth(&font, codepoints, &.{});
                var visible_text = prompt_text;
                if (visible_width > text_available) {
                    const view = try std.unicode.Utf8View.init(prompt_text);
                    var it = view.iterator();
                    var column: usize = 0;
                    while (visible_width > text_available) {
                        const cp = it.nextCodepoint() orelse break;
                        visible_width -= (try shape.nextGlyph(&font, cp, &column)).advance;
                        visible_text = prompt_text[it.i..];
                    }
                }
                batcher.pushScissor(.{ .x = text_x, .y = input_rect.y + 1.5, .w = @max(0, text_right - text_x), .h = input_rect.h - 3 });
                const written = try drawText(arena, &batcher, &font, visible_text, text_x, actions_top + label_baseline - 2, if (remote_connect_prompt.failed) status_modified_color else cursor_color);
                if (blink_visible_now) batcher.quad(.{ .x = text_x + @min(written, text_available) + 1, .y = input_rect.y + 4, .w = cursor_width_px, .h = input_rect.h - 8 }, caret_color);
                batcher.popScissor();
            } else {
                const quarter_w = left_panel_w * 0.25;
                const icon_cy = actions_top + tree_line_h_px * 0.5;
                const nav_icon_scale = @max(icon_scale * 1.14, 0.9);
                const create_icon_scale = @max(icon_scale * 0.78, 0.62);
                for (0..4) |i| {
                    const cx = quarter_w * (@as(f32, @floatFromInt(i)) + 0.5);
                    const enabled = switch (i) {
                        0 => tree_history.canBack(),
                        1 => tree_history.canForward(),
                        else => true,
                    };
                    const hovered = tree_control_hovered == i + 3 and enabled;
                    const button = batcher_mod.Rect{ .x = cx - quarter_w * 0.45, .y = actions_top + 3, .w = quarter_w * 0.9, .h = tree_line_h_px - 6 };
                    tree_style.raisedButton(
                        &batcher,
                        button,
                        if (hovered) tree_style.toolbar_hover else tree_style.toolbar_surface,
                        if (enabled) (if (hovered) tree_style.accent else tree_style.border) else tree_style.toolbar_disabled,
                    );
                    const color = if (!enabled) tree_style.toolbar_disabled else if (hovered) tree_style.accent else tree_style.muted;
                    const plus_color = if (enabled) tree_style.create_accent else tree_style.toolbar_disabled;
                    switch (i) {
                        0 => {
                            tree_style.navArrow(&batcher, cx, icon_cy, nav_icon_scale, false, color);
                        },
                        1 => {
                            tree_style.navArrow(&batcher, cx, icon_cy, nav_icon_scale, true, color);
                        },
                        2 => {
                            tree_style.page(&batcher, cx - 12 * create_icon_scale, icon_cy, create_icon_scale, color);
                            tree_style.plus(&batcher, cx + 9 * create_icon_scale, icon_cy, create_icon_scale, plus_color);
                        },
                        3 => {
                            tree_style.folder(&batcher, cx - 14 * create_icon_scale, icon_cy, create_icon_scale, color);
                            tree_style.plus(&batcher, cx + 9 * create_icon_scale, icon_cy, create_icon_scale, plus_color);
                        },
                        else => unreachable,
                    }
                }
            }
            // Project identity stays visible when a directory becomes the root.
            const root_top = tree_panel_top + 3 * tree_line_h_px;
            batcher.quad(.{ .x = 16, .y = root_top, .w = left_panel_w - 32, .h = 1 }, tree_style.border);
            tree_style.folder(&batcher, 17, root_top + tree_line_h_px * 0.5, icon_scale, tree_style.accent);
            font.setPixelHeight(tree_font_px * 0.88);
            const root_name = std.fs.path.basename(file_tree.rootPath() orelse tree_history.current());
            try drawTreeLabel(arena, &batcher, &font, if (root_name.len == 0) "/" else root_name, 17 + 24 * icon_scale, root_top, left_panel_w - 18, tree_line_h_px, label_baseline - 1, cursor_color);
            font.setPixelHeight(tree_font_px);

            const footer_top = tree_panel_top + tree_h - tree_line_h_px;
            const list_top = tree_panel_top + tree_style.header_rows * tree_line_h_px;
            const tree_offset = workspace_slots[active_workspace].tree_scroll.spring.value;
            batcher.pushScissor(.{ .x = 0, .y = list_top, .w = left_panel_w, .h = @max(0, footer_top - list_top) });
            var row: usize = @intFromFloat(@floor(tree_offset / tree_line_h_px));
            var tree_rows = file_tree.visibleChildren();
            for (0..row) |_| _ = tree_rows.next();
            while (tree_rows.next()) |id| : (row += 1) {
                const path = file_tree.name(id) orelse continue;
                const node = file_tree.node(id).?;
                const row_top = list_top + @as(f32, @floatFromInt(row)) * tree_line_h_px - tree_offset;
                if (row_top >= footer_top) break;
                const active_file = if (open_path) |active| std.mem.eql(u8, active, node.path) else false;
                const selected = if (file_tree.focused) file_tree.selectedId() == id else active_file;
                const hovered = file_tree.hovered_row == row;
                if (selected or hovered) {
                    tree_style.rounded(&batcher, .{ .x = 8, .y = row_top + 2, .w = left_panel_w - 16, .h = tree_line_h_px - 4 }, if (selected) tree_style.selected else tree_style.hover);
                }
                if (selected) tree_style.rounded(&batcher, .{ .x = 8, .y = row_top + 10, .w = 3, .h = tree_line_h_px - 20 }, tree_style.accent);
                const depth = file_tree.depth(id);
                const indent = tree_style.indent(depth, icon_scale);
                var level: usize = 1;
                while (level < depth) : (level += 1) {
                    batcher.quad(.{ .x = tree_style.indent(level, icon_scale) + 4, .y = row_top, .w = 1, .h = tree_line_h_px }, tree_style.border);
                }
                const cy = row_top + tree_line_h_px * 0.5;
                if (node.kind == .directory) {
                    _ = try drawText(arena, &batcher, &font, if (node.expanded) "▾" else "▸", indent - 3 * icon_scale, row_top + label_baseline, tree_style.muted);
                    tree_style.folder(&batcher, indent + 17 * icon_scale, cy, icon_scale, tree_style.accent);
                } else tree_style.fileIcon(&batcher, path, indent + 17 * icon_scale, cy, icon_scale);
                const label_right = left_panel_w - (if (active_file and unsaved) @as(f32, 30) else 18);
                try drawTreeLabel(arena, &batcher, &font, path, indent + 41 * icon_scale, row_top, label_right, tree_line_h_px, label_baseline, if (selected or node.kind == .directory) cursor_color else text_color);
                if (active_file and unsaved) tree_style.rounded(&batcher, .{ .x = left_panel_w - 23, .y = cy - 3, .w = 6, .h = 6 }, status_modified_color);
            }
            if (file_tree.visibleChildCount() == 0) {
                const empty_h = @max(0, footer_top - list_top);
                if (tree_refresh_active and empty_h >= tree_line_h_px) {
                    font.setPixelHeight(tree_font_px * 0.85);
                    try drawTreeLabel(arena, &batcher, &font, "Loading files…", 18, list_top, left_panel_w - 18, tree_line_h_px, label_baseline, tree_style.muted);
                } else if (!tree_refresh_active) {
                    // Fit the complete icon/caption inside the list, including
                    // at large pane zoom or in a short terminal-split window.
                    const empty_em = @min(tree_font_px * 0.85, @min((left_panel_w - 32) / 6, (empty_h - 24) / 4));
                    if (empty_em > 0) {
                        const empty_top = list_top + (empty_h - 4 * empty_em) * 0.5;
                        const center_x = left_panel_w * 0.5;
                        tree_style.emptyFolder(&batcher, center_x, empty_top + 1.1 * empty_em, empty_em / 16);
                        font.setPixelHeight(empty_em);
                        const caption = [_]u21{ 'E', 'm', 'p', 't', 'y' };
                        const caption_w = try shape.runWidth(&font, &caption, &.{});
                        _ = try drawText(arena, &batcher, &font, "Empty", center_x - caption_w * 0.5, empty_top + 3.5 * empty_em, tree_style.muted);
                    }
                }
            }
            batcher.popScissor();
            batcher.quad(.{ .x = 16, .y = footer_top, .w = left_panel_w - 32, .h = 1 }, tree_style.border);
            font.setPixelHeight(tree_font_px * 0.78);
            var tree_footer: [160]u8 = undefined;
            if (tree_find_len > 0) {
                const found = if (file_tree.selectedId()) |id| file_tree.nameMatches(id, tree_find_buf[0..tree_find_len]) else false;
                const footer = std.fmt.bufPrint(&tree_footer, "find: {s}{s}", .{ tree_find_buf[0..tree_find_len], if (found) "" else "  (no match)" }) catch "find";
                _ = try drawText(arena, &batcher, &font, footer, 16, footer_top + label_baseline - 2, if (found) tree_style.accent else tree_style.muted);
            } else {
                const footer = std.fmt.bufPrint(&tree_footer, "{d} items{s}", .{ file_tree.visibleChildCount(), if (tree_refresh_active) " · loading…" else "" }) catch "Files";
                _ = try drawText(arena, &batcher, &font, footer, 16, footer_top + label_baseline - 2, tree_style.muted);
            }
            if (sidebar_running) tree_style.outline(
                &batcher,
                .{ .x = 0, .y = tree_panel_top, .w = left_panel_w, .h = tree_h },
                1.5,
                tree_style.focus_border,
            );
            batcher.popScissor();
            font.setPixelHeight(editor_font_px);
        }
        if (right_panel_w > 0) {
            const chat_font_px = paneFontPx(&workspace_slots[active_workspace], .chat, initial_font_px);
            const chat_layout_font_px = paneLayoutFontPx(&workspace_slots[active_workspace], .chat, initial_font_px);
            const chat_line_h_px = lineHeight(chat_layout_font_px);
            font.setPixelHeight(chat_font_px);
            const x = viewport_w - right_panel_w;
            batcher.quad(.{ .x = x, .y = panel_top, .w = right_panel_w, .h = panel_bottom - panel_top - terminal_h }, picker_panel_color);
            const divider_h = panel_bottom - panel_top - terminal_h;
            batcher.quad(.{ .x = x, .y = panel_top, .w = 8, .h = divider_h }, tree_style.border);
            tree_style.rounded(&batcher, .{ .x = x, .y = panel_top + @max(0, (divider_h - 36) * 0.5), .w = 8, .h = @min(36, divider_h) }, tree_style.muted);
            const chat_bottom = panel_bottom - terminal_h - if (agent_prompt_open) chat_line_h_px + 6 else @as(f32, 0);
            const header_bottom = panel_top + chat_line_h_px;
            const close = chatCloseRect(px_size, panel_top, chat_layout_font_px);
            tree_style.rounded(&batcher, close, picker_hover_color);
            _ = try drawText(arena, &batcher, &font, "×", close.x + close.w * 0.3, close.y + baselineOffset(chat_layout_font_px), cursor_color);
            _ = try drawText(arena, &batcher, &font, "Chat", x + 12, panel_top + baselineOffset(chat_layout_font_px), cursor_color);
            batcher.pushScissor(.{ .x = x + 8, .y = header_bottom, .w = @max(0, right_panel_w - 8), .h = @max(0, chat_bottom - header_bottom) });
            var chat_y = header_bottom - workspace_slots[active_workspace].chat_scroll.spring.value;
            const columns = chatColumns(chat_font_px, right_panel_w);
            for (0..agent.historyCount()) |chat_index| {
                const turn = agent.historyAt(chat_index) orelse break;
                try drawChatRows(arena, &batcher, &font, turn.content, if (turn.role == .user) "you: " else "ai: ", columns, x + 10, &chat_y, chat_line_h_px, baselineOffset(chat_layout_font_px), panel_top, chat_bottom, text_color);
            }
            if (agent.streamedText().len > 0) try drawChatRows(arena, &batcher, &font, agent.streamedText(), "ai: ", columns, x + 10, &chat_y, chat_line_h_px, baselineOffset(chat_layout_font_px), panel_top, chat_bottom, ghost_color);
            batcher.popScissor();
            if (agent_prompt_open) {
                batcher.quad(.{ .x = x + 6, .y = panel_bottom - terminal_h - chat_line_h_px - 4, .w = right_panel_w - 12, .h = chat_line_h_px + 2 }, picker_selected_color);
                _ = try drawText(arena, &batcher, &font, agent.prompt(), x + 12, panel_bottom - terminal_h - 2, cursor_color);
            }
            font.setPixelHeight(editor_font_px);
        }
        if (terminalShown(pane_tree, &terminal)) {
            const terminal_font_px = paneFontPx(&workspace_slots[active_workspace], .terminal, initial_font_px);
            const terminal_layout_font_px = paneLayoutFontPx(&workspace_slots[active_workspace], .terminal, initial_font_px);
            font.setPixelHeight(terminal_font_px);
            const y = panel_bottom - terminal_h;
            batcher.quad(.{
                .x = 0,
                .y = y,
                .w = viewport_w,
                .h = terminal_h,
            }, .{ picker_panel_color[0], picker_panel_color[1], picker_panel_color[2], 255 });
            batcher.quad(.{ .x = 0, .y = y, .w = viewport_w, .h = 8 }, tree_style.border);
            tree_style.rounded(&batcher, .{ .x = @max(0, (viewport_w - 36) * 0.5), .y = y, .w = @min(36, viewport_w), .h = 8 }, tree_style.muted);
            const terminal_line_h = lineHeight(terminal_layout_font_px);
            const terminal_output_y = y + terminal_output_inset_px;
            const terminal_output_h = terminalOutputHeight(terminal_h);
            const terminal_rows = if (terminal_line_h > 0)
                @as(usize, @intFromFloat(@floor(terminal_output_h / terminal_line_h)))
            else
                0;
            if (terminal.activeTab()) |tab| {
                if (terminal_rows > 0) {
                    var output: [terminal_mod.default_scrollback_bytes]u8 = undefined;
                    const total_rows = tab.scrollbackLineCount();
                    const top_offset = @max(0, @as(f32, @floatFromInt(total_rows)) * terminal_line_h - terminal_output_h - tab.scroll.spring.value);
                    const first_row: usize = @intFromFloat(@floor(top_offset / terminal_line_h));
                    const partial = top_offset - @as(f32, @floatFromInt(first_row)) * terminal_line_h;
                    const n = tab.copyScrollbackRows(&output, first_row, terminal_rows + 2);
                    batcher.pushScissor(.{
                        .x = 6,
                        .y = terminal_output_y,
                        .w = @max(@as(f32, 0), viewport_w - 12),
                        .h = terminal_output_h,
                    });
                    if (n > 0) {
                        const start: usize = 0;
                        var cursor = start;
                        var row: usize = 0;
                        while (cursor < n and row < terminal_rows + 2) : (row += 1) {
                            const line_end = if (std.mem.indexOfScalar(u8, output[cursor..n], '\n')) |offset|
                                cursor + offset
                            else
                                n;
                            if (line_end > cursor) {
                                try drawTreeLabel(arena, &batcher, &font, output[cursor..line_end], 10, terminal_output_y - partial + @as(f32, @floatFromInt(row)) * terminal_line_h, viewport_w - 10, terminal_line_h, baselineOffset(terminal_layout_font_px), text_color);
                            }
                            cursor = if (line_end < n) line_end + 1 else n;
                        }
                        if (terminal.focused and tab.scroll.spring.target == 0) {
                            var cursor_line_start = start;
                            var cursor_row: usize = 0;
                            for (output[start..n], 0..) |byte, index| {
                                if (byte == '\n') {
                                    cursor_row += 1;
                                    cursor_line_start = start + index + 1;
                                }
                            }
                            if (cursor_row <= terminal_rows) {
                                var cursor_rows = surface_scroll.Rows{ .text = output[cursor_line_start..n], .columns = @max(1, @as(usize, @intFromFloat(viewport_w / @max(1, terminal_font_px * 0.62)))) };
                                const cursor_line = cursor_rows.next().?;
                                const cursor_cps = try shape.decode(arena, cursor_line);
                                const cursor_width = try shape.runWidth(&font, cursor_cps, &.{});
                                if (blink_visible_now and cursor_line.len == n - cursor_line_start) {
                                    batcher.quad(.{
                                        .x = 10 + cursor_width,
                                        .y = terminal_output_y - partial + @as(f32, @floatFromInt(cursor_row)) * terminal_line_h + 3,
                                        .w = @max(@as(f32, 2), cursor_width_px),
                                        .h = @max(@as(f32, 1), terminal_line_h - 6),
                                    }, caret_color);
                                }
                            }
                        }
                    }
                    batcher.popScissor();
                }
            }
        }

        // The compact toggle stays attached to the divider when open and to
        // the status bar when closed, without shifting editor or shell text.
        if (terminalToggleShown(pane_tree)) {
            const rect = terminalToggleRect(px_size, chrome_layout_font_px, terminal_h);
            const toggle_font_px = terminalToggleFontPx(chrome_layout_font_px);
            tree_style.rounded(&batcher, rect, tree_style.border);
            tree_style.rounded(&batcher, .{ .x = rect.x + 1, .y = rect.y + 1, .w = rect.w - 2, .h = rect.h - 1 }, tree_style.surface);
            // Square off the bottom corners so the tab meets the edge.
            batcher.quad(.{ .x = rect.x + 1, .y = rect.y + rect.h - 6, .w = @max(0, rect.w - 2), .h = 6 }, tree_style.surface);
            batcher.pushScissor(rect);
            font.setPixelHeight(@floatFromInt(toggle_font_px));
            const label = if (terminalShown(pane_tree, &terminal)) "▾ Terminal  M-m" else "▴ Terminal  M-m";
            _ = try drawText(arena, &batcher, &font, label, rect.x + 8, rect.y + 2 + baselineOffset(toggle_font_px), tree_style.muted);
            batcher.popScissor();
        }

        // Terminal rendering temporarily uses its own text metrics. Restore
        // the fixed chrome face before global toasts and overlays are shaped.
        font.setPixelHeight(@floatFromInt(chrome_layout_font_px));
        if (tree_context.opened) {
            const rect = tree_context.rect(px_size, chrome_layout_font_px);
            tree_style.rounded(&batcher, .{ .x = rect.x + 3, .y = rect.y + 4, .w = rect.w, .h = rect.h }, .{ 0, 0, 0, 110 });
            tree_style.rounded(&batcher, rect, picker_panel_color);
            tree_style.outline(&batcher, rect, 1, picker_border_color);
            batcher.pushScissor(rect);
            const row_h = tree_context.rowHeight(chrome_layout_font_px);
            for (tree_context.actions(), 0..) |action, row| {
                const y = rect.y + 4 + @as(f32, @floatFromInt(row)) * row_h;
                if (tree_context.selected == row) tree_style.rounded(&batcher, .{ .x = rect.x + 4, .y = y, .w = rect.w - 8, .h = row_h }, picker_selected_color);
                try drawTreeLabel(arena, &batcher, &font, action.label(), rect.x + 12, y, rect.x + rect.w - 12, row_h, baselineOffset(chrome_layout_font_px), cursor_color);
            }
            batcher.popScissor();
        }
        if (status_message.len != 0 and !picker.open and !close_prompt_open and !language_prompt_open) {
            const toast_cps = try shape.decode(arena, status_message);
            const toast_text_width = try shape.runWidth(&font, toast_cps, &.{});
            const top = if (notebook_canvas.enabled and notebook_canvas.count != 0) notebook_canvas.bodyRect().y else contentTopPxShown(chrome_layout_font_px, metrics_shown);
            const rect = toastRect(viewport_w, chrome_layout_font_px, toast_text_width, top);
            batcher.quad(
                .{ .x = rect.x - 1, .y = rect.y - 1, .w = rect.w + 2, .h = rect.h + 2 },
                picker_border_color,
            );
            batcher.quad(
                .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h },
                picker_panel_color,
            );
            if (status_selection_start != status_selection_end and status_message.len != 0) {
                const selected_start = @min(status_selection_start, status_selection_end);
                const selected_end = @max(status_selection_start, status_selection_end);
                const selection_x = rect.text_x + toast_text_width * @as(f32, @floatFromInt(selected_start)) / @as(f32, @floatFromInt(status_message.len));
                const selection_end_x = rect.text_x + toast_text_width * @as(f32, @floatFromInt(selected_end)) / @as(f32, @floatFromInt(status_message.len));
                batcher.quad(
                    .{ .x = selection_x, .y = rect.y + 4, .w = @max(@as(f32, 1), selection_end_x - selection_x), .h = rect.h - 8 },
                    selection_color,
                );
            }
            batcher.pushScissor(.{
                .x = rect.text_x,
                .y = rect.y,
                .w = rect.text_w,
                .h = rect.h,
            });
            _ = try drawText(
                arena,
                &batcher,
                &font,
                status_message,
                rect.text_x,
                rect.y + 6 + baselineOffset(chrome_layout_font_px),
                status_text_color,
            );
            batcher.popScissor();
            // The whole toast is clickable; the scaled sheets make that
            // clipboard action discoverable without another toolbar row.
            drawToastCopyGlyph(&batcher, rect, chrome_layout_font_px, if (status_copied) tree_style.create_accent else picker_detail_color);
        }
        // Language-support install card: a spinner, what is happening, the
        // current step, and a bar easing through the installer's stages.
        // Work the user is waiting on is centered over the document, unlike
        // incidental toasts at the side, so it cannot be missed.
        if ((grammar_card_shown or language_support.installing()) and !picker.open and !close_prompt_open and !language_prompt_open) {
            const language_active = language_support.installing() and !grammar_card_shown;
            var language_title_buf: [128]u8 = undefined;
            const title = if (language_active)
                std.fmt.bufPrint(&language_title_buf, "Installing {s} language support", .{
                    languageDisplayName(language_support.activeLanguage() orelse "", &language_display_buf),
                }) catch "Installing language support"
            else
                "Installing Zig language support";
            var detail_buf: [64]u8 = undefined;
            const detail = if (language_active)
                "working in the background"
            else
                std.fmt.bufPrint(&detail_buf, "{s}  step {d} of {d}", .{
                    (grammar_tools_mod.Progress{ .stage = grammar_card_stage }).label(),
                    @max(1, grammar_card_stage),
                    grammar_tools_mod.stage_count,
                }) catch "";
            const line_h = lineHeight(chrome_layout_font_px);
            const spinner_r = line_h * 0.32;
            const pad: f32 = 14;
            const text_w = @max(
                try shape.runWidth(&font, try shape.decode(arena, title), &.{}),
                try shape.runWidth(&font, try shape.decode(arena, detail), &.{}),
            );
            const area_left = document_left;
            const area_top = contentTopPxShown(chrome_layout_font_px, metrics_shown);
            const area_bottom = statusBarTopPx(px_size[1], chrome_layout_font_px);
            const w = @min(viewport_w - area_left - 16, @max(line_h * 16, pad * 5 + spinner_r * 2 + text_w));
            const card_h = line_h * 2 + 30;
            const card: batcher_mod.Rect = .{
                .x = @max(area_left + 8, area_left + (viewport_w - area_left - w) * 0.5),
                .y = @max(area_top + 8, area_top + (area_bottom - area_top - card_h) * 0.4),
                .w = w,
                .h = card_h,
            };
            tree_style.rounded(&batcher, .{ .x = card.x + 3, .y = card.y + 4, .w = card.w, .h = card.h }, .{ 0, 0, 0, 110 });
            tree_style.rounded(&batcher, card, picker_panel_color);
            tree_style.outline(&batcher, card, 1, picker_border_color);
            // Eight dots around a circle; the lit one advances each step and
            // the trail behind it fades.
            const center_x = card.x + pad + spinner_r;
            const center_y = card.y + 8 + line_h * 0.5;
            const lead: usize = @intCast((frame_start / grammar_spinner_step_ns) % 8);
            const dot = @max(@as(f32, 3), spinner_r * 0.42);
            for (0..8) |i| {
                const angle = @as(f32, @floatFromInt(i)) * std.math.pi / 4.0;
                const behind = (lead + 8 - i) % 8;
                const alpha: u8 = @intCast(255 - @min(@as(usize, 215), behind * 30));
                const accent = tree_style.accent;
                tree_style.rounded(&batcher, .{
                    .x = center_x + @cos(angle) * spinner_r - dot * 0.5,
                    .y = center_y + @sin(angle) * spinner_r - dot * 0.5,
                    .w = dot,
                    .h = dot,
                }, .{ accent[0], accent[1], accent[2], alpha });
            }
            const text_x = card.x + pad * 2 + spinner_r * 2;
            _ = try drawText(arena, &batcher, &font, title, text_x, card.y + 8 + baselineOffset(chrome_layout_font_px), status_text_color);
            _ = try drawText(arena, &batcher, &font, detail, text_x, card.y + 8 + line_h + baselineOffset(chrome_layout_font_px), picker_detail_color);
            if (!language_active) {
                const bar: batcher_mod.Rect = .{ .x = card.x + pad, .y = card.y + card_h - 12, .w = card.w - pad * 2, .h = 4 };
                tree_style.rounded(&batcher, bar, picker_border_color);
                tree_style.rounded(&batcher, .{ .x = bar.x, .y = bar.y, .w = @max(bar.h, bar.w * std.math.clamp(grammar_card_spring.value, 0, 1)), .h = bar.h }, tree_style.accent);
            }
        }

        // -- 9c. overlay picker (M-q files, M-x commands) --------------------
        // A top band that takes its space out of the document area (the
        // content top above reserves the full row capacity), so text never
        // flows underneath it. Same geometry as the input handlers.
        if (picker.open) {
            const view = picker.window();
            const panel = pickerPanelRect(viewport_w, document_left, chrome_layout_font_px, contentTopPxShown(chrome_layout_font_px, metrics_shown), view.count);
            const panel_w = panel.w;
            const panel_x = panel.x;
            const panel_y = panel.y;
            const panel_h = panel.h;
            const pad = picker_pad_px;

            batcher.quad(
                .{ .x = panel_x - 1, .y = panel_y - 1, .w = panel_w + 2, .h = panel_h + 2 },
                picker_border_color,
            );
            batcher.quad(
                .{ .x = panel_x, .y = panel_y, .w = panel_w, .h = panel_h },
                picker_panel_color,
            );
            batcher.pushScissor(.{ .x = panel_x + 2, .y = panel_y + 2, .w = @max(0, panel_w - 4), .h = @max(0, panel_h - 4) });

            const text_x = panel_x + pad;
            const query_baseline = panel_y + pad + baselineOffset(chrome_layout_font_px);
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
            // Keep the query's end and caret visible without covering the count.
            // The typed text is unchanged; only its drawn origin scrolls.
            const query_x = text_x + prompt_w;
            const query_cps = try shape.decode(arena, picker.query.items);
            const query_w = try shape.runWidth(&font, query_cps, &.{});
            // The count width is computed below; draw the query after it.
            var count_buf: [48]u8 = undefined;
            var scan_status_buf: [64]u8 = undefined;
            // While the file scan is the news — scanning, failed, capped —
            // its status replaces the "{matches}/{entries}" count.
            const scan_status: ?[]const u8 = switch (picker.kind) {
                .files => scan.statusText(&scan_status_buf),
                .search => search_scan.statusText(&scan_status_buf),
                else => null,
            };
            const total = if (picker.kind == .files) scan.paths().len else picker.entries.items.len;
            const counts = scan_status orelse (std.fmt.bufPrint(&count_buf, "{d}/{d}", .{
                picker.matchCount(),
                total,
            }) catch "");
            const count_cps = try shape.decode(arena, counts);
            const count_w = try shape.runWidth(&font, count_cps, &.{});
            const query_right = panel_x + panel_w - pad - count_w - 8;
            const query_available = @max(@as(f32, 0), query_right - query_x);
            const query_scroll = @max(@as(f32, 0), query_w + cursor_width_px + 2 - query_available);
            batcher.pushScissor(.{ .x = query_x, .y = panel_y + 2, .w = query_available, .h = chrome_line_h_px + pad });
            _ = try drawText(arena, &batcher, &font, picker.query.items, query_x - query_scroll, query_baseline, text_color);
            batcher.quad(.{
                .x = query_x + query_w - query_scroll + 1,
                .y = panel_y + pad + 3,
                .w = cursor_width_px,
                .h = chrome_line_h_px - 6,
            }, cursor_color);
            batcher.popScissor();
            _ = try drawText(
                arena,
                &batcher,
                &font,
                counts,
                panel_x + panel_w - pad - count_w,
                query_baseline,
                picker_detail_color,
            );

            // M-c rows share one source column: as wide as the longest
            // visible "path:line", capped so the code keeps most of the row.
            var search_content_x = text_x;
            if (picker.kind == .search) {
                var widest: f32 = 0;
                for (0..view.count) |row| {
                    const entry = picker.entries.items[picker.ranked.items[view.first + row].index];
                    if (entry.id >= search_scan.hits.items.len) continue;
                    const hit = search_scan.hits.items[entry.id];
                    const label = try std.fmt.allocPrint(arena, "{s}:{d}", .{ hit.path, hit.line });
                    widest = @max(widest, try shape.runWidth(&font, try shape.decode(arena, label), &.{}));
                }
                const column_cap = (panel_w - 2 * pad) * 0.45;
                search_content_x = text_x + @min(widest, column_cap) + search_column_gap_px;
            }

            for (0..view.count) |row| {
                const ranked = picker.ranked.items[view.first + row];
                const entry = picker.entries.items[ranked.index];
                const row_y = panel_y + pad + chrome_line_h_px * (1 + @as(f32, @floatFromInt(row)));
                const selected = view.first + row == picker.selected;
                const hovered = picker.hovered != null and picker.hovered.? == view.first + row and !selected;
                if (hovered) {
                    batcher.quad(
                        .{ .x = panel_x + 2, .y = row_y, .w = panel_w - 4, .h = chrome_line_h_px },
                        picker_hover_color,
                    );
                }
                if (selected) {
                    batcher.quad(
                        .{ .x = panel_x + 2, .y = row_y, .w = panel_w - 4, .h = chrome_line_h_px },
                        picker_selected_color,
                    );
                }
                const row_baseline = row_y + baselineOffset(chrome_layout_font_px);
                const label_right = panel_x + panel_w - pad;
                var text_right = label_right;
                if (entry.detail.len != 0) {
                    const detail_cps = try shape.decode(arena, entry.detail);
                    const detail_w = try shape.runWidth(&font, detail_cps, &.{});
                    const detail_x = @max(text_x, label_right - detail_w);
                    text_right = @max(text_x, detail_x - 8);
                    batcher.pushScissor(.{ .x = detail_x, .y = row_y, .w = @max(0, label_right - detail_x), .h = chrome_line_h_px });
                    _ = try drawText(arena, &batcher, &font, entry.detail, detail_x, row_baseline, picker_detail_color);
                    batcher.popScissor();
                }
                batcher.pushScissor(.{ .x = text_x, .y = row_y, .w = @max(0, text_right - text_x), .h = chrome_line_h_px });
                const label_color = if (selected) cursor_color else text_color;
                if (picker.kind == .search and entry.id < search_scan.hits.items.len) {
                    try drawSearchHitRow(arena, &batcher, &font, search_scan.hits.items[entry.id], picker.query.items, text_x, search_content_x, row_y, text_right, chrome_line_h_px, baselineOffset(chrome_layout_font_px), selected);
                } else if (picker.kind == .files) {
                    try drawPickerPath(arena, &batcher, &font, entry.text, text_x, row_y, text_right, chrome_line_h_px, baselineOffset(chrome_layout_font_px), label_color);
                } else {
                    try drawTreeLabel(arena, &batcher, &font, entry.text, text_x, row_y, text_right, chrome_line_h_px, baselineOffset(chrome_layout_font_px), label_color);
                }
                batcher.popScissor();
            }
            batcher.popScissor();
        }
        if (create_prompt.kind) |kind| {
            const prompt = closePromptRect(
                @floatFromInt(px_size[0]),
                @floatFromInt(px_size[1]),
                chrome_layout_font_px,
            );
            const line_h = chrome_line_h_px;
            const title = if (kind == .directory) "New Directory" else "New File";
            const title_color = if (create_prompt.failed) status_modified_color else cursor_color;
            batcher.quad(
                .{ .x = prompt.x - 2, .y = prompt.y - 2, .w = prompt.w + 4, .h = prompt.h + 4 },
                picker_border_color,
            );
            batcher.quad(
                .{ .x = prompt.x, .y = prompt.y, .w = prompt.w, .h = prompt.h },
                picker_panel_color,
            );
            batcher.pushScissor(.{ .x = prompt.x, .y = prompt.y, .w = prompt.w, .h = prompt.h });
            _ = try drawText(arena, &batcher, &font, title, prompt.x + picker_pad_px, prompt.y + picker_pad_px + baselineOffset(chrome_layout_font_px), title_color);
            const input_x = prompt.x + picker_pad_px;
            const input_y = prompt.y + picker_pad_px + line_h;
            batcher.quad(.{ .x = input_x - 2, .y = input_y - 1, .w = prompt.w - 2 * picker_pad_px + 4, .h = line_h + 2 }, picker_selected_color);
            const before_cursor = create_prompt.text()[0..create_prompt.cursor];
            const before_cps = try shape.decode(arena, before_cursor);
            const before_w = try shape.runWidth(&font, before_cps, &.{});
            const input_w = prompt.w - 2 * picker_pad_px;
            const input_scroll = @max(0, before_w - input_w + cursor_width_px);
            batcher.pushScissor(.{ .x = input_x, .y = input_y, .w = input_w, .h = line_h });
            _ = try drawText(arena, &batcher, &font, create_prompt.text(), input_x - input_scroll, input_y + baselineOffset(chrome_layout_font_px), text_color);
            batcher.quad(.{ .x = input_x + before_w - input_scroll, .y = input_y + 3, .w = cursor_width_px, .h = line_h - 6 }, cursor_color);
            batcher.popScissor();
            _ = try drawText(arena, &batcher, &font, "Enter create", input_x, input_y + line_h + baselineOffset(chrome_layout_font_px), picker_detail_color);
            _ = try drawText(arena, &batcher, &font, "Esc cancel", input_x, input_y + 2 * line_h + baselineOffset(chrome_layout_font_px), picker_detail_color);
            batcher.popScissor();
        }
        if (language_prompt_open) {
            const layout = languagePromptLayout(viewport_w, @floatFromInt(px_size[1]), chrome_layout_font_px);
            const prompt = layout.rect;
            const line = layout.row;
            const pad = line * 0.7;
            const px = line / line_height_scale;
            const x = prompt.x + pad;
            const right = prompt.x + prompt.w - pad;
            batcher.quad(.{ .x = 0, .y = 0, .w = viewport_w, .h = @floatFromInt(px_size[1]) }, .{ 7, 10, 16, 164 });
            tree_style.rounded(&batcher, .{ .x = prompt.x, .y = prompt.y + 6, .w = prompt.w, .h = prompt.h }, tree_style.toolbar_shadow);
            tree_style.rounded(&batcher, prompt, tree_style.border);
            tree_style.rounded(&batcher, .{ .x = prompt.x + 1, .y = prompt.y + 1, .w = prompt.w - 2, .h = prompt.h - 2 }, tree_style.background);
            batcher.pushScissor(prompt);
            var title_buf: [128]u8 = undefined;
            const title = std.fmt.bufPrint(&title_buf, "Install {s} support?", .{
                languageDisplayName(language_prompt_name_buf[0..language_prompt_name_len], &language_display_buf),
            }) catch "Install language support?";
            const title_y = prompt.y + line * 1.46;
            font.setPixelHeight(px * 0.69);
            try drawTreeLabel(arena, &batcher, &font, "LANGUAGE SETUP", x, prompt.y + pad, right, line, line * 0.52, tree_style.accent);
            font.setPixelHeight(px);
            try drawTreeLabel(arena, &batcher, &font, title, x, title_y, right, line, line * 0.78, cursor_color);
            font.setPixelHeight(px * 0.8);
            try drawTreeLabel(arena, &batcher, &font, "Adds optional editor tools.", x, prompt.y + line * 2.71, right, line, line * 0.66, tree_style.muted);
            try drawTreeLabel(arena, &batcher, &font, "Install later from M-x.", x, prompt.y + line * 3.43, right, line, line * 0.66, tree_style.muted);
            batcher.quad(.{ .x = x, .y = prompt.y + line * 4.36, .w = right - x, .h = 1 }, tree_style.border);
            const labels = [_][]const u8{ "Install", "Not now", "Never ask" };
            const choices = [_]LanguagePromptChoice{ .yes, .no, .never };
            for (labels, choices) |label, choice| {
                const button = layout.button(choice);
                const selected = choice == language_prompt_choice;
                tree_style.rounded(&batcher, button, if (selected) tree_style.selected else tree_style.surface);
                const width = try shape.runWidth(&font, try shape.decode(arena, label), &.{});
                const label_x = button.x + @max(line * 0.15, (button.w - width) * 0.5);
                try drawTreeLabel(arena, &batcher, &font, label, label_x, button.y, button.x + button.w - line * 0.15, button.h, line * 0.73, if (selected) tree_style.accent else text_color);
            }
            font.setPixelHeight(px * 0.68);
            try drawTreeLabel(arena, &batcher, &font, "←/→ choose    Enter confirm", x, prompt.y + line * 6.05, right, line, line * 0.52, tree_style.muted);
            font.setPixelHeight(@floatFromInt(chrome_layout_font_px));
            batcher.popScissor();
        }
        if (close_prompt_open) {
            const prompt = closePromptRect(
                @floatFromInt(px_size[0]),
                @floatFromInt(px_size[1]),
                chrome_layout_font_px,
            );
            const line_h = chrome_line_h_px;
            batcher.quad(
                .{ .x = prompt.x - 2, .y = prompt.y - 2, .w = prompt.w + 4, .h = prompt.h + 4 },
                picker_border_color,
            );
            batcher.quad(
                .{ .x = prompt.x, .y = prompt.y, .w = prompt.w, .h = prompt.h },
                picker_panel_color,
            );
            _ = try drawText(
                arena,
                &batcher,
                &font,
                if (close_prompt_kind == .buffer_close) "Save Changes ?" else "Save File ?",
                prompt.x + picker_pad_px,
                prompt.y + picker_pad_px + baselineOffset(chrome_layout_font_px),
                cursor_color,
            );
            const button_y = prompt.y + 2 * picker_pad_px + 2 * line_h;
            const button_w = (prompt.w - 3 * picker_pad_px) * 0.5;
            const yes_x = prompt.x + picker_pad_px;
            const no_x = yes_x + button_w + picker_pad_px;
            const selected_x = if (close_prompt_choice == .yes) yes_x else no_x;
            batcher.quad(
                .{ .x = selected_x - 2, .y = button_y - 1, .w = button_w + 4, .h = line_h + 2 },
                picker_selected_color,
            );
            _ = try drawText(arena, &batcher, &font, "Yes", yes_x, button_y + baselineOffset(chrome_layout_font_px), if (close_prompt_choice == .yes) cursor_color else text_color);
            _ = try drawText(arena, &batcher, &font, "No", no_x, button_y + baselineOffset(chrome_layout_font_px), if (close_prompt_choice == .no) cursor_color else text_color);
            _ = try drawText(arena, &batcher, &font, "h/l or ←/→", prompt.x + picker_pad_px, prompt.y + prompt.h - picker_pad_px, picker_detail_color);
        }

        // -- 9c-bis. non-modal find bar (Ctrl+F) ----------------------------
        // A one-line bar sitting directly on top of the status bar, styled
        // with the picker's overlay colors and drawn outside the content
        // scissor so a scrolled document cannot clip it. Query on the left
        // under a `/` prompt (the modal search's own glyph), the match
        // status on the right; the caret never blinks, like the picker's.
        if (find.isOpen()) {
            const bar_height = statusBarHeightPx(chrome_layout_font_px);
            const bar_top = statusBarTopPx(px_size[1], chrome_layout_font_px) - bar_height;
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
            const baseline = bar_top + baselineOffset(chrome_layout_font_px);
            const prompt_w = try drawText(arena, &batcher, &font, "/ ", text_x, baseline, picker_prompt_color);
            const query_w = try drawText(arena, &batcher, &font, find.query(), text_x + prompt_w, baseline, text_color);
            batcher.quad(
                .{
                    .x = text_x + prompt_w + query_w + 1,
                    .y = bar_top + 3,
                    .w = cursor_width_px,
                    .h = statusBarHeightPx(chrome_layout_font_px) - 6,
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
        // Interactive sessions skip the strip entirely — the rows above are
        // document space and the same numbers print to stderr at exit.
        // Scripted/benchmark runs (--frames) keep drawing it, so captures
        // and window smokes still show the numbers.
        if (metrics_shown) {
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
                    top_pad_px + @as(f32, @floatFromInt(i)) * chrome_line_h_px +
                        baselineOffset(chrome_layout_font_px),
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
                caret_blink and (document_has_focus or edit_prompt_open or terminal.isFocused() or remote_connect_prompt.kind != null),
            );
            if (tree_refresh_active or document_worker.busy or notebook_worker.busy or notebook_session.busy()) platform.idle_wait_ms = @min(platform.idle_wait_ms, 16);
            if (edit_polling) platform.idle_wait_ms = @min(platform.idle_wait_ms, 16);
            // The install card's spinner and bar and a jump's fading
            // highlight keep animating.
            if (grammar_card_shown or language_support.installing() or jump_flash_ns != 0) platform.idle_wait_ms = @min(platform.idle_wait_ms, 16);
            // Wake when a resting pointer's hover delay elapses.
            if (hover_moved and nowNs(io) -| hover_since_ns < hover_delay_ns)
                platform.idle_wait_ms = @min(platform.idle_wait_ms, (hover_delay_ns - (nowNs(io) -| hover_since_ns)) / std.time.ns_per_ms + 1);
            continue;
        }
        platform.idle_wait_ms = 0;
        last_drawn_fingerprint = fingerprint;
        last_drawn_state_fingerprint = state_fingerprint;
        last_drawn_batch_fingerprint = fingerprint;
        const capture_this_frame = if (options.capture_path != null)
            frames == (options.capture_frame orelse
                (if (options.max_frames) |max| max - 1 else 0))
        else
            false;
        if (capture_this_frame) try renderer.armCapture();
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
        if (capture_this_frame) {
            const path = options.capture_path.?;
            const pixels = try renderer.captureFrame(allocator);
            defer allocator.free(pixels);
            const extent = renderer.captureExtent();
            const png = try capture_mod.encodePng(allocator, pixels, extent[0], extent[1]);
            defer allocator.free(png);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
            captured_frame = @intCast(frames);
        }

        // -- 11. measure ----------------------------------------------------
        const frame_stats = renderer.stats();
        const submit_end_ns = frame_stats.submit_end_ns;
        const frame_end = nowNs(io);
        frames += 1;
        frame_ring.record(frame_end - frame_start);
        if (meter.onSubmit(submit_end_ns)) |delta| input_ring.record(delta);
        // Process teardown can join the protocol worker and child. Deferring
        // restart until after this frame's submit keeps that work outside the
        // keypress-to-submit latency window while preserving ordered teardown.
        if (lsp_restart_requested and lsp_lifecycle.canQueue(2)) {
            lsp_restart_requested = false;
            lsp_lifecycle.cancel();
            if (lsp_client) |client| try lsp_lifecycle.retire(client);
            lsp_client = null;
            lsp_phase = .initializing;
            definition_request_id = 0;
            freeDiagnosticSpans(allocator, diag_spans);
            diag_spans = &.{};
            diag_gen = 0;
            lsp_snapshot_version = -1;
            if (navigation_mode == .tags) {
                lsp_language = null;
                lsp_phase = .failed;
            } else {
                var wait_for_tools = false;
                if (open_path) |path| {
                    lsp_language = if (extensions.language(path)) |language| language.name else null;
                    const needs_go = usesGoTools(&extensions, path);
                    wait_for_tools = (isPythonPath(path) and
                        (python_tooling.status() == .checking or python_tooling.status() == .installing)) or
                        (needs_go and go_tooling.serverPath() == null and
                            (go_tooling.status() == .checking or go_tooling.status() == .installing));
                    lsp_client = if (wait_for_tools)
                        null
                    else
                        startLanguageServer(
                            allocator,
                            io,
                            &extensions,
                            path,
                            project_root,
                            if (python_environment) |*environment| environment else null,
                            lsp_lifecycle,
                            &go_tooling,
                        );
                    if (wait_for_tools) lsp_phase = .initializing;
                } else lsp_language = null;
                if (lsp_client == null and !lsp_lifecycle.pending and !wait_for_tools) {
                    lsp_phase = .failed;
                    status_message = if (lsp_language != null)
                        "LSP restart failed — server unavailable"
                    else
                        "No LSP configured for this file";
                } else if (wait_for_tools) {
                    lsp_phase = .initializing;
                    if (python_tooling.status() == .installing) {
                        status_message = "installing Python tools…";
                    }
                }
            }
        }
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
            if (open_path) |path| {
                _ = formatBeforeSave(allocator, io, &h, path, options.child_environ, &extensions);
            }
            try j.flush();
        } else if (unsaved) {
            j.destroy();
            journal = null;
            unsaved_close_discards += 1;
        }
    }
    if (session_path) |path| {
        workspace_slots[active_workspace].tree_visible = file_tree.isVisible();
        workspace_slots[active_workspace].tree_focused = file_tree.focused;
        workspace_slots[active_workspace].tree_width_px = file_tree_width_px;
        workspace_slots[active_workspace].terminal_visible = terminal.isVisible();
        workspace_slots[active_workspace].terminal_focused = terminal.isFocused();

        saveDirectorySession(allocator, io, path, initial_cwd, &workspace_layouts, &workspace_slots, &buffers, if (active_preview) null else open_path, active_tab_slot, h.editor().cursor) catch |err| {
            std.debug.print("nitro session: could not save metadata: {s}\n", .{@errorName(err)});
        };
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
        .lsp_completion_requests = lsp_completion_requests,
        .lsp_completion_responses = lsp_completion_responses,
        .lsp_completion_items = lsp_completion_items,
        .lsp_completion_visible_frames = lsp_completion_visible_frames,
        .lsp_completion_accepted = lsp_completion_accepted,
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
        .ai_provider = if (ai_provider) |provider| @tagName(provider) else null,
        .ai_model = if (ai_model.len != 0) ai_model else null,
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
fn atomicTestRewrite(tmp: *testing.TmpDir, temporary: []const u8, target: []const u8, data: []const u8) !void {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = temporary, .data = data });
    try tmp.dir.rename(temporary, tmp.dir, target, testing.io);
}

test "notebook consumers use Python tooling URI without changing disk identity" {
    const a = testing.allocator;
    var runtime = try extensions_mod.Runtime.init(a);
    defer runtime.deinit();
    try testing.expectEqualStrings("python", runtime.language("science.ipynb").?.name);
    try testing.expect(isPythonPath("science.ipynb"));
    const uri = try fileUriFor(a, testing.io, "/tmp/science.ipynb");
    defer a.free(uri);
    try testing.expectEqualStrings("file:///tmp/science.ipynb.nitro.py", uri);
    try testing.expect(notebookBufferId(0, "/tmp/one.ipynb") != notebookBufferId(0, "/tmp/two.ipynb"));
    try testing.expect(notebookBufferId(0, "/tmp/one.ipynb") != notebookBufferId(1, "/tmp/one.ipynb"));
    const lines = [_][]const u8{ "# %% nitro-cell=0", "x = 1", "", "# nitro-notebook-v1: preserved", "" };
    try testing.expectEqual(@as(usize, 3), notebookVisibleLines(&lines, "science.ipynb", false));
    const literal = [_][]const u8{ "text = '''", "# nitro-notebook-v1: literal", "'''" };
    try testing.expectEqual(@as(usize, 3), notebookVisibleLines(&literal, "script.py", false));
}

test "empty and edited Python notebook projections keep preservation data off the source surface" {
    const empty = [_][]const u8{ "# nitro-notebook-v1: preserved", "" };
    try testing.expectEqual(@as(usize, 0), notebookVisibleLines(&empty, "empty.py", false));
    const inserted = [_][]const u8{ "# %%", "new code", "# %% nitro-cell=0", "old code", "# nitro-notebook-v1: preserved", "" };
    try testing.expectEqual(@as(usize, 4), notebookVisibleLines(&inserted, "edited.py", true));
}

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

test "workspace chrome scale is separate from pane scale" {
    var slot = WorkspaceChrome{ .chrome_font_px = 20 };
    try testing.expectEqual(@as(f32, 20), chromeFontPx(&slot, 16));
    try testing.expectEqual(@as(u32, 20), chromeLayoutFontPx(&slot, 16));
    slot.pane_font_px[paneKindIndex(.editor)] = 32;
    try testing.expectEqual(@as(f32, 20), chromeFontPx(&slot, 16));
    slot.chrome_font_px = 32;
    try testing.expectEqual(@as(u32, 32), chromeLayoutFontPx(&slot, 16));
    slot.chrome_font_px = 0;
    try testing.expectEqual(@as(f32, 16), chromeFontPx(&slot, 16));
}

test "hiding the metrics strip gives its rows back to the document" {
    // Shown: the classic 3-line strip. Hidden: one top pad only, so the
    // first document line starts 3 lines + one pad higher.
    try testing.expectEqual(@as(f32, 136.0), contentTopPxShown(20, true));
    try testing.expectEqual(@as(f32, 38.0), contentTopPxShown(20, false));
    try testing.expectEqual(@as(f32, 106.0), sidebarTopPx(20, true));
    try testing.expectEqual(@as(f32, 8.0), sidebarTopPx(20, false));
    try testing.expectEqual(
        contentTopPxShown(20, false),
        sidebarTopPx(20, false) + lineHeight(20),
    );
    try testing.expectEqual(
        contentHeightPx(800, 20) + 98.0,
        contentHeightPxShown(800, 20, false),
    );
    try testing.expectEqual(@as(f32, 38.0), lineTopAt(contentTopPxShown(20, false), 0, 0, 20));
}

test "the picker overlays without reflowing document geometry" {
    const lh = lineHeight(20); // 30
    const top = documentTopPx(20, false, true);
    try testing.expectEqual(contentTopPxShown(20, false), top);
    const rect = pickerPanelRect(800, 0, 20, top, 5);
    try testing.expectEqual(@as(f32, 520), rect.w);
    try testing.expectEqual(@as(f32, 38), rect.y);
    try testing.expectEqual(2 * picker_pad_px + lh * 6, rect.h);
    try testing.expectEqual(@as(?usize, null), pickerRowAt(rect, 20, rect.y + picker_pad_px + lh - 1));
    try testing.expectEqual(@as(?usize, 0), pickerRowAt(rect, 20, rect.y + picker_pad_px + lh));
    try testing.expectEqual(@as(?usize, 2), pickerRowAt(rect, 20, rect.y + picker_pad_px + 3 * lh + 1));
}

test "completion panel shares bounded draw and mouse geometry" {
    const below = completionPanelLayout(
        800,
        200,
        40,
        760,
        30,
        .{ .x = 300, .y = 100 },
        20,
        0,
        0,
    ).?;
    try testing.expectEqual(@as(f32, 300), below.rect.x);
    try testing.expectEqual(@as(f32, 132), below.rect.y);
    try testing.expectEqual(@as(f32, 460), below.rect.w);
    try testing.expectEqual(@as(f32, 248), below.rect.h);
    try testing.expectEqual(@as(usize, 0), below.first);
    try testing.expectEqual(@as(?usize, 0), below.rowAt(310, 136));
    try testing.expectEqual(@as(?usize, 1), below.rowAt(310, 166));
    try testing.expectEqual(@as(?usize, null), below.rowAt(299, 136));

    // A visible terminal lowers the bottom bound. The same popup moves above
    // the caret and keeps its selected row in the visible window.
    const above = completionPanelLayout(
        800,
        200,
        40,
        500,
        30,
        .{ .x = 300, .y = 400 },
        20,
        15,
        8,
    ).?;
    try testing.expect(above.rect.y + above.rect.h < 400);
    try testing.expect(above.rect.y + above.rect.h <= 500);
    try testing.expectEqual(@as(usize, 8), above.first);
    try testing.expectEqual(@as(?usize, 15), above.rowAt(310, above.rect.y + 4 + 7 * 30 + 1));

    try testing.expect(completionPanelLayout(
        300,
        200,
        40,
        760,
        30,
        .{ .x = 220, .y = 100 },
        4,
        0,
        0,
    ) == null);
}

test "content geometry reserves the overlay and floors row capacity" {
    try testing.expectEqual(@as(f32, 30.0), lineHeight(20));
    try testing.expectEqual(@as(f32, 23.0), baselineOffset(20));
    // The line box has to contain the face: ascender above the baseline and
    // descender below it, for the default monospace face (1.02 / 0.30 em).
    try testing.expect(baselineOffset(20) >= 20 * 1.02);
    try testing.expect(lineHeight(20) - baselineOffset(20) >= 20 * 0.30);
    // 2 * top_pad + overlay_row_count * lineHeight(20) = 16 + 3 * 30.
    // 2 * top_pad + overlay_row_count * lineHeight(20) + tab row = 16 + 4 * 30.
    try testing.expectEqual(@as(f32, 136.0), contentTopPx(20));
    // 800 - contentTopPx(136) - statusBarHeightPx(34).
    try testing.expectEqual(@as(f32, 34.0), statusBarHeightPx(20));
    try testing.expectEqual(@as(f32, 630.0), contentHeightPx(800, 20));
    try testing.expectEqual(@as(f32, 766.0), statusBarTopPx(800, 20));
    try testing.expectEqual(@as(f32, 0.0), contentHeightPx(99, 20));
    try testing.expectEqual(@as(usize, 21), linesOnScreen(800, 20));
    try testing.expectEqual(@as(usize, 1), linesOnScreen(127, 20));
    try testing.expectEqual(@as(usize, 1), linesOnScreen(0, 20));
}

test "terminal toggle tab hugs the divider or status bar without a header row" {
    try testing.expectEqual(@as(u32, 16), terminalToggleFontPx(20));
    const hidden = terminalToggleRect(.{ 1000, 800 }, 20, 0);
    // Collapsed: the tab's bottom edge is the status bar top.
    try testing.expectEqual(statusBarTopPx(800, 20), hidden.y + hidden.h);
    try testing.expectEqual(@as(f32, 992), hidden.x + hidden.w);
    // Open: the same tab rises with the divider and keeps its right edge.
    const shown = terminalToggleRect(.{ 1000, 800 }, 20, 184);
    try testing.expectEqual(hidden.y - 184, shown.y);
    try testing.expectEqual(hidden.x, shown.x);
    // A tall terminal never pushes it off the window top.
    try testing.expectEqual(@as(f32, 0), terminalToggleRect(.{ 1000, 800 }, 20, 1200).y);
    // Narrow windows keep it inside the viewport.
    try testing.expectEqual(@as(f32, 8), terminalToggleRect(.{ 120, 800 }, 20, 0).x);
    // Shell text starts 12px below the divider and never uses a reserved row.
    try testing.expectEqual(@as(f32, 172), terminalOutputHeight(184));
    try testing.expectEqual(@as(f32, 0), terminalOutputHeight(12));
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
    try testing.expectEqual(@as(f32, 136), lineTopY(0, 0, 20));
    // Two lines down (2 * 30) minus 14px of animated scroll.
    try testing.expectEqual(@as(f32, 182), lineTopY(2, 14, 20));
}

test "mouse document hit testing ignores chrome and clamps lines" {
    try testing.expectEqual(@as(?usize, null), documentLineAtY(130, 0, 20, 10, 660));
    try testing.expectEqual(@as(?usize, 0), documentLineAtY(136, 0, 20, 10, 660));
    try testing.expectEqual(@as(?usize, 2), documentLineAtY(200, 14, 20, 10, 660));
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

test "unknown startup does not queue a language server" {
    const a = testing.allocator;
    var runtime = try extensions_mod.Runtime.initWithConfig(a, false);
    defer runtime.deinit();
    var lifecycle: lsp_mod.lifecycle.Lifecycle = .{ .allocator = a };
    try testing.expect(startLanguageServer(a, testing.io, &runtime, "sdkconfig.ci", ".", null, &lifecycle, null) == null);
    try testing.expect(!lifecycle.pending);
    try testing.expectEqual(@as(usize, 0), lifecycle.requests.count());
}

test "C to empty unknown file and back cannot retain another buffer's diagnostic snapshot" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "main.c", .data = "int main(void) {}\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sdkconfig.ci", .data = "" });
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &directory);
    const c_path = try std.fs.path.join(a, &.{ directory[0..len], "main.c" });
    defer a.free(c_path);
    const unknown_path = try std.fs.path.join(a, &.{ directory[0..len], "sdkconfig.ci" });
    defer a.free(unknown_path);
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
    defer if (lsp) |client| deinitClient(client, a);
    var language: ?[]const u8 = null;
    var phase: LspPhase = .initializing;
    var read_only = false;
    var stamp: ?persistence_mod.SourceStamp = null;
    var active_slot: usize = std.math.maxInt(usize);
    var next_slot: usize = 0;
    var request: OpenRequest = .{ .allocator = a, .io = testing.io, .path = unknown_path, .harness = &h, .highlight = &syntax, .buffers = &buffers, .active_slot = &active_slot, .next_slot = &next_slot, .extensions = &runtime, .journal = &journal, .unsaved = &dirty, .lsp = &lsp, .lsp_language = &language, .lsp_phase = &phase, .read_only = &read_only, .source_stamp = &stamp, .open_path = &path, .open_path_owned = &owned };
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(lsp == null and language == null);
    try testing.expectEqual(@as(u64, 0), h.display().generation);
    const unknown_slot = active_slot;
    var owner_slot = active_slot;
    var spans: []DiagSpan = &.{};
    defer freeDiagnosticSpans(a, spans);
    var snapshot_version: i64 = -1;
    var revision: u64 = 0;
    for (0..2) |_| {
        // An unspawned initializing client exercises real reuse without installed tooling.
        const client = try a.create(lsp_mod.client.Client);
        client.* = try lsp_mod.client.Client.init(a, "file:///placeholder.c", "c");
        client.command = runtime.language(c_path).?.server;
        lsp = client;
        phase = .initializing;
        request.path = c_path;
        try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
        try testing.expectEqualStrings("c", language.?);
        try testing.expectEqualStrings("c", lsp.?.language_id);
        clearForeignDiagnosticSnapshot(a, active_slot, true, &owner_slot, &spans, &snapshot_version, &revision);
        try testing.expectEqual(@as(usize, 0), spans.len);
        spans = try a.alloc(DiagSpan, 1);
        spans[0] = .{ .start = 0, .end = 0, .severity = 1, .message = try a.dupe(u8, "Too many errors emitted, stopping now") };
        snapshot_version = 1;
        revision = 1;
        clearForeignDiagnosticSnapshot(a, active_slot, true, &owner_slot, &spans, &snapshot_version, &revision);
        try testing.expectEqual(@as(usize, 1), spans.len);
        request.path = unknown_path;
        try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
        try testing.expectEqual(unknown_slot, active_slot);
        try testing.expectEqual(@as(u64, 0), h.display().generation);
        try testing.expect(lsp == null and language == null);
        clearForeignDiagnosticSnapshot(a, active_slot, false, &owner_slot, &spans, &snapshot_version, &revision);
        try testing.expectEqual(@as(usize, 0), spans.len);
        try testing.expectEqual(@as(i64, -1), snapshot_version);
        try testing.expectEqual(@as(u64, 0), revision);
    }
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
    try atomicTestRewrite(&tmp, ".watched.txt.nitro-test-tmp", "watched.txt", "def hello():\n    return 2\n");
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

test "session restore skips missing files, retains tab order and honors explicit file or scratch" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &directory);
    const first = try std.fs.path.join(a, &.{ directory[0..len], "first.txt" });
    defer a.free(first);
    const second = try std.fs.path.join(a, &.{ directory[0..len], "second.txt" });
    defer a.free(second);
    const missing = try std.fs.path.join(a, &.{ directory[0..len], "removed.txt" });
    defer a.free(missing);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "first.txt", .data = "aéz" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "second.txt", .data = "second" });
    for ([_]bool{ false, true }) |explicit| {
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
        var active_slot: usize = std.math.maxInt(usize);
        var next_slot: usize = 0;
        const request: OpenRequest = .{
            .allocator = a,
            .io = testing.io,
            .path = second,
            .harness = &h,
            .highlight = &syntax,
            .buffers = &buffers,
            .active_slot = &active_slot,
            .next_slot = &next_slot,
            .extensions = &runtime,
            .journal = &journal,
            .unsaved = &dirty,
            .lsp = &lsp,
            .lsp_language = &language,
            .lsp_phase = &phase,
            .navigation_mode = .tags,
            .read_only = &read_only,
            .source_stamp = &stamp,
            .open_path = &path,
            .open_path_owned = &owned,
        };
        if (explicit) _ = try openFileInSession(request);
        const saved = session_mod.Session{
            .directory = directory[0..len],
            .active_tab_slot = std.math.maxInt(usize),
            .buffers = &.{
                .{ .path = first, .tab_slot = 0, .cursor = 2 },
                .{ .path = missing, .tab_slot = 1 },
                .{ .path = second, .tab_slot = 2, .cursor = 100 },
                .{ .tab_slot = std.math.maxInt(usize) },
            },
        };
        try restoreSessionBuffers(request, saved, explicit);
        try testing.expectEqual(@as(usize, 0), buffers.items.items[0].tab_slot);
        try testing.expectEqual(@as(usize, 3), buffers.items.items[0].state.cursor);
        try testing.expect(buffers.find(missing) == null);
        try testing.expect(!dirty);
        if (explicit) {
            try testing.expectEqualStrings(second, path.?);
            try testing.expectEqual(@as(usize, 2), active_slot);
            try testing.expectEqual(@as(usize, 6), h.editor().cursor);
            try testing.expect(buffers.items.items[1].path == null);
        } else {
            try testing.expect(path == null);
            try testing.expectEqual(std.math.maxInt(usize), active_slot);
            try testing.expectEqual(@as(usize, 0), h.editor().buffer.length());
            try testing.expectEqual(@as(usize, 2), buffers.items.items[1].tab_slot);
        }
    }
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
    var active_slot: usize = std.math.maxInt(usize);
    var next_slot: usize = 0;
    var request: OpenRequest = .{ .allocator = a, .io = testing.io, .path = first, .harness = &h, .highlight = &syntax, .buffers = &buffers, .active_slot = &active_slot, .next_slot = &next_slot, .extensions = &runtime, .journal = &journal, .unsaved = &dirty, .lsp = &lsp, .lsp_language = &language, .lsp_phase = &phase, .read_only = &read_only, .source_stamp = &stamp, .open_path = &path, .open_path_owned = &owned };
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
    try atomicTestRewrite(&tmp, ".first.txt.nitro-test-tmp", "first.txt", "first, rewritten");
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

test "tree previews replace each other until pinned or edited" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &directory);
    const first = try std.mem.concat(a, u8, &.{ directory[0..len], "/first.txt" });
    defer a.free(first);
    const second = try std.mem.concat(a, u8, &.{ directory[0..len], "/second.txt" });
    defer a.free(second);
    const third = try std.mem.concat(a, u8, &.{ directory[0..len], "/third.txt" });
    defer a.free(third);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "first.txt", .data = "first" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "second.txt", .data = "second" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "third.txt", .data = "third" });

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
    var preview = false;
    var lsp: ?*lsp_mod.client.Client = null;
    var language: ?[]const u8 = null;
    var phase: LspPhase = .initializing;
    var read_only = false;
    var stamp: ?persistence_mod.SourceStamp = null;
    var active_slot: usize = std.math.maxInt(usize);
    var next_slot: usize = 0;
    var request: OpenRequest = .{
        .allocator = a,
        .io = testing.io,
        .path = first,
        .harness = &h,
        .highlight = &syntax,
        .buffers = &buffers,
        .active_slot = &active_slot,
        .next_slot = &next_slot,
        .extensions = &runtime,
        .journal = &journal,
        .unsaved = &dirty,
        .lsp = &lsp,
        .lsp_language = &language,
        .lsp_phase = &phase,
        .read_only = &read_only,
        .source_stamp = &stamp,
        .open_path = &path,
        .open_path_owned = &owned,
        .active_preview = &preview,
    };

    // The first explicitly opened file is pinned. A tree click then creates
    // one replaceable preview beside it.
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    request.path = second;
    request.preview = true;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(preview);
    try testing.expect(buffers.find(first) != null);

    // Another single click destroys the old preview instead of parking it.
    request.path = third;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(preview);
    try testing.expect(buffers.find(second) == null);
    try testing.expectEqual(@as(usize, 2), buffers.items.items.len);

    // A double click is an ordinary open of the same active file and pins it.
    request.preview = false;
    try testing.expectEqual(OpenOutcome.already_open, try openFileInSession(request));
    try testing.expect(!preview);

    // Modified previews are pinned before a switch, so local text is never
    // discarded even if another tree item is clicked immediately afterward.
    request.path = second;
    request.preview = true;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(preview);
    try h.editor().insertText("!");
    dirty = true;
    request.path = first;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(!preview);
    try testing.expect(buffers.find(second) != null);
}

test "untouched files created from the tree and picker retain their buffer state" {
    const a = testing.allocator;
    for ([_]bool{ true, false }) |from_tree| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(testing.io, &directory);
        const other = try std.mem.concat(a, u8, &.{ directory[0..len], "/existing.txt" });
        defer a.free(other);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "existing.txt", .data = "existing" });

        var tree = file_tree_mod.FileTree.init(a);
        defer tree.deinit();
        const refresh = try tree.beginRefresh(directory[0..len]);
        try tree.finishRefresh(refresh);
        var created_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const created = if (from_tree)
            try createTreeEntryNamed(testing.io, &tree, false, "new.txt", &created_buf)
        else blk: {
            const name = try std.fmt.bufPrint(&created_buf, "{s}/picker new.txt", .{directory[0..len]});
            try createPickerFile(testing.io, name);
            break :blk name;
        };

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
        var preview = false;
        var lsp: ?*lsp_mod.client.Client = null;
        var language: ?[]const u8 = null;
        var phase: LspPhase = .initializing;
        var read_only = false;
        var stamp: ?persistence_mod.SourceStamp = null;
        var active_slot: usize = std.math.maxInt(usize);
        var next_slot: usize = 0;
        var request: OpenRequest = .{
            .allocator = a,
            .io = testing.io,
            .path = created,
            .harness = &h,
            .highlight = &syntax,
            .buffers = &buffers,
            .active_slot = &active_slot,
            .next_slot = &next_slot,
            .extensions = &runtime,
            .journal = &journal,
            .unsaved = &dirty,
            .lsp = &lsp,
            .lsp_language = &language,
            .lsp_phase = &phase,
            .read_only = &read_only,
            .source_stamp = &stamp,
            .open_path = &path,
            .open_path_owned = &owned,
            .preview = false,
            .active_preview = &preview,
        };
        try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
        try testing.expectEqualStrings(created, path.?);
        try testing.expect(!preview and !dirty and !read_only);
        try testing.expectEqual(@as(usize, 0), h.editor().buffer.length());
        const created_slot = active_slot;
        const created_syntax = syntax;
        const created_journal = journal;
        const created_generation = h.editor().history.generation();

        // Restore Scratch from its parked entry, then visit an existing file
        // as a normal single-click preview. Neither may replace the new file.
        try testing.expectEqual(@as(usize, 1), buffers.items.items.len);
        try testing.expect(buffers.items.items[0].path == null);
        request.path = "[untitled]";
        request.buffer_index = 0;
        try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
        try testing.expect(path == null);
        const parked = buffers.items.items[buffers.find(created).?];
        try testing.expectEqual(created_slot, parked.tab_slot);
        try testing.expectEqual(created_syntax, parked.highlight);
        try testing.expectEqual(created_journal, parked.journal);
        try testing.expectEqual(created_generation, parked.state.history.generation());
        try testing.expect(!parked.modified);
        request.buffer_index = null;
        request.path = other;
        request.preview = true;
        try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
        try testing.expect(preview);
        try testing.expect(buffers.find(created) != null);

        // Select the retained entry, rather than reopening a path on disk.
        request.buffer_index = buffers.find(created).?;
        request.path = created;
        request.preview = false;
        try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
        try testing.expect(!preview);
        try testing.expectEqual(created_slot, active_slot);
        try testing.expectEqual(created_syntax, syntax);
        try testing.expectEqual(created_journal, journal);
        try testing.expectEqual(created_generation, h.editor().history.generation());
        try testing.expect(buffers.find(other) == null);

        try h.editor().insertText("ready to write");
        try h.editor().cursorTo(5);
        dirty = true;
        request.buffer_index = null;
        request.path = other;
        try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
        request.buffer_index = buffers.find(created).?;
        request.path = created;
        try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
        try testing.expectEqual(@as(usize, 5), h.editor().cursor);
        try testing.expect(dirty);
        const written = try h.editor().buffer.bytes(a);
        defer a.free(written);
        try testing.expectEqualStrings("ready to write", written);
        try testing.expect(try h.editor().undo());
        try testing.expectEqual(@as(usize, 0), h.editor().buffer.length());

        // Failed opens leave the active retained state and parked list intact.
        const missing = try std.fmt.bufPrint(&created_buf, "{s}/missing/failed.txt", .{directory[0..len]});
        request.path = missing;
        request.buffer_index = null;
        const parked_count = buffers.items.items.len;
        try testing.expectEqual(OpenOutcome.failed, try openFileInSession(request));
        try testing.expectEqual(created_slot, active_slot);
        try testing.expectEqual(created_syntax, syntax);
        try testing.expectEqual(parked_count, buffers.items.items.len);
    }
}

test "tree creation preserves duplicate and directory error semantics" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &directory);
    var tree = file_tree_mod.FileTree.init(testing.allocator);
    defer tree.deinit();
    const refresh = try tree.beginRefresh(directory[0..len]);
    try tree.finishRefresh(refresh);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try createTreeEntryNamed(testing.io, &tree, false, "new.txt", &path_buf);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "keep this" });
    try testing.expectError(error.PathAlreadyExists, createTreeEntryNamed(testing.io, &tree, false, "new.txt", &path_buf));
    // A picker scan race opens the existing file without truncating it.
    try createPickerFile(testing.io, path);
    const bytes = try persistence_mod.readSource(testing.allocator, testing.io, path, source_read_limit);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("keep this", bytes);
    const folder = try createTreeEntryNamed(testing.io, &tree, true, "folder", &path_buf);
    const stat = try std.Io.Dir.cwd().statFile(testing.io, folder, .{});
    try testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
    try testing.expectError(error.PathAlreadyExists, createTreeEntryNamed(testing.io, &tree, true, "folder", &path_buf));
    try testing.expectError(error.InvalidName, createTreeEntryNamed(testing.io, &tree, false, "../escape", &path_buf));
}

test "buffer close prompt decisions save with a journal and discard without" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &directory);
    const path = try std.mem.concat(a, u8, &.{ directory[0..len], "/kill.txt" });
    defer a.free(path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "kill.txt", .data = "" });
    const digest: persistence_mod.ContentHash = undefined;
    const journal = try persistence_mod.Journal.create(a, testing.io, path, digest, false);
    defer journal.destroy();

    var events: std.ArrayList(harness_mod.InputEvent) = .empty;
    defer events.deinit(a);
    var save_requested = false;
    var close_after_save = false;
    var close_force = false;
    var message: []const u8 = "";

    // Yes with a journal: save, then close once the save lands.
    try applyBufferCloseChoice(.yes, journal, &save_requested, &close_after_save, &close_force, &events, a, &message);
    try testing.expect(save_requested);
    try testing.expect(close_after_save);
    try testing.expect(!close_force);
    try testing.expectEqual(@as(usize, 0), events.items.len);

    // Yes without a journal: nothing to save, the buffer stays open.
    save_requested = false;
    close_after_save = false;
    try applyBufferCloseChoice(.yes, null, &save_requested, &close_after_save, &close_force, &events, a, &message);
    try testing.expect(!save_requested);
    try testing.expect(!close_after_save);
    try testing.expectEqualStrings("this buffer cannot be saved", message);

    // No: close now, discarding, through one forced .buffer_close event.
    try applyBufferCloseChoice(.no, journal, &save_requested, &close_after_save, &close_force, &events, a, &message);
    try testing.expect(close_force);
    try testing.expect(!close_after_save);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    try testing.expect(events.items[0] == .buffer_close);
}

test "closeActiveBuffer refuses without a parked buffer and kills the active one" {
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
    var active_slot: usize = std.math.maxInt(usize);
    var next_slot: usize = 0;
    var noted_gen: u64 = 0;
    var snapshot_version: i64 = 5;
    var message: []const u8 = "";
    var history = try BufferHistory.init(a, active_slot);
    defer history.deinit();
    var request: OpenRequest = .{ .allocator = a, .io = testing.io, .path = first, .harness = &h, .highlight = &syntax, .buffers = &buffers, .active_slot = &active_slot, .next_slot = &next_slot, .extensions = &runtime, .journal = &journal, .unsaved = &dirty, .lsp = &lsp, .lsp_language = &language, .lsp_phase = &phase, .read_only = &read_only, .source_stamp = &stamp, .open_path = &path, .open_path_owned = &owned, .status_message = &message };
    // Nothing parked: the last buffer cannot close.
    try closeActiveBuffer(request, active_slot, 0, &history, &noted_gen, &snapshot_version);
    try testing.expectEqualStrings("cannot close the last buffer", message);

    // Opening `first` parks the untitled start buffer; opening `second` parks
    // `first`. Killing `second` activates `first` and destroys its entry.
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    const first_slot = active_slot;

    // Park `first` by opening `second`, then kill `second`.
    request.path = second;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expectEqual(@as(usize, 2), buffers.items.items.len);
    noted_gen = h.editor().history.generation();
    try closeActiveBuffer(request, active_slot, 0, &history, &noted_gen, &snapshot_version);
    try testing.expectEqualStrings("buffer closed", message);
    // The untitled start buffer remains parked; `first` is foreground again.
    try testing.expectEqual(@as(usize, 1), buffers.items.items.len);
    try testing.expectEqual(@as(usize, std.math.maxInt(usize)), buffers.items.items[0].tab_slot);
    try testing.expectEqual(noted_gen, h.editor().history.generation());
    try testing.expectEqualStrings(first, path.?);
    try testing.expectEqual(first_slot, active_slot);
    try testing.expectEqual(@as(i64, -1), snapshot_version);
    const shown = try h.editor().buffer.bytes(a);
    defer a.free(shown);
    try testing.expectEqualStrings("first", shown);

    // The oldest parked tab is now the startup scratch buffer. Choosing No
    // for a changed file must discard it and restore scratch, not attempt to
    // resolve an untitled tab as a filename.
    try h.editor().insertText("discarded");
    dirty = true;
    var events: std.ArrayList(harness_mod.InputEvent) = .empty;
    defer events.deinit(a);
    var save_requested = false;
    var close_after_save = false;
    var close_force = false;
    try applyBufferCloseChoice(.no, journal, &save_requested, &close_after_save, &close_force, &events, a, &message);
    try testing.expect(close_force);
    try testing.expect(!save_requested);
    try testing.expect(events.items[0] == .buffer_close);
    try closeActiveBuffer(request, active_slot, 0, &history, &noted_gen, &snapshot_version);
    try testing.expectEqualStrings("buffer closed", message);
    try testing.expectEqual(@as(usize, 0), buffers.items.items.len);
    try testing.expect(path == null);
    try testing.expect(owned == null);
    try testing.expect(!dirty);
    const scratch_text = try h.editor().buffer.bytes(a);
    defer a.free(scratch_text);
    try testing.expectEqualStrings("", scratch_text);
    const disk = try tmp.dir.readFileAlloc(testing.io, "first.txt", a, .limited(1024));
    defer a.free(disk);
    try testing.expectEqualStrings("first", disk);
}

test "tree history supplies parent back and forward navigation" {
    var history = try TreeHistory.init(testing.allocator, "/tmp/project/src");
    defer history.deinit();

    try history.push("/tmp/project/src/editor");
    try testing.expectEqualStrings("/tmp/project/src/editor", history.current());
    try testing.expect(history.canBack());
    try testing.expect(!history.canForward());

    try testing.expect(history.back());
    try testing.expectEqualStrings("/tmp/project/src", history.current());
    try testing.expect(history.canForward());
    try testing.expect(history.forward());
    try testing.expectEqualStrings("/tmp/project/src/editor", history.current());

    try testing.expect(history.back());
    try testing.expect(history.back());
    try testing.expectEqualStrings("/tmp/project", history.current());
    try testing.expect(history.canForward());
    try history.push("/tmp/project/tests");
    try testing.expect(!history.canForward());
    try testing.expectEqualStrings("/tmp/project/tests", history.current());
}

test "initial file directory can navigate to its parent and return" {
    var history = try TreeHistory.init(testing.allocator, "/tmp/myproject/src");
    defer history.deinit();

    try testing.expect(history.canBack());
    try testing.expect(!history.canForward());
    try testing.expect(history.back());
    try testing.expectEqualStrings("/tmp/myproject", history.current());
    try testing.expect(history.forward());
    try testing.expectEqualStrings("/tmp/myproject/src", history.current());
}

test "remote target history is separate, deduplicated, and picker-like" {
    var history: RemoteHistory = .{ .allocator = testing.allocator };
    defer history.deinit();

    try history.record(.ssh, "ssh://old@example.org:22/old");
    try history.record(.ssh, "ssh://new@example.org:22/new");
    try history.record(.ssh, "ssh://old@example.org:22/old");
    try history.record(.docker, "docker://nitro-dev/work");

    try testing.expectEqualStrings("ssh://old@example.org:22/old", history.latest(.ssh).?);
    try testing.expectEqualStrings("docker://nitro-dev/work", history.latest(.docker).?);

    var prompt: RemoteConnectPrompt = .{};
    prompt.open(.ssh, history.latest(.ssh).?, history.latestIndex(.ssh));
    try testing.expect(prompt.previousHistory(&history));
    try testing.expectEqualStrings("ssh://new@example.org:22/new", prompt.text());
    try testing.expect(prompt.nextHistory(&history));
    try testing.expectEqualStrings("ssh://old@example.org:22/old", prompt.text());
    try testing.expect(!prompt.nextHistory(&history));

    try history.record(.ssh, "ssh://new@example.org:22/new");
    prompt.open(.ssh, history.latest(.ssh).?, history.latestIndex(.ssh));
    try testing.expect(prompt.previousHistory(&history));
    try testing.expectEqualStrings("ssh://old@example.org:22/old", prompt.text());
    prompt.append("/changed");
    try testing.expect(prompt.history_index == null);
    try testing.expect(prompt.previousHistory(&history));
    try testing.expectEqualStrings("ssh://new@example.org:22/new", prompt.text());

    prompt.open(.docker, "docker://", null);
    try testing.expect(prompt.previousHistory(&history));
    try testing.expectEqualStrings("docker://nitro-dev/work", prompt.text());
}

test "remote target input keeps focus inside and releases it on outside click" {
    var prompt: RemoteConnectPrompt = .{};
    var tree_focused = true;
    const input = remotePromptRect(40, 32, 320);
    const row = remotePromptRowRect(40, 32, 320);
    try testing.expectEqual(@as(f32, 10), input.x);
    try testing.expectEqual(@as(f32, 106), input.y);
    try testing.expectEqual(@as(f32, 104), row.y);

    prompt.open(.ssh, "ssh://", null);
    try testing.expect(remotePromptConsumesClick(&prompt, &tree_focused, input.x + 12, input.y + 12, row));
    try testing.expect(remotePromptConsumesClick(&prompt, &tree_focused, 5, input.y + 12, row));
    try testing.expectEqual(remote_workspace_mod.Kind.ssh, prompt.kind.?);
    try testing.expect(tree_focused);
    try testing.expect(!remotePromptConsumesClick(&prompt, &tree_focused, 380, input.y + 12, row));
    try testing.expect(prompt.kind == null);
    try testing.expect(!tree_focused);

    // The selected SSH/Docker tiles stay visible above the input, and a
    // click on either tile passes through to switch the prompt's kind.
    prompt.open(.ssh, "ssh://", null);
    tree_focused = true;
    try testing.expect(!remotePromptConsumesClick(&prompt, &tree_focused, input.x + 12, row.y - 16, row));
    try testing.expect(prompt.kind == null);
    try testing.expect(!tree_focused);

    prompt.open(.docker, "docker://", null);
    tree_focused = true;
    try testing.expect(!remotePromptConsumesClick(&prompt, &tree_focused, input.x + 12, row.y + row.h + 12, row));
    try testing.expect(prompt.kind == null);
    try testing.expect(!tree_focused);
}

test "buffer history walks backward and forward and truncates on a new visit" {
    var history = try BufferHistory.init(testing.allocator, 0);
    defer history.deinit();

    try history.visit(1);
    try history.visit(2);
    try testing.expectEqual(@as(?usize, 1), history.previous());
    try testing.expectEqual(@as(?usize, 2), history.next());
    try testing.expectEqual(@as(?usize, null), history.next());

    try history.visit(3);
    try testing.expectEqual(@as(?usize, 2), history.previous());
    try testing.expectEqual(@as(?usize, 1), history.previous());
    try testing.expectEqual(@as(?usize, 0), history.previous());
    try testing.expectEqual(@as(?usize, null), history.previous());

    history.remove(1);
    try testing.expectEqual(@as(?usize, 2), history.next());
    try testing.expectEqual(@as(?usize, 3), history.next());
    try testing.expectEqual(@as(?usize, null), history.next());
}

test "global editor commands escape terminal input" {
    try testing.expect(terminalGlobalEvent(.picker_files));
    try testing.expect(terminalGlobalEvent(.picker_buffers));
    try testing.expect(terminalGlobalEvent(.buffer_history_previous));
    try testing.expect(terminalGlobalEvent(.buffer_history_next));
    try testing.expect(terminalGlobalEvent(.palette));
    try testing.expect(terminalGlobalEvent(.file_tree_toggle));
    try testing.expect(terminalGlobalEvent(.{ .workspace_switch = 0 }));
    try testing.expect(terminalGlobalEvent(.font_increase_all));
    try testing.expect(terminalGlobalEvent(.pane_focus_right));
    try testing.expect(terminalGlobalEventKeepsFocus(.font_increase));
    try testing.expect(terminalGlobalEventKeepsFocus(.{ .workspace_switch = 0 }));
    try testing.expect(!terminalGlobalEventKeepsFocus(.picker_files));
    try testing.expect(terminalGlobalEvent(.pane_fullscreen));
    try testing.expect(terminalGlobalEventKeepsFocus(.pane_fullscreen));
    try testing.expect(!terminalGlobalEvent(.{ .insert_text = "" }));
    try testing.expect(!terminalGlobalEvent(.cursor_left));
    try testing.expect(!terminalGlobalEvent(.{ .terminal_control = 0 }));
}

test "concurrent sessions open writable buffers and adopt shared-file changes" {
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

    // Stand in for another Nitro process with an active journal.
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
    var active_slot: usize = std.math.maxInt(usize);
    var next_slot: usize = 0;
    var request: OpenRequest = .{ .allocator = a, .io = testing.io, .path = own, .harness = &h, .highlight = &syntax, .buffers = &buffers, .active_slot = &active_slot, .next_slot = &next_slot, .extensions = &runtime, .journal = &journal, .unsaved = &dirty, .lsp = &lsp, .lsp_language = &language, .lsp_phase = &phase, .read_only = &read_only, .source_stamp = &stamp, .open_path = &path, .open_path_owned = &owned };
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(!read_only);
    try testing.expect(journal != null);

    // The active file opens with its real contents and a writable journal.
    request.path = taken;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(!read_only);
    try testing.expect(journal != null);
    const text = try h.editor().buffer.bytes(a);
    defer a.free(text);
    try testing.expectEqualStrings("taken", text);

    // A second writable buffer can follow the same file after an external
    // write. Switching away and back adopts the new bytes automatically.
    try atomicTestRewrite(&tmp, ".taken.txt.nitro-test-tmp", "taken.txt", "taken, rewritten");
    request.path = own;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(!read_only);
    try testing.expect(journal != null);
    request.path = taken;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expect(!read_only);
    try testing.expect(journal != null);
    const reloaded = try h.editor().buffer.bytes(a);
    defer a.free(reloaded);
    try testing.expectEqualStrings("taken, rewritten", reloaded);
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
        .scheme_alpha_bits = @bitCast(@as(f32, 1.0)),
        .scheme_result_line = 3,
        .scheme_result_ok = true,
        .scheme_result_text = "42",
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
            s.chrome_font_px = 22;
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
            s.close_prompt_open = true; // opening the save prompt redraws
            break :blk s;
        },
        blk: {
            var s = base;
            s.close_prompt_choice = .no; // moving from Yes to No redraws
            break :blk s;
        },
        blk: {
            var s = base;
            s.close_prompt_kind = .buffer_close; // the kill prompt's title differs
            break :blk s;
        },
        blk: {
            var s = base;
            s.edit_prompt_open = true; // opening the inline AI box redraws
            break :blk s;
        },
        blk: {
            var s = base;
            s.edit_prompt_text = "make it const"; // typing in the box redraws
            break :blk s;
        },
        blk: {
            var s = base;
            s.edit_prompt_cursor = 1; // arrow keys move the box caret
            break :blk s;
        },
        blk: {
            var s = base;
            s.edit_model_name = "claude-sonnet-5-5"; // model row changes
            break :blk s;
        },
        blk: {
            var s = base;
            s.edit_model_choices = 2; // the Up/Down hint appears
            break :blk s;
        },
        blk: {
            var s = base;
            s.agent_prompt_open = true; // chat prompt opening redraws
            break :blk s;
        },
        blk: {
            var s = base;
            s.agent_prompt_text = "hi"; // chat prompt typing redraws
            break :blk s;
        },
        blk: {
            var s = base;
            s.agent_prompt_cursor = 1; // chat prompt caret movement redraws
            break :blk s;
        },
        blk: {
            var s = base;
            s.terminal_scrollback_generation = 1; // PTY output redraws immediately
            break :blk s;
        },
        blk: {
            var s = base;
            s.scheme_result_text = "43"; // a new eval must replace a settled result
            break :blk s;
        },
        blk: {
            var s = base;
            s.status_message = "";
            break :blk s;
        },
        blk: {
            var s = base;
            s.status_copied = true;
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
    const third = try std.mem.concat(a, u8, &.{ directory[0..len], "/third.txt" });
    defer a.free(third);
    defer a.free(second);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "first.txt", .data = "first" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "second.txt", .data = "second" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "third.txt", .data = "third" });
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
    var active_slot: usize = std.math.maxInt(usize);
    var next_slot: usize = 0;
    var request: OpenRequest = .{ .allocator = a, .io = testing.io, .path = first, .harness = &h, .highlight = &syntax, .buffers = &buffers, .active_slot = &active_slot, .next_slot = &next_slot, .extensions = &runtime, .journal = &journal, .unsaved = &dirty, .lsp = &lsp, .lsp_language = &language, .lsp_phase = &phase, .read_only = &read_only, .source_stamp = &stamp, .open_path = &path, .open_path_owned = &owned };
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try h.editor().insertText("edited ");
    dirty = true;
    const cursor = h.editor().cursor;
    request.path = second;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try h.editor().insertText("other ");
    dirty = true;
    request.path = third;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    request.path = second;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    request.path = first;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expectEqual(@as(usize, 0), active_slot);
    try testing.expectEqual(@as(usize, 3), buffers.items.items.len);
    try testing.expectEqual(@as(usize, 1), buffers.items.items[0].tab_slot);
    try testing.expectEqual(@as(usize, 2), buffers.items.items[1].tab_slot);
    try testing.expectEqual(std.math.maxInt(usize), buffers.items.items[2].tab_slot);
    const text = try h.editor().buffer.bytes(a);
    defer a.free(text);
    try testing.expectEqualStrings(second, buffers.items.items[0].path.?);
    try testing.expectEqualStrings(third, buffers.items.items[1].path.?);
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

test "scripted wheels preserve pointer location and fractional deltas" {
    const actions = try parseScript(testing.allocator, "wheel:80,250,0.25,-0.125", &.{});
    defer testing.allocator.free(actions);
    try testing.expectEqual(@as(f32, 80), actions[0].key.mouse_wheel.mouse_x);
    try testing.expectEqual(@as(f32, 250), actions[0].key.mouse_wheel.mouse_y);
    try testing.expectEqual(@as(f32, -0.125), actions[0].key.mouse_wheel.y);
    try testing.expectEqual(@as(f32, 0.25), actions[0].key.mouse_wheel.x);
    for ([_][]const u8{ "wheel:1,2,0", "wheel:1,2,0,1,2", "wheel:nan,2,0,1" }) |invalid| try testing.expectError(error.InvalidScript, parseScript(testing.allocator, invalid, &.{}));
}

test "scripted right clicks preserve position and button without changing left clicks" {
    const actions = try parseScript(testing.allocator, "rightclick:90.5,240.25|click:10,20", &.{});
    defer testing.allocator.free(actions);
    try testing.expectEqual(@as(usize, 4), actions.len);
    try testing.expectEqual(@as(u8, platform_mod.c.SDL_BUTTON_RIGHT), actions[0].key.mouse_button_down.button);
    try testing.expectEqual(@as(f32, 90.5), actions[0].key.mouse_button_down.x);
    try testing.expectEqual(@as(f32, 240.25), actions[1].key.mouse_button_up.y);
    try testing.expectEqual(@as(u8, platform_mod.c.SDL_BUTTON_LEFT), actions[2].key.mouse_button_down.button);
}

test "tree keyboard navigation reveals hidden selection without changing focus" {
    var tree = file_tree_mod.FileTree.init(testing.allocator);
    defer tree.deinit();
    const refresh = try tree.beginRefresh("/tmp");
    var path_buf: [32]u8 = undefined;
    for (0..100) |index| try tree.appendScanEntry(refresh, .{ .path = try std.fmt.bufPrint(&path_buf, "file{d:0>3}.zig", .{index}), .kind = .file });
    try tree.finishRefresh(refresh);
    var slot: WorkspaceChrome = .{};
    _ = tree.handleKey(.end);
    revealTreeSelection(&tree, &slot, 20, 155);
    const row_h = tree_style.rowHeight(20);
    try testing.expectEqual(@as(f32, 100) * row_h - 155, slot.tree_scroll.spring.target);
    try testing.expect(!tree.focused);
    const other: WorkspaceChrome = .{};
    try testing.expectEqual(@as(f32, 0), other.tree_scroll.spring.target);
    _ = tree.handleKey(.home);
    revealTreeSelection(&tree, &slot, 20, 155);
    try testing.expectEqual(@as(f32, 0), slot.tree_scroll.spring.target);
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

test "new wheel motion cannot consume an idle interval before its first frame" {
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 240.0), scrollAnimationDeltaSeconds(0.25, true, 240), 0.000001);
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 60.0), scrollAnimationDeltaSeconds(0.25, true, 60), 0.000001);
    try testing.expectEqual(@as(f32, 0.25), scrollAnimationDeltaSeconds(0.25, false, 240));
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
test "language prompt clicks match its visible buttons at narrow high zoom" {
    const layout = languagePromptLayout(320, 240, 56);
    try testing.expect(layout.rect.x >= 0 and layout.rect.x + layout.rect.w <= 320);
    try testing.expect(layout.rect.y >= 0 and layout.rect.y + layout.rect.h <= 240);
    for ([_]LanguagePromptChoice{ .yes, .no, .never }) |choice| {
        const button = layout.button(choice);
        const y = button.y + button.h * 0.5;
        try testing.expectEqual(choice, languagePromptChoiceAt(layout, button.x + button.w * 0.5, y).?);
        try testing.expectEqual(@as(?LanguagePromptChoice, null), languagePromptChoiceAt(layout, button.x - 1, y));
    }
}

test "language prompt labels use the catalog spelling" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("C++", languageDisplayName("cpp", &buf));
    try testing.expectEqualStrings("TypeScript React", languageDisplayName("typescriptreact", &buf));
    try testing.expectEqualStrings("Custom", languageDisplayName("custom", &buf));
}

test "close prompt defaults to save and supports keyboard and mouse choices" {
    const rect = closePromptRect(800, 600, 20);
    try testing.expectEqual(ClosePromptChoice.yes, closePromptChoiceAt(rect, 20, rect.x + 20, rect.y + 2 * picker_pad_px + 2 * lineHeight(20) + 1).?);
    try testing.expectEqual(ClosePromptChoice.no, closePromptChoiceAt(rect, 20, rect.x + rect.w - 20, rect.y + 2 * picker_pad_px + 2 * lineHeight(20) + 1).?);
    try testing.expectEqual(@as(?ClosePromptChoice, null), closePromptChoiceAt(rect, 20, rect.x, rect.y));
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
    try testing.expectEqual(@as(?[]const u8, "cpp"), languageIdForPath("foo.H"));
    try testing.expectEqual(@as(?[]const u8, "cpp"), languageIdForPath("foo.C"));
    try testing.expectEqual(@as(?[]const u8, "cpp"), languageIdForPath("foo.cppm"));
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
    defer freeDiagnosticSpans(testing.allocator, spans);
    try testing.expectEqual(@as(usize, 2), spans.len);
    // Sorted by start byte; UTF-16 columns map to bytes (line 1 col 12:
    // 'const char *s' is 13 bytes... char 12 lands inside the quote area).
    try testing.expectEqual(@as(usize, 5), spans[0].end);
    try testing.expectEqual(@as(u8, 1), spans[0].severity);
    try testing.expect(spans[1].start >= 7 + 12);
    try testing.expectEqual(@as(u8, 2), spans[1].severity);
}

test "diagnostic explanations outlive server messages and select the line error" {
    const a = testing.allocator;
    const text = "impot\n";
    var index = try lsp_mod.position.LineIndex.init(a, text);
    defer index.deinit();
    var message = "undefined name".*;
    const items = [_]lsp_mod.protocol.Diagnostic{
        .{ .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 5 } }, .severity = 2, .message = @constCast("unused expression") },
        .{ .range = .{ .start = .{ .line = 0, .character = 5 }, .end = .{ .line = 0, .character = 5 } }, .severity = 1, .message = &message },
    };
    const spans = try diagnosticSpans(a, text, &index, &items);
    defer freeDiagnosticSpans(a, spans);
    @memset(&message, 'x');
    const note = diagnosticNoteOnLine(spans, 0, 5).?;
    try testing.expectEqualStrings("undefined name", note.message);
    try testing.expectEqual(@as(u8, 1), note.severity);
    try testing.expect(diagnosticNoteOnLine(spans, 6, 0) == null);
}

test "diagnostic note geometry follows document edges and leaves source clear" {
    const windowed = diagnosticNoteBounds(1000, 360, 20).?;
    try testing.expectEqual(@as(f32, 984), windowed.right);
    try testing.expectEqual(@as(f32, 400), windowed.left);
    const with_ai = diagnosticNoteBounds(1000 - 240, 360, 20).?;
    try testing.expectEqual(@as(f32, 744), with_ai.right);
    try testing.expectEqual(@as(f32, 400), with_ai.left);
    const fullscreen = diagnosticNoteBounds(1920, 360, 20).?;
    try testing.expectEqual(@as(f32, 1904), fullscreen.right);
    try testing.expectEqual(@as(f32, 1104), fullscreen.left);
    try testing.expect(diagnosticNoteBounds(600, 400, 20) == null);
    try testing.expect(diagnosticNoteBounds(760, 600, 20) == null);
}

test "diagnostic notes right align short and UTF-8 clipped messages within the pane" {
    const bytes = try readFont(testing.allocator, testing.io, null);
    defer testing.allocator.free(bytes);
    var font = try outline_mod.Font.init(testing.allocator, bytes, 20);
    defer font.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var batcher = batcher_mod.Batcher.init(testing.allocator);
    defer batcher.deinit();
    const bounds = diagnosticNoteBounds(760, 360, 20).?;
    const long_message = "éééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééé";
    for ([_][]const u8{ "é", long_message }, [_]u21{ 'é', '…' }) |message, last_cp| {
        batcher.reset();
        batcher.pushScissor(.{ .x = 280, .y = 0, .w = 480, .h = 100 });
        try drawLspDiagnosticNote(arena.allocator(), &batcher, &font, message, bounds.left, bounds.right, 0, 30, 20, text_color);
        try testing.expect(batcher.glyphs.items.len != 0);
        const first = batcher.glyphs.items[0];
        try testing.expect(first.rect[0] - (try font.glyph('L')).bearing_x >= bounds.left);
        const last = batcher.glyphs.items[batcher.glyphs.items.len - 1];
        const glyph = try font.glyph(last_cp);
        try testing.expectEqual(glyph.curve_first, last.first);
        try testing.expectApproxEqAbs(bounds.right, last.rect[0] - glyph.bearing_x + glyph.advance, 0.01);
        for (batcher.ops.items) |op| {
            try testing.expectEqual(bounds.left, op.scissor.x);
            try testing.expectEqual(bounds.right, op.scissor.x + op.scissor.w);
        }
    }
    batcher.reset();
    try drawLspDiagnosticNote(arena.allocator(), &batcher, &font, "é", 400, 420, 0, 30, 20, text_color);
    try testing.expectEqual(@as(usize, 0), batcher.glyphs.items.len);
}

fn diagnosticSpanAllocationFailures(allocator: std.mem.Allocator) !void {
    const text = "impot\n";
    var index = try lsp_mod.position.LineIndex.init(allocator, text);
    defer index.deinit();
    const items = [_]lsp_mod.protocol.Diagnostic{
        .{ .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 5 } }, .severity = 2, .message = @constCast("warning") },
        .{ .range = .{ .start = .{ .line = 0, .character = 5 }, .end = .{ .line = 0, .character = 5 } }, .severity = 1, .message = @constCast("non-ASCII: é\nsecond line") },
    };
    const spans = try diagnosticSpans(allocator, text, &index, &items);
    defer freeDiagnosticSpans(allocator, spans);
    try testing.expectEqualStrings("non-ASCII: é\nsecond line", diagnosticNoteOnLine(spans, 0, 5).?.message);
}

test "diagnostic explanation cache frees partial allocations" {
    try testing.checkAllAllocationFailures(testing.allocator, diagnosticSpanAllocationFailures, .{});
}

test "Python typo presentation keeps the primary error and preserves raw diagnostics" {
    // Captured Pyright diagnostics for the user's example (LSP wire format).
    const wire =
        \\{"uri":"file:///example.py","version":1,"diagnostics":[
        \\{"range":{"start":{"line":0,"character":17},"end":{"line":0,"character":20}},"severity":1,"code":"reportReturnType","message":"Function with declared return type \"int\" must return value on all code paths"},
        \\{"range":{"start":{"line":1,"character":4},"end":{"line":1,"character":9}},"severity":1,"code":"reportUndefinedVariable","message":"\"reurn\" is not defined"},
        \\{"range":{"start":{"line":1,"character":4},"end":{"line":1,"character":9}},"severity":2,"code":"reportUnusedExpression","message":"Expression value is unused"},
        \\{"range":{"start":{"line":1,"character":10},"end":{"line":1,"character":11}},"severity":1,"message":"Statements must be separated by newlines or semicolons"},
        \\{"range":{"start":{"line":1,"character":10},"end":{"line":1,"character":15}},"severity":2,"code":"reportUnusedExpression","message":"Expression value is unused"}]}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, wire, .{});
    defer parsed.deinit();
    var diagnostics = try lsp_mod.protocol.parseDiagnostics(testing.allocator, parsed.value);
    defer diagnostics.deinit(testing.allocator);
    const source = "def add(x, y) -> int:\n    reurn x + y\n";
    var index = try lsp_mod.position.LineIndex.init(testing.allocator, source);
    defer index.deinit();
    const spans = try presentedDiagnosticSpans(testing.allocator, source, &index, diagnostics.items, true);
    defer freeDiagnosticSpans(testing.allocator, spans);
    try testing.expectEqual(@as(usize, 1), spans.len);
    try testing.expectEqualStrings("reurn", source[spans[0].start..spans[0].end]);
    try testing.expectEqual(@as(u8, 1), spans[0].severity);
    const raw = try diagnosticSpans(testing.allocator, source, &index, diagnostics.items);
    defer freeDiagnosticSpans(testing.allocator, raw);
    try testing.expectEqual(@as(usize, 5), raw.len);

    // No parser error: undefined variables / unused values / missing returns
    // remain real diagnostics rather than being hidden by a blanket filter.
    var no_parser = [_]lsp_mod.protocol.Diagnostic{ diagnostics.items[0], diagnostics.items[1], diagnostics.items[2], diagnostics.items[4] };
    const normal = try presentedDiagnosticSpans(testing.allocator, source, &index, &no_parser, true);
    defer freeDiagnosticSpans(testing.allocator, normal);
    try testing.expectEqual(@as(usize, 4), normal.len);

    // A genuine incompatible return type isn't the parser's missing-return
    // cascade, even if this function also contains an invalid statement.
    var incompatible = diagnostics.items[0];
    incompatible.message = @constCast("Type str is not assignable to return type int");
    try testing.expect(!pythonDiagnosticCascade(source, diagnostics.items, incompatible));

    // A missing return in a different function is unrelated to this typo.
    const unrelated = "def other() -> int:\n    pass\ndef add(x, y) -> int:\n    reurn x + y\n";
    const elsewhere = diagnostics.items[0];
    for (diagnostics.items) |*item| {
        item.range.start.line += 2;
        item.range.end.line += 2;
    }
    try testing.expect(!pythonDiagnosticCascade(unrelated, diagnostics.items, elsewhere));
}

test "notebook result diagnostics preserve undefined names and ordinary Python warnings" {
    const source = "# %%\nvalue = 1\nvalue\n";
    const items = [_]lsp_mod.protocol.Diagnostic{
        .{ .range = .{ .start = .{ .line = 2, .character = 0 }, .end = .{ .line = 2, .character = 5 } }, .code = @constCast("reportUnusedExpression"), .message = @constCast("Expression value is unused") },
        .{ .range = .{ .start = .{ .line = 2, .character = 0 }, .end = .{ .line = 2, .character = 5 } }, .code = @constCast("reportUndefinedVariable"), .message = @constCast("Name is not defined") },
    };
    var index = try lsp_mod.position.LineIndex.init(testing.allocator, source);
    defer index.deinit();
    const notebook = try presentedDiagnosticSpans(testing.allocator, source, &index, &items, true);
    defer freeDiagnosticSpans(testing.allocator, notebook);
    try testing.expectEqual(@as(usize, 1), notebook.len);
    try testing.expectEqualStrings("Name is not defined", notebook[0].message);
    const ordinary = "# comment\nvalue = 1\nvalue\n";
    var ordinary_index = try lsp_mod.position.LineIndex.init(testing.allocator, ordinary);
    defer ordinary_index.deinit();
    const python = try presentedDiagnosticSpans(testing.allocator, ordinary, &ordinary_index, &items, true);
    defer freeDiagnosticSpans(testing.allocator, python);
    try testing.expectEqual(@as(usize, 2), python.len);
}

test "saved workspace typography restores separately and follows configured base" {
    var slot: WorkspaceChrome = .{};
    const saved = ui_preferences.Workspace{ .configured = true, .font_scale = .{ 1.5, 1, 1.25, 0.8 }, .chrome_scale = 1.1, .tree_visible = false, .tree_width = 410 };
    restoreWorkspacePreferences(&slot, saved, 20, true);
    try testing.expectEqual([4]f32{ 30, 20, 25, 16 }, slot.pane_font_px);
    try testing.expectEqual(@as(f32, 22), slot.chrome_font_px);
    try testing.expect(!slot.tree_visible and slot.tree_width_manual);
    var tree = file_tree_mod.FileTree.init(testing.allocator);
    defer tree.deinit();
    tree.setVisible(false);
    var slots: [panes_mod.max_workspaces]WorkspaceChrome = @splat(.{});
    slots[0] = slot;
    const p = currentUIPreferences(&slots, 0, &tree, 410, 20, false, true);
    try testing.expectEqual(saved, p.workspaces[0]);
    restoreWorkspacePreferences(&slot, p.workspaces[0], 24, true);
    try testing.expectEqual(@as(f32, 36), slot.pane_font_px[0]);
    var explicit: WorkspaceChrome = .{ .pane_font_px = @splat(40), .chrome_font_px = 40 };
    restoreWorkspacePreferences(&explicit, saved, 20, false);
    try testing.expectEqual(@as(f32, 40), explicit.pane_font_px[0]);
}

test "mouse columns match rendered glyph advances across HiDPI and pane zoom" {
    const bytes = try readFont(testing.allocator, testing.io, null);
    defer testing.allocator.free(bytes);
    var font = try outline_mod.Font.init(testing.allocator, bytes, 20);
    defer font.deinit();
    const line = "    reurn x + y éλ";
    const cps = try shape.decode(testing.allocator, line);
    defer testing.allocator.free(cps);
    for ([_]f32{ 16, 27, 42.5 }) |pane_px| {
        for ([_]f32{ 1, 1.5, 2 }) |display_scale| {
            for ([_]f32{ content_left_px, content_left_px + file_tree_panel_width_px }) |left| {
                font.setPixelHeight(pane_px);
                const placed = try shape.layoutLine(testing.allocator, &font, cps, left, 100);
                defer testing.allocator.free(placed);
                var byte: usize = 0;
                for (placed) |p| {
                    const next = byte + try std.unicode.utf8ByteSequenceLength(line[byte]);
                    const pen = p.x - p.glyph.bearing_x;
                    // Simulate drawing chrome after the editor at a different
                    // size, as the real frame loop does before every click.
                    font.setPixelHeight(20);
                    try testing.expectEqual(byte, try documentByteAtMouseX(&font, pane_px, line, (pen + p.glyph.advance * 0.25) / display_scale, display_scale, left));
                    font.setPixelHeight(20);
                    try testing.expectEqual(next, try documentByteAtMouseX(&font, pane_px, line, (pen + p.glyph.advance * 0.75) / display_scale, display_scale, left));
                    const press = harness_mod.MousePoint{ .x = (pen + p.glyph.advance * 0.75) / display_scale, .y = 100 };
                    const hit = try documentHitAtMouseX(&font, pane_px, line, press.x, display_scale, left);
                    try testing.expectEqual(next, hit.caret);
                    try testing.expectEqual(byte, hit.cell_start);
                    try testing.expectEqual(next, hit.cell_end);
                    try testing.expectEqual(byte, mouseDragAnchor(hit.cell_start, hit.cell_end, press, 0, .{ .x = press.x + 4, .y = 100 }, 0));
                    try testing.expectEqual(next, mouseDragAnchor(hit.cell_start, hit.cell_end, press, 1, .{ .x = press.x + 4, .y = 96 }, 0));
                    byte = next;
                }
                try testing.expectEqual(@as(usize, 0), try documentByteAtMouseX(&font, pane_px, line, (left - 1) / display_scale, display_scale, left));
                try testing.expectEqual(line.len, try documentByteAtMouseX(&font, pane_px, line, (left + 9999) / display_scale, display_scale, left));
            }
        }
    }
}

test "tiny pointer jitter leaves a click alone before drag selection begins" {
    const press = harness_mod.MousePoint{ .x = 100, .y = 200 };
    try testing.expect(!mouseDragThresholdPassed(press, .{ .x = 102.9, .y = 198 }));
    try testing.expect(mouseDragThresholdPassed(press, .{ .x = 103, .y = 200 }));
    try testing.expect(mouseDragThresholdPassed(press, .{ .x = 100, .y = 197 }));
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

test "M-i selects a syntax error in the current C function" {
    const source = "int main(void) {\n    int value = 0;\n    return value\n}\nint other(void) { return 1 }\n";
    const highlighter = try highlight_mod.Highlighter.create(testing.allocator, false);
    defer highlighter.destroy();
    highlighter.provideFullSource(try testing.allocator.dupe(u8, source));
    highlighter.schedule(1);
    try highlighter.processRequests();
    highlighter.collect(1);
    const syntax = highlighter.exactSyntax(1).?;
    const cursor = std.mem.indexOf(u8, source, "int value").?;
    const target = syntaxRepairRange(source, cursor, syntax).?;
    try testing.expectEqualStrings("    return value", source[target.start..target.end]);
    try testing.expect(highlighter.exactSyntax(2) == null);
}

test "auto-detected AI provider prefers subscription logins and ignores llama.cpp" {
    const Provider = ai_protocol.Provider;
    try testing.expectEqual(@as(?Provider, .chatgpt), autoProvider(&.{ .openai, .chatgpt, .anthropic }));
    try testing.expectEqual(@as(?Provider, .anthropic), autoProvider(&.{ .llama_cpp, .anthropic, .openrouter }));
    try testing.expectEqual(@as(?Provider, .openai), autoProvider(&.{ .llama_cpp, .openai }));
    // A local server is never chosen by inference: it is only used by an
    // explicit --ai-provider / --ai-base-url.
    try testing.expectEqual(@as(?Provider, null), autoProvider(&.{.llama_cpp}));
    try testing.expect(providerAuthenticated(&.{ .chatgpt, .llama_cpp }, .chatgpt));
    try testing.expect(!providerAuthenticated(&.{ .chatgpt, .llama_cpp }, .anthropic));
}
test "definition file URIs decode only local absolute paths" {
    const path = try filePathFromUri(testing.allocator, "file:///tmp/a%20b.py");
    defer testing.allocator.free(path.?);
    try testing.expectEqualStrings("/tmp/a b.py", path.?);
    try testing.expectEqual(@as(?[]u8, null), try filePathFromUri(testing.allocator, "https://example.test/a.py"));
    try testing.expectError(error.InvalidUri, filePathFromUri(testing.allocator, "file:///tmp/%ZZ"));
}

test "Windows file URI normalization uses forward slashes and preserves drive roots" {
    const uri = try windowsFileUri(testing.allocator, "C:\\Users\\nitro\\main.zig");
    defer testing.allocator.free(uri);
    try testing.expectEqualStrings("file:///C:/Users/nitro/main.zig", uri);

    const rooted = try windowsFileUri(testing.allocator, "\\\\server\\share\\file.zig");
    defer testing.allocator.free(rooted);
    try testing.expectEqualStrings("file://///server/share/file.zig", rooted);
}

test "Python newline indentation preserves whitespace and follows colons" {
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings("\t", pythonNewlineIndent("if ready:", 9, &out));
    try testing.expectEqualStrings("\t\t", pythonNewlineIndent("    if ready:", 13, &out));
    try testing.expectEqualStrings("\t\t", pythonNewlineIndent("    else:", 9, &out));
    try testing.expectEqualStrings("\t", pythonNewlineIndent("    return value", 17, &out));
    try testing.expectEqualStrings("", pythonNewlineIndent("if ready:", 3, &out));
    try testing.expectEqualStrings("\t", pythonNewlineIndent("\treturn value", 13, &out));
    // A caret mapped from the blank area to the right of the line still sees
    // the complete indentation and block colon.
    try testing.expectEqualStrings("\t\t", pythonNewlineIndent("    if ready:", 100, &out));
    try testing.expectEqualStrings("\t", pythonNewlineIndent("    return value", 100, &out));
}

test "Python normal-mode open below carries block indentation" {
    var out: [257]u8 = undefined;
    try testing.expectEqualStrings("\n\t", pythonOpenBelowText("if ready:", 9, &out));
    try testing.expectEqualStrings("\n\t\t", pythonOpenBelowText("    def run():\n", 14, &out));
    // A blank line continues the suite or statement above it.
    try testing.expectEqualStrings("\n\t", pythonOpenBelowText("if ready:\n\n", 10, &out));
    try testing.expectEqualStrings("\n\t", pythonOpenBelowText("def f():\n    a = 1\n\n", 19, &out));
}

test "modal open below indents C and C++ blocks at any cursor column" {
    var out: [257]u8 = undefined;
    for ([_][]const u8{ "c", "cpp" }) |language| {
        const text = "int main() {\n}\n";
        for (0..modal_mod.lineEnd(text, 0)) |cursor| {
            try testing.expectEqualStrings("\n\t", modalOpenText(text, cursor, false, language, &.{}, &out));
        }
        try testing.expectEqualStrings("\n    \t", modalOpenText("    if (ready) {\n    }", 5, false, language, &.{}, &out));
        try testing.expectEqualStrings("\n\t\t", modalOpenText("\t} else {\n\t}", 2, false, language, &.{}, &out));
        try testing.expectEqualStrings("\n\t", modalOpenText("int main() {", 0, false, language, &.{}, &out));
        try testing.expectEqualStrings("\n\t", modalOpenText("int main()\n{\n}", 11, false, language, &.{}, &out));
        try testing.expectEqualStrings("\n\t", modalOpenText("\treturn 0;\n}", 2, false, language, &.{}, &out));
        try testing.expectEqualStrings("\n", modalOpenText("}\n", 0, false, language, &.{}, &out));
        try testing.expectEqualStrings("\n", modalOpenText("int main() {}", 0, false, language, &.{}, &out));
        try testing.expectEqualStrings("\n", modalOpenText("", 0, false, language, &.{}, &out));
        try testing.expectEqualStrings("\n", modalOpenText(text, 0, true, language, &.{}, &out));
        try testing.expectEqualStrings("\t\n", modalOpenText("\tif (ready) {", 1, true, language, &.{}, &out));
        // A blank line continues its block, even when it carries the outer
        // indentation instead of the block's.
        try testing.expectEqualStrings("\n\t", modalOpenText("int main() {\n\n}\n", 13, false, language, &.{}, &out));
        try testing.expectEqualStrings("\t\n", modalOpenText("int main() {\n\n}\n", 13, true, language, &.{}, &out));
        try testing.expectEqualStrings("\n\t\t", modalOpenText("int main() {\n\tif (x) {\n\n\t}\n}", 23, false, language, &.{}, &out));
    }
    // Other real lines keep their existing open-line behavior; a blank line
    // continues the line above it.
    try testing.expectEqualStrings("\n", modalOpenText("a {", 0, false, null, &.{}, &out));
    try testing.expectEqualStrings("\n", modalOpenText("a {", 0, false, "markdown", &.{}, &out));
    try testing.expectEqualStrings("\n\t", modalOpenText("  a\n\n", 4, false, "markdown", &.{}, &out));
    try testing.expectEqualStrings("\n\t", modalOpenText("if ready:", 0, false, "python", &.{}, &out));
    try testing.expectEqualStrings("\t\n", modalOpenText("\tif ready:", 1, true, "python", &.{}, &out));
    var tiny: [1]u8 = undefined;
    try testing.expectEqualStrings("\n", modalOpenText("int main() {", 0, false, "c", &.{}, &tiny));
    try testing.expectEqualStrings("", modalOpenText("int main() {", 0, false, "c", &.{}, tiny[0..0]));
}

test "C open below ignores comment and literal braces without stale syntax" {
    var out: [257]u8 = undefined;
    for ([_][]const u8{
        "// {",
        "/* { */",
        "/* comment\n{",
        "const char *s = \"{\";",
        "char c = '{';",
        "const char *s = \"\\\"{\";",
        "auto s = R\"tag({ \" {\n{ )tag\";",
        "auto s = u8R\"tag(\"{\")tag\";",
        "int values[] = {1, 2};",
    }) |text| {
        try testing.expectEqualStrings("\n", modalOpenText(text, text.len, false, "cpp", &.{}, &out));
    }
    for ([_][]const u8{
        "int main() { // }",
        "int main() { /* } */",
        "/* { */ int main() {",
        "/* comment\n} */ int main() {",
        "if (value > 1'000) {",
        "if (c == u8'{') {",
        "if (s == R\"tag({)tag\") {",
    }) |text| {
        try testing.expectEqualStrings("\n\t", modalOpenText(text, text.len, false, "cpp", &.{}, &out));
    }
}

test "C modal open places the caret inside braces and undoes in one step" {
    const text = "int main() {\n}\n";
    var h = harness_mod.Harness.init(testing.allocator);
    defer h.deinit();
    try h.editor().insertText(text);
    try h.editor().cursorTo(0);
    var modal = modal_mod.Modal.init(testing.allocator);
    defer modal.deinit();
    modal.enabled = true;
    var effect = try modal.key(.{ .text = text, .cursor = 0 }, 'o');
    var out: [257]u8 = undefined;
    effect.open.text = modalOpenText(text, 0, false, "c", &.{}, &out);
    var save = false;
    var quit = false;
    var confirm_discard: ?u64 = null;
    var status_message: []const u8 = "";
    var clipboard: platform_mod.Platform = undefined;
    try applyModalEffect(&h, effect, .{
        .save = &save,
        .quit = &quit,
        .confirm_discard = &confirm_discard,
        .status_message = &status_message,
        .clipboard = &clipboard,
        .modal = &modal,
    });
    try h.refreshDisplay();
    try testing.expectEqualStrings("\t", h.display().lines[1]);
    try testing.expectEqualStrings("}", h.display().lines[2]);
    try testing.expectEqual(@as(usize, 14), h.editor().cursor);
    try testing.expectEqual(modal_mod.Mode.insert, modal.mode);
    try testing.expect(try h.editor().undo());
    const restored = try h.editor().buffer.bytes(testing.allocator);
    defer testing.allocator.free(restored);
    try testing.expectEqualStrings(text, restored);
    try testing.expect(try h.editor().redo());
    try testing.expectEqual(@as(usize, 14), h.editor().cursor);
}

test "formatter feedback names missing tools and toast uses available width" {
    try testing.expectEqualStrings(
        "Python formatter missing — install ruff or black; saved unformatted",
        missingFormatterMessage("main.py"),
    );
    // (1374, 20): a 900px-wide message fits the viewport; an 1800px one is
    // clipped to the available width and the text shrinks accordingly.
    const fits = toastRect(1374, 20, 900, 100);
    try testing.expectEqual(@as(f32, 29), toastCopyWidth(20));
    try testing.expectEqual(@as(f32, 99), toastCopyWidth(68));
    try testing.expectEqual(@as(f32, 956), fits.w);
    try testing.expectEqual(@as(f32, 410), fits.x);
    try testing.expectEqual(@as(f32, 900), fits.text_w);
    try testing.expectEqual(@as(f32, 1337), fits.copy_x);
    const clipped = toastRect(1374, 20, 1800, 100);
    try testing.expectEqual(@as(f32, 1358), clipped.w);
    try testing.expectEqual(@as(f32, 1302), clipped.text_w);
    try testing.expectEqualStrings(
        "Python formatter failed — check LSP diagnostics; saved unformatted",
        failedFormatterMessage("main.py"),
    );
}

test "wordRangeAt spans the run at the cursor or the next word" {
    // Mid-word: the whole run around the cursor.
    const mid = wordRangeAt("one two three", 5).?;
    try testing.expectEqual(@as(usize, 4), mid.start);
    try testing.expectEqual(@as(usize, 7), mid.end);
    // Between words: the next word starting at or after the cursor.
    const between = wordRangeAt("one two", 3).?;
    try testing.expectEqual(@as(usize, 4), between.start);
    try testing.expectEqual(@as(usize, 7), between.end);
    try testing.expect(wordRangeAt("   ", 1) == null);
    try testing.expect(wordRangeAt("one", 3) == null);
}

test "nextWordOccurrence steps through occurrences and wraps" {
    const text = "foo bar foo";
    // Cursor inside the first occurrence: forward lands on the second.
    try testing.expectEqual(@as(?usize, 8), nextWordOccurrence(text, 1, true));
    // Cursor inside the first occurrence: backward has none before, wraps
    // to the last occurrence.
    try testing.expectEqual(@as(?usize, 8), nextWordOccurrence(text, 1, false));
    // Cursor inside the second occurrence: forward wraps to the first,
    // backward steps to the first.
    try testing.expectEqual(@as(?usize, 0), nextWordOccurrence(text, 9, true));
    try testing.expectEqual(@as(?usize, 0), nextWordOccurrence(text, 9, false));
    // Cursor outside any occurrence: the nearest occurrence starting in
    // the requested direction; `bar` occurs once, so the gap before it has
    // nothing behind it to step to.
    try testing.expectEqual(@as(?usize, 4), nextWordOccurrence(text, 3, true));
    try testing.expectEqual(@as(?usize, null), nextWordOccurrence(text, 3, false));
    // A cursor past the last word wraps forward to the first occurrence.
    try testing.expectEqual(@as(?usize, 0), nextWordOccurrence(text, text.len, true));
    // A single occurrence has no other occurrence to step to.
    try testing.expectEqual(@as(?usize, null), nextWordOccurrence("only", 1, true));
    try testing.expectEqual(@as(?usize, null), nextWordOccurrence("only", 1, false));
}

test "nextWordOccurrence treats whole words across lines" {
    const text = "foo\nbar\nfoo bar\n";
    // Multi-line occurrences: forward from the first `foo` lands on the
    // second line's; backward from that one steps (and wraps) to it.
    try testing.expectEqual(@as(?usize, 8), nextWordOccurrence(text, 1, true));
    try testing.expectEqual(@as(?usize, 8), nextWordOccurrence(text, 1, false));
    try testing.expectEqual(@as(?usize, 0), nextWordOccurrence(text, 9, true));
    try testing.expectEqual(@as(?usize, 0), nextWordOccurrence(text, 9, false));
    try testing.expectEqual(@as(?usize, 4), nextWordOccurrence(text, 13, true));
    // A cursor past the last word: forward wraps to the first `bar`,
    // backward stays on the last one.
    try testing.expectEqual(@as(?usize, 4), nextWordOccurrence(text, 16, true));
    try testing.expectEqual(@as(?usize, 12), nextWordOccurrence(text, 16, false));
    // Underscores and digits count as word bytes, so `foo_2` is a word of
    // its own: no bare `foo` line matches it, but `foo` still steps
    // between its own occurrences.
    const underscores = "foo_2 foo\nfoo\n";
    try testing.expectEqual(@as(?usize, null), nextWordOccurrence(underscores, 1, true));
    try testing.expectEqual(@as(?usize, 10), nextWordOccurrence(underscores, 7, true));
}

test "jumpWordOccurrence moves the caret to the next occurrence" {
    var h = harness_mod.Harness.init(testing.allocator);
    defer h.deinit();
    try h.editor().insertText("alpha beta alpha\n");
    try h.editor().cursorTo(2);
    const message = try jumpWordOccurrence(&h, testing.allocator, 1);
    try testing.expect(message == null);
    try testing.expectEqual(@as(usize, 11), h.editor().cursor);
    // From the last occurrence, forward wraps back to the first.
    const wrapped = try jumpWordOccurrence(&h, testing.allocator, 1);
    try testing.expect(wrapped == null);
    try testing.expectEqual(@as(usize, 0), h.editor().cursor);
}

test "jumpWordOccurrence reports a blocked jump without moving" {
    var h = harness_mod.Harness.init(testing.allocator);
    defer h.deinit();
    try h.editor().insertText("only one\n");
    try h.editor().cursorTo(1);
    try testing.expectEqualStrings(
        "no other occurrence",
        (try jumpWordOccurrence(&h, testing.allocator, 1)).?,
    );
    try testing.expectEqual(@as(usize, 1), h.editor().cursor);
    // A cursor on whitespace with no word has nothing to search for.
    try h.editor().cursorTo(8);
    try testing.expectEqualStrings(
        "no word at cursor",
        (try jumpWordOccurrence(&h, testing.allocator, -1)).?,
    );
    try testing.expectEqual(@as(usize, 8), h.editor().cursor);
}

test "create prompt supports readline editing and UTF-8 boundaries" {
    var prompt: CreatePrompt = .{};
    prompt.open(.file);
    prompt.insert("café.py");
    prompt.home();
    prompt.right();
    prompt.delete();
    try testing.expectEqualStrings("cfé.py", prompt.text());
    prompt.end();
    prompt.backspace();
    try testing.expectEqualStrings("cfé.p", prompt.text());
    prompt.home();
    prompt.insert("new_");
    try testing.expectEqualStrings("new_cfé.p", prompt.text());
    prompt.close();
    try testing.expect(prompt.kind == null);
}

test "startup editor overrides restored fullscreen and competing keyboard owners" {
    const nodes = [_]panes_mod.SavedNode{
        .{ .orientation = .vertical },
        .{ .kind = .editor },
        .{ .orientation = .horizontal },
        .{ .kind = .chat },
        .{ .orientation = .vertical },
        .{ .kind = .terminal },
        .{ .kind = .file_tree },
    };
    for (1..4) |ordinal| {
        var panes = try panes_mod.PaneTree.fromSaved(testing.allocator, .{
            .nodes = &nodes,
            .active_ordinal = ordinal,
            .fullscreen = true,
        });
        defer panes.deinit();
        var terminal = try terminal_mod.Terminal.init(testing.allocator, .{});
        defer terminal.deinit();
        terminal.visible = true;
        terminal.focused = true;
        var tree = file_tree_mod.FileTree.init(testing.allocator);
        defer tree.deinit();
        tree.setVisible(true);

        try testing.expectEqual(panes_mod.PaneKind.editor, focusStartup(&panes, &terminal, &tree, true));
        try testing.expect(documentFocused(.{
            .pane_kind = panes.activeKind(),
            .terminal = terminal.focused,
            .tree_visible = tree.isVisible(),
            .tree = tree.focused,
        }));
        try testing.expect(terminal.isVisible() and tree.isVisible());
        var geometry: [panes_mod.max_panes]panes_mod.PaneGeometry = undefined;
        const count = try panes.layout(.{ .x = 0, .y = 0, .w = 800, .h = 600 }, &geometry);
        try testing.expectEqual(@as(usize, 1), count);
        try testing.expectEqual(panes_mod.PaneKind.editor, geometry[0].kind);
        try testing.expect(!panes.canUndo());
    }
}

test "startup without editor chooses visible chat terminal tree then remaining pane" {
    var panes = try panes_mod.PaneTree.fromSaved(testing.allocator, .{
        .nodes = &.{.{ .kind = .chat }},
    });
    defer panes.deinit();
    var terminal = try terminal_mod.Terminal.init(testing.allocator, .{});
    defer terminal.deinit();
    terminal.visible = true;
    terminal.focused = true;
    var tree = file_tree_mod.FileTree.init(testing.allocator);
    defer tree.deinit();
    tree.setVisible(true);

    try testing.expectEqual(panes_mod.PaneKind.chat, focusStartup(&panes, &terminal, &tree, true));
    try testing.expect(!terminal.focused and !tree.focused);
    // Chrome panels remain eligible even without a corresponding split leaf.
    try testing.expectEqual(panes_mod.PaneKind.terminal, focusStartup(&panes, &terminal, &tree, false));
    try testing.expect(terminal.focused and !tree.focused);
    terminal.visible = false;
    try testing.expectEqual(panes_mod.PaneKind.file_tree, focusStartup(&panes, &terminal, &tree, false));
    try testing.expect(!terminal.focused and tree.focused);
    tree.setVisible(false);
    try testing.expectEqual(panes_mod.PaneKind.chat, focusStartup(&panes, &terminal, &tree, false));
    try testing.expect(!terminal.focused and !tree.focused);
}

test "keyboard owner hides the document caret behind focused surfaces" {
    try testing.expect(documentFocused(.{}));
    inline for ([_]FocusState{
        .{ .pane_kind = .file_tree },
        .{ .terminal = true },
        .{ .tree_visible = true, .tree = true },
        .{ .picker = true },
        .{ .find = true },
        .{ .remote_prompt = true },
        .{ .create_prompt = true },
        .{ .agent_prompt = true },
        .{ .edit_prompt = true },
        .{ .close_prompt = true },
    }) |state| try testing.expect(!documentFocused(state));
    // A stale focus bit on a hidden tree cannot steal the visible editor.
    try testing.expect(documentFocused(.{ .tree_visible = false, .tree = true }));
}

test "inline edit prompt edits on codepoint boundaries and refuses bad text" {
    var prompt: EditPrompt = .{};
    prompt.open();
    try testing.expect(prompt.insert("h\u{e9}llo"));
    try testing.expectEqualStrings("h\u{e9}llo", prompt.text());
    prompt.backspace();
    try testing.expectEqualStrings("h\u{e9}ll", prompt.text());
    prompt.home();
    prompt.right(); // past 'h'
    prompt.right(); // past '\u{e9}' as one codepoint
    try testing.expect(prompt.insert("X"));
    try testing.expectEqualStrings("h\u{e9}Xll", prompt.text());
    prompt.delete();
    try testing.expectEqualStrings("h\u{e9}Xl", prompt.text());
    try testing.expect(!prompt.insert("\n"));
    try testing.expect(!prompt.insert("\xff"));
    try testing.expectEqualStrings("h\u{e9}Xl", prompt.text());
    // Capacity is a byte bound and never splits the input it accepted.
    const full = try testing.allocator.alloc(u8, edit_prompt_capacity + 1);
    defer testing.allocator.free(full);
    @memset(full, 'a');
    var fresh: EditPrompt = .{};
    fresh.open();
    try testing.expect(fresh.insert(full[0..edit_prompt_capacity]));
    try testing.expect(!fresh.insert("b"));
}

test "the edit dock reserves source space and clears the terminal tab" {
    const bounds: batcher_mod.Rect = .{ .x = 280, .y = 120, .w = 720, .h = 340 };
    const tab: batcher_mod.Rect = .{ .x = 805, .y = 435, .w = 187, .h = 25 };
    const first = EditPromptLayout.init(bounds, 292, tab, 30, 12, 0, 0, false).?;
    const review = EditPromptLayout.init(bounds, 292, tab, 30, 12, 0, 0, true).?;
    const menu = EditPromptLayout.init(bounds, 292, tab, 30, 12, 9, 8, true).?;
    for ([_]EditPromptLayout{ first, review, menu }) |layout| {
        const input = layout.inputRect();
        try testing.expect(layout.dock.y >= bounds.y + 30);
        try testing.expect(layout.dock.y < input.y);
        try testing.expect(input.y + input.h <= tab.y);
        try testing.expectEqual(bounds.x + bounds.w - 24, input.x + input.w);
        try testing.expect(input.w > layout.model.w + layout.submit.w);
        try testing.expect(layout.submit.x + layout.submit.w < tab.x);
        try testing.expectEqual(bounds.y + bounds.h, layout.dock.y + layout.dock.h);
    }
    try testing.expect(menu.dock.y < review.dock.y);
    const item = menu.modelRow(menu.rows - 1);
    try testing.expectEqual(@as(?usize, 8), menu.modelAt(item.x + 1, item.y + 1));
}

test "review hint row sits between source lines and has no source position" {
    const rows: ReviewRows = .{ .hint = 2 };
    try testing.expectEqual(@as(usize, 1), rows.rowForLine(1));
    try testing.expectEqual(@as(usize, 3), rows.rowForLine(2));
    try testing.expectEqual(@as(?usize, null), rows.lineAtRow(2));
    try testing.expectEqual(@as(?usize, 2), rows.lineAtRow(3));
    try testing.expectEqual(LineRange{ .first = 1, .count = 2 }, rows.visibleLines(.{ .first = 1, .count = 3 }));
    try testing.expectEqual(LineRange{ .first = 2, .count = 0 }, rows.visibleLines(.{ .first = 2, .count = 1 }));
    try testing.expectEqual(@as(usize, 3), rows.rowCount(2));
}

test "repeated direct Enter edits refresh before a later letter" {
    var h = harness_mod.Harness.init(testing.allocator);
    defer h.deinit();
    h.editor().tabs_for_indent = true;
    for (0..4) |index| {
        try h.editor().newline();
        try testing.expect(try refreshDisplayIfStale(&h));
        try testing.expectEqual(index + 2, h.display().lines.len);
        try testing.expectEqual(index + 1, h.display().cursor_line);
        try testing.expect(!try refreshDisplayIfStale(&h));
    }
    try h.push(.{ .insert_text = "x" });
    _ = try h.run();
    try testing.expectEqualStrings("x", h.display().lines[4]);
}

test "visual clipboard replacement is one undoable transaction" {
    const source = "abcd\nefgh\n";
    for ([_]modal_mod.Mode{ .visual, .visual_line, .visual_block }) |mode| {
        var h = harness_mod.Harness.init(testing.allocator);
        defer h.deinit();
        try h.editor().insertText(source);
        const cursor: usize = if (mode == .visual_block) 7 else 2;
        try h.editor().cursorTo(cursor);
        h.editor().setSelectionAnchor(1);
        var modal = modal_mod.Modal.init(testing.allocator);
        defer modal.deinit();
        modal.enabled = true;
        modal.mode = mode;
        const effect = try modal.key(.{
            .text = source,
            .cursor = cursor,
            .anchor = 1,
            .block_anchor = .{ .line = 0, .column = 1 },
            .clipboard_text = "λ",
        }, 'p');
        var save = false;
        var quit = false;
        var confirm: ?u64 = null;
        var status: []const u8 = "";
        // Replacement must not publish deleted text to the clipboard. No SDL
        // platform is needed for this command-layer/undo integration check.
        var clipboard: platform_mod.Platform = undefined;
        try applyModalEffect(&h, effect, .{
            .save = &save,
            .quit = &quit,
            .confirm_discard = &confirm,
            .status_message = &status,
            .clipboard = &clipboard,
            .modal = &modal,
        });
        const expected = switch (mode) {
            .visual => "aλd\nefgh\n",
            .visual_line => "λefgh\n",
            .visual_block => "aλd\neλh\n",
            else => unreachable,
        };
        const replaced = try h.editor().buffer.bytes(testing.allocator);
        defer testing.allocator.free(replaced);
        try testing.expectEqualStrings(expected, replaced);
        try testing.expect(h.editor().selection_anchor == null);
        try testing.expect(try h.editor().undo());
        const undone = try h.editor().buffer.bytes(testing.allocator);
        defer testing.allocator.free(undone);
        try testing.expectEqualStrings(source, undone);
        try testing.expect(try h.editor().redo());
        const redone = try h.editor().buffer.bytes(testing.allocator);
        defer testing.allocator.free(redone);
        try testing.expectEqualStrings(expected, redone);
    }
}

test "repeated folder toggles invalidate idle frames even when selection does not move" {
    var tree = file_tree_mod.FileTree.init(testing.allocator);
    defer tree.deinit();
    const refresh = try tree.beginRefresh("/project");
    try tree.appendScanEntry(refresh, .{ .path = "child/file.txt", .kind = .file });
    try tree.finishRefresh(refresh);
    const child = tree.lookup("/project/child").?;
    tree.selected = child;
    var summary = FrameStateSummary{ .tree_selected = child, .tree_generation = tree.revision };
    const closed = stateFingerprint(summary);
    _ = tree.toggleExpanded(child);
    summary.tree_generation = tree.revision;
    const opened = stateFingerprint(summary);
    try testing.expect(closed != opened);
    _ = tree.toggleExpanded(child);
    summary.tree_generation = tree.revision;
    try testing.expect(opened != stateFingerprint(summary));
    const visible = stateFingerprint(summary);
    summary.tree_visible = false;
    try testing.expect(visible != stateFingerprint(summary));
    summary.tree_visible = true;
    const unfocused = stateFingerprint(summary);
    summary.tree_focused = true;
    try testing.expect(unfocused != stateFingerprint(summary));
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

test "PDF buffers keep their path without journaling binary bytes and preserve Markdown preview state" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &directory);
    const first = try std.mem.concat(a, u8, &.{ directory[0..len], "/first.md" });
    defer a.free(first);
    const second = try std.mem.concat(a, u8, &.{ directory[0..len], "/second.pdf" });
    const third = try std.mem.concat(a, u8, &.{ directory[0..len], "/third.txt" });
    defer a.free(third);
    defer a.free(second);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "first.md", .data = "# Original\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "second.pdf", .data = "%PDF-1.4\n\x00binary bytes" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "third.txt", .data = "third" });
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
    var active_slot: usize = std.math.maxInt(usize);
    var next_slot: usize = 0;
    var request: OpenRequest = .{ .allocator = a, .io = testing.io, .path = first, .harness = &h, .highlight = &syntax, .buffers = &buffers, .active_slot = &active_slot, .next_slot = &next_slot, .extensions = &runtime, .journal = &journal, .unsaved = &dirty, .lsp = &lsp, .lsp_language = &language, .lsp_phase = &phase, .read_only = &read_only, .source_stamp = &stamp, .open_path = &path, .open_path_owned = &owned };
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    h.editor().markdown_preview = true;
    h.editor().document_scroll = 123;
    try h.editor().insertText("unsaved");
    dirty = true;
    const local = try h.editor().buffer.bytes(a);
    defer a.free(local);
    request.path = second;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expectEqualStrings(second, path.?);
    try testing.expect(read_only);
    try testing.expect(journal == null);
    try testing.expect(!dirty);
    try testing.expectEqual(@as(usize, 0), h.editor().buffer.length());
    h.editor().pdf_page = 2;
    request.path = first;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    const restored = try h.editor().buffer.bytes(a);
    defer a.free(restored);
    try testing.expectEqualStrings(local, restored);
    try testing.expect(h.editor().markdown_preview);
    try testing.expectEqual(@as(f32, 123), h.editor().document_scroll);
    try testing.expect(dirty);
    request.path = second;
    try testing.expectEqual(OpenOutcome.opened, try openFileInSession(request));
    try testing.expectEqual(@as(u32, 2), h.editor().pdf_page);
    try testing.expect(read_only and journal == null);
    const disk = try tmp.dir.readFileAlloc(testing.io, "second.pdf", a, .limited(1024));
    defer a.free(disk);
    try testing.expectEqualStrings("%PDF-1.4\n\x00binary bytes", disk);
}

test "notebook Vim ranges cannot delete or replace hidden cell metadata" {
    const bounds = notebook_canvas_mod.codecRange{ .start = 5, .end = 12 };
    const deletion = fencedNotebookEffect(.{ .delete = .{ .start = 0, .end = 100 } }, bounds);
    try testing.expectEqual(@as(usize, 5), deletion.delete.start);
    try testing.expectEqual(@as(usize, 12), deletion.delete.end);
    const replacement = fencedNotebookEffect(.{ .replace = .{ .range = .{ .start = 0, .end = 100 }, .text = "replacement" } }, bounds);
    try testing.expect(replacement == .command_failed);
    const open = fencedNotebookEffect(.{ .open = .{ .at = 100, .text = "\n" } }, bounds);
    try testing.expectEqual(@as(usize, 12), open.open.at);
}

test "panel sizing reserves document space and restores requested sizes after window growth" {
    var slot: WorkspaceChrome = .{ .terminal_height_px = 400, .chat_width_px = 500 };
    var panes = try panes_mod.PaneTree.init(testing.allocator);
    defer panes.deinit();
    var terminal = try terminal_mod.Terminal.init(testing.allocator, .{});
    defer terminal.deinit();
    const large = [2]u32{ 1280, 900 };
    const small = [2]u32{ 600, 300 };
    try testing.expectEqual(@as(f32, 400), terminalHeight(&slot, &panes, &terminal, large, 20, false));
    const available = statusBarTopPx(small[1], 20) - documentTopPx(20, false, false);
    try testing.expectEqual(available - 96, terminalHeight(&slot, &panes, &terminal, small, 20, false));
    try testing.expectEqual(@as(f32, 160), chatWidth(&slot, small[0], 280));
    try testing.expectEqual(@as(f32, 0), chatWidth(&slot, 320, 280));
    try testing.expectEqual(@as(f32, 500), chatWidth(&slot, large[0], 280));
    try testing.expectEqual(@as(f32, 400), terminalHeight(&slot, &panes, &terminal, large, 20, false));
    slot.terminal_height_px = 1;
    slot.chat_width_px = 1;
    try testing.expectEqual(@as(f32, 96), terminalHeight(&slot, &panes, &terminal, large, 20, false));
    try testing.expectEqual(@as(f32, 160), chatWidth(&slot, large[0], 280));
}

test "fullscreen projects editor and terminal without changing owned workspace presentation" {
    var layouts = try panes_mod.WorkspaceLayouts.init(testing.allocator);
    defer layouts.deinit();
    const panes = layouts.current();
    var terminal = try terminal_mod.Terminal.init(testing.allocator, .{});
    defer terminal.deinit();
    const tab = try terminal.openTab("retained shell");
    terminal.visible = true;
    terminal.focused = false;
    var tree = file_tree_mod.FileTree.init(testing.allocator);
    defer tree.deinit();
    tree.setVisible(true);
    const slot: WorkspaceChrome = .{ .initialized = true, .tree_visible = true, .terminal_visible = true, .chat_visible = true, .tree_width_px = 387, .terminal_height_px = 251, .chat_width_px = 433 };
    const size = [2]u32{ 1400, 1000 };
    const height = terminalHeight(&slot, panes, &terminal, size, 20, false);
    const width = chatWidth(&slot, size[0], slot.tree_width_px);
    var slots: [panes_mod.max_workspaces]WorkspaceChrome = @splat(.{});
    slots[0] = slot;
    const prefs = currentUIPreferences(&slots, 0, &tree, slot.tree_width_px, 20, false, false);

    try panes.toggleFullscreen();
    try testing.expect(!treeShown(panes, &tree));
    try testing.expect(!terminalShown(panes, &terminal));
    try testing.expect(!chatShown(panes, true));
    try testing.expectEqual(@as(f32, 0), terminalHeight(&slot, panes, &terminal, size, 20, false));
    try panes.toggleFullscreen();
    try testing.expect(treeShown(panes, &tree));
    try testing.expect(terminalShown(panes, &terminal));
    try testing.expect(chatShown(panes, true));
    try testing.expectEqual(height, terminalHeight(&slot, panes, &terminal, size, 20, false));

    terminal.focused = true;
    try panes.toggleFullscreen();
    try testing.expect(terminalShown(panes, &terminal));
    try testing.expect(!treeShown(panes, &tree));
    try testing.expectEqual(statusBarTopPx(size[1], 20) - sidebarTopPx(20, false), terminalHeight(&slot, panes, &terminal, size, 20, false));
    _ = terminalHeight(&slot, panes, &terminal, .{ 700, 400 }, 20, false);
    try testing.expect(terminal.focused);
    try testing.expectEqual(@as(?usize, tab), terminal.activeTabId());
    try terminal.enqueueInputActive("still the same shell");
    var input: [64]u8 = undefined;
    try testing.expectEqualStrings("still the same shell", input[0..terminal.activeTab().?.peekInput(&input)]);

    // The pane tree remains the only fullscreen state, including workspace ownership.
    const second = try layouts.switchTo(1);
    try second.toggleFullscreen();
    try testing.expect(!second.isFullscreen());
    try testing.expect((try layouts.switchTo(0)).isFullscreen());
    const saved = try panes.exportLayout(testing.allocator);
    defer testing.allocator.free(saved.nodes);
    try testing.expect(saved.fullscreen);
    try testing.expect(tree.isVisible() and terminal.isVisible());
    try testing.expectEqualDeep(prefs, currentUIPreferences(&slots, 0, &tree, slot.tree_width_px, 20, false, false));
    try panes.toggleFullscreen();
    try testing.expectEqual(height, terminalHeight(&slot, panes, &terminal, size, 20, false));
    try testing.expectEqual(width, chatWidth(&slot, size[0], slot.tree_width_px));
    try testing.expect(terminal.focused and treeShown(panes, &tree));
}
