//! Native notebook geometry. Fixed storage, shared by drawing, cursor-follow
//! and pointer routing. Projection boundaries are never document mutations.
const std = @import("std");
const codec = @import("notebook.zig");
const outputs = @import("notebook_view.zig");
const lens = @import("notebook_lens.zig");
const ui = @import("../ui/batcher.zig");
const outline = @import("../text/outline.zig");
const shape = @import("../text/shape.zig");
const style = @import("tree_style.zig");
const markdown = @import("markdown_view.zig");
const Spring = @import("../ui/spring.zig").Spring;

const ink: [4]u8 = .{ 222, 228, 239, 255 };
const muted: [4]u8 = .{ 134, 150, 173, 255 };
pub const codecRange = struct { start: usize, end: usize };
const green: [4]u8 = .{ 145, 218, 172, 255 };
const red: [4]u8 = .{ 241, 143, 148, 255 };
pub const max_cells = 4096;
pub const Cell = struct {
    first: usize = 0,
    body: usize = 0,
    end: usize = 0,
    kind: codec.Kind = .code,
    identity: u64 = 0,
    owned: bool = false,
    output: ?usize = null,
    cached: ?usize = null,
    experiment_top: f32 = 0,
    lens_top: f32 = 0,
    lens_height: f32 = 0,
    lens_count: usize = 0,
    top: f32 = 0,
    source_top: f32 = 0,
    source_height: f32 = 0,
    output_top: f32 = 0,
    height: f32 = 0,
    preview: bool = false,
};
pub const Action = union(enum) {
    none,
    run_all,
    interrupt,
    restart,
    insert_code,
    insert_markdown,
    clear,
    run: usize,
    through: usize,
    pin: usize,
    unpin: usize,
    restore: usize,
    inspect: struct { cell: usize, object: ?usize },
    edit: usize,
    select: usize,
};
pub const Model = struct {
    cells: [max_cells]Cell = undefined,
    count: usize = 0,
    enabled: bool = false,
    overflow: bool = false,
    rect: ui.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    row: f32 = 28,
    card_x: f32 = 0,
    card_w: f32 = 0,
    height: f32 = 0,
    selected: usize = 0,
    selection_y: Spring = Spring.init(0, .{}),
    selection_h: Spring = Spring.init(0, .{}),
    activity: Spring = Spring.init(0, .{ .frequency_hz = 1.2 }),
    arrival: Spring = Spring.init(1, .{ .frequency_hz = 5 }),
    arrival_cell: ?usize = null,
    last_buffer: u64 = 0,
    last_pending: ?usize = null,
    generation: u64 = 0,
    lens_cell: ?usize = null,
    lens_object: usize = 0,
    geometry_key: ?[14]u64 = null,

    pub fn toolbarHeight(self: *const Model) f32 {
        return self.row * (if (self.rect.w < self.row * 22) @as(f32, 3.7) else 2.5);
    }
    pub fn bodyRect(self: *const Model) ui.Rect {
        return .{ .x = self.rect.x, .y = self.rect.y + self.toolbarHeight(), .w = self.rect.w, .h = @max(0, self.rect.h - self.toolbarHeight()) };
    }
    pub fn textLeft(self: *const Model) f32 {
        return self.card_x + self.row * 1.9;
    }
    pub fn textWidth(self: *const Model) f32 {
        return @max(1, self.card_w - self.row * 2.5);
    }

    pub fn rebuild(self: *Model, lines: []const []const u8, visible_lines: usize, rect: ui.Rect, row: f32, result: ?*const outputs.Result, edit_cell: ?usize, cursor_line: usize, buffer_id: u64) void {
        self.rect = rect;
        self.row = row;
        const key = [14]u64{ buffer_id, self.generation, visible_lines, @as(u32, @bitCast(rect.x)), @as(u32, @bitCast(rect.y)), @as(u32, @bitCast(rect.w)), @as(u32, @bitCast(rect.h)), @as(u32, @bitCast(row)), if (result) |cache| cache.generation +% 1 else 0, if (result) |cache| cache.revision else 0, edit_cell orelse std.math.maxInt(u64), cursor_line, self.lens_cell orelse std.math.maxInt(u64), self.lens_object };
        if (self.geometry_key) |previous| if (std.mem.eql(u64, &key, &previous)) return;
        self.geometry_key = key;
        self.count = 0;
        self.overflow = false;
        const padding = @min(row * 0.8, rect.w * 0.04);
        self.card_w = @max(1, @min(rect.w - 2 * padding, row * 48));
        self.card_x = rect.x + (rect.w - self.card_w) * 0.5;
        var lex: codec.Lex = .{};
        var namespace: ?[]const u8 = null;
        const limit = @min(visible_lines, lines.len);
        for (lines[0..limit], 0..) |line, i| {
            const candidate = codec.marker(line);
            const owned = if (codec.markerNamespace(line)) |n| if (namespace) |old| std.mem.eql(u8, n, old) else false else false;
            if (candidate != null and (lex.quote == 0 or owned)) {
                if (self.count == max_cells) {
                    self.overflow = true;
                    self.cells[self.count - 1].end = i;
                    break;
                }
                if (self.count != 0) self.cells[self.count - 1].end = i;
                const m = candidate.?;
                if (namespace == null) namespace = codec.markerNamespace(line);
                self.cells[self.count] = .{ .first = i, .body = @min(i + 1, limit), .end = limit, .kind = m.kind, .owned = m.id.len != 0, .identity = outputs.identityHash(m.id, self.count) };
                self.count += 1;
                lex = .{};
            } else {
                if (self.count == 0) {
                    self.cells[0] = .{ .first = 0, .body = 0, .end = limit, .identity = outputs.identityHash("", 0) };
                    self.count = 1;
                }
                if (self.cells[self.count - 1].kind == .code) lex.scan(line);
            }
        }
        self.selected = self.cellAtLine(cursor_line) orelse 0;
        var y = row * 0.7;
        var cache_index: usize = 0;
        for (self.cells[0..self.count], 0..) |*cell, index| {
            var hasher = std.hash.Wyhash.init(0);
            for (lines[cell.body..cell.end], cell.body..) |line, j| {
                if (j > cell.body) hasher.update("\n");
                hasher.update(line);
            }
            if (!cell.owned and cell.end > cell.body) hasher.update("\n");
            const source_hash = hasher.final();
            if (result) |cache| {
                // The common case is ordered cells. Reordered identities fall
                // back to a bounded lookup without tying outputs to row numbers.
                var match: ?usize = null;
                if (cache_index < cache.cells.len and cache.cells[cache_index].identity == cell.identity) match = cache_index else {
                    for (cache.cells, 0..) |cached, k| if (cached.identity == cell.identity) {
                        match = k;
                        break;
                    };
                }
                if (match) |k| {
                    cache_index = k + 1;
                    cell.cached = k;
                    if (cache.cells[k].source_hash == source_hash) cell.output = k;
                }
            }
            const cached = if (cell.output) |k| result.?.cells[k] else null;
            cell.preview = cell.kind == .markdown and edit_cell != index and cached != null and cached.?.markdown != null;
            cell.top = y;
            cell.source_top = y + row * 1.65;
            // Keep empty source rows stable while the caret moves. Selection
            // and output springs never resize or reflow the source layout.
            cell.source_height = if (cell.preview) @max(row, cached.?.markdown.?.height) else @as(f32, @floatFromInt(@max(1, cell.end -| cell.body))) * row;
            cell.experiment_top = cell.source_top + cell.source_height + row * 0.25;
            cell.output_top = cell.experiment_top + (if (cell.kind == .code) row * 1.2 else row * 0.2);
            const baseline = if (cell.cached) |k| result.?.cells[k].baseline else null;
            const split = baseline != null and self.textWidth() >= row * 20;
            const output_width = if (split) (self.textWidth() - row * 0.6) / 2 else self.textWidth();
            var output_height = if (cached) |value| outputHeight(value, output_width, row) else @as(f32, 0);
            if (baseline) |previous| {
                const previous_height = @max(row * 2.6, outputHeight(previous.*, output_width, row));
                output_height = if (split) @max(@max(row * 2.6, output_height), previous_height) else @max(row * 2.6, output_height) + previous_height + row * 0.4;
            }
            cell.lens_top = cell.output_top + output_height + row * 0.25;
            if (cached) |value| if (value.lens) |*snapshot| {
                cell.lens_count = snapshot.objects.len;
                cell.lens_height = lens.height(snapshot, if (self.lens_cell == index) self.lens_object else null, self.textWidth(), row);
            };
            cell.height = cell.lens_top - y + cell.lens_height + row * 0.55;
            y += cell.height + row * 0.7;
        }
        self.height = @max(y + row, row * 5);
        if (self.count != 0) {
            const cell = self.cells[self.selected];
            if (self.last_buffer != buffer_id) {
                self.selection_y.snap(cell.top);
                self.selection_h.snap(cell.height);
                self.arrival.snap(1);
                self.arrival_cell = null;
            }
            self.selection_y.retarget(cell.top);
            self.selection_h.retarget(cell.height);
        }
        self.last_buffer = buffer_id;
    }
    pub fn step(self: *Model, dt: f32, pending: ?usize) void {
        self.selection_y.step(dt);
        self.selection_h.step(dt);
        if (pending != null) {
            if (self.activity.atRest()) self.activity.retarget(if (self.activity.value < 0.5) 1 else 0);
            self.activity.step(dt);
        } else self.activity.snap(0);
        if (self.last_pending != null and pending == null) {
            self.arrival_cell = self.last_pending;
            self.arrival.snap(0);
            self.arrival.retarget(1);
        }
        self.last_pending = pending;
        self.arrival.step(dt);
    }
    pub fn fingerprint(self: *const Model) u64 {
        const values = [_]f32{ self.selection_y.value, self.selection_h.value, self.activity.value, self.arrival.value, @floatFromInt(self.selected), self.height };
        const lens_state = [_]u64{ self.lens_cell orelse std.math.maxInt(u64), self.lens_object };
        const seed = std.hash.Wyhash.hash(@intFromBool(self.enabled), std.mem.asBytes(&lens_state));
        return std.hash.Wyhash.hash(seed, std.mem.asBytes(&values));
    }
    pub fn cellAtLine(self: *const Model, line: usize) ?usize {
        if (self.count == 0) return null;
        var lo: usize = 0;
        var hi = self.count;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.cells[mid].first > line) hi = mid else lo = mid;
        }
        return lo;
    }
    pub fn lineY(self: *const Model, line: usize) f32 {
        const cell = self.cells[self.cellAtLine(line) orelse return 0];
        return cell.source_top + @as(f32, @floatFromInt(line -| cell.body)) * self.row;
    }
    pub fn hidden(self: *const Model, line: usize) bool {
        const cell = self.cells[self.cellAtLine(line) orelse return true];
        return line < cell.body or line >= cell.end or cell.preview;
    }
    pub fn prefix(self: *const Model, line: usize, bytes: []const u8) usize {
        const cell = self.cells[self.cellAtLine(line) orelse return 0];
        if (cell.kind == .code) return 0;
        return if (std.mem.startsWith(u8, bytes, "# ")) 2 else if (std.mem.eql(u8, bytes, "#")) 1 else 0;
    }
    pub fn lineAt(self: *const Model, y: f32, scroll: f32) ?usize {
        if (self.count == 0) return null;
        const local = @max(0, y - self.bodyRect().y + scroll);
        for (self.cells[0..self.count]) |cell| {
            if (local < cell.top + cell.height) {
                const row: usize = @intFromFloat(@floor(@max(0, local - cell.source_top) / self.row));
                return @min(@max(cell.body, cell.end -| 1), cell.body + row);
            }
        }
        return @max(self.cells[self.count - 1].body, self.cells[self.count - 1].end -| 1);
    }
    pub fn visible(self: *const Model, scroll: f32, line_count: usize) struct { first: usize, count: usize } {
        const first = self.lineAt(self.bodyRect().y, scroll) orelse return .{ .first = 0, .count = 0 };
        const end = self.lineAt(self.bodyRect().y + self.bodyRect().h, scroll) orelse first;
        return .{ .first = @min(first, line_count), .count = @min(line_count, end + 1) -| @min(first, line_count) };
    }
    pub fn editBounds(self: *const Model, lines: []const []const u8, offsets: []const usize, cursor_line: usize) ?codecRange {
        const index = self.cellAtLine(cursor_line) orelse return .{ .start = 0, .end = 0 };
        const cell = self.cells[index];
        if (cell.body >= lines.len or cell.end > lines.len) return null;
        const start = offsets[cell.body] + self.prefix(cell.body, lines[cell.body]);
        const boundary = if (cell.end < offsets.len) offsets[cell.end] else offsets[lines.len - 1] + lines[lines.len - 1].len;
        return .{ .start = start, .end = @max(start, boundary -| 1) };
    }
    pub fn plotWidth(self: *const Model, plot: outputs.Plot) f32 {
        return @min(self.textWidth(), @as(f32, @floatFromInt(plot.width)));
    }
    pub fn buttonRect(self: *const Model, index: usize) ui.Rect {
        const gap = self.row * 0.25;
        const available = @max(1, self.rect.w - 2 * gap);
        const columns: usize = if (self.rect.w < self.row * 22) 3 else 6;
        const w = @min(self.row * 4.1, (available - @as(f32, @floatFromInt(columns - 1)) * gap) / @as(f32, @floatFromInt(columns)));
        return .{ .x = self.rect.x + gap + @as(f32, @floatFromInt(index % columns)) * (w + gap), .y = self.rect.y + self.row * (0.2 + @as(f32, @floatFromInt(index / columns)) * 1.2), .w = @max(1, w), .h = self.row * 1.05 };
    }
    pub fn experimentButton(self: *const Model, cell: Cell, index: usize, scroll: f32) ui.Rect {
        const available = self.textWidth();
        const w = @min(self.row * 4.6, (available - self.row * 0.6) / 4);
        return .{ .x = self.textLeft() + @as(f32, @floatFromInt(index)) * (w + self.row * 0.2), .y = self.bodyRect().y + cell.experiment_top - scroll, .w = @max(1, w), .h = self.row };
    }
    pub fn actionAt(self: *const Model, x: f32, y: f32, scroll: f32) Action {
        if (!contains(self.rect, x, y)) return .none;
        if (y < self.bodyRect().y) {
            for (0..6) |i| if (contains(self.buttonRect(i), x, y)) return switch (i) {
                0 => .run_all,
                1 => .interrupt,
                2 => .restart,
                3 => .insert_code,
                4 => .insert_markdown,
                else => .clear,
            };
            return .{ .select = self.selected };
        }
        const local = y - self.bodyRect().y + scroll;
        for (self.cells[0..self.count], 0..) |cell, i| {
            if (cell.kind == .code and local >= cell.experiment_top and local < cell.output_top) {
                for (0..4) |j| if (contains(self.experimentButton(cell, j, scroll), x, y)) return switch (j) {
                    0 => .{ .through = i },
                    1 => .{ .pin = i },
                    2 => .{ .restore = i },
                    else => .{ .unpin = i },
                };
            }
            if (cell.lens_height > 0 and local >= cell.lens_top and local < cell.lens_top + cell.lens_height) {
                const offset = local - cell.lens_top;
                if (offset < self.row * 1.5) return .{ .inspect = .{ .cell = i, .object = if (self.lens_cell == i) null else 0 } };
                if (self.lens_cell == i) {
                    const object: usize = @intFromFloat(@floor(@max(0, offset - self.row * 1.6) / (self.row * 0.95)));
                    if (object < cell.lens_count) return .{ .inspect = .{ .cell = i, .object = object } };
                }
                return .{ .select = i };
            }
            if (local >= cell.top and local < cell.source_top) {
                if (x < self.textLeft() and cell.kind == .code) return .{ .run = i };
                if (cell.kind == .markdown) return .{ .edit = i };
                return .{ .select = i };
            }
            if (cell.preview and local >= cell.source_top and local < cell.output_top) return .{ .edit = i };
            if (local >= cell.output_top and local < cell.top + cell.height) return .{ .select = i };
        }
        return .none;
    }
};
fn contains(r: ui.Rect, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}
fn colorAlpha(c: [4]u8, alpha: f32) [4]u8 {
    var out = c;
    out[3] = @intFromFloat(@as(f32, @floatFromInt(c[3])) * std.math.clamp(alpha, 0, 1));
    return out;
}
fn text(arena: std.mem.Allocator, batch: *ui.Batcher, font: *outline.Font, bytes: []const u8, x: f32, y: f32, color: [4]u8) !void {
    var end = @min(bytes.len, 2048);
    while (end > 0 and end < bytes.len and (bytes[end] & 0xc0) == 0x80) end -= 1;
    const cps = try shape.decode(arena, bytes[0..end]);
    const placed = try shape.layoutLine(arena, font, cps, x, y);
    for (placed) |p| {
        if (p.glyph.curve_count == 0) continue;
        batch.glyph(.{ .x = p.x, .y = p.y, .w = p.glyph.width, .h = p.glyph.height }, p.glyph.curve_first, p.glyph.curve_count, color);
    }
}

