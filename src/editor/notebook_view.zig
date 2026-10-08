//! Worker-owned notebook output parsing and non-overwriting exports. Cached
//! immutable cell text/pixels are consumed by native rendering without parsing.
const std = @import("std");
const codec = @import("notebook.zig");
const lens = @import("notebook_lens.zig");
const rope = @import("../buffer/rope.zig");
const spsc = @import("../core/spsc.zig");
const batcher = @import("../ui/batcher.zig");
const document = @import("document.zig");
const markdown_view = @import("markdown_view.zig");
const outline = @import("../text/outline.zig");
const export_file = @import("notebook_cli.zig").exportFile;
extern fn nitro_png_decode(data: [*]const u8, len: c_int, width: *c_int, height: *c_int) ?[*]u8;
extern fn nitro_png_free(pixels: ?*anyopaque) void;
pub const Line = struct { start: usize, end: usize };
pub const Plot = struct {
    pixels: []u32 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    atlas_y: u32 = 0,
    pub fn image(self: Plot, id: u64) batcher.Image {
        return .{ .id = id, .width = self.width, .height = self.height, .pixels = self.pixels };
    }
};
pub const Cell = struct {
    start: usize,
    end: usize,
    line: usize,
    kind: codec.Kind = .code,
    identity: u64 = 0,
    source_hash: u64 = 0,
    markdown: ?document.Markdown = null,
    count: ?i64 = null,
    duration_ms: ?u64 = null,
    upstream_changed: bool = false,
    lens: ?lens.Lens = null,
    baseline: ?*Cell = null,
    failed: bool = false,
    text: []u8,
    lines: []Line = &.{},
    plots: []Plot = &.{},
    truncated: bool = false,
    pub fn deinit(self: Cell, allocator: std.mem.Allocator) void {
        if (self.lens) |value| {
            var l = value;
            l.deinit();
        }
        if (self.baseline) |previous| {
            previous.deinit(allocator);
            allocator.destroy(previous);
        }
        if (self.markdown) |value| {
            var markdown = value;
            markdown.deinit();
        }
        allocator.free(self.text);
        allocator.free(self.lines);
        for (self.plots) |plot| allocator.free(plot.pixels);
        allocator.free(self.plots);
    }
};
pub const Result = struct {
    buffer_id: u64,
    generation: u64,
    snapshot: rope.Rope,
    cells: []Cell = &.{},
    atlas: Plot = .{},
    ignored: []Line = &.{},
    visible_end: usize = 0,
    visible_lines: usize = 1,
    revision: u64 = 0,
    path: []u8 = &.{},
    notebook: bool = false,
    message: []const u8 = "",
    export_done: bool = false,
    pub fn native(self: *const Result, offset: usize) bool {
        if (offset >= self.visible_end) return false;
        var lo: usize = 0;
        var hi = self.ignored.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.ignored[mid].end < offset) lo = mid + 1 else hi = mid;
        }
        return lo >= self.ignored.len or offset < self.ignored[lo].start;
    }
    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        self.snapshot.deinit();
        for (self.cells) |cell| cell.deinit(allocator);
        allocator.free(self.cells);
        allocator.free(self.atlas.pixels);
        allocator.free(self.ignored);
        allocator.free(self.path);
        self.* = undefined;
    }
    /// All notebook plots share one worker-packed bitmap. Scissoring a scaled
    /// atlas region reuses the renderer's single image slot on both backends.
    pub fn drawPlot(self: *const Result, batch: *batcher.Batcher, plot: Plot, rect: batcher.Rect) void {
        if (plot.width == 0 or self.atlas.pixels.len == 0) return;
        const clip = batch.activeScissor();
        const x = @max(clip.x, rect.x);
        const y = @max(clip.y, rect.y);
        const right = @min(clip.x + clip.w, rect.x + rect.w);
        const bottom = @min(clip.y + clip.h, rect.y + rect.h);
        if (right <= x or bottom <= y) return;
        batch.pushScissor(.{ .x = x, .y = y, .w = right - x, .h = bottom - y });
        defer batch.popScissor();
        const scale = rect.w / @as(f32, @floatFromInt(plot.width));
        const key = [_]u64{ self.buffer_id, self.generation, self.revision };
        batch.image(.{ .x = rect.x, .y = rect.y - @as(f32, @floatFromInt(plot.atlas_y)) * scale, .w = @as(f32, @floatFromInt(self.atlas.width)) * scale, .h = @as(f32, @floatFromInt(self.atlas.height)) * scale }, self.atlas.image(std.hash.Wyhash.hash(0x4e4f5445, std.mem.asBytes(&key))));
    }
    pub fn at(self: *const Result, cursor: usize) ?usize {
        for (self.cells, 0..) |cell, index| if (cursor >= cell.start and (cursor < cell.end or index + 1 == self.cells.len)) return index;
        return null;
    }
};
pub const Request = struct {
    buffer_id: u64,
    generation: u64,
    snapshot: rope.Rope,
    path: []u8 = &.{},
    revision: u64 = 0,
    live_json: []u8 = &.{},
    live_index: usize = 0,
    live_count: ?i64 = null,
    width: f32 = 800,
    font_px: f32 = 24,
};
pub const Worker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    group: std.Io.Group = .init,
    requests: spsc.Spsc(Request, 1) = .{},
    results: spsc.Spsc(Result, 1) = .{},
    wake_epoch: std.atomic.Value(u32) = .init(0),
    busy: bool = false,
    fonts: ?struct { regular: outline.Font, italic: outline.Font } = null,
    pub fn create(allocator: std.mem.Allocator, io: std.Io) !*Worker {
        const self = try allocator.create(Worker);
        self.* = .{ .allocator = allocator, .io = io };
        errdefer allocator.destroy(self);
        try self.group.concurrent(io, main, .{self});
        return self;
    }
    pub fn destroy(self: *Worker) void {
        self.group.cancel(self.io);
        while (self.requests.pop()) |request| {
            var snapshot = request.snapshot;
            snapshot.deinit();
            self.allocator.free(request.path);
            self.allocator.free(request.live_json);
        }
        while (self.results.pop()) |out| {
            var result = out;
            result.deinit(self.allocator);
        }
        self.allocator.destroy(self);
    }
    pub fn submit(self: *Worker, request: Request) bool {
        if (self.busy) return false;
        self.requests.push(request) catch return false;
        self.busy = true;
        _ = self.wake_epoch.fetchAdd(1, .release);
        self.io.futexWake(u32, &self.wake_epoch.raw, 1);
        return true;
    }
    pub fn poll(self: *Worker) ?Result {
        const result = self.results.pop() orelse return null;
        self.busy = false;
        return result;
    }
    fn main(self: *Worker) std.Io.Cancelable!void {
        while (true) {
            const epoch = self.wake_epoch.load(.acquire);
            const request = self.requests.pop() orelse {
                try self.io.futexWait(u32, &self.wake_epoch.raw, epoch);
                continue;
            };
            defer self.allocator.free(request.live_json);
            var result = Result{ .buffer_id = request.buffer_id, .generation = request.generation, .revision = request.revision, .snapshot = request.snapshot, .path = request.path, .export_done = request.path.len != 0 };
            const source = request.snapshot.bytes(self.allocator) catch {
                result.message = "Notebook source exceeds available memory";
                self.results.push(result) catch unreachable;
                continue;
            };
            defer self.allocator.free(source);
            if (request.path.len != 0) {
                result.export_done = true;
                self.exportSource(source, request.path) catch |err| {
                    result.message = if (err == error.PathAlreadyExists) "Notebook export conflict — destination already exists; rename or remove it explicitly" else "Notebook export failed; destination left untouched";
                };
                if (result.message.len == 0) result.message = "Notebook exported";
            } else self.build(&result, source, request) catch {
                result.message = "Notebook output preview unavailable; editable source preserved";
            };
            self.results.push(result) catch unreachable;
        }
    }
    fn exportSource(self: *Worker, source: []const u8, path: []const u8) !void {
        const bytes = if (std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".ipynb")) try codec.toNotebook(self.allocator, source) else try self.allocator.dupe(u8, source);
        defer self.allocator.free(bytes);
        try export_file(self.allocator, self.io, path, bytes);
    }
    fn build(self: *Worker, result: *Result, source: []const u8, request: Request) !void {
        if (source.len > 64 * 1024 * 1024) return error.NotebookTooLarge;
        result.visible_end = codec.capsuleStart(source) orelse source.len;
        result.visible_lines = std.mem.countScalar(u8, source[0..result.visible_end], '\n') + @as(usize, if (result.visible_end == source.len) 1 else 0);
        result.notebook = result.visible_end < source.len or @import("notebook_lsp.zig").hasCellMarkers(source[0..result.visible_end]);
        var ignored: std.ArrayList(Line) = .empty;
        defer ignored.deinit(self.allocator);
        var scan: @import("notebook_lsp.zig").Scan = .{};
        var pos: usize = 0;
        while (pos < result.visible_end) {
            const end = @min(std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse result.visible_end, result.visible_end);
            if (scan.line(source[pos..end])) try ignored.append(self.allocator, .{ .start = pos, .end = end });
            pos = if (end < result.visible_end) end + 1 else end;
        }
        result.ignored = try ignored.toOwnedSlice(self.allocator);
        const markers = try codec.parseCells(self.allocator, source);
        defer codec.freeCells(self.allocator, markers);
        const json = try codec.toNotebook(self.allocator, source);
        defer self.allocator.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, json, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        const values = parsed.value.object.get("cells").?.array.items;
        var live: ?std.json.Parsed(std.json.Value) = null;
        defer if (live) |*parsed_live| parsed_live.deinit();
        if (request.live_json.len != 0) live = try std.json.parseFromSlice(std.json.Value, self.allocator, request.live_json, .{ .allocate = .alloc_always });
        var cells: std.ArrayList(Cell) = .empty;
        errdefer {
            for (cells.items) |cell| cell.deinit(self.allocator);
            cells.deinit(self.allocator);
        }
        var pixel_count: usize = 0;
        var scanned_offset: usize = 0;
        var source_line: usize = 0;
        for (markers, 0..) |marker, index| {
            source_line += std.mem.countScalar(u8, source[scanned_offset..marker.marker_start], '\n');
            scanned_offset = marker.marker_start;
            var cell = Cell{ .start = marker.marker_start, .end = marker.source_end, .line = source_line, .kind = marker.kind, .identity = identityHash(marker.id, index), .source_hash = std.hash.Wyhash.hash(0, source[marker.source_start..marker.source_end]), .text = &.{} };
            errdefer cell.deinit(self.allocator);
            if (marker.kind == .markdown) if (self.fonts) |fonts| {
                const body = try codec.cellSource(self.allocator, source, marker);
                defer self.allocator.free(body);
                if (body.len <= 4 * 1024 * 1024) {
                    var markdown = try document.Markdown.parse(self.allocator, body);
                    errdefer markdown.deinit();
                    var regular = fonts.regular;
                    var italic = fonts.italic;
                    try markdown_view.layout(&markdown, &regular, &italic, request.width, request.font_px);
                    cell.markdown = markdown;
                }
            };
            if (index < values.len) {
                const value = values[index];
                if (value.object.get("execution_count")) |count| if (count == .integer) {
                    cell.count = count.integer;
                };
                if (index == request.live_index and live != null) cell.count = request.live_count;
                const output_value = if (index == request.live_index and live != null) live.?.value else value.object.get("outputs") orelse .null;
                try self.hydrate(&cell, output_value, &pixel_count);
                const metadata = value.object.get("metadata") orelse .null;
                const exp = if (metadata == .object) metadata.object.get(codec.experiment_key) orelse .null else .null;
                if (exp == .object) {
                    if (exp.object.get("duration_ms")) |d| if (d == .integer and d.integer >= 0) {
                        cell.duration_ms = @intCast(d.integer);
                    };
                    if (exp.object.get("upstream")) |u| if (u == .string) {
                        const recorded = std.fmt.parseInt(u64, u.string, 16) catch null;
                        if (recorded) |hash| cell.upstream_changed = hash != codec.prefixHash(values, index);
                    };
                    if (exp.object.get("baseline")) |b| if (b == .object) {
                        const previous = try self.allocator.create(Cell);
                        previous.* = .{ .start = cell.start, .end = cell.end, .line = cell.line, .text = &.{} };
                        cell.baseline = previous;
                        if (b.object.get("execution_count")) |count| if (count == .integer) {
                            previous.count = count.integer;
                        };
                        if (b.object.get("duration_ms")) |d| if (d == .integer and d.integer >= 0) {
                            previous.duration_ms = @intCast(d.integer);
                        };
                        try self.hydrate(previous, b.object.get("outputs") orelse .null, &pixel_count);
                    };
                }
            }
            try cells.append(self.allocator, cell);
        }
        result.cells = try cells.toOwnedSlice(self.allocator);
        try self.packPlots(result);
    }
    fn hydrate(self: *Worker, cell: *Cell, output_value: std.json.Value, pixel_count: *usize) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        var plots: std.ArrayList(Plot) = .empty;
        defer plots.deinit(self.allocator);
        errdefer for (plots.items) |plot| self.allocator.free(plot.pixels);
        if (output_value == .array) for (output_value.array.items) |output| {
            if (output != .object) continue;
            if (output.object.get("text")) |stream| try appendValue(self.allocator, &text, stream);
            if (output.object.get("data")) |data| if (data == .object) {
                if (data.object.get(lens.mime)) |snapshot| {
                    const next = lens.Lens.parse(self.allocator, snapshot) catch null;
                    if (next) |valid| {
                        if (cell.lens) |*old| old.deinit();
                        cell.lens = valid;
                    }
                }
                if (data.object.get("image/png") == null and data.object.get(lens.mime) == null) {
                    if (data.object.get("text/plain")) |plain| try appendValue(self.allocator, &text, plain);
                }
                if (data.object.get("image/png")) |png| {
                    var plot: Plot = .{};
                    decodePng(self.allocator, png, &plot) catch {
                        try text.appendSlice(self.allocator, "[PNG output unavailable or exceeds image limit]\n");
                    };
                    if (plot.pixels.len != 0) {
                        if (pixel_count.* + plot.pixels.len > 16 * 1024 * 1024) {
                            self.allocator.free(plot.pixels);
                            try text.appendSlice(self.allocator, "[PNG preview cache limit reached; notebook retains the image]\n");
                        } else {
                            plots.append(self.allocator, plot) catch |err| {
                                self.allocator.free(plot.pixels);
                                return err;
                            };
                            pixel_count.* += plot.pixels.len;
                        }
                    }
                }
            };
            if (output.object.get("output_type")) |kind| if (kind == .string and std.mem.eql(u8, kind.string, "error")) {
                cell.failed = true;
                if (output.object.get("traceback")) |traceback| try appendValue(self.allocator, &text, traceback) else {
                    if (output.object.get("ename")) |name| try appendValue(self.allocator, &text, name);
                    if (output.object.get("evalue")) |message| try appendValue(self.allocator, &text, message);
                }
            };
        };
        if (plots.items.len > 1) try composePlots(self.allocator, &plots, &text);
        cell.text = try text.toOwnedSlice(self.allocator);
        cell.lines = try lineRanges(self.allocator, cell.text);
        cell.truncated = cell.text.len >= 1024 * 1024 or cell.lines.len == 16384;
        cell.plots = try plots.toOwnedSlice(self.allocator);
    }
    fn packPlots(self: *Worker, result: *Result) !void {
        var width: usize = 0;
        for (0..2) |version| for (result.cells) |*entry| {
            const cell = if (version == 0) entry else entry.baseline orelse continue;
            for (cell.plots) |plot| width = @max(width, plot.width);
        };
        if (width == 0) return;
        const max_pixels = (batcher.image_capacity_bytes - 8) / 4;
        var height: usize = 0;
        for (0..2) |version| for (result.cells) |*entry| {
            const cell = if (version == 0) entry else entry.baseline orelse continue;
            var omitted = false;
            for (cell.plots) |*plot| {
                const next = height + plot.height + 1;
                if (width * next > max_pixels) {
                    self.allocator.free(plot.pixels);
                    plot.* = .{};
                    omitted = true;
                } else {
                    plot.atlas_y = @intCast(height);
                    height = next;
                }
            }
            if (omitted) {
                const notice = "[Additional plots exceed the 16 MiB preview atlas; all images remain in the notebook]\n";
                const updated = try std.mem.concat(self.allocator, u8, &.{ cell.text, notice });
                errdefer self.allocator.free(updated);
                const ranges = try lineRanges(self.allocator, updated);
                self.allocator.free(cell.text);
                self.allocator.free(cell.lines);
                cell.text = updated;
                cell.lines = ranges;
                cell.truncated = true;
            }
        };
        if (height == 0) return;
        const pixels = try self.allocator.alloc(u32, width * height);
        @memset(pixels, 0xff211913);
        for (0..2) |version| for (result.cells) |*entry| {
            const cell = if (version == 0) entry else entry.baseline orelse continue;
            for (cell.plots) |*plot| {
                if (plot.width == 0) continue;
                for (0..plot.height) |y| @memcpy(pixels[(@as(usize, plot.atlas_y) + y) * width ..][0..plot.width], plot.pixels[y * plot.width ..][0..plot.width]);
                self.allocator.free(plot.pixels);
                plot.pixels = &.{};
            }
        };
        result.atlas = .{ .pixels = pixels, .width = @intCast(width), .height = @intCast(height) };
    }
    fn composePlots(allocator: std.mem.Allocator, plots: *std.ArrayList(Plot), text: *std.ArrayList(u8)) !void {
        var width: usize = 0;
        for (plots.items) |plot| width = @max(width, plot.width);
        var height: usize = 0;
        var accepted: usize = 0;
        const max_pixels = (batcher.image_capacity_bytes - 8) / 4;
        for (plots.items) |plot| {
            const next = height + plot.height + if (height != 0) @as(usize, 8) else 0;
            if (width * next > max_pixels) break;
            height = next;
            accepted += 1;
        }
        if (accepted < plots.items.len) try text.appendSlice(allocator, "[Additional PNGs exceed the native preview atlas limit; notebook retains every image]\n");
        if (accepted == 0) {
            for (plots.items[1..]) |plot| allocator.free(plot.pixels);
            plots.shrinkRetainingCapacity(1);
            return;
        }
        const pixels = try allocator.alloc(u32, width * height);
        @memset(pixels, 0xff231b17);
        var row: usize = 0;
        for (plots.items[0..accepted]) |plot| {
            const left = (width - plot.width) / 2;
            for (0..plot.height) |y| {
                @memcpy(pixels[(row + y) * width + left ..][0..plot.width], plot.pixels[y * plot.width ..][0..plot.width]);
            }
            row += plot.height + 8;
        }
        for (plots.items) |plot| allocator.free(plot.pixels);
        plots.shrinkRetainingCapacity(1);
        plots.items[0] = .{ .pixels = pixels, .width = @intCast(width), .height = @intCast(height) };
    }
    test "multiple plots compose into one bounded native bitmap" {
        const a = std.testing.allocator;
        var plots: std.ArrayList(Plot) = .empty;
        defer {
            for (plots.items) |plot| a.free(plot.pixels);
            plots.deinit(a);
        }
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        const one = try a.alloc(u32, 2);
        @memset(one, 0xff0000ff);
        try plots.append(a, .{ .width = 2, .height = 1, .pixels = one });
        const two = try a.alloc(u32, 1);
        two[0] = 0xff00ff00;
        try plots.append(a, .{ .width = 1, .height = 1, .pixels = two });
        try composePlots(a, &plots, &text);
        try std.testing.expectEqual(@as(usize, 1), plots.items.len);
        try std.testing.expectEqual(@as(u32, 2), plots.items[0].width);
        try std.testing.expectEqual(@as(u32, 10), plots.items[0].height);
        try std.testing.expectEqual(@as(u32, 0xff0000ff), plots.items[0].pixels[0]);
        try std.testing.expectEqual(@as(u32, 0xff00ff00), plots.items[0].pixels[18]);
    }
};
fn lineRanges(allocator: std.mem.Allocator, text: []const u8) ![]Line {
    var lines: std.ArrayList(Line) = .empty;
    errdefer lines.deinit(allocator);
    var at: usize = 0;
    while (at < text.len) {
        const end = if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |newline| newline else text.len;
        try lines.append(allocator, .{ .start = at, .end = end });
        if (lines.items.len == 16384 and end < text.len) {
            lines.items[lines.items.len - 1] = .{ .start = end, .end = end };
            break;
        }
        at = if (end < text.len) end + 1 else end;
    }
    return lines.toOwnedSlice(allocator);
}
fn decodePng(allocator: std.mem.Allocator, value: std.json.Value, plot: *Plot) !void {
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(allocator);
    try appendBase64(allocator, &encoded, value);
    const decoder = std.base64.standard.Decoder;
    const length = try decoder.calcSizeForSlice(encoded.items);
    if (length > 16 * 1024 * 1024) return error.ImageTooLarge;
    const png = try allocator.alloc(u8, length);
    defer allocator.free(png);
    try decoder.decode(png, encoded.items);
    if (png.len < 24 or !std.mem.eql(u8, png[0..8], "\x89PNG\r\n\x1a\n")) return error.NotPng;
    const width = std.mem.readInt(u32, png[16..20], .big);
    const height = std.mem.readInt(u32, png[20..24], .big);
    if (width == 0 or height == 0 or width > 4096 or height > 4096 or @as(u64, width) * height > (batcher.image_capacity_bytes - 8) / 4) return error.ImageTooLarge;
    var w: c_int = 0;
    var h: c_int = 0;
    const rgba = nitro_png_decode(png.ptr, @intCast(png.len), &w, &h) orelse return error.InvalidPng;
    defer nitro_png_free(rgba);
    if (w != width or h != height) return error.InvalidPng;
    const pixels = try allocator.alloc(u32, @as(usize, width) * height);
    @memcpy(std.mem.sliceAsBytes(pixels), rgba[0 .. pixels.len * 4]);
    plot.pixels = pixels;
    plot.width = width;
    plot.height = height;
}
fn appendBase64(allocator: std.mem.Allocator, encoded: *std.ArrayList(u8), value: std.json.Value) !void {
    if (value == .array) {
        for (value.array.items) |part| try appendBase64(allocator, encoded, part);
        return;
    }
    if (value != .string) return error.InvalidPng;
    for (value.string) |byte| {
        if (std.ascii.isWhitespace(byte)) continue;
        if (encoded.items.len >= 22 * 1024 * 1024) return error.ImageTooLarge;
        try encoded.append(allocator, byte);
    }
}
fn appendValue(allocator: std.mem.Allocator, text: *std.ArrayList(u8), value: std.json.Value) !void {
    if (value == .array) {
        for (value.array.items) |part| try appendValue(allocator, text, part);
        return;
    }
    if (value != .string or text.items.len >= 1024 * 1024) return;
    var escape = false;
    for (value.string) |byte| {
        if (byte == 0x1b) {
            escape = true;
            continue;
        }
        if (escape) {
            if (byte >= '@' and byte <= '~' and byte != '[') escape = false;
            continue;
        }
        if (byte == '\n' or byte == '\t' or byte >= 0x20) try text.append(allocator, byte);
        if (text.items.len >= 1024 * 1024) break;
    }
    if (text.items.len != 0 and text.items[text.items.len - 1] != '\n') try text.append(allocator, '\n');
}
test "native notebook text rejects terminal escapes and control bytes" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try appendValue(std.testing.allocator, &text, .{ .string = "\x1b[31mError\x1b[0m\x07\n" });
    try std.testing.expectEqualStrings("Error\n", text.items);
}

