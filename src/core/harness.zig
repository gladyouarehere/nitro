//! core/harness — headless driver: input queue → editor core → display list.
//!
//! The `Harness` owns an `EditorState`, a FIFO input queue, and a per-display
//! arena. Each `step()` applies exactly one queued event through the
//! `EditorState` (all mutations via the command layer, decision #15), then
//! rebuilds the `DisplayList` from scratch in the arena — reset with
//! `retain_capacity` so the loop shape already matches the zero-alloc GPU
//! frame loop that arrives later. `refreshDisplay()` performs the same rebuild
//! after an out-of-band transaction without consuming an event.
//!
//! Only an applied `step()` folds the display list into the rolling Wyhash
//! (`display_hasher`), which keeps `runScript`'s deterministic replay oracle
//! defined solely by its queued events. Refreshes never alter replay hashes.

const std = @import("std");
const state_mod = @import("../editor/state.zig");

const EditorState = state_mod.EditorState;

/// One queued input event. `insert_text` bytes are borrowed: the caller
/// must keep them alive until the event is applied; the command layer
/// copies what it retains.
pub const InputEvent = union(enum) {
    insert_text: []const u8,
    clipboard_copy,
    clipboard_paste,
    backspace,
    delete_forward,
    newline,
    cursor_left,
    cursor_right,
    cursor_up,
    cursor_down,
    cursor_home,
    cursor_end,
    cursor_left_select,
    cursor_right_select,
    cursor_up_select,
    cursor_down_select,
    cursor_home_select,
    cursor_end_select,
    cursor_add_up,
    cursor_add_down,
    cursor_remove,
    undo,
    redo,
    goto_definition,
    find_references,
    /// Meta+S: picker over the open document's LSP symbols.
    lsp_symbols,
    lsp_status,
    lsp_restart,
    lsp_mode,
    /// M-x "install language support": current file's language, or a
    /// language picker when no typed file is open.
    install_language_support,
    tags_mode,
    tags_generate,
    tags_reload,
    tags_status,
    tags_find,
    completion_request,
    completion_accept,
    completion_dismiss,
    /// Ctrl+E: request a streamed AI edit of the cursor's current line.
    edit_request,
    /// Ctrl+K: request an inline AI edit at the cursor.
    agent_inline_request,
    /// Meta+[ / Meta+]: jump to the previous/next occurrence of the word
    /// under the cursor. While an AI timeline is visible the same keys scrub
    /// it instead; the runner owns that gate.
    word_previous,
    word_next,
    /// Vim Ctrl+D / Ctrl+U and Meta+. / Meta+,: move the caret and the view
    /// half a screen down/up, keeping the caret's row on screen.
    scroll_half_page_down,
    scroll_half_page_up,
    /// Vim `zz`: scroll so the caret line sits in the middle of the view.
    scroll_center,
    /// Scheme evaluation is available from M-x; Meta+B evaluates the whole
    /// buffer and Meta+D describes the symbol. Meta+E owns the file tree.
    scheme_eval_form,
    scheme_eval_buffer,
    /// Ctrl+. expands the form at the cursor in place (macroexpansion view).
    scheme_expand_form,
    /// Meta+D describes the symbol at the cursor (binding, type, arity).
    scheme_describe,
    /// Meta+R opens a raw Chez REPL terminal tab.
    scheme_repl,
    notebook_run_cell,
    notebook_run_advance,
    notebook_run_all,
    notebook_run_through,
    notebook_pin_baseline,
    notebook_clear_baseline,
    notebook_inspect_data,
    notebook_restore_baseline,
    notebook_interrupt,
    notebook_restart,
    notebook_clear_outputs,
    notebook_export_python,
    notebook_export_ipynb,
    notebook_next_cell,
    notebook_previous_cell,
    notebook_insert_code,
    notebook_insert_markdown,
    chat_request,
    /// Ctrl+Alt+V: open the visual-block selection modal.
    modal_visual_block,
    /// Alt+Up/Down move the selected post-stream review hunk.
    hunk_previous,
    hunk_next,
    /// Alt+Enter accepts and Alt+Backspace rejects the selected hunk.
    hunk_accept,
    hunk_reject,
    /// Ctrl+S: explicit save of a file-backed session.
    save,
    font_increase,
    format_buffer,
    font_decrease,
    font_reset,
    font_increase_all,
    font_decrease_all,
    font_reset_all,
    /// Named-command actions that do not otherwise have a core input event.
    quit,
    /// Mode tabs: a fresh editor / reverse-engineering program in its own
    /// tab, starting in the current mode's folder.
    editor_mode,
    reverse_mode,
    /// Shift+Alt+E / Shift+Alt+R: switch to the most recently used editor or
    /// reverse-engineering program, spawning it when none is open.
    program_editor,
    program_reverse,
    toggle_modal,
    toggle_line_numbers,
    palette,
    picker_files,
    /// Ctrl+F: the non-modal find bar. Runner-intercepted like the picker.
    find_open,
    /// M-c: project-wide text search in the picker window (native, no
    /// external grep). Runner-intercepted like the other pickers.
    search_open,
    picker_buffers,
    /// M-o/M-i walk backward/forward through the visited buffer history.
    buffer_history_previous,
    buffer_history_next,
    extension_command: usize,
    picker_next,
    terminal_control: u8,
    buffer_close,
    workspace_switch: usize,
    tree_create_file,
    tree_create_directory,
    tree_navigate_back,
    tree_navigate_forward,
    tree_open_directory,
    workspace_picker,
    /// M-U opens the command-history picker; M-u reruns its newest entry.
    run_shell_command,
    run_last_shell_command,
    /// Non-document editor-surface controls are intercepted by the runner.
    file_tree_toggle,
    terminal_toggle,
    terminal_new_tab,
    terminal_select_tab: usize,
    pane_fullscreen,
    pane_split_vertical,
    pane_split_horizontal,
    pane_close,
    pane_focus_left,
    pane_focus_down,
    pane_focus_up,
    pane_focus_right,
    pane_swap_left,
    pane_swap_down,
    pane_swap_up,
    pane_swap_right,
    /// Platform input is translated here but consumed by the interactive
    /// runner, not by the headless document core.
    mouse_button_down: MouseButton,
    mouse_button_up: MouseButton,
    mouse_motion: MousePoint,
    mouse_wheel: MouseWheel,
};