pub fn draw(model: *const Model, arena: std.mem.Allocator, batch: *ui.Batcher, font: *outline.Font, result: ?*const outputs.Result, scroll: f32, size: f32, pending: ?usize, focused: bool) !void {
    const rect = model.bodyRect();
    batch.quad(rect, .{ 17, 21, 29, 255 });
    batch.pushScissor(rect);
    defer batch.popScissor();
    if (model.count == 0) {
        const y = rect.y + model.row * 2;
        try text(arena, batch, font, "A fresh notebook", model.card_x + model.row, y, ink);
        font.setPixelHeight(size * 0.8);
        try text(arena, batch, font, "Add a code or text cell above to begin.", model.card_x + model.row, y + model.row * 1.4, muted);
        font.setPixelHeight(size);
    }
    for (model.cells[0..model.count], 0..) |cell, index| {
        const top = rect.y + cell.top - scroll;
        if (top + cell.height < rect.y or top >= rect.y + rect.h) continue;
        const r = ui.Rect{ .x = model.card_x, .y = top, .w = model.card_w, .h = cell.height };
        style.rounded(batch, r, .{ 45, 55, 71, 255 });
        style.rounded(batch, .{ .x = r.x + 1, .y = r.y + 1, .w = @max(0, r.w - 2), .h = @max(0, r.h - 2) }, if (cell.kind == .code) .{ 24, 30, 40, 255 } else .{ 22, 28, 37, 255 });
        const value = if (cell.output) |k| result.?.cells[k] else null;
        const busy = pending == index;
        const accent = if (busy) style.accent else if (value != null and value.?.failed) red else if (value != null and value.?.count != null) green else muted;
        const header_y = top + model.row * 0.35;
        const button = ui.Rect{ .x = r.x + model.row * 0.35, .y = header_y, .w = model.row * 1.05, .h = model.row };
        style.rounded(batch, button, if (busy) .{ 43, 67, 98, 255 } else .{ 35, 45, 59, 255 });
        font.setPixelHeight(size * 0.8);
        try text(arena, batch, font, if (cell.kind == .code) (if (busy) "··" else "▷") else if (cell.kind == .markdown) "M" else "R", button.x + model.row * 0.22, button.y + size * 0.85, accent);
        var label: [96]u8 = undefined;
        const kind = switch (cell.kind) {
            .code => "Python",
            .markdown => "Markdown",
            .raw => "Raw text",
        };
        const title = std.fmt.bufPrint(&label, "{s}  /  {d:0>2}", .{ kind, index + 1 }) catch kind;
        try text(arena, batch, font, title, model.textLeft(), header_y + size * 0.85, muted);
        var count: [48]u8 = undefined;
        const status = if (cell.kind == .markdown) (if (cell.preview) "Edit" else "Done") else if (busy) "Running" else if (value != null and value.?.failed) "Error" else if (value != null and value.?.count != null) std.fmt.bufPrint(&count, "In [{d}]", .{value.?.count.?}) catch "Done" else "Not run";
        const status_w = @as(f32, @floatFromInt(status.len)) * size * 0.48;
        if (r.w > model.row * 12) try text(arena, batch, font, status, r.x + r.w - status_w - model.row * 0.65, header_y + size * 0.85, accent);
        font.setPixelHeight(size);
        if (busy) {
            const width = @max(1, r.w - model.row);
            const segment = width * 0.24;
            batch.quad(.{ .x = r.x + model.row * 0.5 + (width - segment) * model.activity.value, .y = top + model.row * 1.35, .w = segment, .h = 2 }, style.accent);
        }
        if (cell.preview) {
            const m = &result.?.cells[cell.output.?].markdown.?;
            const source_y = rect.y + cell.source_top - scroll;
            batch.pushScissor(.{ .x = model.textLeft() - 24, .y = @max(rect.y, source_y), .w = model.textWidth() + 24, .h = @max(0, @min(source_y + cell.source_height, rect.y + rect.h) - @max(rect.y, source_y)) });
            markdown.draw(batch, m, .{ .x = model.textLeft() - 24, .y = source_y, .w = model.textWidth() + 24, .h = cell.source_height }, 0);
            batch.popScissor();
        }
        const cached = if (cell.cached) |k| result.?.cells[k] else null;
        const baseline = if (cached) |c| c.baseline else null;
        if (cell.kind == .code) {
            const labels = [_][]const u8{ "Run through", if (baseline != null) "Update pin" else "Pin baseline", "Restore source", "Unpin" };
            font.setPixelHeight(size * 0.66);
            for (labels, 0..) |label_text, i| {
                const control = model.experimentButton(cell, i, scroll);
                const clip = lens.intersect(control, rect);
                if (clip.w <= 0 or clip.h <= 0) continue;
                style.rounded(batch, control, .{ 31, 42, 54, 255 });
                batch.pushScissor(clip);
                const compact = [_][]const u8{ "Run to", "Pin", "Restore", "Unpin" };
                var label_width: f32 = 0;
                for (label_text) |cp| label_width += (try font.glyph(cp)).advance;
                try text(arena, batch, font, if (label_width + model.row * 0.44 > control.w) compact[i] else label_text, control.x + model.row * 0.22, control.y + model.row * 0.71, if (i >= 2 and baseline == null) .{ 76, 91, 108, 255 } else if (i == 1) .{ 173, 161, 227, 255 } else muted);
                batch.popScissor();
            }
            if (value) |v| {
                const x = model.experimentButton(cell, 3, scroll).x + model.experimentButton(cell, 3, scroll).w + model.row * 0.4;
                var info: [96]u8 = undefined;
                const provenance = if (v.upstream_changed) "Upstream edited" else if (v.duration_ms) |d| std.fmt.bufPrint(&info, "Recorded · {d}ms", .{d}) catch "Recorded" else "";
                if (x + @as(f32, @floatFromInt(provenance.len)) * size * 0.42 < r.x + r.w) try text(arena, batch, font, provenance, x, rect.y + cell.experiment_top - scroll + model.row * 0.71, if (v.upstream_changed) .{ 232, 185, 113, 255 } else muted);
            }
            font.setPixelHeight(size);
        }
        const output_y = rect.y + cell.output_top - scroll;
        const split = baseline != null and model.textWidth() >= model.row * 20;
        const output_width = if (split) (model.textWidth() - model.row * 0.6) / 2 else model.textWidth();
        const current_height = if (value) |v| outputHeight(v, output_width, model.row) else @as(f32, 0);
        if (baseline) |previous| {
            const previous_height = @max(model.row * 2.6, outputHeight(previous.*, output_width, model.row));
            const panel_height = if (split) @max(@max(model.row * 2.6, current_height), previous_height) else @max(model.row * 2.6, current_height);
            try drawOutput(arena, batch, font, result.?, value, previous, .{ .x = model.textLeft(), .y = output_y, .w = output_width, .h = panel_height }, rect, model.row, size, "CURRENT", if (model.arrival_cell == index) model.arrival.value else 1);
            try drawOutput(arena, batch, font, result.?, previous.*, if (value) |*v| v else null, .{ .x = if (split) model.textLeft() + output_width + model.row * 0.6 else model.textLeft(), .y = if (split) output_y else output_y + panel_height + model.row * 0.4, .w = output_width, .h = if (split) panel_height else previous_height }, rect, model.row, size, "BASELINE", 1);
        } else if (value) |output| if (current_height > 0) {
            try drawOutput(arena, batch, font, result.?, output, null, .{ .x = model.textLeft(), .y = output_y, .w = output_width, .h = current_height }, rect, model.row, size, if (output.failed) "TRACEBACK" else "OUTPUT", if (model.arrival_cell == index) model.arrival.value else 1);
        };
        if (value) |v| if (v.lens) |*snapshot| {
            try lens.draw(snapshot, if (baseline) |b| if (b.lens) |*l| l else null else null, if (model.lens_cell == index) model.lens_object else null, arena, batch, font, .{ .x = model.textLeft(), .y = rect.y + cell.lens_top - scroll, .w = model.textWidth(), .h = cell.lens_height }, model.row, size);
        };
    }
    if (model.count != 0 and focused) style.rounded(batch, .{ .x = model.card_x - model.row * 0.25, .y = rect.y + model.selection_y.value - scroll + model.row * 0.25, .w = @max(2, model.row * 0.1), .h = @max(0, model.selection_h.value - model.row * 0.5) }, style.accent);
}