test "saved cell output hydration is native and never evaluates rich HTML" {
    const a = std.testing.allocator;
    const python = try codec.toPython(a, "{\"cells\":[{\"cell_type\":\"code\",\"metadata\":{},\"source\":\"%time 1\\nbroken python\\n\",\"execution_count\":3,\"outputs\":[{\"output_type\":\"stream\",\"name\":\"stdout\",\"text\":[\"one\\n\",\"two\\n\"]},{\"output_type\":\"display_data\",\"metadata\":{},\"data\":{\"text/html\":\"<script>throw 1</script>\"}}]}],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}");
    defer a.free(python);
    var buffer = rope.Rope.init(a);
    defer buffer.deinit();
    try buffer.insert(0, python);
    var worker = Worker{ .allocator = a, .io = std.testing.io };
    var result = Result{ .buffer_id = 1, .generation = 2, .snapshot = buffer.contentSnapshot() };
    defer result.deinit(a);
    try worker.build(&result, python, .{ .buffer_id = 1, .generation = 2, .snapshot = result.snapshot });
    try std.testing.expectEqual(@as(?i64, 3), result.cells[0].count);
    try std.testing.expectEqualStrings("one\ntwo\n", result.cells[0].text);
    try std.testing.expectEqual(@as(usize, 2), result.cells[0].lines.len);
    try std.testing.expect(!result.native(std.mem.indexOf(u8, python, "%time").?));
    try std.testing.expect(result.native(std.mem.indexOf(u8, python, "broken python").?));
    try std.testing.expect(!result.native(codec.capsuleStart(python).?));
}

