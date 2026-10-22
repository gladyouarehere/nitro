//! sse — incremental Server-Sent Events parser (W3C EventSource wire format).
//!
//! Provider deltas arrive as an HTTP body that is read in arbitrary-sized
//! pieces off the socket, so this parser is fed bytes and asked for events:
//! `feed` never parses, `next` returns one complete event per call or null
//! while the buffer holds none. Frames may split at ANY byte boundary,
//! including between `\r` and `\n` and in the middle of a UTF-8 sequence.
//!
//! Implemented rules (all tested below):
//! - Line terminators: `\n` and `\r\n`.
//! - `data:` lines accumulate, joined with `\n`; the trailing `\n` the spec
//!   appends per line is stripped at dispatch.
//! - `event:` sets the event name for the frame; absent means `null`.
//! - A leading `:` marks a comment/heartbeat line and is ignored.
//! - A single leading space after the field colon is stripped (`data: x` and
//!   `data:x` are identical).
//! - `id:`, `retry:` and unknown fields are ignored, as are field lines with
//!   no colon at all.
//! - A blank line terminates the frame. A blank line with no `data` field
//!   seen dispatches nothing and resets the frame (spec behaviour).
//! - Bounds: a line longer than `max_line_bytes` fails with
//!   `error.LineTooLong` and an accumulated frame past `max_event_bytes`
//!   fails with `error.EventTooLarge`. Both are clean, terminal errors for
//!   the stream — the buffer never grows without bound.
//!
//! Returned slices borrow the parser's buffers and stay valid until the next
//! `next` call.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// One dispatched event.
pub const Event = struct {
    /// The `event:` field value, or null when the frame carried none.
    name: ?[]const u8,
    /// Concatenated `data:` values, newline-joined, trailing newline removed.
    data: []const u8,
};

pub const Error = error{ LineTooLong, EventTooLarge, OutOfMemory };

/// Default single-line bound (1 MiB): larger than any provider delta, small
/// enough that a runaway stream cannot exhaust memory.
pub const default_max_line_bytes: usize = 1024 * 1024;
/// Default accumulated-frame bound (8 MiB).
pub const default_max_event_bytes: usize = 8 * 1024 * 1024;

pub const Parser = struct {
    gpa: Allocator,
    in: std.ArrayList(u8) = .empty,
    /// Bytes of `in` already consumed; reclaimed on the next `next`.
    in_start: usize = 0,
    name: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    /// Whether the frame being accumulated has seen a `data` field.
    has_data: bool = false,
    /// Set after an event is returned; its buffers are reused on re-entry.
    pending_reset: bool = false,
    max_line_bytes: usize = default_max_line_bytes,
    max_event_bytes: usize = default_max_event_bytes,

    pub fn init(gpa: Allocator) Parser {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Parser) void {
        self.in.deinit(self.gpa);
        self.name.deinit(self.gpa);
        self.data.deinit(self.gpa);
        self.* = undefined;
    }

    /// Appends raw body bytes. Never parses.
    pub fn feed(self: *Parser, bytes: []const u8) Allocator.Error!void {
        try self.in.appendSlice(self.gpa, bytes);
    }

    /// Returns the next complete event, or null when more bytes are needed.
    pub fn next(self: *Parser) Error!?Event {
        if (self.pending_reset) {
            self.resetFrame();
            self.pending_reset = false;
        }
        while (true) {
            self.compact();
            const buffered = self.in.items;
            const nl = std.mem.indexOfScalar(u8, buffered, '\n') orelse {
                if (buffered.len > self.max_line_bytes) return error.LineTooLong;
                return null;
            };
            if (nl > self.max_line_bytes) return error.LineTooLong;
            self.in_start = nl + 1;
            const line = if (nl > 0 and buffered[nl - 1] == '\r') buffered[0 .. nl - 1] else buffered[0..nl];

            if (line.len == 0) {
                // Blank line: dispatch, or reset an empty frame.
                if (!self.has_data) {
                    self.resetFrame();
                    continue;
                }
                // The spec appends `\n` per data line; drop the last one.
                if (self.data.items.len > 0) _ = self.data.pop();
                self.pending_reset = true;
                return .{
                    .name = if (self.name.items.len > 0) self.name.items else null,
                    .data = self.data.items,
                };
            }
            if (line[0] == ':') continue; // comment / heartbeat

            const colon = std.mem.indexOfScalar(u8, line, ':');
            const field = if (colon) |c| line[0..c] else line;
            var value = if (colon) |c| line[c + 1 ..] else line[line.len..];
            if (value.len > 0 and value[0] == ' ') value = value[1..];

            if (std.mem.eql(u8, field, "data")) {
                if (self.data.items.len + value.len + 1 > self.max_event_bytes) return error.EventTooLarge;
                try self.data.ensureUnusedCapacity(self.gpa, value.len + 1);
                self.data.appendSliceAssumeCapacity(value);
                self.data.appendAssumeCapacity('\n');
                self.has_data = true;
            } else if (std.mem.eql(u8, field, "event")) {
                self.name.clearRetainingCapacity();
                try self.name.appendSlice(self.gpa, value);
            }
            // `id`, `retry`, unknown fields, and colonless lines: ignored.
        }
    }

    fn resetFrame(self: *Parser) void {
        self.name.clearRetainingCapacity();
        self.data.clearRetainingCapacity();
        self.has_data = false;
    }

    fn compact(self: *Parser) void {
        if (self.in_start == 0) return;
        const remaining = self.in.items.len - self.in_start;
        std.mem.copyForwards(u8, self.in.items[0..remaining], self.in.items[self.in_start..]);
        self.in.shrinkRetainingCapacity(remaining);
        self.in_start = 0;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Expected = struct { name: ?[]const u8, data: []const u8 };

/// Feeds `stream` in fixed-size pieces and asserts the exact event sequence.
fn expectEvents(stream: []const u8, chunk: usize, want: []const Expected) !void {
    var parser = Parser.init(testing.allocator);
    defer parser.deinit();

    var seen: usize = 0;
    var fed: usize = 0;
    while (fed < stream.len) {
        const n = @min(chunk, stream.len - fed);
        try parser.feed(stream[fed..][0..n]);
        fed += n;
        while (try parser.next()) |event| {
            try testing.expect(seen < want.len);
            const expected = want[seen];
            if (expected.name) |name| {
                try testing.expectEqualStrings(name, event.name.?);
            } else {
                try testing.expectEqual(@as(?[]const u8, null), event.name);
            }
            try testing.expectEqualStrings(expected.data, event.data);
            seen += 1;
        }
    }
    try testing.expectEqual(want.len, seen);
}

test "openai-shaped stream parses identically at every chunk boundary" {
    const stream =
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}\n\n" ++
        "data: [DONE]\n\n";
    const want = [_]Expected{
        .{ .name = null, .data = "{\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}" },
        .{ .name = null, .data = "{\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}" },
        .{ .name = null, .data = "[DONE]" },
    };
    for ([_]usize{ 1, 2, 3, 5, 13, 64, 4096 }) |chunk| try expectEvents(stream, chunk, &want);
}

test "anthropic-shaped stream keeps event names, CRLF and LF both work" {
    const lf =
        "event: message_start\ndata: {\"type\":\"message_start\"}\n\n" ++
        "event: ping\ndata: {\"type\":\"ping\"}\n\n" ++
        "event: content_block_delta\ndata: {\"delta\":{\"text\":\"Hi\"}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    const want = [_]Expected{
        .{ .name = "message_start", .data = "{\"type\":\"message_start\"}" },
        .{ .name = "ping", .data = "{\"type\":\"ping\"}" },
        .{ .name = "content_block_delta", .data = "{\"delta\":{\"text\":\"Hi\"}}" },
        .{ .name = "message_stop", .data = "{\"type\":\"message_stop\"}" },
    };
    for ([_]usize{ 1, 4, 17, 4096 }) |chunk| try expectEvents(lf, chunk, &want);

    const crlf = try std.mem.replaceOwned(u8, testing.allocator, lf, "\n", "\r\n");
    defer testing.allocator.free(crlf);
    for ([_]usize{ 1, 2, 3, 4096 }) |chunk| try expectEvents(crlf, chunk, &want);
}