fn outputHeight(value: outputs.Cell, width: f32, row: f32) f32 {
    if (value.lines.len == 0 and value.plots.len == 0) return 0;
    var h = row * (1.8 + @as(f32, @floatFromInt(value.lines.len)));
    for (value.plots) |plot| if (plot.width != 0) {
        h += @min(width, @as(f32, @floatFromInt(plot.width))) * @as(f32, @floatFromInt(plot.height)) / @as(f32, @floatFromInt(plot.width)) + row * 0.4;
    };
    return h;
}
fn drawOutput(arena: std.mem.Allocator, batch: *ui.Batcher, font: *outline.Font, result: *const outputs.Result, value: ?outputs.Cell, other: ?*const outputs.Cell, r: ui.Rect, viewport: ui.Rect, row: f32, size: f32, heading: []const u8, alpha: f32) !void {
    if (r.y + r.h < viewport.y or r.y >= viewport.y + viewport.h) return;
    const top = @max(viewport.y, r.y);
    const bottom = @min(viewport.y + viewport.h, r.y + r.h);
    batch.pushScissor(.{ .x = r.x, .y = top, .w = r.w, .h = @max(0, bottom - top) });
    defer batch.popScissor();
    batch.quad(r, if (std.mem.eql(u8, heading, "BASELINE")) .{ 29, 26, 43, 255 } else .{ 18, 27, 35, 255 });
    font.setPixelHeight(size * 0.65);
    var label: [128]u8 = undefined;
    const title = if (value) |v| if (v.duration_ms) |d| std.fmt.bufPrint(&label, "{s} · {d}ms", .{ heading, d }) catch heading else heading else heading;
    try text(arena, batch, font, title, r.x + row * 0.2, r.y + row, colorAlpha(if (std.mem.eql(u8, heading, "BASELINE")) .{ 173, 161, 227, 255 } else muted, alpha));
    font.setPixelHeight(size * (if (other != null) @as(f32, 0.83) else 1));
    defer font.setPixelHeight(size);
    const output = value orelse {
        try text(arena, batch, font, "Run to compare", r.x + row * 0.2, r.y + row * 2.2, muted);
        return;
    };
    const output_y = r.y + row * 1.45 + (1 - alpha) * 6;
    const first: usize = @min(output.lines.len, @as(usize, @intFromFloat(@floor(@max(0, viewport.y - output_y - row) / row))));
    const last = @min(output.lines.len, first + @as(usize, @intFromFloat(@ceil(viewport.h / row))) + 3);
    for (output.lines[first..last], first..) |line, i| {
        const changed = if (other) |old| i >= old.lines.len or !std.mem.eql(u8, output.text[line.start..line.end], old.text[old.lines[i].start..old.lines[i].end]) else false;
        try text(arena, batch, font, output.text[line.start..line.end], r.x + row * 0.2, output_y + @as(f32, @floatFromInt(i)) * row + size, colorAlpha(if (output.failed) red else if (changed) .{ 142, 220, 185, 255 } else ink, alpha));
    }
    var y = output_y + @as(f32, @floatFromInt(output.lines.len)) * row;
    for (output.plots) |plot| {
        if (plot.width == 0) continue;
        const w = @min(r.w, @as(f32, @floatFromInt(plot.width)));
        const h = w * @as(f32, @floatFromInt(plot.height)) / @as(f32, @floatFromInt(plot.width));
        if (y + h >= viewport.y and y < viewport.y + viewport.h) result.drawPlot(batch, plot, .{ .x = r.x, .y = y, .w = w, .h = h });
        y += h + row * 0.4;
    }
}