pub fn identityHash(id: []const u8, index: usize) u64 {
    return std.hash.Wyhash.hash(if (id.len == 0) @intCast(index + 1) else 0, id);
}

test "visual cell cache retains untouched outputs and rejects changed source" {
    const a = std.testing.allocator;
    const python = try codec.toPython(a, "{\"cells\":[{\"cell_type\":\"code\",\"metadata\":{},\"source\":\"x = 1\\n\",\"execution_count\":1,\"outputs\":[{\"output_type\":\"stream\",\"name\":\"stdout\",\"text\":\"kept\\n\"}]},{\"cell_type\":\"code\",\"metadata\":{},\"source\":\"y = 2\\n\",\"execution_count\":null,\"outputs\":[]}],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}");
    defer a.free(python);
    var buffer = rope.Rope.init(a);
    defer buffer.deinit();
    try buffer.insert(0, python);
    var worker = Worker{ .allocator = a, .io = std.testing.io };
    var result = Result{ .buffer_id = 1, .generation = 2, .snapshot = buffer.contentSnapshot() };
    defer result.deinit(a);
    try worker.build(&result, python, .{ .buffer_id = 1, .generation = 2, .snapshot = result.snapshot });
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(a);
    var split = std.mem.splitScalar(u8, python[0..result.visible_end], '\n');
    while (split.next()) |line| try lines.append(a, line);
    _ = lines.pop(); // Footer boundary is not a source row.
    var model = @import("notebook_canvas.zig").Model{};
    model.rebuild(lines.items, lines.items.len, .{ .x = 0, .y = 0, .w = 800, .h = 600 }, 28, &result, null, 1, 1);
    try std.testing.expectEqual(@as(?usize, 0), model.cells[0].output);
    try std.testing.expectEqual(@as(?usize, 1), model.cells[1].output);
    const second_body = model.cells[1].body;
    lines.items[second_body] = "y = 3";
    model.generation += 1;
    model.rebuild(lines.items, lines.items.len, model.rect, 28, &result, null, second_body, 1);
    try std.testing.expectEqual(@as(?usize, 0), model.cells[0].output);
    try std.testing.expectEqual(@as(?usize, null), model.cells[1].output);
}

