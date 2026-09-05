//! position — LSP position ↔ byte-offset conversion (the classic UTF-16 trap).
//!
//! LSP positions are `{line, character}` where `character` counts UTF-16
//! code units from the line start; nitro's rope and buffers count bytes
//! (and codepoints). This module is the bridge. It works on plain
//! `[]const u8` document text — for the LSP client that text is the mirror
//! of what was last sent with `client.Client.openDocument`/`changeDocument`,
//! which the editor fills from a rope snapshot, so rope byte offsets and
//! these byte offsets are the same currency.
//!
//! Exact LSP semantics implemented (per the LSP specification):
//! - Line terminators are "\r\n", "\r" and "\n"; a position's `character`
//!   never counts terminator bytes.
//! - If `character` is greater than the line's width it clamps to the line
//!   end (excluding the terminator).
//! - If `character` lands between the surrogate halves of an astral
//!   codepoint (or `character` points mid-codepoint in the reverse
//!   direction), the result snaps to the nearest codepoint start so the
//!   returned byte offset is always a valid codepoint boundary.
//!
//! `LineIndex` is rebuilt whenever the document text changes; building it
//! allocates (one `usize` per line) and is therefore a worker/setup-time
//! operation, never a frame-path one. Lookups after construction allocate
//! nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// An LSP position: `character` counts UTF-16 code units.
pub const Position = struct {
    line: u32 = 0,
    character: u32 = 0,
};

/// Byte offset of the start of every line (line 0 starts at 0); built by
/// scanning terminators. `starts.len` is the line count (>= 1).
pub const LineIndex = struct {
    gpa: Allocator,
    starts: []usize,

    pub fn init(gpa: Allocator, text: []const u8) Allocator.Error!LineIndex {
        var starts: std.ArrayList(usize) = .empty;
        errdefer starts.deinit(gpa);
        try starts.append(gpa, 0);
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            switch (text[i]) {
                '\n' => try starts.append(gpa, i + 1),
                // "\r\n" is one terminator: the '\n' branch records it.
                '\r' => if (i + 1 >= text.len or text[i + 1] != '\n') try starts.append(gpa, i + 1),
                else => {},
            }
        }
        return .{ .gpa = gpa, .starts = try starts.toOwnedSlice(gpa) };
    }

    pub fn deinit(self: *LineIndex) void {
        self.gpa.free(self.starts);
        self.* = undefined;
    }

    pub fn lineCount(self: *const LineIndex) usize {
        return self.starts.len;
    }

    /// Byte length of line `line`'s terminator (2 for "\r\n", else 1 when a
    /// terminator exists, 0 for the last line when the text has no trailing
    /// newline).
    pub fn terminatorLength(self: *const LineIndex, text: []const u8, line: usize) usize {
        if (line + 1 >= self.starts.len) {
            // Last line: a trailing "\r\n" was consumed as a terminator, so
            // nothing remains.
            return 0;
        }
        const next = self.starts[line + 1];
        if (next == 0) return 0;
        if (text[next - 1] == '\n') {
            if (next - 1 > self.starts[line] and text[next - 2] == '\r') return 2;
            return 1;
        }
        return 1; // lone '\r'
    }

    /// End of line `line`'s CONTENT (terminator excluded), in bytes.
    pub fn contentEnd(self: *const LineIndex, text: []const u8, line: usize) usize {
        if (line + 1 >= self.starts.len) return text.len;
        return self.starts[line + 1] - self.terminatorLength(text, line);
    }

    /// UTF-16 width of line `line`'s content.
    pub fn contentUtf16Length(self: *const LineIndex, text: []const u8, line: usize) u32 {
        return utf16Width(text[self.starts[line]..self.contentEnd(text, line)]);
    }
};

/// UTF-16 code units of `text` (which must be valid UTF-8; invalid bytes
/// count as one unit each — the rope never produces them).
pub fn utf16Width(text: []const u8) u32 {
    var units: u32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        units += if (seq_len == 4) 2 else 1;
        i += seq_len;
    }
    return units;
}