pub fn drawToolbar(model: *const Model, arena: std.mem.Allocator, batch: *ui.Batcher, font: *outline.Font, size: f32, busy: bool, started: bool, interpreter: []const u8) !void {
    const r = model.rect;
    batch.pushScissor(.{ .x = r.x, .y = r.y, .w = r.w, .h = @min(r.h, model.toolbarHeight()) });
    defer batch.popScissor();
    batch.quad(.{ .x = r.x, .y = r.y, .w = r.w, .h = model.toolbarHeight() }, .{ 24, 30, 40, 255 });
    font.setPixelHeight(size * 0.78);
    const labels = [_][]const u8{ "▷ Run all", "Stop", "Restart", "+ Code", "+ Text", "Clear" };
    const small = [_][]const u8{ "Run", "Stop", "Reset", "+ Py", "+ Md", "Clear" };
    for (labels, 0..) |label, i| {
        const button = model.buttonRect(i);
        style.rounded(batch, button, if (i == 0) .{ 37, 60, 82, 255 } else .{ 32, 40, 53, 255 });
        batch.pushScissor(button);
        try text(arena, batch, font, if (button.w < model.row * 3) small[i] else label, button.x + model.row * 0.3, button.y + size * 0.92, if (i == 0) style.accent else if ((i == 1 and !busy) or (i == 2 and !started)) muted else ink);
        batch.popScissor();
    }
    const y = r.y + model.toolbarHeight() - model.row * 0.43;
    style.rounded(batch, .{ .x = r.x + model.row * 0.45, .y = y - size * 0.4, .w = size * 0.28, .h = size * 0.28 }, if (busy) style.accent else if (started) green else muted);
    var status: [512]u8 = undefined;
    const kernel = if (r.w < model.row * 22)
        std.fmt.bufPrint(&status, "{s} · {d} {s}", .{ if (busy) "Running" else if (started) "Ready" else "Not started", model.count, if (model.count == 1) "cell" else "cells" }) catch "Notebook"
    else
        std.fmt.bufPrint(&status, "{s} · {s} · {d} {s}", .{ if (busy) "Running" else if (started) "Kernel ready" else "Kernel not started", std.fs.path.basename(interpreter), model.count, if (model.count == 1) "cell" else "cells" }) catch "Notebook";
    try text(arena, batch, font, kernel, r.x + model.row * 0.9, y, muted);
    if (r.w > model.row * 34) try text(arena, batch, font, "Ctrl+Enter  run    Shift+Enter  next", r.x + r.w - model.row * 15.5, y, muted);
    if (model.overflow) try text(arena, batch, font, "Notebook exceeds 4096 visual cells; export Python to view all cells", r.x + model.row, y, red);
    font.setPixelHeight(size);
    batch.quad(.{ .x = r.x, .y = r.y + model.toolbarHeight() - 1, .w = r.w, .h = 1 }, .{ 48, 59, 76, 255 });
}