pub const MousePoint = struct { x: f32, y: f32 };
pub const MouseButton = struct { x: f32, y: f32, button: u8, clicks: u8 = 1 };
pub const MouseWheel = struct {
    x: f32,
    y: f32,
    /// Pointer location in logical window coordinates at the wheel event.
    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
};

pub const DisplayCursor = struct {
    line: usize,
    col: usize,
};

/// Render-ready snapshot of the editor content (v1):
/// `cursor_col` counts BYTES from the line start. All `lines` slices are
/// arena-owned copies valid until the next display rebuild.
pub const DisplayList = struct {
    lines: []const []const u8,
    line_offsets: []const usize,
    cursor_line: usize,
    cursor_col: usize,
    cursors: []const DisplayCursor,
    /// Selected byte range, or null. Not folded into the replay hash.
    selection: ?EditorState.Range,
    generation: u64,
};

/// Headless driver: input queue → editor core → display list.
pub const Harness = struct {
    allocator: std.mem.Allocator,
    editor_state: EditorState,
    /// Arena reset (retain capacity) at the start of every display rebuild;
    /// keeps the per-step-rebuild loop shape the zero-alloc GPU frame loop
    /// will require later.
    step_arena: std.heap.ArenaAllocator,
    queue: std.ArrayList(InputEvent),
    queue_head: usize,
    display_list: DisplayList,
    /// Rolling hash folded after every applied step (see file docs).
    display_hasher: std.hash.Wyhash,

    pub fn init(allocator: std.mem.Allocator) Harness {
        return .{
            .allocator = allocator,
            .editor_state = EditorState.init(allocator),
            .step_arena = std.heap.ArenaAllocator.init(allocator),
            .queue = .empty,
            .queue_head = 0,
            // An empty document renders as exactly one empty line.
            .display_list = .{
                .lines = &.{""},
                .line_offsets = &.{0},
                .cursor_line = 0,
                .cursor_col = 0,
                .cursors = &.{.{ .line = 0, .col = 0 }},
                .selection = null,
                .generation = 0,
            },
            .display_hasher = std.hash.Wyhash.init(0),
        };
    }

    pub fn deinit(self: *Harness) void {
        self.queue.deinit(self.allocator);
        self.editor_state.deinit();
        self.step_arena.deinit();
    }

    /// Queues `event` at the tail of the input queue.
    pub fn push(self: *Harness, event: InputEvent) !void {
        try self.queue.append(self.allocator, event);
    }

    /// Applies ONE queued event via the editor state, rebuilds the display
    /// list from the step arena, and folds it into the rolling display
    /// hash. Returns false when the queue was empty (no state change, the
    /// previous display list stays valid).
    pub fn step(self: *Harness) !bool {
        if (self.queue_head >= self.queue.items.len) return false;
        const event = self.queue.items[self.queue_head];
        self.queue_head += 1;
        if (self.queue_head == self.queue.items.len) {
            // Drained: reclaim the consumed prefix for the next batch.
            self.queue.clearRetainingCapacity();
            self.queue_head = 0;
        }

        const ed = self.editor();
        switch (event) {
            .insert_text => |text| try ed.insertText(text),
            .backspace => try ed.backspace(),
            .delete_forward => try ed.deleteForward(),
            .newline => try ed.newline(),
            .cursor_left => {
                ed.clearSelection();
                try ed.moveCursor(-1);
            },
            .cursor_right => {
                ed.clearSelection();
                try ed.moveCursor(1);
            },
            .cursor_up => {
                ed.clearSelection();
                try ed.moveCursorLine(-1);
            },
            .cursor_down => {
                ed.clearSelection();
                try ed.moveCursorLine(1);
            },
            .cursor_home => {
                ed.clearSelection();
                try ed.moveCursorHome();
            },
            .cursor_end => {
                ed.clearSelection();
                try ed.moveCursorEnd();
            },
            .cursor_left_select => try ed.moveCursorSelect(-1),
            .cursor_right_select => try ed.moveCursorSelect(1),
            .cursor_up_select => try ed.moveCursorLineSelect(-1),
            .cursor_down_select => try ed.moveCursorLineSelect(1),
            .cursor_home_select => try ed.moveCursorHomeSelect(),
            .cursor_end_select => try ed.moveCursorEndSelect(),
            .cursor_add_up => try ed.addCursorUp(),
            .cursor_add_down => try ed.addCursorDown(),
            .cursor_remove => ed.removeCursor(),
            .undo => {
                _ = try ed.undo();
            },
            .redo => {
                _ = try ed.redo();
            },
            // Presentation/controller commands are intercepted by the real
            // editor runner. The headless harness deliberately treats them
            // as non-mutating events.
            .goto_definition,
            .find_references,
            .lsp_symbols,
            .lsp_status,
            .lsp_restart,
            .lsp_mode,
            .install_language_support,
            .tags_mode,
            .tags_generate,
            .tags_reload,
            .tags_status,
            .tags_find,
            .completion_request,
            .completion_accept,
            .completion_dismiss,
            .edit_request,
            .agent_inline_request,
            .chat_request,
            .modal_visual_block,
            .clipboard_copy,
            .clipboard_paste,
            .save,
            .format_buffer,
            .font_increase,
            .font_decrease,
            .font_reset,
            .font_increase_all,
            .font_decrease_all,
            .font_reset_all,
            .quit,
            .toggle_modal,
            .toggle_line_numbers,
            .palette,
            .picker_files,
            .tree_create_file,
            .tree_create_directory,
            .tree_navigate_back,
            .tree_navigate_forward,
            .tree_open_directory,
            .find_open,
            .picker_buffers,
            .buffer_history_previous,
            .buffer_history_next,
            .word_previous,
            .word_next,
            .scroll_half_page_down,
            .scroll_half_page_up,
            .scroll_center,
            .search_open,
            .extension_command,
            .picker_next,
            .terminal_control,
            .run_shell_command,
            .run_last_shell_command,
            .buffer_close,
            .workspace_switch,
            .workspace_picker,
            .hunk_previous,
            .hunk_next,
            .hunk_accept,
            .hunk_reject,
            .scheme_eval_form,
            .scheme_eval_buffer,
            .scheme_expand_form,
            .scheme_describe,
            .scheme_repl,
            .notebook_run_cell,
            .notebook_run_advance,
            .notebook_run_all,
            .notebook_run_through,
            .notebook_pin_baseline,
            .notebook_clear_baseline,
            .notebook_inspect_data,
            .notebook_restore_baseline,
            .notebook_interrupt,
            .notebook_restart,
            .notebook_clear_outputs,
            .notebook_export_python,
            .notebook_export_ipynb,
            .notebook_next_cell,
            .notebook_previous_cell,
            .notebook_insert_code,
            .notebook_insert_markdown,
            .file_tree_toggle,
            .terminal_toggle,
            .terminal_new_tab,
            .terminal_select_tab,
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
            .mouse_button_down,
            .mouse_button_up,
            .mouse_motion,
            .mouse_wheel,
            // Mode-tab switches are host policy; the editor core has no state
            // for them and the runner consumes them before this point.
            .editor_mode,
            .reverse_mode,
            .program_editor,
            .program_reverse,
            => {},
        }
        try self.refreshDisplay();
        self.foldDisplayHash();
        return true;
    }

    /// Drains the queue to completion. Returns the number of events applied.
    pub fn run(self: *Harness) !usize {
        var applied: usize = 0;
        while (try self.step()) applied += 1;
        return applied;
    }

    /// The current display list; valid until the next display rebuild.
    pub fn display(self: *const Harness) *const DisplayList {
        return &self.display_list;
    }

    /// The editor core this harness drives.
    pub fn editor(self: *Harness) *EditorState {
        return &self.editor_state;
    }

    /// Rebuilds the current display without applying a queued event.
    ///
    /// This is for command-layer mutations performed through `editor()` by a
    /// subsystem such as staging. It deliberately does not fold the rebuilt
    /// list into the replay hash: replay semantics remain one hash fold per
    /// successfully applied queued event.
    pub fn refreshDisplay(self: *Harness) !void {
        try self.rebuildDisplay();
    }

    /// Rebuilds the display list in the step arena (reset while retaining
    /// capacity, so the loop pattern matches the zero-allocation GPU frame
    /// path).
    fn rebuildDisplay(self: *Harness) !void {
        _ = self.step_arena.reset(.retain_capacity);
        const arena = self.step_arena.allocator();
        const ed = &self.editor_state;
        const content = try ed.buffer.bytes(arena);
        const cur = @min(ed.cursor, content.len);
        const line_start = if (std.mem.lastIndexOfScalar(u8, content[0..cur], '\n')) |nl| nl + 1 else 0;
        const lines = try arena.alloc([]const u8, ed.buffer.lineCount());
        const offsets = try arena.alloc(usize, lines.len);
        var it = std.mem.splitScalar(u8, content, '\n');
        var i: usize = 0;
        var offset: usize = 0;
        while (it.next()) |line| : (i += 1) {
            lines[i] = line;
            offsets[i] = offset;
            offset += line.len + 1;
        }
        std.debug.assert(i == lines.len);
        const cursor_points = try arena.alloc(DisplayCursor, ed.cursorCount());
        for (cursor_points, 0..) |*point, ci| {
            const at = @min(ed.cursorOffset(ci), content.len);
            const start = if (std.mem.lastIndexOfScalar(u8, content[0..at], '\n')) |nl| nl + 1 else 0;
            point.* = .{
                .line = std.mem.countScalar(u8, content[0..at], '\n'),
                .col = at - start,
            };
        }
        self.display_list = .{
            .lines = lines,
            .line_offsets = offsets,
            .cursor_line = std.mem.countScalar(u8, content[0..cur], '\n'),
            .cursor_col = cur - line_start,
            .cursors = cursor_points,
            .selection = ed.selectionRange(),
            .generation = ed.history.generation(),
        };
    }

    /// Folds the already rebuilt display into the queued-event replay hash.
    fn foldDisplayHash(self: *Harness) void {
        const d = &self.display_list;
        for (d.lines) |line| {
            self.display_hasher.update(line);
            self.display_hasher.update("\n");
        }
        self.display_hasher.update(std.mem.asBytes(&d.cursor_line));
        self.display_hasher.update(std.mem.asBytes(&d.cursor_col));
        self.display_hasher.update(std.mem.asBytes(&d.generation));
    }
};

