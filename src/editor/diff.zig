//! Streaming edit diff primitives.
//!
//! `myersChars` compares UTF-8 codepoints (never bytes) and returns coalesced
//! character runs. Callers hand it a frame arena or other bounded scratch
//! allocator; no allocation is retained by the editor frame path.

const std = @import("std");

pub const Kind = enum { equal, insert, delete };

pub const Run = struct {
    kind: Kind,
    old_start: usize,
    old_end: usize,
    new_start: usize,
    new_end: usize,
};

pub const Plan = struct {
    allocator: std.mem.Allocator,
    runs: []Run,

    pub fn deinit(self: *Plan) void {
        self.allocator.free(self.runs);
        self.* = undefined;
    }
};

pub const Anchor = struct {
    old_line: usize,
    new_line: usize,
    old_byte: usize,
    new_byte: usize,
};

/// Patience-diff anchors for complete lines in `old` and `new`. Only lines
/// unique on both sides participate, then a longest increasing subsequence of
/// their new-line positions preserves order. The caller re-diffs only the
/// gaps between these stable anchors (and may pass active-tail slices rather
/// than whole documents).
pub fn patienceAnchors(allocator: std.mem.Allocator, old: []const u8, new: []const u8) ![]Anchor {
    const old_lines = try lineRanges(allocator, old);
    defer allocator.free(old_lines);
    const new_lines = try lineRanges(allocator, new);
    defer allocator.free(new_lines);

    var candidates: std.ArrayList(Anchor) = .empty;
    defer candidates.deinit(allocator);
    for (old_lines, 0..) |old_line, old_index| {
        var old_count: usize = 0;
        for (old_lines) |other| {
            if (std.mem.eql(u8, old[old_line.start..old_line.end], old[other.start..other.end])) old_count += 1;
        }
        if (old_count != 1) continue;
        var match: ?usize = null;
        var new_count: usize = 0;
        for (new_lines, 0..) |new_line, new_index| {
            if (std.mem.eql(u8, old[old_line.start..old_line.end], new[new_line.start..new_line.end])) {
                match = new_index;
                new_count += 1;
            }
        }
        if (new_count == 1) {
            const new_index = match.?;
            try candidates.append(allocator, .{
                .old_line = old_index,
                .new_line = new_index,
                .old_byte = old_line.start,
                .new_byte = new_lines[new_index].start,
            });
        }
    }
    if (candidates.items.len == 0) return allocator.alloc(Anchor, 0);

    const lengths = try allocator.alloc(usize, candidates.items.len);
    defer allocator.free(lengths);
    const previous = try allocator.alloc(?usize, candidates.items.len);
    defer allocator.free(previous);
    var best: usize = 0;
    for (candidates.items, 0..) |candidate, i| {
        lengths[i] = 1;
        previous[i] = null;
        for (candidates.items[0..i], 0..) |prior, j| {
            if (prior.new_line < candidate.new_line and lengths[j] + 1 > lengths[i]) {
                lengths[i] = lengths[j] + 1;
                previous[i] = j;
            }
        }
        if (lengths[i] > lengths[best]) best = i;
    }

    const anchors = try allocator.alloc(Anchor, lengths[best]);
    var cursor: ?usize = best;
    var write_index = anchors.len;
    while (cursor) |index| {
        write_index -= 1;
        anchors[write_index] = candidates.items[index];
        cursor = previous[index];
    }
    return anchors;
}

const ByteRange = struct { start: usize, end: usize };

fn lineRanges(allocator: std.mem.Allocator, text: []const u8) ![]ByteRange {
    var lines: std.ArrayList(ByteRange) = .empty;
    errdefer lines.deinit(allocator);
    var start: usize = 0;
    for (text, 0..) |byte, at| {
        if (byte != '\n') continue;
        try lines.append(allocator, .{ .start = start, .end = at + 1 });
        start = at + 1;
    }
    if (start < text.len) try lines.append(allocator, .{ .start = start, .end = text.len });
    return lines.toOwnedSlice(allocator);
}