test "multi-line data joins with newlines, single leading space stripped once" {
    const stream =
        "data: line one\ndata:line two\ndata:  indented\n\n" ++
        "data:\n\n" ++
        "data: tail\n\n";
    const want = [_]Expected{
        .{ .name = null, .data = "line one\nline two\n indented" },
        .{ .name = null, .data = "" },
        .{ .name = null, .data = "tail" },
    };
    for ([_]usize{ 1, 6, 4096 }) |chunk| try expectEvents(stream, chunk, &want);
}

test "comments, heartbeats, unknown fields and colonless lines dispatch nothing" {
    const stream =
        ": ping\n\n" ++
        ":\n" ++
        "retry: 3000\n" ++
        "id: 42\n" ++
        "colonless\n" ++
        "unknown: value\n" ++
        "\n" ++
        "event: only_name\n\n" ++
        "data: real\n\n";
    const want = [_]Expected{.{ .name = null, .data = "real" }};
    for ([_]usize{ 1, 3, 9, 4096 }) |chunk| try expectEvents(stream, chunk, &want);
}

test "event name does not leak into the following frame" {
    const stream =
        "event: named\ndata: a\n\n" ++
        "data: b\n\n";
    const want = [_]Expected{
        .{ .name = "named", .data = "a" },
        .{ .name = null, .data = "b" },
    };
    for ([_]usize{ 1, 4096 }) |chunk| try expectEvents(stream, chunk, &want);
}

test "trailing partial frame is never dispatched" {
    var parser = Parser.init(testing.allocator);
    defer parser.deinit();
    try parser.feed("data: complete\n\ndata: partial\n");
    try testing.expectEqualStrings("complete", (try parser.next()).?.data);
    try testing.expectEqual(@as(?Event, null), try parser.next());
    // Only the blank line completes it.
    try parser.feed("\n");
    try testing.expectEqualStrings("partial", (try parser.next()).?.data);
}

test "over-long line fails cleanly instead of growing the buffer" {
    var parser = Parser.init(testing.allocator);
    defer parser.deinit();
    parser.max_line_bytes = 32;
    try parser.feed("data: ");
    try testing.expectEqual(@as(?Event, null), try parser.next());
    try parser.feed(&@as([64]u8, @splat('x')));
    try testing.expectError(error.LineTooLong, parser.next());
}

test "accumulated frame past the bound fails cleanly" {
    var parser = Parser.init(testing.allocator);
    defer parser.deinit();
    parser.max_event_bytes = 64;
    var i: usize = 0;
    const err = while (i < 100) : (i += 1) {
        try parser.feed("data: 0123456789\n");
        if (parser.next()) |event| {
            try testing.expectEqual(@as(?Event, null), event);
        } else |e| break e;
    } else return error.BoundNeverEnforced;
    try testing.expectEqual(Error.EventTooLarge, err);
}

test "utf-8 payloads survive byte-level splitting" {
    const stream = "data: 日本語のトークン🚀\n\ndata: é\n\n";
    const want = [_]Expected{
        .{ .name = null, .data = "日本語のトークン🚀" },
        .{ .name = null, .data = "é" },
    };
    for ([_]usize{ 1, 2, 3, 4096 }) |chunk| try expectEvents(stream, chunk, &want);
}