test "notebook geometry shares pointer rows with source rows across inline outputs" {
    var model = Model{};
    const lines = [_][]const u8{ "# %%", "x = 1", "", "# %% [markdown]", "# # Heading", "# Body", "" };
    model.enabled = true;
    model.rebuild(&lines, lines.len, .{ .x = 300, .y = 80, .w = 900, .h = 600 }, 28, null, null, 1, 1);
    try std.testing.expectEqual(@as(usize, 2), model.count);
    try std.testing.expect(model.hidden(0));
    try std.testing.expectEqual(@as(usize, 2), model.prefix(4, lines[4]));
    for ([_]usize{ 1, 4, 5 }) |line| try std.testing.expectEqual(line, model.lineAt(model.bodyRect().y + model.lineY(line) + 5 - 30, 30).?);
    try std.testing.expect(model.lineY(4) > model.lineY(1) + 28);
    try std.testing.expectEqual(@as(std.meta.Tag(Action), .run), std.meta.activeTag(model.actionAt(model.card_x + 12, model.bodyRect().y + model.cells[0].top + 12, 0)));
}

test "notebook marker-like strings stay in the same cell and footer is excluded" {
    var model = Model{};
    const lines = [_][]const u8{ "# %% nitro-cell=a-0", "s = '''", "# %%", "'''", "# %% nitro-cell=a-1", "42", "", "# nitro-notebook-v1: hidden" };
    model.rebuild(&lines, 7, .{ .x = 0, .y = 0, .w = 320, .h = 240 }, 28, null, null, 5, 1);
    try std.testing.expectEqual(@as(usize, 2), model.count);
    try std.testing.expect(!model.hidden(2));
    try std.testing.expect(model.hidden(7));
    for (0..6) |i| try std.testing.expect(model.buttonRect(i).x + model.buttonRect(i).w <= model.rect.w);
}