pub const max_codepoints: usize = 4096;
/// Hard upper bound on the coalesced runs one `myersChars` plan can hold:
/// the search rejects any input whose `max = n + m` exceeds `max_codepoints`,
/// and every coalesced run consumes at least one codepoint of the old or the
/// new side, so a returned plan never exceeds `n + m <= max_codepoints`
/// runs. Reserving `max_runs` slots once is therefore always sufficient; no
/// steady-frame path needs to grow the storage.
pub const max_runs: usize = max_codepoints;

/// Myers' shortest-edit-script algorithm over Unicode codepoints. The
/// returned byte ranges always land on UTF-8 boundaries. Equal, inserted and
/// deleted runs are coalesced, so animation opens one span per contiguous run
/// instead of exhausting the fixed span pool one character at a time.
pub fn myersChars(allocator: std.mem.Allocator, old: []const u8, new: []const u8) !Plan {
    if (!std.unicode.utf8ValidateSlice(old) or !std.unicode.utf8ValidateSlice(new)) {
        return error.InvalidUtf8;
    }
    const old_offsets = try codepointOffsets(allocator, old);
    defer allocator.free(old_offsets);
    const new_offsets = try codepointOffsets(allocator, new);
    defer allocator.free(new_offsets);
    const n = old_offsets.len - 1;
    const m = new_offsets.len - 1;
    const max = n + m;
    if (max > max_codepoints) return error.DiffTooLarge;

    const width = max * 2 + 3;
    const center: isize = @intCast(max + 1);
    var frontier = try allocator.alloc(isize, width);
    defer allocator.free(frontier);
    @memset(frontier, -1);
    frontier[@intCast(center + 1)] = 0;
    var trace = try allocator.alloc(isize, (max + 1) * width);
    defer allocator.free(trace);

    var distance: usize = 0;
    var found = false;
    search: while (distance <= max) : (distance += 1) {
        const d: isize = @intCast(distance);
        var k = -d;
        while (k <= d) : (k += 2) {
            const slot: usize = @intCast(center + k);
            var x: isize = if (k == -d or (k != d and frontier[slot - 1] < frontier[slot + 1]))
                frontier[slot + 1]
            else
                frontier[slot - 1] + 1;
            var y = x - k;
            while (x < @as(isize, @intCast(n)) and y < @as(isize, @intCast(m)) and
                codepointEqual(old, old_offsets, @intCast(x), new, new_offsets, @intCast(y)))
            {
                x += 1;
                y += 1;
            }
            frontier[slot] = x;
            if (x == @as(isize, @intCast(n)) and y == @as(isize, @intCast(m))) {
                @memcpy(trace[distance * width ..][0..width], frontier);
                found = true;
                break :search;
            }
        }
        @memcpy(trace[distance * width ..][0..width], frontier);
    }
    std.debug.assert(found);

    var reverse: std.ArrayList(Kind) = .empty;
    defer reverse.deinit(allocator);
    try reverse.ensureTotalCapacity(allocator, max);
    var x: isize = @intCast(n);
    var y: isize = @intCast(m);
    var d = distance;
    while (d > 0) : (d -= 1) {
        const row = trace[(d - 1) * width ..][0..width];
        const k = x - y;
        const di: isize = @intCast(d);
        const slot: usize = @intCast(center + k);
        const previous_k: isize = if (k == -di or (k != di and row[slot - 1] < row[slot + 1]))
            k + 1
        else
            k - 1;
        const previous_x = row[@intCast(center + previous_k)];
        const previous_y = previous_x - previous_k;
        while (x > previous_x and y > previous_y) {
            try reverse.append(allocator, .equal);
            x -= 1;
            y -= 1;
        }
        if (x == previous_x) {
            try reverse.append(allocator, .insert);
            y -= 1;
        } else {
            try reverse.append(allocator, .delete);
            x -= 1;
        }
    }
    while (x > 0 and y > 0) {
        try reverse.append(allocator, .equal);
        x -= 1;
        y -= 1;
    }
    while (x > 0) : (x -= 1) try reverse.append(allocator, .delete);
    while (y > 0) : (y -= 1) try reverse.append(allocator, .insert);
    std.mem.reverse(Kind, reverse.items);

    var runs: std.ArrayList(Run) = .empty;
    errdefer runs.deinit(allocator);
    try runs.ensureTotalCapacity(allocator, reverse.items.len);
    var old_cp: usize = 0;
    var new_cp: usize = 0;
    for (reverse.items) |kind| {
        const old_next = old_cp + @intFromBool(kind != .insert);
        const new_next = new_cp + @intFromBool(kind != .delete);
        const next: Run = .{
            .kind = kind,
            .old_start = old_offsets[old_cp],
            .old_end = old_offsets[old_next],
            .new_start = new_offsets[new_cp],
            .new_end = new_offsets[new_next],
        };
        if (runs.items.len > 0 and runs.items[runs.items.len - 1].kind == kind) {
            runs.items[runs.items.len - 1].old_end = next.old_end;
            runs.items[runs.items.len - 1].new_end = next.new_end;
        } else {
            try runs.append(allocator, next);
        }
        old_cp = old_next;
        new_cp = new_next;
    }
    return .{ .allocator = allocator, .runs = try runs.toOwnedSlice(allocator) };
}