pub const ReplayResult = struct {
    seed: u64,
    events: usize,
    final_bytes: usize,
    content_hash: u64,
    display_hash: u64,
    generation: u64,
};

/// Fixed pool of insert texts for the script generator: ASCII words,
/// multi-byte UTF-8, whitespace, and newlines. All entries are short
/// (length capped small) so scripts exercise codepoint boundaries densely.
const script_texts = [_][]const u8{
    "hello", "world", "nitro", "rope", "ed", "a",
    "é",
    "日本",
    "🚀",
    "é日本🚀",
    "\n",    " ",     "\n\n",  "ok",   "z",
};

/// Picks one deterministic event by weighted PRNG index: inserts ~40%,
/// backspace/delete_forward ~25%, cursor moves ~20%, undo/redo ~15%.
fn scriptEvent(rand: std.Random) InputEvent {
    const roll = rand.uintLessThan(usize, 100);
    if (roll < 40) {
        return .{ .insert_text = script_texts[rand.uintLessThan(usize, script_texts.len)] };
    } else if (roll < 65) {
        return if (rand.boolean()) .backspace else .delete_forward;
    } else if (roll < 85) {
        return switch (rand.uintLessThan(usize, 4)) {
            0 => .cursor_left,
            1 => .cursor_right,
            2 => .cursor_home,
            3 => .cursor_end,
            else => unreachable,
        };
    } else {
        return if (rand.boolean()) .undo else .redo;
    }
}

