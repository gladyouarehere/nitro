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
const canvas_bg: [4]u8 = .{ 17, 21, 29, 255 };
const toolbar_widths = [_]f32{ 3.55, 2.45, 3.15, 3.15, 3.15, 2.7 };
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
    has_text: bool = false,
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
    copy: usize,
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
    copied_output: ?u64 = null,
    geometry_key: ?[12]u64 = null,

    fn compactToolbar(self: *const Model) bool {
        return self.card_w < self.row * 20.5;
    }

    pub fn toolbarHeight(self: *const Model) f32 {
        return if (self.count == 0) 0 else self.row * (if (self.compactToolbar()) @as(f32, 3.6) else 2.35);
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
        const key = [12]u64{ buffer_id, self.generation, visible_lines, @as(u32, @bitCast(rect.x)), @as(u32, @bitCast(rect.y)), @as(u32, @bitCast(rect.w)), @as(u32, @bitCast(rect.h)), @as(u32, @bitCast(row)), if (result) |cache| cache.generation +% 1 else 0, if (result) |cache| cache.revision else 0, edit_cell orelse std.math.maxInt(u64), cursor_line };
        if (self.geometry_key) |previous| if (std.mem.eql(u64, &key, &previous)) return;
        if (self.geometry_key) |previous| {
            if (previous[0] != key[0] or previous[8] != key[8] or previous[9] != key[9]) self.copied_output = null;
        }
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
            cell.output_top = cell.source_top + cell.source_height + row * 0.4;
            const output_height = if (cached) |value| outputHeight(value, self.textWidth(), row) else @as(f32, 0);
            cell.has_text = if (cached) |value| value.text.len != 0 else false;
            cell.height = cell.output_top - y + output_height + row * 0.55;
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
        const seed = self.copied_output orelse 0;
        return std.hash.Wyhash.hash(seed ^ @intFromBool(self.enabled), std.mem.asBytes(&values));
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
    fn buttonRect(self: *const Model, index: usize) ui.Rect {
        const row = self.row;
        const gap = row * 0.2;
        if (self.compactToolbar()) {
            const w = @max(0, @min(row * 3.6, (self.card_w - 2 * gap) / 3));
            return .{ .x = self.card_x + @as(f32, @floatFromInt(index % 3)) * (w + gap), .y = self.rect.y + row * (0.25 + @as(f32, @floatFromInt(index / 3)) * 1.25), .w = w, .h = row };
        }
        var x = self.card_x;
        for (toolbar_widths[0..index], 1..) |w, next| x += row * w + if (next == 3 or next == 5) row * 0.55 else gap;
        return .{ .x = x, .y = self.rect.y + row * 0.25, .w = row * toolbar_widths[index], .h = row };
    }

    fn emptyCard(self: *const Model) ui.Rect {
        const w = @min(self.card_w, self.row * 21);
        const h = @min(self.rect.h, self.row * 6.1);
        return .{ .x = self.rect.x + (self.rect.w - w) * 0.5, .y = self.rect.y + (self.rect.h - h) * 0.36, .w = w, .h = h };
    }

    fn emptyButtonRect(self: *const Model, index: usize) ui.Rect {
        const card = self.emptyCard();
        const gap = @min(card.w * 0.04, self.row * 0.35);
        const w = @min(self.row * 5, (card.w - 3 * gap) * 0.5);
        return .{ .x = card.x + (card.w - 2 * w - gap) * 0.5 + @as(f32, @floatFromInt(index)) * (w + gap), .y = card.y + card.h * 0.72, .w = w, .h = card.h * 0.17 };
    }

    fn runRect(self: *const Model, top: f32) ui.Rect {
        return .{ .x = self.card_x + self.row * 0.35, .y = top + self.row * 0.35, .w = self.row * 1.05, .h = self.row };
    }
    pub fn copyRect(self: *const Model, cell: Cell, scroll: f32) ui.Rect {
        return .{ .x = self.textLeft() + self.textWidth() - self.row * 1.2, .y = self.bodyRect().y + cell.output_top - scroll + self.row * 0.1, .w = self.row, .h = self.row };
    }
    pub fn actionAt(self: *const Model, x: f32, y: f32, scroll: f32) Action {
        if (!contains(self.rect, x, y)) return .none;
        if (self.count == 0) {
            if (contains(self.emptyButtonRect(0), x, y)) return .insert_code;
            if (contains(self.emptyButtonRect(1), x, y)) return .insert_markdown;
            return .none;
        }
        if (y < self.bodyRect().y) {
            for (0..6) |i| if (contains(self.buttonRect(i), x, y)) return switch (i) {
                0 => .run_all,
                1 => .interrupt,
                2 => .restart,
                3 => .insert_code,
                4 => .insert_markdown,
                else => .clear,
            };
            return .none;
        }
        const local = y - self.bodyRect().y + scroll;
        for (self.cells[0..self.count], 0..) |cell, i| {
            if (cell.has_text and contains(self.copyRect(cell, scroll), x, y)) return .{ .copy = i };
            if (local >= cell.top and local < cell.source_top) {
                if (cell.kind == .code and contains(self.runRect(self.bodyRect().y + cell.top - scroll), x, y)) return .{ .run = i };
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
    emitText(batch, placed, 0, color);
}

fn emitText(batch: *ui.Batcher, placed: []const shape.PlacedGlyph, x: f32, color: [4]u8) void {
    for (placed) |p| {
        if (p.glyph.curve_count == 0) continue;
        batch.glyph(.{ .x = x + p.x, .y = p.y, .w = p.glyph.width, .h = p.glyph.height }, p.glyph.curve_first, p.glyph.curve_count, color);
    }
}

fn centeredText(arena: std.mem.Allocator, batch: *ui.Batcher, font: *outline.Font, label: []const u8, rect: ui.Rect, baseline: f32, color: [4]u8) !void {
    const placed = try shape.layoutLine(arena, font, try shape.decode(arena, label), 0, baseline);
    if (placed.len == 0) return;
    const last = placed[placed.len - 1];
    const width = last.x - last.glyph.bearing_x + last.glyph.advance;
    if (width <= rect.w) {
        emitText(batch, placed, rect.x + (rect.w - width) * 0.5, color);
        return;
    }
    const parent = batch.activeScissor();
    const x = @max(rect.x, parent.x);
    const y = @max(rect.y, parent.y);
    batch.pushScissor(.{ .x = x, .y = y, .w = @max(0, @min(rect.x + rect.w, parent.x + parent.w) - x), .h = @max(0, @min(rect.y + rect.h, parent.y + parent.h) - y) });
    defer batch.popScissor();
    emitText(batch, placed, rect.x, color);
}

pub fn draw(model: *const Model, arena: std.mem.Allocator, batch: *ui.Batcher, font: *outline.Font, result: ?*const outputs.Result, scroll: f32, size: f32, pending: ?usize, focused: bool) !void {
    const rect = model.bodyRect();
    batch.quad(rect, canvas_bg);
    batch.pushScissor(rect);
    defer batch.popScissor();
    if (model.count == 0) {
        const card = model.emptyCard();
        const scale = @min(@as(f32, 1), @min(card.h / (model.row * 6.1), card.w / (model.row * 12)));
        if (scale <= 0 or card.w <= 2 or card.h <= 2) return;
        style.rounded(batch, card, style.border);
        style.rounded(batch, .{ .x = card.x + 1, .y = card.y + 1, .w = card.w - 2, .h = card.h - 2 }, style.background);
        const mark_y = card.y + card.h * 0.23;
        const mark_scale = size * scale / 11;
        style.rounded(batch, .{ .x = card.x + card.w * 0.5 - 13 * mark_scale, .y = mark_y - 13 * mark_scale, .w = 26 * mark_scale, .h = 26 * mark_scale }, style.selected);
        style.page(batch, card.x + card.w * 0.5 - 8.5 * mark_scale, mark_y, mark_scale, style.accent);
        font.setPixelHeight(size * scale);
        try centeredText(arena, batch, font, "Start a notebook", card, card.y + card.h * 0.46, ink);
        font.setPixelHeight(size * scale * 0.78);
        try centeredText(arena, batch, font, "Add your first cell to begin.", card, card.y + card.h * 0.61, muted);
        for ([_][]const u8{ "+ Code cell", "+ Text cell" }, 0..) |label, i| {
            const button = model.emptyButtonRect(i);
            style.rounded(batch, button, if (i == 0) style.selected else style.surface);
            try centeredText(arena, batch, font, label, button, button.y + button.h * 0.5 + size * scale * 0.23, if (i == 0) style.accent else ink);
        }
        font.setPixelHeight(size);
        return;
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
        const button = model.runRect(top);
        if (cell.kind == .code) style.rounded(batch, button, if (busy) style.selected else style.surface);
        font.setPixelHeight(size * 0.8);
        try centeredText(arena, batch, font, if (cell.kind == .code) (if (busy) "··" else "▶") else if (cell.kind == .markdown) "M" else "R", button, button.y + button.h * 0.5 + size * 0.23, accent);
        var label: [96]u8 = undefined;
        const kind = switch (cell.kind) {
            .code => "Python",
            .markdown => "Markdown",
            .raw => "Raw text",
        };
        const title = std.fmt.bufPrint(&label, "{s} · {d:0>2}", .{ kind, index + 1 }) catch kind;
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
        const output_y = rect.y + cell.output_top - scroll;
        if (value) |output| {
            const output_height = outputHeight(output, model.textWidth(), model.row);
            if (output_height > 0) {
                try drawOutput(arena, batch, font, result.?, output, .{ .x = model.textLeft(), .y = output_y, .w = model.textWidth(), .h = output_height }, rect, model.row, size, if (model.arrival_cell == index) model.arrival.value else 1);
                if (cell.has_text) drawCopy(batch, model.copyRect(cell, scroll), if (model.copied_output == cell.identity) green else muted);
            }
        }
    }
    if (model.count != 0 and focused) style.rounded(batch, .{ .x = model.card_x - model.row * 0.25, .y = rect.y + model.selection_y.value - scroll + model.row * 0.25, .w = @max(2, model.row * 0.1), .h = @max(0, model.selection_h.value - model.row * 0.5) }, style.accent);
}

fn drawCopy(batch: *ui.Batcher, rect: ui.Rect, color: [4]u8) void {
    const size = rect.w * 0.44;
    const stroke = @max(@as(f32, 1), rect.w * 0.045);
    const offset = size * 0.25;
    const x = rect.x + (rect.w - size - offset) * 0.5;
    const y = rect.y + (rect.h - size - offset) * 0.5;
    for ([_]ui.Rect{
        .{ .x = x + offset, .y = y, .w = size, .h = size },
        .{ .x = x, .y = y + offset, .w = size, .h = size },
    }) |r| {
        batch.quad(.{ .x = r.x, .y = r.y, .w = r.w, .h = stroke }, color);
        batch.quad(.{ .x = r.x, .y = r.y + r.h - stroke, .w = r.w, .h = stroke }, color);
        batch.quad(.{ .x = r.x, .y = r.y, .w = stroke, .h = r.h }, color);
        batch.quad(.{ .x = r.x + r.w - stroke, .y = r.y, .w = stroke, .h = r.h }, color);
    }
}

fn outputHeight(value: outputs.Cell, width: f32, row: f32) f32 {
    if (value.lines.len == 0 and value.plots.len == 0) return 0;
    var h = row * (1.8 + @as(f32, @floatFromInt(value.lines.len)));
    for (value.plots) |plot| if (plot.width != 0) {
        h += @min(width, @as(f32, @floatFromInt(plot.width))) * @as(f32, @floatFromInt(plot.height)) / @as(f32, @floatFromInt(plot.width)) + row * 0.4;
    };
    return h;
}
fn drawOutput(arena: std.mem.Allocator, batch: *ui.Batcher, font: *outline.Font, result: *const outputs.Result, output: outputs.Cell, r: ui.Rect, viewport: ui.Rect, row: f32, size: f32, alpha: f32) !void {
    if (r.y + r.h < viewport.y or r.y >= viewport.y + viewport.h) return;
    const top = @max(viewport.y, r.y);
    const bottom = @min(viewport.y + viewport.h, r.y + r.h);
    batch.pushScissor(.{ .x = r.x, .y = top, .w = r.w, .h = @max(0, bottom - top) });
    defer batch.popScissor();
    batch.quad(r, .{ 18, 27, 35, 255 });
    font.setPixelHeight(size * 0.65);
    try text(arena, batch, font, if (output.failed) "Error" else "Output", r.x + row * 0.2, r.y + row, colorAlpha(muted, alpha));
    font.setPixelHeight(size);
    defer font.setPixelHeight(size);
    const output_y = r.y + row * 1.45 + (1 - alpha) * 6;
    const first: usize = @min(output.lines.len, @as(usize, @intFromFloat(@floor(@max(0, viewport.y - output_y - row) / row))));
    const last = @min(output.lines.len, first + @as(usize, @intFromFloat(@ceil(viewport.h / row))) + 3);
    for (output.lines[first..last], first..) |line, i| {
        try text(arena, batch, font, output.text[line.start..line.end], r.x + row * 0.2, output_y + @as(f32, @floatFromInt(i)) * row + size, colorAlpha(if (output.failed) red else ink, alpha));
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
    if (model.count == 0) return;
    const r = model.rect;
    const height = @min(r.h, model.toolbarHeight());
    batch.pushScissor(.{ .x = r.x, .y = r.y, .w = r.w, .h = height });
    defer batch.popScissor();
    batch.quad(.{ .x = r.x, .y = r.y, .w = r.w, .h = height }, canvas_bg);
    font.setPixelHeight(size * 0.77);
    defer font.setPixelHeight(size);
    const labels = [_][]const u8{ "▶ Run all", "Stop", "Restart", "+ Code", "+ Text", "Clear" };
    const small = [_][]const u8{ "Run", "Stop", "Reset", "+ Py", "+ Md", "Clear" };
    for (labels, 0..) |label, i| {
        const button = model.buttonRect(i);
        const disabled = (i == 1 and !busy) or (i == 2 and !started);
        const primary = i == 0 and !busy;
        if (!disabled) style.rounded(batch, button, if (primary) style.selected else style.surface);
        const shown = if (button.w < model.row * 2.9 and (i == 0 or i == 2 or i == 3 or i == 4)) small[i] else label;
        try centeredText(arena, batch, font, shown, button, button.y + button.h * 0.5 + size * 0.22, if (primary) style.accent else if (disabled or (i == 0 and busy)) muted else ink);
    }
    const y = r.y + height - model.row * 0.38;
    const dot = size * 0.25;
    style.rounded(batch, .{ .x = model.card_x + model.row * 0.13, .y = y - size * 0.4, .w = dot, .h = dot }, if (busy) style.accent else if (started) green else muted);
    var status: [512]u8 = undefined;
    const kernel = if (model.overflow) "More than 4096 cells · Export Python to see all cells" else if (model.compactToolbar())
        std.fmt.bufPrint(&status, "{s} · {d} {s}", .{ if (busy) "Running" else if (started) "Ready" else "Not started", model.count, if (model.count == 1) "cell" else "cells" }) catch "Notebook"
    else
        std.fmt.bufPrint(&status, "{s} · {s} · {d} {s}", .{ if (busy) "Running" else if (started) "Kernel ready" else "Kernel not started", std.fs.path.basename(interpreter), model.count, if (model.count == 1) "cell" else "cells" }) catch "Notebook";
    try text(arena, batch, font, kernel, model.card_x + model.row * 0.6, y, if (model.overflow) red else muted);
    batch.quad(.{ .x = model.card_x, .y = r.y + height - 1, .w = model.card_w, .h = 1 }, style.border);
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

test "empty notebook buttons add the chosen cell without a hidden toolbar" {
    var model = Model{};
    model.rebuild(&.{}, 0, .{ .x = 160, .y = 40, .w = 190, .h = 300 }, 28, null, null, 0, 1);
    for ([_]std.meta.Tag(Action){ .insert_code, .insert_markdown }, 0..) |expected, i| {
        const button = model.emptyButtonRect(i);
        try std.testing.expectEqual(expected, std.meta.activeTag(model.actionAt(button.x + button.w * 0.5, button.y + button.h * 0.5, 0)));
    }
    try std.testing.expect(model.actionAt(165, 45, 0) == .none);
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

test "output copy feedback invalidates idle rendering" {
    var model = Model{ .enabled = true };
    const before = model.fingerprint();
    model.copied_output = 123;
    try std.testing.expect(before != model.fingerprint());
}

test "saved baselines cannot expand output geometry and copy clicks target the output" {
    const a = std.testing.allocator;
    const lines = [_][]const u8{ "# %%", "value" };
    var hash = std.hash.Wyhash.init(0);
    hash.update("value\n");
    var output_lines = [_]outputs.Line{.{ .start = 0, .end = 4 }};
    var cells = [_]outputs.Cell{.{ .start = 0, .end = 10, .line = 1, .identity = outputs.identityHash("", 0), .source_hash = hash.final(), .text = @constCast("0.01"), .lines = &output_lines }};
    var result: outputs.Result = .{ .buffer_id = 1, .generation = 1, .snapshot = @import("../buffer/rope.zig").Rope.init(a), .cells = &cells };
    defer result.snapshot.deinit();
    var model: Model = .{};
    model.rebuild(&lines, lines.len, .{ .x = 0, .y = 0, .w = 800, .h = 600 }, 28, &result, null, 1, 1);
    const height = model.height;
    var previous = cells[0];
    previous.plots = &.{};
    cells[0].baseline = &previous;
    result.revision += 1;
    model.rebuild(&lines, lines.len, model.rect, 28, &result, null, 1, 1);
    try std.testing.expectEqual(height, model.height);
    const button = model.copyRect(model.cells[0], 10);
    const action = model.actionAt(button.x + button.w / 2, button.y + button.h / 2, 10);
    try std.testing.expect(action == .copy);
    try std.testing.expectEqual(@as(usize, 0), action.copy);
    model.copied_output = model.cells[0].identity;
    result.revision += 1;
    model.rebuild(&lines, lines.len, model.rect, 28, &result, null, 1, 1);
    try std.testing.expect(model.copied_output == null);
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
