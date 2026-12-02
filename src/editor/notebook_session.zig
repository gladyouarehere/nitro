//! Notebook command controller. Kernel ownership follows one buffer; output
//! changes are ordinary undoable text transactions in the preservation capsule.
const std = @import("std");
const codec = @import("notebook.zig");
const kernel = @import("notebook_kernel.zig");
const state = @import("state.zig");
const commands = @import("commands.zig");
const harness = @import("../core/harness.zig");
pub const Session = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    client: ?*kernel.Client = null,
    buffer_id: ?u64 = null,
    pending: ?struct { request: u64, generation: u64, index: usize, cell_id: u64, advance_end: bool = false } = null,
    run_all: bool = false,
    run_stop: ?usize = null,
    revision: u64 = 0,
    live_revision: u64 = 0,
    error_text: [4096]u8 = undefined,
    retirer: *kernel.Retirer,
    expected_generation: ?u64 = null,
    completed: [1024]Completed = @splat(.{}),
    completed_next: usize = 0,
    live: ?struct { json: []u8, index: usize, count: ?i64, generation: u64 } = null,
    const Completed = struct { request: u64 = 0, generation: u64 = 0, index: usize = 0, cell_id: u64 = 0 };
    pub fn clearLive(self: *Session) void {
        if (self.live) |live| {
            self.allocator.free(live.json);
            self.live_revision +%= 1;
        }
        self.live = null;
    }
    pub fn init(allocator: std.mem.Allocator, io: std.Io) !Session {
        return .{ .allocator = allocator, .io = io, .retirer = try kernel.Retirer.create(allocator) };
    }
    pub fn deinit(self: *Session) void {
        if (self.client) |client| client.deinit();
        self.clearLive();
        self.retirer.deinit();
    }
    pub fn switchBuffer(self: *Session, id: u64) !bool {
        if (self.buffer_id != null and self.buffer_id.? == id) return false;
        const had_kernel = self.client != null;
        if (self.client) |client| try self.retirer.retire(client);
        self.client = null;
        self.pending = null;
        self.run_all = false;
        self.buffer_id = id;
        self.clearLive();
        self.expected_generation = null;
        self.completed = @splat(.{});
        self.revision +%= 1;
        return had_kernel;
    }
    pub fn busy(self: *const Session) bool {
        return self.pending != null;
    }
    fn ensure(self: *Session, interpreter: []const u8, root: []const u8, environ: ?*const std.process.Environ.Map) !*kernel.Client {
        if (self.client == null) self.client = try kernel.Client.create(self.allocator, self.io, interpreter, root, environ);
        return self.client.?;
    }
    pub fn run(self: *Session, editor: *state.EditorState, id: u64, all: bool, advance: bool, through: bool, interpreter: []const u8, root: []const u8, environ: ?*const std.process.Environ.Map) !void {
        _ = try self.switchBuffer(id);
        if (self.busy()) return error.KernelBusy;
        if (self.expected_generation != null and self.expected_generation.? != editor.history.generation()) self.completed = @splat(.{});
        self.expected_generation = editor.history.generation();
        const source = try editor.buffer.bytes(self.allocator);
        defer self.allocator.free(source);
        const cells = try codec.parseCells(self.allocator, source);
        defer codec.freeCells(self.allocator, cells);
        const selected = codec.cellAt(cells, editor.cursor) orelse return error.NoCell;
        const index = if (all or through) @as(usize, 0) else selected;
        self.run_all = all or through;
        self.run_stop = if (through) selected else null;
        if (cells.len != 0 and cells[index].kind == .markdown) editor.notebook_markdown_edit = null;
        if (all or through or cells[index].kind == .code) try self.execute(editor, source, cells, index, interpreter, root, environ);
        if (advance) {
            if (index + 1 < cells.len) try editor.cursorTo(cells[index + 1].source_start) else {
                try editor.cursorTo(cells[index].source_end);
                if (self.pending) |*pending| pending.advance_end = true else try insertCell(editor, cells[index].source_end, false);
            }
        }
    }
    fn execute(self: *Session, editor: *state.EditorState, source: []const u8, cells: []const codec.Cell, start: usize, interpreter: []const u8, root: []const u8, environ: ?*const std.process.Environ.Map) !void {
        var index = start;
        while (index < cells.len and cells[index].kind != .code) : (index += 1) {}
        if (index == cells.len or (self.run_stop != null and index > self.run_stop.?)) {
            self.run_all = false;
            return;
        }
        const code = try codec.cellSource(self.allocator, source, cells[index]);
        defer self.allocator.free(code);
        const cell_id = std.hash.Wyhash.hash(index, cells[index].id);
        const generation = editor.history.generation();
        self.expected_generation = generation;
        self.clearLive();
        for (&self.completed) |*completed| if (completed.request != 0 and completed.index == index) {
            completed.request = 0;
        };
        const client = try self.ensure(interpreter, root, environ);
        const request = try client.execute(code, .{ .buffer_id = self.buffer_id.?, .version = generation, .cell_id = cell_id });
        self.pending = .{ .request = request, .generation = generation, .index = index, .cell_id = cell_id };
        self.revision +%= 1;
    }
    pub fn interrupt(self: *Session) !void {
        self.run_all = false;
        const pending = self.pending orelse return error.NoKernel;
        if (self.client) |client| try client.interrupt(pending.request) else return error.NoKernel;
    }
    pub fn restart(self: *Session) !void {
        self.pending = null;
        self.run_all = false;
        self.completed = @splat(.{});
        self.expected_generation = null;
        self.clearLive();
        self.revision +%= 1;
        if (self.client) |client| try client.restart() else return error.NoKernel;
    }
    pub fn poll(self: *Session, editor: *state.EditorState, id: u64, interpreter: []const u8, root: []const u8, environ: ?*const std.process.Environ.Map) !?[]const u8 {
        if (try self.switchBuffer(id)) return "Notebook kernel stopped on buffer switch; run explicitly to start a fresh kernel";
        const client = self.client orelse return null;
        var message: ?[]const u8 = null;
        while (client.nextEvent()) |event| {
            defer kernel.freeEvent(self.allocator, &event);
            if (event.kind == .failure or event.kind == .exited) {
                self.pending = null;
                self.run_all = false;
                self.clearLive();
                self.revision +%= 1;
                var shown = @min(event.text.len, 3000);
                while (shown > 0 and shown < event.text.len and (event.text[shown] & 0xc0) == 0x80) shown -= 1;
                const reason = if (shown != 0) event.text[0..shown] else if (event.kind == .exited) "kernel exited; run again" else "request failed";
                message = if (event.kind == .exited)
                    std.fmt.bufPrint(&self.error_text, "Notebook: {s}", .{reason}) catch "Notebook kernel exited"
                else
                    std.fmt.bufPrint(&self.error_text, "Notebook kernel ({s}): {s}", .{ interpreter, reason }) catch "Notebook kernel failed";
                if (event.kind == .exited) {
                    try self.retirer.retire(client);
                    self.client = null;
                    return message;
                }
                continue;
            }
            if (event.kind != .complete and event.kind != .output) continue;
            if (event.tag.buffer_id != id) continue;
            if (self.expected_generation == null or editor.history.generation() != self.expected_generation.?) {
                self.run_all = false;
                self.clearLive();
                self.completed = @splat(.{});
                if (event.kind == .complete and self.pending != null and event.id == self.pending.?.request) self.pending = null;
                self.revision +%= 1;
                message = "Notebook source changed during execution; stale outputs discarded";
                continue;
            }
            const pending_matches = if (self.pending) |pending|
                event.id == pending.request and event.tag.cell_id == pending.cell_id and event.tag.version == pending.generation
            else
                false;
            if (event.kind == .output and pending_matches) {
                const pending = self.pending.?;
                const json = try self.allocator.dupe(u8, event.outputs_json);
                self.clearLive();
                self.live = .{ .json = json, .index = pending.index, .count = event.execution_count, .generation = editor.history.generation() };
                self.revision +%= 1;
                self.live_revision +%= 1;
                continue;
            }
            var completed_match: ?Completed = null;
            if (event.kind == .output and !pending_matches) {
                for (self.completed) |completed| if (completed.request != 0 and
                    completed.request == event.id and completed.cell_id == event.tag.cell_id and completed.generation == event.tag.version)
                {
                    completed_match = completed;
                    break;
                };
            }
            if (!pending_matches and completed_match == null) continue;
            const index = if (pending_matches) self.pending.?.index else completed_match.?.index;
            const source = try editor.buffer.bytes(self.allocator);
            defer self.allocator.free(source);
            const updated = if (event.kind == .complete) try codec.applyRecordedOutputs(self.allocator, source, index, event.outputs_json, event.execution_count, event.duration_ms) else try codec.applyOutputs(self.allocator, source, index, event.outputs_json, event.execution_count);
            defer self.allocator.free(updated);
            const output_cursor = try projectedCursor(self.allocator, source, updated, editor.cursor);
            try replaceAt(editor, source, updated, if (event.kind == .complete) "notebook cell outputs" else "notebook display update", output_cursor);
            self.expected_generation = editor.history.generation();
            self.revision +%= 1;
            if (event.kind != .complete) continue;
            const pending = self.pending.?;
            self.pending = null;
            self.clearLive();
            self.completed[self.completed_next] = .{ .request = pending.request, .generation = pending.generation, .index = pending.index, .cell_id = pending.cell_id };
            self.completed_next = (self.completed_next + 1) % self.completed.len;
            if (pending.advance_end) {
                const cells = try codec.parseCells(self.allocator, updated);
                defer codec.freeCells(self.allocator, cells);
                try insertCell(editor, cells[pending.index].source_end, false);
                self.expected_generation = editor.history.generation();
            }
            message = if (event.ok) "Notebook cell finished" else "Notebook cell failed — run all stopped";
            if (!event.ok) self.run_all = false;
            if (self.run_all) {
                const cells = try codec.parseCells(self.allocator, updated);
                defer codec.freeCells(self.allocator, cells);
                try self.execute(editor, updated, cells, pending.index + 1, interpreter, root, environ);
            }
        }
        return message;
    }
};
pub fn replace(editor: *state.EditorState, old: []const u8, new: []const u8, label: []const u8) !void {
    return replaceAt(editor, old, new, label, @min(editor.cursor, new.len));
}
fn replaceAt(editor: *state.EditorState, old: []const u8, new: []const u8, label: []const u8, target_cursor: usize) !void {
    if (std.mem.eql(u8, old, new)) return;
    var start: usize = 0;
    while (start < old.len and start < new.len and old[start] == new[start]) : (start += 1) {}
    while (start != 0 and start < old.len and (old[start] & 0xc0) == 0x80) start -= 1;
    var old_end = old.len;
    var new_end = new.len;
    while (old_end > start and new_end > start and old[old_end - 1] == new[new_end - 1]) {
        old_end -= 1;
        new_end -= 1;
    }
    while (old_end < old.len and (old[old_end] & 0xc0) == 0x80) {
        old_end += 1;
        new_end += 1;
    }
    var ops: [2]commands.EditOp = undefined;
    var n: usize = 0;
    if (old_end > start) {
        ops[n] = .{ .delete = .{ .start = start, .end = old_end } };
        n += 1;
    }
    if (new_end > start) {
        ops[n] = .{ .insert = .{ .at = start, .text = new[start..new_end] } };
        n += 1;
    }
    const cursor = editor.cursor;
    try editor.applyTransaction(.{ .ops = ops[0..n], .label = label }, .{ .undo_cursor = cursor, .redo_cursor = target_cursor });
    try editor.cursorTo(target_cursor);
}
fn projectedCursor(allocator: std.mem.Allocator, old: []const u8, new: []const u8, cursor: usize) !usize {
    if (codec.capsuleStart(old)) |footer| {
        if (cursor <= footer and std.mem.startsWith(u8, new, old[0..cursor])) return cursor;
    }
    const before = try codec.parseCells(allocator, old);
    defer codec.freeCells(allocator, before);
    const after = try codec.parseCells(allocator, new);
    defer codec.freeCells(allocator, after);
    const index = codec.cellAt(before, cursor) orelse return @min(cursor, new.len);
    if (index >= after.len) return @min(cursor, new.len);
    const old_cell = before[index];
    const new_cell = after[index];
    if (cursor < old_cell.source_start) return new_cell.marker_start;
    const old_prefix = old[old_cell.source_start..@min(cursor, old_cell.source_end)];
    const row = std.mem.countScalar(u8, old_prefix, '\n');
    const column = if (std.mem.lastIndexOfScalar(u8, old_prefix, '\n')) |newline| old_prefix.len - newline - 1 else old_prefix.len;
    var at = new_cell.source_start;
    var remaining = row;
    while (remaining != 0 and at < new_cell.source_end) : (remaining -= 1) {
        at = if (std.mem.indexOfScalarPos(u8, new, at, '\n')) |newline| @min(newline + 1, new_cell.source_end) else new_cell.source_end;
    }
    const end = @min(std.mem.indexOfScalarPos(u8, new, at, '\n') orelse new_cell.source_end, new_cell.source_end);
    if (std.mem.startsWith(u8, new[at..end], "# nitro-literal: ")) at += "# nitro-literal: ".len;
    return @min(end, at + column);
}
pub fn insertCell(editor: *state.EditorState, at: usize, markdown: bool) !void {
    const text: []const u8 = if (markdown)
        (if (at == 0) "# %% [markdown]\n# \n" else "\n# %% [markdown]\n# \n")
    else
        (if (at == 0) "# %%\n\n" else "\n# %%\n\n");
    const ops = [_]commands.EditOp{.{ .insert = .{ .at = at, .text = text } }};
    // Keep an actual editable body row before the hidden capsule or next marker.
    const cursor = at + text.len - 1;
    try editor.applyTransaction(.{ .ops = &ops, .label = if (markdown) "notebook insert markdown cell" else "notebook insert code cell" }, .{ .undo_cursor = editor.cursor, .redo_cursor = cursor });
    editor.clearSelection();
    try editor.cursorTo(cursor);
}
pub fn editCommand(allocator: std.mem.Allocator, editor: *state.EditorState, event: harness.InputEvent) !bool {
    switch (event) {
        .notebook_next_cell, .notebook_previous_cell, .notebook_insert_code, .notebook_insert_markdown, .notebook_clear_outputs, .notebook_pin_baseline, .notebook_clear_baseline, .notebook_restore_baseline => {},
        else => return false,
    }
    const source = try editor.buffer.bytes(allocator);
    defer allocator.free(source);
    const cells = try codec.parseCells(allocator, source);
    defer codec.freeCells(allocator, cells);
    if (cells.len == 0) {
        if (event == .notebook_insert_code or event == .notebook_insert_markdown) {
            try insertCell(editor, codec.capsuleStart(source) orelse source.len, event == .notebook_insert_markdown);
        }
        if (event == .notebook_insert_markdown) editor.notebook_markdown_edit = 0;
        return true;
    }
    const index = codec.cellAt(cells, editor.cursor) orelse return error.NoCell;
    switch (event) {
        .notebook_next_cell => if (index + 1 < cells.len) {
            try editor.cursorTo(cells[index + 1].source_start);
        },
        .notebook_previous_cell => if (index != 0) {
            try editor.cursorTo(cells[index - 1].source_start);
        },
        .notebook_insert_code, .notebook_insert_markdown => try insertCell(editor, cells[index].source_end, event == .notebook_insert_markdown),
        .notebook_restore_baseline => {
            const updated = try codec.restoreBaseline(allocator, source, index);
            defer allocator.free(updated);
            const restored = try codec.parseCells(allocator, updated);
            defer codec.freeCells(allocator, restored);
            try replaceAt(editor, source, updated, "notebook restore baseline source", restored[index].source_start);
        },
        .notebook_pin_baseline, .notebook_clear_baseline => {
            const updated = try codec.baseline(allocator, source, index, event == .notebook_pin_baseline);
            defer allocator.free(updated);
            try replace(editor, source, updated, if (event == .notebook_pin_baseline) "notebook pin baseline" else "notebook clear baseline");
        },
        .notebook_clear_outputs => {
            const updated = try codec.clearOutputs(allocator, source);
            defer allocator.free(updated);
            try replace(editor, source, updated, "notebook clear outputs");
        },
        else => unreachable,
    }
    if (event == .notebook_insert_markdown) editor.notebook_markdown_edit = index + 1 else if (event == .notebook_insert_code or event == .notebook_next_cell or event == .notebook_previous_cell) editor.notebook_markdown_edit = null;
    return true;
}

