//! Immutable, bounded data-lens snapshots. Parsing happens on the notebook worker.
const std = @import("std");
const Value = std.json.Value;
const ui = @import("../ui/batcher.zig");
const outline = @import("../text/outline.zig");
const shape = @import("../text/shape.zig");
const style = @import("tree_style.zig");
pub const mime = "application/vnd.nitro.lens+json";
pub const Column = struct { name: []const u8, dtype: []const u8, missing: usize = 0, redacted: bool = false, sampled: usize = 0, min: ?f64 = null, max: ?f64 = null, mean: ?f64 = null, histogram: [12]u32 = @splat(0) };
pub const Object = struct { name: []const u8, kind: []const u8, type_name: []const u8, summary: []const u8, number: ?f64 = null, rows: usize = 0, sampled: usize = 0, columns: []Column = &.{}, preview: [][]const []const u8 = &.{} };
pub const Lens = struct {
    arena: std.heap.ArenaAllocator,
    objects: []Object,
    omitted: usize = 0,
    pub fn deinit(self: *Lens) void {
        self.arena.deinit();
    }
    pub fn find(self: *const Lens, name: []const u8) ?Object {
        for (self.objects) |object| if (std.mem.eql(u8, object.name, name)) return object;
        return null;
    }
    pub fn parse(allocator: std.mem.Allocator, value: Value) !Lens {
        if (integer(value, "version") != 1) return error.InvalidLens;
        const list = get(value, "objects");
        if (list != .array or list.array.items.len > 24) return error.InvalidLens;
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const objects = try a.alloc(Object, list.array.items.len);
        for (list.array.items, objects) |item, *object| {
            object.* = .{ .name = try string(a, item, "name"), .kind = try string(a, item, "kind"), .type_name = try string(a, item, "type"), .summary = try string(a, item, "summary"), .number = number(item, "number"), .rows = integer(item, "rows"), .sampled = integer(item, "sampled") };
            const cols = get(item, "columns");
            if (cols == .array) {
                if (cols.array.items.len > 6) return error.InvalidLens;
                object.columns = try a.alloc(Column, cols.array.items.len);
                for (cols.array.items, object.columns) |col, *dest| {
                    dest.* = .{ .name = try string(a, col, "name"), .dtype = try string(a, col, "dtype"), .missing = integer(col, "missing"), .redacted = get(col, "redacted") == .bool and get(col, "redacted").bool, .sampled = integer(col, "sampled"), .min = number(col, "min"), .max = number(col, "max"), .mean = number(col, "mean") };
                    const bins = get(col, "histogram");
                    if (bins == .array) for (bins.array.items[0..@min(12, bins.array.items.len)], 0..) |bin, i| {
                        if (bin == .integer and bin.integer >= 0) dest.histogram[i] = @intCast(@min(1024, bin.integer));
                    };
                }
            }
            const preview = get(item, "preview");
            if (preview == .array) {
                if (preview.array.items.len > 5) return error.InvalidLens;
                object.preview = try a.alloc([]const []const u8, preview.array.items.len);
                for (preview.array.items, object.preview) |row, *dest| {
                    if (row != .array or row.array.items.len > 6) return error.InvalidLens;
                    const strings = try a.alloc([]const u8, row.array.items.len);
                    for (row.array.items, strings) |val, *s| s.* = try safeString(a, if (val == .string) val.string else "");
                    dest.* = strings;
                }
            }
        }
        return .{ .arena = arena, .objects = objects, .omitted = integer(value, "omitted") };
    }
};
fn get(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
fn integer(value: Value, key: []const u8) usize {
    const n = get(value, key);
    return if (n == .integer and n.integer >= 0) @intCast(@min(n.integer, 1 << 40)) else 0;
}
fn number(value: Value, key: []const u8) ?f64 {
    const n = get(value, key);
    const f: f64 = switch (n) {
        .float => n.float,
        .integer => @floatFromInt(n.integer),
        .number_string => std.fmt.parseFloat(f64, n.number_string) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(f)) f else null;
}
fn string(a: std.mem.Allocator, value: Value, key: []const u8) ![]const u8 {
    const v = get(value, key);
    return safeString(a, if (v == .string) v.string else "");
}
fn safeString(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidLens;
    var n = @min(80, bytes.len);
    while (n > 0 and n < bytes.len and bytes[n] & 0xc0 == 0x80) n -= 1;
    const out = try a.dupe(u8, bytes[0..n]);
    for (out) |*byte| if (byte.* < 32 or byte.* == 127) {
        byte.* = ' ';
    };
    return out;
}
pub fn height(lens: *const Lens, selected: ?usize, width: f32, row: f32) f32 {
    if (selected == null or lens.objects.len == 0) return row * 1.5;
    const object = lens.objects[@min(selected.?, lens.objects.len - 1)];
    const columns: usize = if (width < row * 20) 1 else 2;
    const profiles = (object.columns.len + columns - 1) / columns;
    return row * (3.4 + @as(f32, @floatFromInt(lens.objects.len)) * 0.95 + @as(f32, @floatFromInt(profiles)) * 3.2 + @as(f32, @floatFromInt(object.preview.len)) * 0.9 + if (object.preview.len != 0) @as(f32, 1.6) else 0);
}
pub fn objectAt(lens: *const Lens, y: f32, row: f32) ?usize {
    if (y < row * 1.6) return null;
    const i: usize = @intFromFloat(@floor((y - row * 1.6) / (row * 0.95)));
    return if (i < lens.objects.len) i else null;
}
const muted: [4]u8 = .{ 137, 156, 177, 255 };
const ink: [4]u8 = .{ 220, 231, 243, 255 };
const mint: [4]u8 = .{ 132, 219, 186, 255 };
fn text(a: std.mem.Allocator, batch: *ui.Batcher, font: *outline.Font, bytes: []const u8, x: f32, y: f32, color: [4]u8, width: f32) !void {
    if (width <= 0) return;
    const placed = try shape.layoutLine(a, font, try shape.decode(a, bytes), x, y);
    for (placed) |p| {
        if (p.x + p.glyph.width > x + width) break;
        if (p.glyph.curve_count != 0) batch.glyph(.{ .x = p.x, .y = p.y, .w = p.glyph.width, .h = p.glyph.height }, p.glyph.curve_first, p.glyph.curve_count, color);
    }
}
pub fn intersect(a: ui.Rect, b: ui.Rect) ui.Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{ .x = x, .y = y, .w = @max(0, @min(a.x + a.w, b.x + b.w) - x), .h = @max(0, @min(a.y + a.h, b.y + b.h) - y) };
}
pub fn draw(lens: *const Lens, baseline: ?*const Lens, selected: ?usize, a: std.mem.Allocator, batch: *ui.Batcher, font: *outline.Font, r: ui.Rect, row: f32, size: f32) !void {
    const clip = intersect(r, batch.activeScissor());
    if (clip.w <= 0 or clip.h <= 0) return;
    batch.pushScissor(clip);
    batch.quad(r, .{ 16, 28, 34, 255 });
    defer batch.popScissor();
    font.setPixelHeight(size * 0.72);
    var label: [2048]u8 = undefined;
    const heading = try std.fmt.bufPrint(&label, "{s} DATA LENS  ·  {d} {s}{s}", .{ if (selected != null) "▾" else "▸", lens.objects.len, if (lens.objects.len == 1) "object" else "objects", if (lens.omitted != 0) " · bounded sample" else "" });
    try text(a, batch, font, heading, r.x + row * 0.35, r.y + row, mint, r.w - row * 0.7);
    if (selected == null or lens.objects.len == 0) {
        font.setPixelHeight(size);
        return;
    }
    const selected_index = @min(selected.?, lens.objects.len - 1);
    const object = lens.objects[selected_index];
    for (lens.objects, 0..) |item, i| {
        const y = r.y + row * (1.6 + @as(f32, @floatFromInt(i)) * 0.95);
        if (i == selected_index) style.rounded(batch, .{ .x = r.x + row * 0.25, .y = y, .w = r.w - row * 0.5, .h = row * 0.88 }, .{ 34, 59, 64, 255 });
        const old = if (baseline) |b| b.find(item.name) else null;
        const line = if (item.number != null and old != null and old.?.number != null)
            try std.fmt.bufPrint(&label, "{s}   {s}  ·  {s}   Δ {s}{d:.4}", .{ item.name, item.type_name, item.summary, if (item.number.? >= old.?.number.?) "+" else "", item.number.? - old.?.number.? })
        else
            try std.fmt.bufPrint(&label, "{s}   {s}  ·  {s}", .{ item.name, item.type_name, item.summary });
        try text(a, batch, font, line, r.x + row * 0.45, y + row * 0.66, if (i == selected_index) ink else muted, r.w - row);
    }
    var y = r.y + row * (2 + @as(f32, @floatFromInt(lens.objects.len)) * 0.95);
    const caption = if (object.sampled != 0) try std.fmt.bufPrint(&label, "{s} · {d} of {d} sampled · first rows below", .{ object.name, object.sampled, object.rows }) else try std.fmt.bufPrint(&label, "{s} · {s}", .{ object.name, object.summary });
    try text(a, batch, font, caption, r.x + row * 0.4, y + row * 0.65, mint, r.w - row);
    y += row * 1.1;
    const cols: usize = if (r.w < row * 20) 1 else 2;
    const w = (r.w - row * 0.8) / @as(f32, @floatFromInt(cols));
    for (object.columns, 0..) |col, i| {
        const x = r.x + row * 0.4 + @as(f32, @floatFromInt(i % cols)) * w;
        const top = y + @as(f32, @floatFromInt(i / cols)) * row * 3.2;
        const name = if (col.redacted) try std.fmt.bufPrint(&label, "{s}  ·  redacted", .{col.name}) else try std.fmt.bufPrint(&label, "{s}  ·  {s}  ·  {d} missing", .{ col.name, col.dtype, col.missing });
        try text(a, batch, font, name, x, top + row * 0.65, ink, w - row * 0.3);
        if (col.mean) |mean| {
            const stats = try std.fmt.bufPrint(&label, "min {d:.3} · mean {d:.3} · max {d:.3}", .{ col.min orelse mean, mean, col.max orelse mean });
            try text(a, batch, font, stats, x, top + row * 1.45, muted, w - row * 0.3);
            const peak = @max(1, std.mem.max(u32, &col.histogram));
            const bin_w = @max(1, (w - row * 0.5) / 12);
            for (col.histogram, 0..) |n, bin| {
                const h = @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(peak)) * row;
                batch.quad(.{ .x = x + @as(f32, @floatFromInt(bin)) * bin_w, .y = top + row * 2.7 - h, .w = @max(1, bin_w - 2), .h = @max(1, h) }, .{ 82, 168, 153, 255 });
            }
        }
    }
    y += @as(f32, @floatFromInt((object.columns.len + cols - 1) / cols)) * row * 3.2;
    if (object.preview.len != 0 and object.columns.len != 0) {
        const cw = (r.w - row * 0.8) / @as(f32, @floatFromInt(object.columns.len));
        for (object.columns, 0..) |col, j| try text(a, batch, font, col.name, r.x + row * 0.4 + @as(f32, @floatFromInt(j)) * cw, y + row * 0.7, mint, cw - 5);
        y += row;
        for (object.preview, 0..) |values, i| {
            const line_y = y + @as(f32, @floatFromInt(i)) * row * 0.9;
            if (i % 2 == 0) batch.quad(.{ .x = r.x + row * 0.25, .y = line_y, .w = r.w - row * 0.5, .h = row * 0.85 }, .{ 23, 38, 43, 255 });
            for (values, 0..) |v, j| try text(a, batch, font, v, r.x + row * 0.4 + @as(f32, @floatFromInt(j)) * cw, line_y + row * 0.66, ink, cw - 5);
        }
    }
    font.setPixelHeight(size);
}