/// Converts a byte offset into an LSP position. Offsets inside a codepoint
/// snap down to the codepoint's start; offsets past the end clamp; offsets
/// on a terminator byte map to the preceding line's end position.
pub fn byteToPosition(text: []const u8, index: *const LineIndex, byte_offset: usize) Position {
    const last_line = index.starts.len - 1;
    // Greatest line whose start is <= offset.
    var lo: usize = 0;
    var hi: usize = last_line;
    while (lo < hi) {
        const mid = lo + (hi - lo + 1) / 2;
        if (index.starts[mid] <= byte_offset) lo = mid else hi = mid - 1;
    }
    const line = lo;
    const line_start = index.starts[line];

    // Terminator bytes map to the line-end position: clamp to the line's
    // content end BEFORE snapping/counting, then snap mid-codepoint offsets
    // down to the codepoint boundary.
    var offset = @min(byte_offset, text.len);
    offset = @min(offset, index.contentEnd(text, line));
    while (offset > line_start and offset < text.len and (text[offset] & 0xC0) == 0x80) offset -= 1;

    var units: u32 = 0;
    var b = line_start;
    while (b < offset) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[b]) catch 1;
        units += if (seq_len == 4) 2 else 1;
        b += seq_len;
    }
    return .{ .line = @intCast(line), .character = units };
}

/// Converts an LSP position into a byte offset. Lines and characters clamp
/// to the document/line extents; a character between the surrogate halves
/// of an astral codepoint snaps to that codepoint's start. The result is
/// always a codepoint boundary within the line's content (never inside the
/// terminator).
pub fn positionToByte(text: []const u8, index: *const LineIndex, pos: Position) usize {
    const last_line = index.starts.len - 1;
    const line = @min(@as(usize, pos.line), last_line);
    const line_start = index.starts[line];
    const line_end = index.contentEnd(text, line);

    const target: u32 = pos.character;
    var units: u32 = 0;
    var b = line_start;
    while (b < line_end and units < target) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[b]) catch 1;
        const width: u32 = if (seq_len == 4) 2 else 1;
        if (units + width > target) break; // inside an astral pair: snap to its start
        units += width;
        b += seq_len;
    }
    return b;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

// Naive oracle implementations (full scans, no index) mirroring the spec
// rules; every property test cross-checks the indexed versions against them.

fn oracleByteToPosition(text: []const u8, byte_offset: usize) Position {
    var line: u32 = 0;
    var line_start: usize = 0;
    var i: usize = 0;
    const offset = @min(byte_offset, text.len);
    while (i < offset) {
        if (text[i] == '\n') {
            line += 1;
            line_start = i + 1;
        } else if (text[i] == '\r' and (i + 1 >= text.len or text[i + 1] != '\n')) {
            line += 1;
            line_start = i + 1;
        }
        i += 1;
    }
    // Terminator bytes map to the line-end position: clamp to content end.
    var end = @min(offset, oracleLineEnd(text, line_start));
    while (end > line_start and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    return .{ .line = line, .character = utf16Width(text[line_start..end]) };
}

fn oracleLineEnd(text: []const u8, line_start: usize) usize {
    var end = line_start;
    while (end < text.len) {
        if (text[end] == '\n') break;
        if (text[end] == '\r') break;
        end += 1;
    }
    return end;
}

fn oraclePositionToByte(text: []const u8, pos: Position) usize {
    var line: usize = 0;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < text.len and line < pos.line) {
        if (text[i] == '\n') {
            line += 1;
            line_start = i + 1;
        } else if (text[i] == '\r' and (i + 1 >= text.len or text[i + 1] != '\n')) {
            line += 1;
            line_start = i + 1;
        }
        i += 1;
    }
    const line_end = oracleLineEnd(text, line_start);
    var units: u32 = 0;
    var b = line_start;
    while (b < line_end and units < pos.character) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[b]) catch 1;
        const width: u32 = if (seq_len == 4) 2 else 1;
        if (units + width > pos.character) break;
        units += width;
        b += seq_len;
    }
    return b;
}