test "notebook commands navigate and insert through one undoable transaction" {
    const a = std.testing.allocator;
    var editor = state.EditorState.init(a);
    defer editor.deinit();
    const source = "# %%\nx = 1\n# %% [markdown]\n# hello\n";
    try editor.insertText(source);
    try editor.cursorTo(0);
    const generation = editor.history.generation();
    try std.testing.expect(try editCommand(a, &editor, .notebook_next_cell));
    try std.testing.expectEqual(generation, editor.history.generation());
    try std.testing.expect(editor.cursor > 10);
    try std.testing.expect(try editCommand(a, &editor, .notebook_previous_cell));
    try std.testing.expectEqual(@as(usize, 5), editor.cursor);
    try std.testing.expect(try editCommand(a, &editor, .notebook_insert_markdown));
    try std.testing.expectEqual(generation + 1, editor.history.generation());
    try std.testing.expect(try editor.undo());
    const restored = try editor.buffer.bytes(a);
    defer a.free(restored);
    try std.testing.expectEqualStrings(source, restored);
}

test "new cells keep editable bodies and typed content ahead of the preservation footer" {
    const a = std.testing.allocator;
    const original = try codec.toPython(a, "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{},\"cells\":[]}");
    defer a.free(original);
    for ([_]bool{ false, true }) |markdown| {
        var editor = state.EditorState.init(a);
        defer editor.deinit();
        try editor.insertText(original);
        try editor.cursorTo(0);
        try std.testing.expect(try editCommand(a, &editor, if (markdown) .notebook_insert_markdown else .notebook_insert_code));
        const inserted = try editor.buffer.bytes(a);
        defer a.free(inserted);
        const cells = try codec.parseCells(a, inserted);
        defer codec.freeCells(a, cells);
        try std.testing.expectEqual(cells[0].source_start + @as(usize, if (markdown) 2 else 0), editor.cursor);
        try std.testing.expect(editor.cursor < codec.capsuleStart(inserted).?);
        const content = if (markdown) "Analysis" else "6 * 7";
        try editor.insertText(content);
        const typed = try editor.buffer.bytes(a);
        defer a.free(typed);
        const typed_cells = try codec.parseCells(a, typed);
        defer codec.freeCells(a, typed_cells);
        const source = try codec.cellSource(a, typed, typed_cells[0]);
        defer a.free(source);
        try std.testing.expectEqualStrings(content, std.mem.trimEnd(u8, source, "\n"));
        try std.testing.expect(try editor.undo());
        try std.testing.expect(try editor.undo());
        const restored = try editor.buffer.bytes(a);
        defer a.free(restored);
        try std.testing.expectEqualStrings(original, restored);
    }
}