/// Deterministic replay: same `seed` + `events_count` => identical result,
/// always. Generates the event script from a seeded PRNG, pushes every
/// event, runs the queue to completion, and reports hashes over the final
/// buffer bytes and the per-step display sequence.
pub fn runScript(allocator: std.mem.Allocator, seed: u64, events_count: usize) !ReplayResult {
    var harness = Harness.init(allocator);
    defer harness.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var i: usize = 0;
    while (i < events_count) : (i += 1) try harness.push(scriptEvent(rand));
    const applied = try harness.run();
    const content = try harness.editor_state.buffer.bytes(allocator);
    defer allocator.free(content);
    return .{
        .seed = seed,
        .events = applied,
        .final_bytes = content.len,
        .content_hash = std.hash.Wyhash.hash(0, content),
        .display_hash = harness.display_hasher.final(),
        .generation = harness.editor_state.history.generation(),
    };
}

const testing = std.testing;

test "replay is deterministic for a fixed seed and event count" {
    const a = try runScript(testing.allocator, 7, 500);
    const b = try runScript(testing.allocator, 7, 500);
    try testing.expectEqual(a, b);
}

test "different seeds produce different content hashes" {
    const a = try runScript(testing.allocator, 7, 500);
    const b = try runScript(testing.allocator, 8, 500);
    try testing.expect(a.content_hash != b.content_hash);
}

