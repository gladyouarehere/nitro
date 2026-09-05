//! jsonrpc — Content-Length framed JSON-RPC 2.0 byte transport (LSP wire format).
//!
//! LSP frames are `Content-Length: N\r\n\r\n` followed by exactly N bytes of
//! JSON. This module owns the byte framing only: an incremental reader that
//! survives partial reads and garbage bytes, and a frame encoder. JSON
//! parsing/serialization lives in protocol.zig; there is no std.http here
//! (Core Decision #8, risk #10).
//!
//! Reader recovery rules (tested below): a header block without a parsable
//! `Content-Length` (or whose declared length exceeds `max_message_bytes`)
//! is discarded through its `\r\n\r\n` and parsing resumes at the next
//! candidate header; if no separator arrives within `max_header_bytes`, the
//! buffered prefix is cut down so a stream of garbage can never grow the
//! buffer without bound. Bodies may arrive split across any number of feeds.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const separator = "\r\n\r\n";

/// Upper bound on any single message body accepted by default (64 MiB).
pub const default_max_message_bytes: usize = 64 * 1024 * 1024;

/// Upper bound on a header block; a larger separator-less prefix is garbage.
pub const default_max_header_bytes: usize = 16 * 1024;

/// Appends one complete frame carrying `body` to `out`.
pub fn encodeFrame(out: *std.ArrayList(u8), gpa: Allocator, body: []const u8) Allocator.Error!void {
    var header_buf: [48]u8 = undefined;
    const header = std.fmt.bufPrint(&header_buf, "Content-Length: {d}\r\n\r\n", .{body.len}) catch unreachable;
    try out.ensureUnusedCapacity(gpa, header.len + body.len);
    out.appendSliceAssumeCapacity(header);
    out.appendSliceAssumeCapacity(body);
}

/// Incremental framed-message reader. Feed it whatever the stream yielded;
/// `nextMessage` returns one complete body per call (fresh allocation, caller
/// frees) or null while the buffer holds no complete frame.
pub const Reader = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    start: usize = 0,
    max_message_bytes: usize = default_max_message_bytes,
    max_header_bytes: usize = default_max_header_bytes,

    pub fn init(gpa: Allocator) Reader {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Reader) void {
        self.buf.deinit(self.gpa);
        self.* = undefined;
    }

    /// Appends raw stream bytes. Never parses.
    pub fn feed(self: *Reader, bytes: []const u8) Allocator.Error!void {
        try self.buf.appendSlice(self.gpa, bytes);
    }

    /// Extracts the next complete message body, or null. Caller owns the
    /// returned slice and frees it with the reader's allocator.
    pub fn nextMessage(self: *Reader) Allocator.Error!?[]u8 {
        while (true) {
            self.compact();
            const data: []const u8 = self.buf.items;
            const sep = std.mem.indexOf(u8, data, separator) orelse {
                // No complete header block buffered. If the prefix can never
                // become one, keep only bytes that could still precede a
                // separator (a separator spans 4 bytes, so 3 suffice).
                if (data.len > self.max_header_bytes) {
                    const keep = @min(data.len, separator.len - 1);
                    std.mem.copyForwards(u8, self.buf.items[0..keep], data[data.len - keep ..]);
                    self.buf.shrinkRetainingCapacity(keep);
                }
                return null;
            };

            const body_start = sep + separator.len;
            const content_length = parseContentLength(data[0..sep]) orelse {
                // Malformed header block: discard and resync after it.
                self.start = body_start;
                continue;
            };
            if (content_length > self.max_message_bytes) {
                // Absurd declared length: treat as corruption, resync.
                self.start = body_start;
                continue;
            }
            if (data.len - body_start < content_length) return null; // body incomplete

            const body = try self.gpa.dupe(u8, data[body_start..][0..content_length]);
            self.start = body_start + content_length;
            return body;
        }
    }

    /// Drops consumed bytes, keeping the live window compact.
    fn compact(self: *Reader) void {
        if (self.start == 0) return;
        const remaining = self.buf.items.len - self.start;
        std.mem.copyForwards(u8, self.buf.items[0..remaining], self.buf.items[self.start..]);
        self.buf.shrinkRetainingCapacity(remaining);
        self.start = 0;
    }
};