test "multi-byte UTF-8: one astral codepoint is two UTF-16 units" {
    const text = "a🚀b"; // 1 + 4 + 1 bytes; 🚀 = 2 UTF-16 units
    var index = try LineIndex.init(testing.allocator, text);
    defer index.deinit();

    try testing.expectEqual(Position{ .line = 0, .character = 0 }, byteToPosition(text, &index, 0));
    try testing.expectEqual(Position{ .line = 0, .character = 1 }, byteToPosition(text, &index, 1));
    try testing.expectEqual(Position{ .line = 0, .character = 3 }, byteToPosition(text, &index, 5));
    try testing.expectEqual(Position{ .line = 0, .character = 4 }, byteToPosition(text, &index, 6));
    // Byte 3 (mid-🚀) snaps to the codepoint start.
    try testing.expectEqual(Position{ .line = 0, .character = 1 }, byteToPosition(text, &index, 3));

    try testing.expectEqual(@as(usize, 1), positionToByte(text, &index, .{ .line = 0, .character = 1 }));
    try testing.expectEqual(@as(usize, 5), positionToByte(text, &index, .{ .line = 0, .character = 3 }));
    // Character 2 sits between the surrogate halves: snaps to the codepoint.
    try testing.expectEqual(@as(usize, 1), positionToByte(text, &index, .{ .line = 0, .character = 2 }));
    try testing.expectEqual(@as(usize, 6), positionToByte(text, &index, .{ .line = 0, .character = 4 }));
}

test "CRLF, lone CR and LF terminators are all line breaks" {
    const text = "a\r\nb\rc\nd";
    var index = try LineIndex.init(testing.allocator, text);
    defer index.deinit();
    try testing.expectEqual(@as(usize, 4), index.lineCount());
    try testing.expectEqual(@as(usize, 3), index.starts[1]); // after "\r\n"
    try testing.expectEqual(@as(usize, 5), index.starts[2]); // after "\r"
    try testing.expectEqual(@as(usize, 7), index.starts[3]); // after "\n"
    try testing.expectEqual(@as(usize, 2), index.terminatorLength(text, 0));
    try testing.expectEqual(@as(usize, 1), index.terminatorLength(text, 1));
    try testing.expectEqual(@as(usize, 1), index.terminatorLength(text, 2));
    try testing.expectEqual(@as(usize, 0), index.terminatorLength(text, 3));

    try testing.expectEqual(Position{ .line = 1, .character = 1 }, byteToPosition(text, &index, 4));
    // The '\r' and '\n' bytes of "\r\n" both map to the line-end position.
    try testing.expectEqual(Position{ .line = 0, .character = 1 }, byteToPosition(text, &index, 1));
    try testing.expectEqual(Position{ .line = 0, .character = 1 }, byteToPosition(text, &index, 2));
    try testing.expectEqual(@as(usize, 1), positionToByte(text, &index, .{ .line = 0, .character = 1 }));
}

test "line-start boundaries" {
    const text = "é日\n\nxyz";
    var index = try LineIndex.init(testing.allocator, text);
    defer index.deinit();
    for (index.starts, 0..) |start, line| {
        const pos = byteToPosition(text, &index, start);
        try testing.expectEqual(@as(u32, @intCast(line)), pos.line);
        try testing.expectEqual(@as(u32, 0), pos.character);
        try testing.expectEqual(start, positionToByte(text, &index, .{ .line = @intCast(line), .character = 0 }));
    }
}

test "clamping: line and character overshoot land on the line content end" {
    const text = "ab\nchat🚀";
    var index = try LineIndex.init(testing.allocator, text);
    defer index.deinit();

    // Line overshoot clamps to the last line.
    try testing.expectEqual(@as(usize, 3), positionToByte(text, &index, .{ .line = 99, .character = 0 }));
    // Character overshoot clamps to that line's content end.
    try testing.expectEqual(@as(usize, 2), positionToByte(text, &index, .{ .line = 0, .character = 999 }));
    // Line 1 content is 6 UTF-16 units wide ("chat" + astral pair).
    try testing.expectEqual(@as(u32, 6), index.contentUtf16Length(text, 1));
    try testing.expectEqual(@as(usize, 11), positionToByte(text, &index, .{ .line = 1, .character = 999 }));
    // Byte offset overshoot clamps to the document end.
    try testing.expectEqual(Position{ .line = 1, .character = 6 }, byteToPosition(text, &index, 999));
}

test "empty text and terminator-only text" {
    var empty_index = try LineIndex.init(testing.allocator, "");
    defer empty_index.deinit();
    try testing.expectEqual(@as(usize, 1), empty_index.lineCount());
    try testing.expectEqual(Position{ .line = 0, .character = 0 }, byteToPosition("", &empty_index, 0));
    try testing.expectEqual(@as(usize, 0), positionToByte("", &empty_index, .{}));

    const text = "\r\n\r\n";
    var index = try LineIndex.init(testing.allocator, text);
    defer index.deinit();
    try testing.expectEqual(@as(usize, 3), index.lineCount());
    for (index.starts, 0..) |start, line| {
        try testing.expectEqual(@as(u32, @intCast(line)), byteToPosition(text, &index, start).line);
    }
}