/// A visual cell is its own text editor. Structural markers/footer cannot be
/// reached by ordinary deletion; arrow movement skips the hidden boundaries.
pub fn routeInput(model: *const Model, editor: *@import("state.zig").EditorState, event: @import("../core/harness.zig").InputEvent, lines: []const []const u8, offsets: []const usize, cursor_line: usize) !bool {
    const index = model.cellAtLine(cursor_line) orelse return false;
    const cell = model.cells[index];
    if (cell.body >= lines.len or cell.end > lines.len) return false;
    const start = offsets[cell.body] + model.prefix(cell.body, lines[cell.body]);
    const boundary = if (cell.end < offsets.len) offsets[cell.end] else offsets[lines.len - 1] + lines[lines.len - 1].len;
    const end = @max(start, boundary -| 1);
    const edits = switch (event) {
        .insert_text, .newline, .completion_accept, .backspace, .delete_forward => true,
        .terminal_control => |control| control == 23,
        else => false,
    };
    if (edits and editor.selectionRange() != null) {
        try editor.cursorTo(std.math.clamp(editor.cursor, start, end));
        editor.setSelectionAnchor(std.math.clamp(editor.selection_anchor.?, start, end));
        if (editor.cursor == editor.selection_anchor.?) editor.clearSelection();
    }
    if (editor.selectionRange() != null) return false;
    if ((event == .backspace or (event == .terminal_control and event.terminal_control == 23)) and editor.cursor <= start) return true;
    if (event == .delete_forward and editor.cursor >= end) return true;
    var destination: ?usize = null;
    if ((event == .cursor_left and editor.cursor <= start) or (event == .cursor_up and cursor_line <= cell.body)) {
        if (index != 0) {
            const previous = model.cells[index - 1];
            const row = @max(previous.body, previous.end -| 1);
            if (row < lines.len) destination = offsets[row] + lines[row].len;
        } else return true;
    } else if ((event == .cursor_right and editor.cursor >= end) or (event == .cursor_down and cursor_line + 1 >= cell.end)) {
        if (index + 1 < model.count) {
            const row = model.cells[index + 1].body;
            if (row < lines.len) destination = offsets[row] + model.prefix(row, lines[row]);
        } else return true;
    } else if (event == .cursor_home and model.prefix(cursor_line, lines[cursor_line]) != 0) {
        destination = offsets[cursor_line] + model.prefix(cursor_line, lines[cursor_line]);
    }
    if (destination) |at| {
        editor.clearSelection();
        try editor.cursorTo(at);
        return true;
    }
    return false;
}