test "cell output commit and clear are loss preserving single undo steps" {
    const a = std.testing.allocator;
    var editor = state.EditorState.init(a);
    defer editor.deinit();
    const original = try codec.toPython(a, "{\"cells\":[{\"cell_type\":\"code\",\"metadata\":{\"keep\":1},\"source\":[\"x = 1\\n\"],\"outputs\":[],\"execution_count\":null}],\"metadata\":{\"custom\":true},\"nbformat\":4,\"nbformat_minor\":5}");
    defer a.free(original);
    try editor.insertText(original);
    try editor.cursorTo(0);
    const updated = try codec.applyOutputs(a, original, 0, "[{\"output_type\":\"stream\",\"name\":\"stdout\",\"text\":\"hi\\n\"}]", 1);
    defer a.free(updated);
    const generation = editor.history.generation();
    try replace(&editor, original, updated, "notebook cell outputs");
    try std.testing.expectEqual(generation + 1, editor.history.generation());
    try std.testing.expectEqualStrings(original[0..codec.capsuleStart(original).?], updated[0..codec.capsuleStart(updated).?]);
    try std.testing.expect(try editCommand(a, &editor, .notebook_clear_outputs));
    try std.testing.expect(try editor.undo());
    const with_outputs = try editor.buffer.bytes(a);
    defer a.free(with_outputs);
    try std.testing.expectEqualStrings(updated, with_outputs);
    try std.testing.expect(try editor.undo());
    const restored = try editor.buffer.bytes(a);
    defer a.free(restored);
    try std.testing.expectEqualStrings(original, restored);
}