test "plots in different cells share the bitmap without aliasing their pixels" {
    const a = std.testing.allocator;
    var result = Result{ .buffer_id = 7, .generation = 3, .snapshot = rope.Rope.init(a) };
    defer result.deinit(a);
    result.cells = try a.alloc(Cell, 2);
    for (result.cells, 0..) |*cell, i| {
        cell.* = .{ .start = i, .end = i + 1, .line = i, .text = &.{} };
        cell.plots = try a.alloc(Plot, 1);
        const pixels = try a.alloc(u32, 2);
        @memset(pixels, if (i == 0) @as(u32, 0xff0000ff) else 0xff00ff00);
        cell.plots[0] = .{ .width = 2, .height = 1, .pixels = pixels };
    }
    var worker = Worker{ .allocator = a, .io = std.testing.io };
    try worker.packPlots(&result);
    try std.testing.expectEqual(@as(u32, 2), result.atlas.width);
    try std.testing.expectEqual(@as(u32, 4), result.atlas.height);
    try std.testing.expectEqual(@as(u32, 0xff0000ff), result.atlas.pixels[0]);
    try std.testing.expectEqual(@as(u32, 0xff00ff00), result.atlas.pixels[4]);
    try std.testing.expectEqual(@as(u32, 2), result.cells[1].plots[0].atlas_y);
    try std.testing.expectEqual(@as(usize, 0), result.cells[0].plots[0].pixels.len);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var batch = batcher.Batcher.init(arena.allocator());
    result.drawPlot(&batch, result.cells[0].plots[0], .{ .x = 10, .y = 10, .w = 20, .h = 10 });
    result.drawPlot(&batch, result.cells[1].plots[0], .{ .x = 10, .y = 30, .w = 20, .h = 10 });
    try std.testing.expectEqual(result.atlas.pixels.ptr, batch.image_source.?.pixels.ptr);
}