test "equal-height data lens selections invalidate idle rendering" {
    var model = Model{ .enabled = true, .lens_cell = 0 };
    const first = model.fingerprint();
    model.lens_object = 1;
    try std.testing.expect(first != model.fingerprint());
    const second = model.fingerprint();
    model.lens_cell = 1;
    try std.testing.expect(second != model.fingerprint());
}

test "cell editing protects hidden boundaries and arrow navigation skips them" {
    const a = std.testing.allocator;
    var editor = @import("state.zig").EditorState.init(a);
    defer editor.deinit();
    const source = "# %%\nx\n# %%\ny\n";
    try editor.insertText(source);
    const lines = [_][]const u8{ "# %%", "x", "# %%", "y", "" };
    const offsets = [_]usize{ 0, 5, 7, 12, 14 };
    var model = Model{};
    model.rebuild(&lines, 4, .{ .x = 0, .y = 0, .w = 800, .h = 600 }, 28, null, null, 1, 1);
    try editor.cursorTo(5);
    const gen = editor.history.generation();
    try std.testing.expect(try routeInput(&model, &editor, .backspace, &lines, &offsets, 1));
    try std.testing.expectEqual(gen, editor.history.generation());
    try std.testing.expect(try routeInput(&model, &editor, .cursor_down, &lines, &offsets, 1));
    try std.testing.expectEqual(@as(usize, 12), editor.cursor);
    try std.testing.expect(try routeInput(&model, &editor, .cursor_up, &lines, &offsets, 3));
    try std.testing.expectEqual(@as(usize, 6), editor.cursor);
}