test "kernel complete drops stale generations and foreign request tags" {
    const a = std.testing.allocator;
    var editor = state.EditorState.init(a);
    defer editor.deinit();
    try editor.insertText("# %%\nx = 1\n");
    var session = try Session.init(a, std.testing.io);
    defer session.deinit();
    _ = try session.switchBuffer(7);
    const client = try a.create(kernel.Client);
    client.* = .{ .allocator = a, .io = std.testing.io, .interpreter = try a.dupe(u8, "python3"), .project_root = try a.dupe(u8, "."), .environ = null };
    session.client = client;
    const generation = editor.history.generation();
    session.pending = .{ .request = 1, .generation = generation, .index = 0, .cell_id = 11 };
    session.expected_generation = generation;
    try client.inbound.push(.{ .kind = .complete, .id = 2, .tag = .{ .buffer_id = 7, .version = generation, .cell_id = 11 }, .outputs_json = try a.dupe(u8, "[]"), .text = try a.dupe(u8, ""), .ok = true });
    _ = try session.poll(&editor, 7, "python3", ".", null);
    try std.testing.expect(session.pending != null);
    try editor.insertText("changed");
    try client.inbound.push(.{ .kind = .complete, .id = 1, .tag = .{ .buffer_id = 7, .version = generation, .cell_id = 11 }, .outputs_json = try a.dupe(u8, "[]"), .text = try a.dupe(u8, ""), .ok = true });
    _ = try session.poll(&editor, 7, "python3", ".", null);
    try std.testing.expect(session.pending == null);
    const source = try editor.buffer.bytes(a);
    defer a.free(source);
    try std.testing.expect(codec.capsuleStart(source) == null);
}