test "saved experiment cache owns baseline and lens and flags upstream source drift" {
    const a = std.testing.allocator;
    const initial = try codec.applyRecordedOutputs(a, "# %%\nx = 1\n# %%\nprint(x)\n", 1, "[{\"output_type\":\"stream\",\"name\":\"stdout\",\"text\":\"1\\n\"},{\"output_type\":\"display_data\",\"metadata\":{},\"data\":{\"application/vnd.nitro.lens+json\":{\"version\":1,\"objects\":[{\"name\":\"x\",\"kind\":\"scalar\",\"type\":\"int\",\"summary\":\"1\",\"number\":1}]}}}]", 1, 12);
    defer a.free(initial);
    const pinned = try codec.baseline(a, initial, 1, true);
    defer a.free(pinned);
    const edited = try std.mem.replaceOwned(u8, a, pinned, "x = 1", "x = 2");
    defer a.free(edited);
    var buffer = rope.Rope.init(a);
    defer buffer.deinit();
    try buffer.insert(0, edited);
    var worker = Worker{ .allocator = a, .io = std.testing.io };
    var result = Result{ .buffer_id = 1, .generation = 2, .snapshot = buffer.contentSnapshot() };
    defer result.deinit(a);
    try worker.build(&result, edited, .{ .buffer_id = 1, .generation = 2, .snapshot = result.snapshot });
    try std.testing.expect(result.cells[1].upstream_changed);
    try std.testing.expectEqual(@as(?u64, 12), result.cells[1].duration_ms);
    try std.testing.expectEqual(@as(?f64, 1), result.cells[1].lens.?.find("x").?.number);
    try std.testing.expectEqualStrings("1\n", result.cells[1].baseline.?.text);
    try std.testing.expectEqual(@as(?f64, 1), result.cells[1].baseline.?.lens.?.find("x").?.number);
}

