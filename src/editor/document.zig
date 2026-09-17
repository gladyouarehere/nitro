//! Native document presentation. Parsing/rasterization lives on a cancellable
//! IO worker; immutable results cross bounded SPSC queues. Rope snapshots are
//! retained/released exclusively on their owner thread.
const std = @import("std");
const rope = @import("../buffer/rope.zig");
const spsc = @import("../core/spsc.zig");
const batcher = @import("../ui/batcher.zig");
const outline = @import("../text/outline.zig");
const markdown_view = @import("markdown_view.zig");
pub const md = @cImport({
    @cInclude("md4c.h");
    @cInclude("entity.h");
});
pub const Kind = enum { source, markdown, pdf };
pub fn kind(path: ?[]const u8) Kind {
    const ext = std.fs.path.extension(path orelse return .source);
    if (std.ascii.eqlIgnoreCase(ext, ".pdf")) return .pdf;
    if (std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown")) return .markdown;
    return .source;
}
pub const Event = struct {
    tag: enum { block_enter, block_leave, span_enter, span_leave, text },
    value: c_uint,
    detail: u32 = 0,
    offset: usize = 0,
    len: usize = 0,
};
pub const Primitive = struct { rect: batcher.Rect, color: [4]u8, first: u32 = 0, count: u32 = 0 };
pub const Chunk = struct { first: usize, count: usize, min_y: f32, max_y: f32 };
pub const Markdown = struct {
    chunks: std.ArrayList(Chunk) = .empty,
    primitives: std.ArrayList(Primitive) = .empty,
    height: f32 = 0,
    allocator: std.mem.Allocator,
    events: std.ArrayList(Event) = .empty,
    text: std.ArrayList(u8) = .empty,
    pub fn deinit(self: *Markdown) void {
        self.chunks.deinit(self.allocator);
        self.primitives.deinit(self.allocator);
        self.events.deinit(self.allocator);
        self.text.deinit(self.allocator);
    }
    fn append(self: *Markdown, e: Event) c_int {
        if (self.events.items.len >= 500000) return 1;
        self.events.append(self.allocator, e) catch return 1;
        return 0;
    }
    fn context(user: ?*anyopaque) *Markdown {
        return @ptrCast(@alignCast(user.?));
    }
    fn enterBlock(t: md.MD_BLOCKTYPE, detail: ?*anyopaque, user: ?*anyopaque) callconv(.c) c_int {
        var v: u32 = 0;
        if (t == md.MD_BLOCK_H) v = @as(*md.MD_BLOCK_H_DETAIL, @ptrCast(@alignCast(detail.?))).level;
        if (t == md.MD_BLOCK_OL) v = @as(*md.MD_BLOCK_OL_DETAIL, @ptrCast(@alignCast(detail.?))).start;
        if (t == md.MD_BLOCK_TABLE) v = @as(*md.MD_BLOCK_TABLE_DETAIL, @ptrCast(@alignCast(detail.?))).col_count;
        if (t == md.MD_BLOCK_LI) {
            const li: *md.MD_BLOCK_LI_DETAIL = @ptrCast(@alignCast(detail.?));
            if (li.is_task != 0) v = if (li.task_mark == 'x' or li.task_mark == 'X') 2 else 1;
        }
        return context(user).append(.{ .tag = .block_enter, .value = t, .detail = v });
    }
    fn leaveBlock(t: md.MD_BLOCKTYPE, _: ?*anyopaque, user: ?*anyopaque) callconv(.c) c_int {
        return context(user).append(.{ .tag = .block_leave, .value = t });
    }
    fn enterSpan(t: md.MD_SPANTYPE, _: ?*anyopaque, user: ?*anyopaque) callconv(.c) c_int {
        return context(user).append(.{ .tag = .span_enter, .value = t });
    }
    fn leaveSpan(t: md.MD_SPANTYPE, _: ?*anyopaque, user: ?*anyopaque) callconv(.c) c_int {
        return context(user).append(.{ .tag = .span_leave, .value = t });
    }
    fn textCallback(t: md.MD_TEXTTYPE, p: [*c]const u8, n: md.MD_SIZE, user: ?*anyopaque) callconv(.c) c_int {
        const self = context(user);
        const at = self.text.items.len;
        self.text.appendSlice(self.allocator, p[0..n]) catch return 1;
        return self.append(.{ .tag = .text, .value = t, .offset = at, .len = n });
    }
    pub fn parse(allocator: std.mem.Allocator, source: []const u8) !Markdown {
        if (source.len > 4 * 1024 * 1024) return error.DocumentTooLarge;
        var result = Markdown{ .allocator = allocator };
        errdefer result.deinit();
        const parser = md.MD_PARSER{
            .abi_version = 0,
            .flags = md.MD_DIALECT_GITHUB | md.MD_FLAG_NOHTML,
            .enter_block = enterBlock,
            .leave_block = leaveBlock,
            .enter_span = enterSpan,
            .leave_span = leaveSpan,
            .text = textCallback,
            .debug_log = null,
            .syntax = null,
        };
        if (md.md_parse(source.ptr, @intCast(source.len), &parser, &result) != 0) return error.MarkdownParseFailed;
        return result;
    }
};
pub const Page = struct {
    width: u32,
    height: u32,
    pixels: []u32,
    pages: u32,
    pub fn image(self: Page, id: u64) batcher.Image {
        return .{ .width = self.width, .height = self.height, .pixels = self.pixels, .id = id };
    }
};
pub const Result = struct {
    id: u64,
    snapshot: ?rope.Rope = null,
    markdown: ?Markdown = null,
    page: ?Page = null,
    message: []const u8 = "",
    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        if (self.snapshot) |*snapshot| snapshot.deinit();
        if (self.markdown) |*markdown| markdown.deinit();
        if (self.page) |page| allocator.free(page.pixels);
        self.* = undefined;
    }
};
pub const Request = struct {
    id: u64,
    snapshot: ?rope.Rope = null,
    path: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    width: f32 = 800,
    font_px: f32 = 24,
    page: u32 = 1,
};
pub const Worker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    group: std.Io.Group = .init,
    requests: spsc.Spsc(Request, 1) = .{},
    results: spsc.Spsc(Result, 1) = .{},
    held_snapshot: ?rope.Rope = null,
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
        if (self.held_snapshot) |*snapshot| snapshot.deinit();
        while (self.requests.pop()) |req| if (req.snapshot) |s| {
            var snap = s;
            snap.deinit();
        };
        while (self.results.pop()) |r| {
            var result = r;
            result.deinit(self.allocator);
        }
        self.allocator.destroy(self);
    }
    /// No allocation: snapshot ownership transfers only after successful push.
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
            self.held_snapshot = request.snapshot;
            var result = Result{ .id = request.id, .snapshot = request.snapshot };
            if (request.snapshot) |snapshot| {
                const source = snapshot.bytes(self.allocator) catch {
                    result.message = "Could not read Markdown source";
                    self.held_snapshot = null;
                    self.results.push(result) catch unreachable;
                    continue;
                };
                defer self.allocator.free(source);
                result.markdown = Markdown.parse(self.allocator, source) catch null;
                if (result.markdown) |*doc| {
                    if (self.fonts) |fonts| {
                        var regular = fonts.regular;
                        var italic = fonts.italic;
                        markdown_view.layout(doc, &regular, &italic, request.width, request.font_px) catch {
                            doc.deinit();
                            result.markdown = null;
                        };
                    }
                }
                if (result.markdown == null) result.message = "Markdown preview unavailable (maximum 4 MiB)";
            } else {
                result.page = renderPdf(self.allocator, self.io, request.path[0..request.path_len], request.page) catch |err| blk: {
                    if (err == error.Canceled) return error.Canceled;
                    result.message = switch (err) {
                        error.FileNotFound => "PDF viewing needs Poppler (pdfinfo and pdftoppm)",
                        error.PdfFailed => "Cannot open PDF — damaged or password protected",
                        else => "Could not render PDF page",
                    };
                    break :blk null;
                };
            }
            self.held_snapshot = null;
            self.results.push(result) catch unreachable;
        }
    }
};
fn succeeded(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}
pub fn renderPdf(allocator: std.mem.Allocator, io: std.Io, path: []const u8, page: u32) !Page {
    const info = try std.process.run(allocator, io, .{
        .argv = &.{ "pdfinfo", path },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(info.stdout);
    defer allocator.free(info.stderr);
    if (!succeeded(info.term)) return error.PdfFailed;
    var pages: u32 = 0;
    var lines = std.mem.splitScalar(u8, info.stdout, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, "Pages:")) {
        pages = std.fmt.parseInt(u32, std.mem.trim(u8, line[6..], " \t\r"), 10) catch 0;
    };
    if (pages == 0 or page == 0 or page > pages) return error.PdfFailed;
    var page_buf: [16]u8 = undefined;
    const page_arg = try std.fmt.bufPrint(&page_buf, "{d}", .{page});
    const raster = try std.process.run(allocator, io, .{
        .argv = &.{ "pdftoppm", "-f", page_arg, "-l", page_arg, "-singlefile", "-scale-to", "1600", path },
        .stdout_limit = .limited(batcher.image_capacity_bytes),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(raster.stdout);
    defer allocator.free(raster.stderr);
    if (!succeeded(raster.term)) return error.PdfFailed;
    var result = try decodePpm(allocator, raster.stdout);
    result.pages = pages;
    return result;
}
pub fn decodePpm(allocator: std.mem.Allocator, bytes: []const u8) !Page {
    var pos: usize = 0;
    const magic = try ppmToken(bytes, &pos);
    if (!std.mem.eql(u8, magic, "P6")) return error.InvalidPpm;
    const w = std.fmt.parseInt(u32, try ppmToken(bytes, &pos), 10) catch return error.InvalidPpm;
    const h = std.fmt.parseInt(u32, try ppmToken(bytes, &pos), 10) catch return error.InvalidPpm;
    const max = try ppmToken(bytes, &pos);
    if (!std.mem.eql(u8, max, "255") or w == 0 or h == 0 or w > 1600 or h > 1600) return error.InvalidPpm;
    if (pos >= bytes.len or !std.ascii.isWhitespace(bytes[pos])) return error.InvalidPpm;
    if (bytes[pos] == '\r' and pos + 1 < bytes.len and bytes[pos + 1] == '\n') pos += 1;
    pos += 1; // exactly the raster separator; pixels may themselves be whitespace
    const count = @as(usize, w) * h;
    if (bytes.len - pos != count * 3 or count * 4 + 8 > batcher.image_capacity_bytes) return error.InvalidPpm;
    const pixels = try allocator.alloc(u32, count);
    for (pixels, 0..) |*pixel, i| {
        const p = bytes[pos + i * 3 ..][0..3];
        pixel.* = @as(u32, p[0]) | (@as(u32, p[1]) << 8) | (@as(u32, p[2]) << 16) | 0xff000000;
    }
    return .{ .width = w, .height = h, .pixels = pixels, .pages = 1 };
}
fn ppmToken(bytes: []const u8, pos: *usize) ![]const u8 {
    while (pos.* < bytes.len) {
        if (std.ascii.isWhitespace(bytes[pos.*])) {
            pos.* += 1;
            continue;
        }
        if (bytes[pos.*] == '#') {
            while (pos.* < bytes.len and bytes[pos.*] != '\n') pos.* += 1;
            continue;
        }
        break;
    }
    const start = pos.*;
    while (pos.* < bytes.len and !std.ascii.isWhitespace(bytes[pos.*]) and bytes[pos.*] != '#') pos.* += 1;
    if (pos.* == start) return error.InvalidPpm;
    return bytes[start..pos.*];
}
test "document extensions are case insensitive" {
    try std.testing.expectEqual(Kind.markdown, kind("README.MD"));
    try std.testing.expectEqual(Kind.pdf, kind("pages.PDF"));
    try std.testing.expectEqual(Kind.source, kind(null));
}
test "PPM decoding preserves whitespace-valued pixels and rejects truncation" {
    const page = try decodePpm(std.testing.allocator, "P6\n# comment\n2 1\n255\n\x20\x0a\x0d\xff\x00\x7f");
    defer std.testing.allocator.free(page.pixels);
    try std.testing.expectEqual(@as(u32, 0xff0d0a20), page.pixels[0]);
    try std.testing.expectEqual(@as(u32, 0xff7f00ff), page.pixels[1]);
    try std.testing.expectError(error.InvalidPpm, decodePpm(std.testing.allocator, "P6\n1 1\n255\nX"));
}
test "Markdown parses nested styling tables and tasks as native events" {
    var doc = try Markdown.parse(std.testing.allocator, "# Heading\n\n**bold _italic_** and `code`\n\n- [x] done\n\n| A | B |\n|---|---|\n| one | two |\n");
    defer doc.deinit();
    var heading = false;
    var strong = false;
    var task = false;
    var table = false;
    for (doc.events.items) |e| {
        if (e.tag == .block_enter and e.value == md.MD_BLOCK_H) heading = true;
        if (e.tag == .span_enter and e.value == md.MD_SPAN_STRONG) strong = true;
        if (e.tag == .block_enter and e.value == md.MD_BLOCK_LI and e.detail == 2) task = true;
        if (e.tag == .block_enter and e.value == md.MD_BLOCK_TABLE) table = true;
    }
    try std.testing.expect(heading and strong and task and table);
    try std.testing.expect(std.mem.indexOf(u8, doc.text.items, "**") == null);
}

test "document worker retains an immutable source snapshot across subsequent edits" {
    const a = std.testing.allocator;
    var editor = @import("state.zig").EditorState.init(a);
    defer editor.deinit();
    try editor.insertText("# Original\n\n**keep me**\n");
    const worker = try Worker.create(a, std.testing.io);
    defer worker.destroy();
    try std.testing.expect(worker.submit(.{ .id = 19, .snapshot = editor.buffer.contentSnapshot() }));
    try editor.insertText("new unsaved source\n");
    var received: ?Result = null;
    for (0..500) |_| {
        received = worker.poll();
        if (received != null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(3), .awake);
    }
    var result = received orelse return error.WorkerTimeout;
    defer result.deinit(a);
    try std.testing.expectEqual(@as(u64, 19), result.id);
    try std.testing.expect(result.markdown != null);
    try std.testing.expect(std.mem.indexOf(u8, result.markdown.?.text.items, "Original") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.markdown.?.text.items, "new unsaved") == null);
    const current = try editor.buffer.bytes(a);
    defer a.free(current);
    try std.testing.expect(std.mem.indexOf(u8, current, "new unsaved") != null);
}

test "document worker cancellation releases queued or in-flight snapshots" {
    var editor = @import("state.zig").EditorState.init(std.testing.allocator);
    defer editor.deinit();
    try editor.insertText("# Cancel safely\n");
    const worker = try Worker.create(std.testing.allocator, std.testing.io);
    try std.testing.expect(worker.submit(.{ .id = 1, .snapshot = editor.buffer.contentSnapshot() }));
    worker.destroy();
    const bytes = try editor.buffer.bytes(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("# Cancel safely\n", bytes);
}