test "data lens bounds untrusted MIME and preserves numeric deltas" {
    const a = std.testing.allocator;
    const p = try std.json.parseFromSlice(Value, a, "{\"version\":1,\"objects\":[{\"name\":\"score\",\"kind\":\"scalar\",\"type\":\"float\",\"summary\":\"0.9\\n\",\"number\":0.9}]}", .{});
    defer p.deinit();
    var lens = try Lens.parse(a, p.value);
    defer lens.deinit();
    try std.testing.expectEqualStrings("0.9 ", lens.objects[0].summary);
    try std.testing.expectEqual(@as(?f64, 0.9), lens.find("score").?.number);
    try std.testing.expect(lens.find("missing") == null);
    try std.testing.expectError(error.InvalidLens, Lens.parse(a, .null));
}

test "oversized and malformed saved lens previews are rejected" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        "{\"version\":1,\"objects\":[{\"preview\":[null]}]}",
        "{\"version\":1,\"objects\":[{\"preview\":[[],[],[],[],[],[]]}]}",
        "{\"version\":1,\"objects\":[{\"columns\":[{},{},{},{},{},{},{}]}]}",
    }) |json| {
        const parsed = try std.json.parseFromSlice(Value, a, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidLens, Lens.parse(a, parsed.value));
    }
}