fn codepointOffsets(allocator: std.mem.Allocator, text: []const u8) ![]usize {
    var offsets: std.ArrayList(usize) = .empty;
    errdefer offsets.deinit(allocator);
    try offsets.ensureTotalCapacity(allocator, text.len + 1);
    var at: usize = 0;
    while (at < text.len) {
        try offsets.append(allocator, at);
        at += std.unicode.utf8ByteSequenceLength(text[at]) catch unreachable;
    }
    try offsets.append(allocator, text.len);
    return offsets.toOwnedSlice(allocator);
}

fn codepointEqual(
    old: []const u8,
    old_offsets: []const usize,
    old_cp: usize,
    new: []const u8,
    new_offsets: []const usize,
    new_cp: usize,
) bool {
    return std.mem.eql(
        u8,
        old[old_offsets[old_cp]..old_offsets[old_cp + 1]],
        new[new_offsets[new_cp]..new_offsets[new_cp + 1]],
    );
}

const testing = std.testing;

test "Myers character diff coalesces observable insert delete and equal runs" {
    var plan = try myersChars(testing.allocator, "return left + right;", "return left - value;");
    defer plan.deinit();

    var inserted = false;
    var deleted = false;
    var rebuilt_old: std.ArrayList(u8) = .empty;
    defer rebuilt_old.deinit(testing.allocator);
    var rebuilt_new: std.ArrayList(u8) = .empty;
    defer rebuilt_new.deinit(testing.allocator);
    for (plan.runs) |run| {
        inserted = inserted or run.kind == .insert;
        deleted = deleted or run.kind == .delete;
        if (run.kind != .insert) try rebuilt_old.appendSlice(testing.allocator, "return left + right;"[run.old_start..run.old_end]);
        if (run.kind != .delete) try rebuilt_new.appendSlice(testing.allocator, "return left - value;"[run.new_start..run.new_end]);
    }
    try testing.expect(inserted and deleted);
    try testing.expectEqualStrings("return left + right;", rebuilt_old.items);
    try testing.expectEqualStrings("return left - value;", rebuilt_new.items);
}

test "Myers character diff keeps UTF-8 ranges on codepoint boundaries" {
    var plan = try myersChars(testing.allocator, "a日b", "a語b");
    defer plan.deinit();
    for (plan.runs) |run| {
        try testing.expect(run.old_start == 0 or run.old_start == "a日b".len or ("a日b"[run.old_start] & 0xC0) != 0x80);
        try testing.expect(run.new_start == 0 or run.new_start == "a語b".len or ("a語b"[run.new_start] & 0xC0) != 0x80);
    }
}

test "patience anchors keep committed lines stable while the active tail revises" {
    const old = "header\nstable one\nstable two\nwrong tail\n";
    const new = "header\nstable one\nstable two\nright tail\n";
    const anchors = try patienceAnchors(testing.allocator, old, new);
    defer testing.allocator.free(anchors);
    try testing.expectEqual(@as(usize, 3), anchors.len);
    try testing.expectEqualStrings(
        "stable two\n",
        old[anchors[2].old_byte .. anchors[2].old_byte + "stable two\n".len],
    );
    try testing.expect(anchors[2].old_byte < std.mem.indexOf(u8, old, "wrong").?);
    try testing.expect(anchors[2].new_byte < std.mem.indexOf(u8, new, "right").?);
}