test "markdown run and advance never execute neighboring Python implicitly" {
    const a = std.testing.allocator;
    var editor = state.EditorState.init(a);
    defer editor.deinit();
    try editor.insertText("# %% [markdown]\n# description\n# %%\nraise Exception('must not execute')\n");
    try editor.cursorTo(0);
    var session = try Session.init(a, std.testing.io);
    defer session.deinit();
    const generation = editor.history.generation();
    try session.run(&editor, 1, false, false, false, "unavailable-python", ".", null);
    try std.testing.expect(session.client == null);
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
    try session.run(&editor, 1, false, true, false, "unavailable-python", ".", null);
    try std.testing.expect(session.client == null);
    try std.testing.expect(editor.cursor > 30);
    try std.testing.expectEqual(generation, editor.history.generation());
}

test "scoped replay skips Markdown and stops after the selected code cell" {
    const a = std.testing.allocator;
    var editor = state.EditorState.init(a);
    defer editor.deinit();
    try editor.insertText("# %% [markdown]\n# experiment\n# %%\nx = 21\n# %%\nprint(x * 2)\n# %%\nraise Exception('excluded')\n");
    const source = try editor.buffer.bytes(a);
    defer a.free(source);
    const cells = try codec.parseCells(a, source);
    defer codec.freeCells(a, cells);
    try editor.cursorTo(cells[2].source_start);
    var session = try Session.init(a, std.testing.io);
    defer session.deinit();
    _ = try session.switchBuffer(9);
    const client = try a.create(kernel.Client);
    client.* = .{ .allocator = a, .io = std.testing.io, .interpreter = try a.dupe(u8, "python3"), .project_root = try a.dupe(u8, "."), .environ = null };
    session.client = client;
    try session.run(&editor, 9, false, false, true, "python3", ".", null);
    try std.testing.expectEqual(@as(?usize, 2), session.run_stop);
    try std.testing.expectEqual(@as(usize, 1), session.pending.?.index);
    for ([_]usize{ 1, 2 }) |index| {
        const pending = session.pending.?;
        try std.testing.expectEqual(index, pending.index);
        try client.inbound.push(.{ .kind = .complete, .id = pending.request, .tag = .{ .buffer_id = 9, .version = pending.generation, .cell_id = pending.cell_id }, .outputs_json = try a.dupe(u8, "[]"), .text = try a.dupe(u8, ""), .ok = true, .execution_count = @intCast(index) });
        _ = try session.poll(&editor, 9, "python3", ".", null);
    }
    try std.testing.expect(session.pending == null and !session.run_all);
    const updated = try editor.buffer.bytes(a);
    defer a.free(updated);
    const json = try codec.toNotebook(a, updated);
    defer a.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(std.json.Value.null, parsed.value.object.get("cells").?.array.items[3].object.get("execution_count").?);
}