test "zero events leaves an empty one-line document at generation 0" {
    const r = try runScript(testing.allocator, 7, 0);
    try testing.expectEqual(@as(usize, 0), r.events);
    try testing.expectEqual(@as(usize, 0), r.final_bytes);
    try testing.expectEqual(@as(u64, 0), r.generation);

    var harness = Harness.init(testing.allocator);
    defer harness.deinit();
    try testing.expectEqual(@as(usize, 0), try harness.run());
    const d = harness.display();
    try testing.expectEqual(@as(usize, 1), d.lines.len);
    try testing.expectEqualStrings("", d.lines[0]);
    try testing.expectEqual(@as(usize, 0), d.cursor_line);
    try testing.expectEqual(@as(usize, 0), d.cursor_col);
    try testing.expectEqual(@as(u64, 0), d.generation);
}

test "out-of-band transaction stays stale until an explicit display refresh" {
    var harness = Harness.init(testing.allocator);
    defer harness.deinit();
    try harness.push(.{ .insert_text = "old" });
    try testing.expectEqual(@as(usize, 1), try harness.run());

    const hash_before = harness.display_hasher.final();
    const ed = harness.editor();
    try ed.applyTransaction(
        .{ .ops = &.{.{ .insert = .{ .at = 3, .text = "\nnew" } }} },
        .{ .undo_cursor = 3, .redo_cursor = 7 },
    );
    try ed.cursorTo(7);

    // No queued event rebuilt the list: all display fields still describe
    // the old editor version.
    var d = harness.display();
    try testing.expectEqual(@as(usize, 1), d.lines.len);
    try testing.expectEqualStrings("old", d.lines[0]);
    try testing.expectEqual(@as(usize, 0), d.cursor_line);
    try testing.expectEqual(@as(usize, 3), d.cursor_col);
    try testing.expectEqual(@as(u64, 1), d.generation);

    try harness.refreshDisplay();
    d = harness.display();
    try testing.expectEqual(@as(usize, 2), d.lines.len);
    try testing.expectEqualStrings("old", d.lines[0]);
    try testing.expectEqualStrings("new", d.lines[1]);
    try testing.expectEqual(@as(usize, 1), d.cursor_line);
    try testing.expectEqual(@as(usize, 3), d.cursor_col);
    try testing.expectEqual(@as(u64, 2), d.generation);
    try testing.expectEqual(hash_before, harness.display_hasher.final());
}