/// Case-insensitive `Content-Length` extraction from a raw header block
/// (headers already split off the body). Returns null when absent or
/// malformed; unknown headers (e.g. `Content-Type`) are ignored.
fn parseContentLength(header_block: []const u8) ?usize {
    var found = false;
    var length: usize = 0;
    var lines = std.mem.splitSequence(u8, header_block, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "content-length")) continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (value.len == 0) return null;
        length = std.fmt.parseInt(usize, value, 10) catch return null;
        found = true;
    }
    return if (found) length else null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectRoundTrip(bodies: []const []const u8, chunk: usize) !void {
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(testing.allocator);
    for (bodies) |body| try encodeFrame(&wire, testing.allocator, body);

    var reader = Reader.init(testing.allocator);
    defer reader.deinit();

    var fed: usize = 0;
    while (fed < wire.items.len) {
        const n = @min(chunk, wire.items.len - fed);
        try reader.feed(wire.items[fed..][0..n]);
        fed += n;
    }
    for (bodies) |body| {
        const got = (try reader.nextMessage()).?;
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(body, got);
    }
    try testing.expectEqual(@as(?[]u8, null), try reader.nextMessage());
}

test "frame encode/decode round trip" {
    try expectRoundTrip(&.{ "{}", "{\"jsonrpc\":\"2.0\"}", "é日🚀" }, 4096);
}

test "round trip survives 1-byte feeds and message boundaries" {
    try expectRoundTrip(&.{ "a", "bb", "{\"x\":[1,2,3]}", "ccc" }, 1);
}

test "partial header, partial body: nextMessage stays null until complete" {
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(testing.allocator);
    try encodeFrame(&wire, testing.allocator, "hello");

    try reader.feed(wire.items[0..5]); // "Conte"
    try testing.expectEqual(@as(?[]u8, null), try reader.nextMessage());
    try reader.feed(wire.items[5..15]); // into the body
    try testing.expectEqual(@as(?[]u8, null), try reader.nextMessage());
    try reader.feed(wire.items[15..]);
    const got = (try reader.nextMessage()).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("hello", got);
}

test "recovers from malformed header block before a valid frame" {
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    try reader.feed("garbage: not a header\r\n\r\n" ++
        "Content-Length: 2\r\n\r\nok");
    const got = (try reader.nextMessage()).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("ok", got);
}

test "recovers when declared length is absurd, resyncs on next header" {
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    reader.max_message_bytes = 128;
    try reader.feed("Content-Length: 99999999999999999999\r\n\r\n" ++
        "Content-Length: 3\r\n\r\nyes");
    const got = (try reader.nextMessage()).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("yes", got);
}

test "separator-less garbage is cut to max_header_bytes, stream still recovers" {
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    reader.max_header_bytes = 16;
    try reader.feed("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"); // no separator anywhere
    try testing.expectEqual(@as(?[]u8, null), try reader.nextMessage());
    try testing.expect(reader.buf.items.len <= 3);
    try reader.feed("\r\nContent-Length: 2\r\n\r\nhi");
    const got = (try reader.nextMessage()).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("hi", got);
}

test "header parsing: content-type line, case-insensitive names, spaces" {
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    try reader.feed("Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n" ++
        "content-length : 4\r\n\r\ndone");
    const got = (try reader.nextMessage()).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("done", got);
}

test "empty body frame is valid" {
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    try reader.feed("Content-Length: 0\r\n\r\n");
    const got = (try reader.nextMessage()).?;
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(usize, 0), got.len);
}

test "large message (2 MiB) across many feeds" {
    const size = 2 * 1024 * 1024;
    const body = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(body);
    for (body, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(testing.allocator);
    try encodeFrame(&wire, testing.allocator, body);

    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    var fed: usize = 0;
    while (fed < wire.items.len) {
        const n = @min(prng.random().intRangeAtMost(usize, 1, 99_999), wire.items.len - fed);
        try reader.feed(wire.items[fed..][0..n]);
        fed += n;
    }
    const got = (try reader.nextMessage()).?;
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, body, got);
}