test "pin and clear baseline are individually undoable without changing source" {
    const a = std.testing.allocator;
    var editor = state.EditorState.init(a);
    defer editor.deinit();
    const projected = try codec.applyRecordedOutputs(a, "# %%\nprint(42)\n", 0, "[{\"output_type\":\"stream\",\"name\":\"stdout\",\"text\":\"42\\n\"}]", 1, 8);
    defer a.free(projected);
    try editor.insertText(projected);
    try editor.cursorTo(0);
    const generation = editor.history.generation();
    try std.testing.expect(try editCommand(a, &editor, .notebook_pin_baseline));
    const pinned = try editor.buffer.bytes(a);
    defer a.free(pinned);
    try std.testing.expectEqual(generation + 1, editor.history.generation());
    try std.testing.expectEqualStrings(projected[0..codec.capsuleStart(projected).?], pinned[0..codec.capsuleStart(pinned).?]);
    try std.testing.expect(try editCommand(a, &editor, .notebook_clear_baseline));
    try std.testing.expect(try editor.undo());
    const restored = try editor.buffer.bytes(a);
    defer a.free(restored);
    try std.testing.expectEqualStrings(pinned, restored);
    try std.testing.expect(try editor.undo());
    const original = try editor.buffer.bytes(a);
    defer a.free(original);
    try std.testing.expectEqualStrings(projected, original);
}