test "undo to empty drains every transaction to an empty cursor-0 buffer" {
    var harness = Harness.init(testing.allocator);
    defer harness.deinit();
    // Same generator as runScript(seed 7): a real mixed event script.
    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();
    var i: usize = 0;
    while (i < 500) : (i += 1) try harness.push(scriptEvent(rand));
    _ = try harness.run();
    try testing.expect(harness.editor().history.canUndo());
    while (harness.editor().history.canUndo()) {
        try harness.push(.undo);
        _ = try harness.step();
    }
    const ed = harness.editor();
    try testing.expectEqual(@as(usize, 0), ed.buffer.length());
    try testing.expectEqual(@as(usize, 0), ed.cursor);
    try testing.expect(!ed.history.canUndo());
    try testing.expect(ed.history.canRedo()); // every drained entry is now redoable
}

test "display list reflects content and cursor exactly" {
    var harness = Harness.init(testing.allocator);
    defer harness.deinit();
    try harness.push(.{ .insert_text = "hello" });
    try harness.push(.newline);
    try harness.push(.{ .insert_text = "wörld" }); // 6 bytes: w C3 B6 r l d
    try testing.expectEqual(@as(usize, 3), try harness.run());
    var d = harness.display();
    try testing.expectEqual(@as(usize, 2), d.lines.len);
    try testing.expectEqualStrings("hello", d.lines[0]);
    try testing.expectEqualStrings("wörld", d.lines[1]);
    try testing.expectEqual(@as(usize, 1), d.cursor_line);
    try testing.expectEqual(@as(usize, 6), d.cursor_col);
    try testing.expectEqual(@as(u64, 3), d.generation);

    try harness.push(.cursor_home);
    _ = try harness.step();
    d = harness.display();
    try testing.expectEqual(@as(usize, 1), d.cursor_line);
    try testing.expectEqual(@as(usize, 0), d.cursor_col);
    try testing.expectEqual(@as(u64, 3), d.generation);

    try harness.push(.cursor_end);
    _ = try harness.step();
    d = harness.display();
    try testing.expectEqual(@as(usize, 6), d.cursor_col);

    // Undo of insert{6,"wörld"}: seam undo_cursor = at = 6 -> line 1,
    // col 0 (a codepoint boundary in the restored frame).
    try harness.push(.undo);
    _ = try harness.step();
    d = harness.display();
    try testing.expectEqual(@as(usize, 2), d.lines.len);
    try testing.expectEqualStrings("hello", d.lines[0]);
    try testing.expectEqualStrings("", d.lines[1]);
    try testing.expectEqual(@as(usize, 1), d.cursor_line);
    try testing.expectEqual(@as(usize, 0), d.cursor_col);
    try testing.expectEqual(@as(u64, 4), d.generation);

    // Redo re-applies insert{6,"wörld"}: seam redo_cursor = at + len
    // = 12, after the re-inserted text.
    try harness.push(.redo);
    _ = try harness.step();
    d = harness.display();
    try testing.expectEqualStrings("wörld", d.lines[1]);
    try testing.expectEqual(@as(usize, 6), d.cursor_col);
    try testing.expectEqual(@as(u64, 5), d.generation);
}

