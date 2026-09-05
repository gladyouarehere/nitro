//! jsonlines — newline-delimited JSON byte framing for the sidecar protocol.
//!
//! The editor↔sidecar wire format is one UTF-8 JSON object per line,
//! `\n`-terminated (Core Decision #9). This module owns the byte framing
//! only — exactly the role `src/lsp/jsonrpc.zig` plays for LSP's
//! `Content-Length` frames — so both sides share one reader and one encoder.
//! Message shapes live in `protocol.zig`; there is no `std.http` anywhere in
//! this module or its module tree (risk #10: the editor imports this).
//!
//! Reader recovery rules (tested below):
//! - Lines may arrive split across any number of feeds, at any boundary.
//! - A line longer than `max_line_bytes` is discarded through its terminating
//!   `\n` and reported once as `error.LineTooLong`; parsing resumes at the
//!   next line, so a peer that emits one absurd line does not kill the
//!   session and cannot grow the buffer without bound.
//! - An empty line yields an empty body; the protocol layer rejects it as
//!   malformed rather than this layer guessing.
//! - Bytes after the last `\n` stay buffered: a stream that ends mid-line
//!   never produces a truncated message.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Upper bound on one JSON line accepted by default (8 MiB). Generate
/// requests carry whole prompts, so this is generous; it exists to bound
/// memory, not to express policy.
pub const default_max_line_bytes: usize = 8 * 1024 * 1024;

/// Appends `body` plus the `\n` terminator to `out`. Asserts `body` contains
/// no newline — a message body with an embedded newline would frame as two
/// lines and desynchronize the stream. JSON string escaping (`\n`) makes this
/// unreachable for encoder output, so it is an assertion, not an error.
pub fn encodeLine(out: *std.ArrayList(u8), gpa: Allocator, body: []const u8) Allocator.Error!void {
    std.debug.assert(std.mem.indexOfScalar(u8, body, '\n') == null);
    try out.ensureUnusedCapacity(gpa, body.len + 1);
    out.appendSliceAssumeCapacity(body);
    out.appendAssumeCapacity('\n');
}

/// Incremental line reader. Feed it whatever the stream yielded; `nextLine`
/// returns one complete body per call (a slice into the reader's own buffer,
/// valid until the next `feed`/`nextLine`) or null while no full line is
/// buffered.
pub const Reader = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    /// Bytes of `buf` already handed out; dropped on the next `nextLine`.
    start: usize = 0,
    max_line_bytes: usize = default_max_line_bytes,
    /// Set while discarding an over-long line: everything up to the next
    /// `\n` is garbage.
    discarding: bool = false,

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

    /// Extracts the next complete line, or null when none is buffered. The
    /// returned slice borrows the reader's buffer: copy it if it must outlive
    /// the next call.
    pub fn nextLine(self: *Reader) error{LineTooLong}!?[]const u8 {
        while (true) {
            self.compact();
            const data = self.buf.items;
            const nl = std.mem.indexOfScalar(u8, data, '\n') orelse {
                // No terminator yet. Refuse to buffer an unbounded prefix.
                if (data.len > self.max_line_bytes) {
                    self.buf.clearRetainingCapacity();
                    self.discarding = true;
                }
                return null;
            };
            self.start = nl + 1;
            if (self.discarding) {
                self.discarding = false;
                return error.LineTooLong;
            }
            if (nl > self.max_line_bytes) return error.LineTooLong;
            // Tolerate CRLF from a peer that framed with Windows newlines.
            const end = if (nl > 0 and data[nl - 1] == '\r') nl - 1 else nl;
            return data[0..end];
        }
    }

    /// Drops the previously returned line, keeping the live window compact.
    fn compact(self: *Reader) void {
        if (self.start == 0) return;
        const remaining = self.buf.items.len - self.start;
        std.mem.copyForwards(u8, self.buf.items[0..remaining], self.buf.items[self.start..]);
        self.buf.shrinkRetainingCapacity(remaining);
        self.start = 0;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectRoundTrip(bodies: []const []const u8, chunk: usize) !void {
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(testing.allocator);
    for (bodies) |body| try encodeLine(&wire, testing.allocator, body);

    var reader = Reader.init(testing.allocator);
    defer reader.deinit();

    var fed: usize = 0;
    while (fed < wire.items.len) {
        const n = @min(chunk, wire.items.len - fed);
        try reader.feed(wire.items[fed..][0..n]);
        fed += n;
    }
    for (bodies) |body| {
        const got = (try reader.nextLine()).?;
        try testing.expectEqualStrings(body, got);
    }
    try testing.expectEqual(@as(?[]const u8, null), try reader.nextLine());
}

test "round trip survives every feed boundary" {
    const bodies: []const []const u8 = &.{ "{}", "{\"type\":\"hello\"}", "{\"t\":\"é日🚀\"}", "x" };
    for ([_]usize{ 1, 2, 3, 7, 4096 }) |chunk| try expectRoundTrip(bodies, chunk);
}

test "incomplete trailing line is never handed out" {
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    try reader.feed("{\"a\":1}\n{\"b\":2");
    try testing.expectEqualStrings("{\"a\":1}", (try reader.nextLine()).?);
    try testing.expectEqual(@as(?[]const u8, null), try reader.nextLine());
    try reader.feed("}\n");
    try testing.expectEqualStrings("{\"b\":2}", (try reader.nextLine()).?);
}

test "over-long line reports once and the stream resynchronizes" {
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    reader.max_line_bytes = 16;

    try reader.feed("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"); // 36 bytes, no newline
    try testing.expectEqual(@as(?[]const u8, null), try reader.nextLine());
    // Buffer was released rather than grown.
    try testing.expectEqual(@as(usize, 0), reader.buf.items.len);
    try reader.feed("more garbage\n{\"ok\":1}\n");
    try testing.expectError(error.LineTooLong, reader.nextLine());
    try testing.expectEqualStrings("{\"ok\":1}", (try reader.nextLine()).?);
}

test "CRLF framing and empty lines" {
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    try reader.feed("{\"a\":1}\r\n\n{\"b\":2}\n");
    try testing.expectEqualStrings("{\"a\":1}", (try reader.nextLine()).?);
    try testing.expectEqualStrings("", (try reader.nextLine()).?);
    try testing.expectEqualStrings("{\"b\":2}", (try reader.nextLine()).?);
    try testing.expectEqual(@as(?[]const u8, null), try reader.nextLine());
}

test "many lines in one feed are drained in order" {
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(testing.allocator);
    var expected: std.ArrayList([]u8) = .empty;
    defer {
        for (expected.items) |e| testing.allocator.free(e);
        expected.deinit(testing.allocator);
    }
    for (0..500) |i| {
        const body = try std.fmt.allocPrint(testing.allocator, "{{\"id\":{d}}}", .{i});
        try expected.append(testing.allocator, body);
        try encodeLine(&wire, testing.allocator, body);
    }
    var reader = Reader.init(testing.allocator);
    defer reader.deinit();
    try reader.feed(wire.items);
    for (expected.items) |want| try testing.expectEqualStrings(want, (try reader.nextLine()).?);
    try testing.expectEqual(@as(?[]const u8, null), try reader.nextLine());
}