test "source restoration and undo retain pinned results without starting a kernel" {
    const a = std.testing.allocator;
    const output = "[{\"output_type\":\"stream\",\"name\":\"stdout\",\"text\":\"1\\n\"}]";
    const initial = try codec.applyRecordedOutputs(a, "# %%\nscore = 1\n", 0, output, 1, 8);
    defer a.free(initial);
    const pinned = try codec.baseline(a, initial, 0, true);
    defer a.free(pinned);
    const changed = try std.mem.replaceOwned(u8, a, pinned, "score = 1", "score = 2");
    defer a.free(changed);
    var editor = state.EditorState.init(a);
    defer editor.deinit();
    try editor.insertText(changed);
    try editor.cursorTo(0);
    try std.testing.expect(try editCommand(a, &editor, .notebook_restore_baseline));
    const restored = try editor.buffer.bytes(a);
    defer a.free(restored);
    const json = try codec.toNotebook(a, restored);
    defer a.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    const cell = parsed.value.object.get("cells").?.array.items[0];
    try std.testing.expect(cell.object.get("execution_count").? == .null);
    try std.testing.expectEqual(@as(usize, 0), cell.object.get("outputs").?.array.items.len);
    try std.testing.expect(cell.object.get("metadata").?.object.get(codec.experiment_key).?.object.get("baseline") != null);
    try std.testing.expect(try editor.undo());
    const undone = try editor.buffer.bytes(a);
    defer a.free(undone);
    try std.testing.expectEqualStrings(changed, undone);
    try std.testing.expect(try editor.redo());
    const redone = try editor.buffer.bytes(a);
    defer a.free(redone);
    try std.testing.expectEqualStrings(restored, redone);
}