test "invalid UTF-8 bytes degrade to single-unit positions without crashing" {
    // The rope never produces this; the mapping must still be total.
    const text = "a\xc3"; // truncated 2-byte sequence
    var index = try LineIndex.init(testing.allocator, text);
    defer index.deinit();
    try testing.expectEqual(Position{ .line = 0, .character = 2 }, byteToPosition(text, &index, 2));
}

test "property: byte→position→byte and position→byte→position round trips vs oracle" {
    const atoms = [_][]const u8{ "a", "b", "é", "日", "🚀", "\n", "\r\n", "\r", "" };
    var prng = std.Random.DefaultPrng.init(0x5EED_0001);
    const random = prng.random();

    for (0..64) |case| {
        // Build a random small document.
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(testing.allocator);
        const parts = random.intRangeAtMost(usize, 1, 24);
        for (0..parts) |_| {
            try doc.appendSlice(testing.allocator, atoms[random.intRangeLessThan(usize, 0, atoms.len - 1)]);
        }
        const text = doc.items;
        var index = try LineIndex.init(testing.allocator, text);
        defer index.deinit();

        // Every codepoint boundary offset round-trips exactly, except the
        // '\n' of a "\r\n" pair: both terminator bytes map to the same
        // line-end position (that IS the LSP mapping).
        var offset: usize = 0;
        while (offset <= text.len) : (offset += 1) {
            if (offset < text.len and (text[offset] & 0xC0) == 0x80) continue; // mid-codepoint
            const pos = byteToPosition(text, &index, offset);
            try testing.expectEqual(oracleByteToPosition(text, offset), pos);
            if (offset > 0 and text[offset - 1] == '\r' and offset < text.len and text[offset] == '\n') continue;
            try testing.expectEqual(offset, positionToByte(text, &index, pos));
        }

        // Mid-codepoint bytes snap to their codepoint's start position.
        offset = 0;
        while (offset < text.len) : (offset += 1) {
            const pos = byteToPosition(text, &index, offset);
            try testing.expectEqual(oracleByteToPosition(text, offset), pos);
            try testing.expectEqual(pos, byteToPosition(text, &index, positionToByte(text, &index, pos)));
        }

        // Overshooting positions clamp to a boundary and stay stable.
        try testing.expectEqual(oraclePositionToByte(text, .{ .line = 9999, .character = 3 }), positionToByte(text, &index, .{ .line = 9999, .character = 3 }));
        if (index.lineCount() > 0) {
            const last = index.lineCount() - 1;
            const wide = Position{ .line = @intCast(last), .character = 9999 };
            const wide_byte = positionToByte(text, &index, wide);
            try testing.expectEqual(wide_byte, positionToByte(text, &index, byteToPosition(text, &index, wide_byte)));
        }
        _ = case;
    }
}

test "property: terminator bytes and document end never split codepoints" {
    const atoms = [_][]const u8{ "x", "é", "🚀", "\n", "\r\n", "\r" };
    var prng = std.Random.DefaultPrng.init(0x5EED_0002);
    const random = prng.random();
    for (0..64) |_| {
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(testing.allocator);
        for (0..random.intRangeAtMost(usize, 1, 20)) |_| {
            try doc.appendSlice(testing.allocator, atoms[random.intRangeLessThan(usize, 0, atoms.len)]);
        }
        const text = doc.items;
        var index = try LineIndex.init(testing.allocator, text);
        defer index.deinit();

        // Every position the index can produce maps to a codepoint boundary.
        for (0..index.lineCount()) |line| {
            const width = index.contentUtf16Length(text, line);
            for (0..width + 2) |character| {
                const byte = positionToByte(text, &index, .{ .line = @intCast(line), .character = @intCast(character) });
                if (byte < text.len) {
                    try testing.expect((text[byte] & 0xC0) != 0x80); // not a continuation byte
                    try testing.expect(byte >= index.starts[line]);
                    try testing.expect(byte <= index.contentEnd(text, line));
                }
            }
        }
    }
}