test "current and pinned plot pixels share one atlas without overwriting each other" {
    const a = std.testing.allocator;
    var result = Result{ .buffer_id = 7, .generation = 3, .snapshot = rope.Rope.init(a) };
    defer result.deinit(a);
    result.cells = try a.alloc(Cell, 1);
    const current = &result.cells[0];
    current.* = .{ .start = 0, .end = 1, .line = 0, .text = &.{} };
    const previous = try a.create(Cell);
    previous.* = .{ .start = 0, .end = 1, .line = 0, .text = &.{} };
    current.baseline = previous;
    for ([_]*Cell{ current, previous }, 0..) |cell, i| {
        cell.plots = try a.alloc(Plot, 1);
        const pixels = try a.alloc(u32, 2);
        @memset(pixels, if (i == 0) @as(u32, 0xff0000ff) else 0xff00ff00);
        cell.plots[0] = .{ .width = 2, .height = 1, .pixels = pixels };
    }
    var worker = Worker{ .allocator = a, .io = std.testing.io };
    try worker.packPlots(&result);
    try std.testing.expectEqual(@as(u32, 0xff0000ff), result.atlas.pixels[0]);
    try std.testing.expectEqual(@as(u32, 0xff00ff00), result.atlas.pixels[4]);
    try std.testing.expectEqual(@as(u32, 0), current.plots[0].atlas_y);
    try std.testing.expectEqual(@as(u32, 2), previous.plots[0].atlas_y);
}
