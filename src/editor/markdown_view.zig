//! Worker-built native Markdown layout. The frame thread composes visible
//! cached primitives without parsing, font lookup, or persistent allocation.
const std = @import("std");
const document = @import("document.zig");
const md = document.md;
const ui = @import("../ui/batcher.zig");
const outline = @import("../text/outline.zig");
pub const Theme = struct {
    text: [4]u8 = .{ 210, 214, 222, 255 },
    heading: [4]u8 = .{ 240, 243, 250, 255 },
    link: [4]u8 = .{ 139, 185, 255, 255 },
    muted: [4]u8 = .{ 155, 169, 188, 255 },
    code: [4]u8 = .{ 29, 34, 44, 255 },
    border: [4]u8 = .{ 71, 83, 102, 255 },
};
pub const Metrics = struct { height: f32, glyphs: usize };
const Layout = struct {
    output: *document.Markdown,
    failed: bool = false,
    font: *outline.Font,
    italic_font: *outline.Font,
    rect: ui.Rect,
    scroll: f32,
    base: f32,
    theme: Theme,
    x: f32,
    y: f32,
    left: f32,
    right: f32,
    size: f32,
    indent: u32 = 0,
    quote: u32 = 0,
    code: bool = false,
    heading: bool = false,
    styles: [16]u16 = .{0} ** 16,
    lists: [64]struct { ordered: bool, number: u32 } = undefined,
    list_depth: usize = 0,
    table_cols: u32 = 0,
    cell: u32 = 0,
    row_y: f32 = 0,
    row_end: f32 = 0,
    in_cell: bool = false,
    table_header: bool = false,
    glyphs: usize = 0,
    fn lineHeight(self: *const Layout) f32 {
        return self.size * 1.5;
    }
    fn setSize(self: *Layout, size: f32) void {
        self.size = size;
        self.font.setPixelHeight(size);
        self.italic_font.setPixelHeight(size);
    }
    fn inset(self: *Layout) void {
        self.left = self.rect.x + 24 + @as(f32, @floatFromInt(self.indent)) * self.base * 1.5;
        self.right = self.rect.x + self.rect.w - 24;
        self.x = self.left;
    }
    fn visible(_: *const Layout) bool {
        return true;
    }
    fn emit(self: *Layout, primitive: document.Primitive) void {
        if (self.output.primitives.items.len >= 8 * 1024 * 1024) {
            self.failed = true;
            return;
        }
        self.output.primitives.append(self.output.allocator, primitive) catch {
            self.failed = true;
        };
    }
    fn finishLine(self: *Layout) void {
        self.y += self.lineHeight();
        self.x = self.left;
    }
    fn rectAt(self: *Layout, x: f32, y: f32, w: f32, h: f32, color: [4]u8) void {
        const top = self.rect.y + y - self.scroll;
        if (top + h >= self.rect.y and top < self.rect.y + self.rect.h)
            self.emit(.{ .rect = .{ .x = x, .y = top, .w = w, .h = h }, .color = color });
    }
    fn glyph(self: *Layout, cp: u21) !void {
        const italic = self.styles[md.MD_SPAN_EM] != 0;
        const font = if (italic) self.italic_font else self.font;
        const g = try font.glyph(cp);
        const strong = self.heading or self.table_header or self.styles[md.MD_SPAN_STRONG] != 0;
        const link = self.styles[md.MD_SPAN_A] != 0;
        const inline_code = self.styles[md.MD_SPAN_CODE] != 0;
        const color = if (link) self.theme.link else if (strong) self.theme.heading else if (self.quote > 0) self.theme.muted else self.theme.text;
        if (self.visible()) {
            if (self.code and self.x == self.left) self.rectAt(self.left, self.y, self.right - self.left, self.lineHeight(), self.theme.code);
            if (inline_code) self.rectAt(self.x, self.y, g.advance, self.lineHeight(), self.theme.code);
            if (self.quote > 0 and self.x == self.left) self.rectAt(self.rect.x + 16, self.y, 3, self.lineHeight(), self.theme.border);
            if (g.curve_count > 0) {
                const r = ui.Rect{ .x = self.x + g.bearing_x, .y = self.rect.y + self.y - self.scroll + self.size * 1.15 - g.bearing_y, .w = g.width, .h = g.height };
                self.emit(.{ .rect = r, .first = g.curve_first, .count = g.curve_count, .color = color });
                self.glyphs += 1;
                if (strong) {
                    var thick = r;
                    thick.x += self.size * 0.025;
                    self.emit(.{ .rect = thick, .first = g.curve_first, .count = g.curve_count, .color = color });
                    self.glyphs += 1;
                }
            }
            if (link) self.rectAt(self.x, self.y + self.size * 1.3, g.advance, 1, self.theme.link);
            if (self.styles[md.MD_SPAN_DEL] != 0) self.rectAt(self.x, self.y + self.size * 0.82, g.advance, 1, self.theme.muted);
        }
        self.x += g.advance;
    }
    fn text(self: *Layout, bytes: []const u8) !void {
        var pos: usize = 0;
        while (pos < bytes.len) {
            if (bytes[pos] == '\n') {
                self.finishLine();
                pos += 1;
                continue;
            }
            if (!self.code and !std.ascii.isWhitespace(bytes[pos])) {
                var end = pos;
                var width: f32 = 0;
                while (end < bytes.len and !std.ascii.isWhitespace(bytes[end])) {
                    const n: usize = std.unicode.utf8ByteSequenceLength(bytes[end]) catch 1;
                    const cp = std.unicode.utf8Decode(bytes[end..@min(bytes.len, end + n)]) catch 0xfffd;
                    width += (try self.font.glyph(cp)).advance;
                    end += @min(n, bytes.len - end);
                }
                if (self.x > self.left and self.x + width > self.right) self.finishLine();
            }
            const n: usize = std.unicode.utf8ByteSequenceLength(bytes[pos]) catch 1;
            const cp = std.unicode.utf8Decode(bytes[pos..@min(bytes.len, pos + n)]) catch 0xfffd;
            const advance = (try self.font.glyph(cp)).advance;
            if (self.x > self.left and self.x + advance > self.right) self.finishLine();
            if (cp == '\t') {
                for (0..4) |_| try self.glyph(' ');
            } else if (cp != ' ' or self.x > self.left or self.code) try self.glyph(cp);
            pos += @min(n, bytes.len - pos);
            // Consume the remainder of the word without quadratic rescanning.
            if (!self.code and cp != ' ' and cp != '\t') {
                while (pos < bytes.len and !std.ascii.isWhitespace(bytes[pos])) {
                    const m: usize = std.unicode.utf8ByteSequenceLength(bytes[pos]) catch 1;
                    const next = std.unicode.utf8Decode(bytes[pos..@min(bytes.len, pos + m)]) catch 0xfffd;
                    if (self.x > self.left and self.x + (try self.font.glyph(next)).advance > self.right) self.finishLine();
                    try self.glyph(next);
                    pos += @min(m, bytes.len - pos);
                }
            }
        }
    }
    fn marker(self: *Layout, task: u32) !void {
        const x = self.x;
        self.x -= self.base * 1.5;
        if (task != 0) {
            const box = self.base * 0.7;
            const top = self.y + self.base * 0.4;
            self.rectAt(self.x, top, box, 1.5, self.theme.border);
            self.rectAt(self.x, top + box - 1.5, box, 1.5, self.theme.border);
            self.rectAt(self.x, top, 1.5, box, self.theme.border);
            self.rectAt(self.x + box - 1.5, top, 1.5, box, self.theme.border);
            if (task == 2) self.rectAt(self.x + 3, top + 3, box - 6, box - 6, .{ 153, 230, 173, 255 });
        } else if (self.list_depth > 0 and self.lists[self.list_depth - 1].ordered) {
            const list = &self.lists[self.list_depth - 1];
            var buf: [20]u8 = undefined;
            try self.text(try std.fmt.bufPrint(&buf, "{d}.", .{list.number}));
            list.number +|= 1;
        } else try self.text("•");
        self.x = x;
    }
};
pub fn layout(doc: *document.Markdown, font: *outline.Font, italic_font: *outline.Font, width: f32, size: f32) !void {
    const rect = ui.Rect{ .x = 0, .y = 0, .w = width, .h = std.math.inf(f32) };
    const scroll: f32 = 0;
    const old = font.scale;
    const italic_old = italic_font.scale;
    defer {
        font.scale = old;
        italic_font.scale = italic_old;
    }
    var l = Layout{ .output = doc, .font = font, .italic_font = italic_font, .rect = rect, .scroll = scroll, .base = size, .theme = .{}, .x = rect.x + 24, .y = 18, .left = rect.x + 24, .right = rect.x + rect.w - 24, .size = size };
    l.setSize(size);
    for (doc.events.items) |e| switch (e.tag) {
        .span_enter => {
            if (e.value < l.styles.len) l.styles[e.value] +|= 1;
            if (e.value == md.MD_SPAN_IMG) try l.text("[Image: ");
        },
        .span_leave => {
            if (e.value < l.styles.len) l.styles[e.value] -|= 1;
            if (e.value == md.MD_SPAN_IMG) try l.text("]");
        },
        .text => {
            if (e.value == md.MD_TEXT_SOFTBR) try l.text(" ") else if (e.value == md.MD_TEXT_BR) l.finishLine() else if (e.value == md.MD_TEXT_NULLCHAR) try l.text("�") else if (e.value == md.MD_TEXT_ENTITY) {
                var buffer: [8]u8 = undefined;
                try l.text(decodeEntity(doc.text.items[e.offset..][0..e.len], &buffer));
            } else try l.text(doc.text.items[e.offset..][0..e.len]);
        },
        .block_enter => switch (e.value) {
            md.MD_BLOCK_H => {
                l.heading = true;
                l.setSize(size * @as(f32, switch (e.detail) {
                    1 => 1.8,
                    2 => 1.5,
                    3 => 1.25,
                    else => 1.1,
                }));
            },
            md.MD_BLOCK_QUOTE => {
                l.quote += 1;
                l.indent += 1;
                l.inset();
            },
            md.MD_BLOCK_UL, md.MD_BLOCK_OL => {
                if (l.x > l.left) l.finishLine();
                if (l.list_depth < l.lists.len) {
                    l.lists[l.list_depth] = .{ .ordered = e.value == md.MD_BLOCK_OL, .number = e.detail };
                    l.list_depth += 1;
                }
                l.indent += 1;
                l.inset();
            },
            md.MD_BLOCK_LI => try l.marker(e.detail),
            md.MD_BLOCK_CODE => {
                l.code = true;
                l.setSize(size * 0.9);
                l.y += size * 0.4;
            },
            md.MD_BLOCK_HR => {
                l.rectAt(l.left, l.y + size * 0.5, l.right - l.left, 1, l.theme.border);
                l.y += size * 1.5;
            },
            md.MD_BLOCK_TABLE => {
                l.table_cols = @max(1, @min(32, e.detail));
            },
            md.MD_BLOCK_TR => {
                l.row_y = l.y;
                l.row_end = l.y;
                l.cell = 0;
            },
            md.MD_BLOCK_TH, md.MD_BLOCK_TD => {
                l.in_cell = true;
                l.table_header = e.value == md.MD_BLOCK_TH;
                const cell_width = (rect.w - 48) / @as(f32, @floatFromInt(l.table_cols));
                l.left = rect.x + 24 + @as(f32, @floatFromInt(l.cell)) * cell_width + 8;
                l.right = l.left + cell_width - 16;
                l.x = l.left;
                l.y = l.row_y + 4;
            },
            else => {},
        },
        .block_leave => switch (e.value) {
            md.MD_BLOCK_H, md.MD_BLOCK_P => {
                l.finishLine();
                l.y += size * (if (l.list_depth > 0) @as(f32, 0.1) else @as(f32, 0.45));
                l.heading = false;
                l.setSize(size);
            },
            md.MD_BLOCK_CODE => {
                if (l.x > l.left) l.finishLine();
                l.y += size * 0.6;
                l.code = false;
                l.setSize(size);
            },
            md.MD_BLOCK_LI => {
                if (l.x > l.left) l.finishLine();
            },
            md.MD_BLOCK_QUOTE => {
                l.quote -= 1;
                l.indent -= 1;
                l.inset();
                l.y += size * 0.35;
            },
            md.MD_BLOCK_UL, md.MD_BLOCK_OL => {
                if (l.list_depth > 0) l.list_depth -= 1;
                l.indent -= 1;
                l.inset();
                l.y += size * 0.3;
            },
            md.MD_BLOCK_TH, md.MD_BLOCK_TD => {
                l.row_end = @max(l.row_end, l.y + l.lineHeight() + 4);
                l.cell += 1;
                l.in_cell = false;
                l.table_header = false;
            },
            md.MD_BLOCK_TR => {
                l.y = l.row_end;
                l.inset();
                l.rectAt(l.left, l.y, l.right - l.left, 1, l.theme.border);
            },
            md.MD_BLOCK_TABLE => {
                l.table_cols = 0;
                l.y += size * 0.5;
            },
            else => {},
        },
    };
    if (l.failed) return error.OutOfMemory;
    doc.height = l.y + size * 2;
    var first: usize = 0;
    while (first < doc.primitives.items.len) {
        const count = @min(256, doc.primitives.items.len - first);
        var min_y = std.math.inf(f32);
        var max_y: f32 = 0;
        for (doc.primitives.items[first..][0..count]) |primitive| {
            min_y = @min(min_y, primitive.rect.y);
            max_y = @max(max_y, primitive.rect.y + primitive.rect.h);
        }
        try doc.chunks.append(doc.allocator, .{ .first = first, .count = count, .min_y = min_y, .max_y = max_y });
        first += count;
    }
}
fn decodeEntity(bytes: []const u8, buffer: *[8]u8) []const u8 {
    if (md.entity_lookup(bytes.ptr, bytes.len)) |entity| {
        var n: usize = 0;
        for (entity.*.codepoints) |raw| {
            if (raw == 0) continue;
            const cp = std.math.cast(u21, raw) orelse return "�";
            n += std.unicode.utf8Encode(cp, buffer[n..][0..4]) catch return "�";
        }
        return buffer[0..n];
    }
    if (bytes.len > 3 and bytes[0] == '&' and bytes[1] == '#' and bytes[bytes.len - 1] == ';') {
        const hex = bytes[2] == 'x' or bytes[2] == 'X';
        const cp = std.fmt.parseInt(u21, bytes[if (hex) 3 else 2 .. bytes.len - 1], if (hex) 16 else 10) catch return bytes;
        if (cp == 0) return "�";
        const n = std.unicode.utf8Encode(cp, buffer[0..4]) catch return "�";
        return buffer[0..n];
    }
    return bytes;
}
/// Compose visible cached glyphs without reparsing, relayout, or font lookup.
pub fn draw(batch: *ui.Batcher, doc: *const document.Markdown, rect: ui.Rect, scroll: f32) void {
    var glyphs: usize = 0;
    var emitted: usize = 0;
    for (doc.chunks.items) |chunk| {
        if (chunk.max_y < scroll or chunk.min_y >= scroll + rect.h) continue;
        for (doc.primitives.items[chunk.first..][0..chunk.count]) |primitive| {
            var r = primitive.rect;
            r.x += rect.x;
            r.y += rect.y - scroll;
            if (r.y + r.h < rect.y or r.y >= rect.y + rect.h or r.x + r.w < rect.x or r.x >= rect.x + rect.w) continue;
            if (emitted >= 8000) continue;
            emitted += 1;
            if (primitive.count > 0) {
                if (glyphs >= 6000 or primitive.count > ui.max_frame_curves - batch.curve_count) continue;
                batch.glyph(r, primitive.first, primitive.count, primitive.color);
                glyphs += 1;
            } else batch.quad(r, primitive.color);
        }
    }
}