test "input queue applies events in FIFO order with exact intermediate state" {
    var harness = Harness.init(testing.allocator);
    defer harness.deinit();
    try harness.push(.{ .insert_text = "ab" });
    try harness.push(.cursor_left);
    try harness.push(.{ .insert_text = "X" });
    try harness.push(.backspace);

    try testing.expect(try harness.step()); // insert "ab"
    var d = harness.display();
    try testing.expectEqualStrings("ab", d.lines[0]);
    try testing.expectEqual(@as(usize, 2), d.cursor_col);
    try testing.expectEqual(@as(u64, 1), d.generation);

    try testing.expect(try harness.step()); // cursor left
    d = harness.display();
    try testing.expectEqual(@as(usize, 1), d.cursor_col);
    try testing.expectEqual(@as(u64, 1), d.generation); // moves don't bump

    try testing.expect(try harness.step()); // insert "X" at offset 1
    d = harness.display();
    try testing.expectEqualStrings("aXb", d.lines[0]);
    try testing.expectEqual(@as(usize, 2), d.cursor_col);
    try testing.expectEqual(@as(u64, 2), d.generation);

    try testing.expect(try harness.step()); // backspace removes X
    d = harness.display();
    try testing.expectEqualStrings("ab", d.lines[0]);
    try testing.expectEqual(@as(usize, 1), d.cursor_col);
    try testing.expectEqual(@as(u64, 3), d.generation);

    try testing.expect(!try harness.step()); // queue empty: no-op step
    d = harness.display();
    try testing.expectEqual(@as(u64, 3), d.generation); // state untouched
}

test "scripted and hand-built sequences keep the buffer valid UTF-8" {
    // Random scripts mix inserts, deletes, codepoint cursor moves, and
    // undo/redo densely; the final buffer must still be valid UTF-8
    // (regression: a mid-codepoint cursor used to split codepoints).
    for ([_]u64{ 7, 8 }) |seed| {
        var harness = Harness.init(testing.allocator);
        defer harness.deinit();
        var prng = std.Random.DefaultPrng.init(seed);
        const rand = prng.random();
        var i: usize = 0;
        while (i < 500) : (i += 1) try harness.push(scriptEvent(rand));
        _ = try harness.run();
        const content = try harness.editor_state.buffer.bytes(testing.allocator);
        defer testing.allocator.free(content);
        try testing.expect(std.unicode.utf8ValidateSlice(content));
    }

    // Hand-built: cursor_left always lands on a codepoint boundary, so the
    // next insert can never split a codepoint, and undo round-trips
    // without InvalidUtf8.
    var harness = Harness.init(testing.allocator);
    defer harness.deinit();
    try harness.push(.{ .insert_text = "héllo" }); // h C3 A9 l l o
    try harness.push(.cursor_left); // boundary before 'o' (offset 5)
    try harness.push(.cursor_left); // boundary before the second 'l'
    try harness.push(.cursor_left); // boundary before the first 'l'
    try harness.push(.cursor_left); // boundary before é (offset 1)
    try harness.push(.{ .insert_text = "X" });
    try testing.expectEqual(@as(usize, 6), try harness.run());
    var d = harness.display();
    try testing.expectEqualStrings("hXéllo", d.lines[0]);
    try testing.expectEqual(@as(usize, 0), d.cursor_line);
    try testing.expectEqual(@as(usize, 2), d.cursor_col);
    try harness.push(.undo);
    _ = try harness.step();
    d = harness.display();
    try testing.expectEqualStrings("héllo", d.lines[0]);
    try testing.expect(std.unicode.utf8ValidateSlice(d.lines[0]));
}
test "display exposes primary and secondary cursor points" {
    var harness = Harness.init(testing.allocator);
    defer harness.deinit();
    try harness.push(.{ .insert_text = "a\nb" });
    try harness.push(.cursor_up);
    try harness.push(.cursor_home);
    try harness.push(.cursor_add_down);
    try harness.push(.{ .insert_text = "é" });
    _ = try harness.run();
    const d = harness.display();
    try testing.expectEqual(@as(usize, 2), d.cursors.len);
    try testing.expectEqual(@as(usize, 0), d.cursors[0].line);
    try testing.expectEqual(@as(usize, 2), d.cursors[0].col);
    try testing.expectEqual(@as(usize, 1), d.cursors[1].line);
    try testing.expectEqual(@as(usize, 2), d.cursors[1].col);
}
