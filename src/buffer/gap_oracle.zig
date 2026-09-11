//! Naive gap-buffer oracle for the persistent rope. Test-only reference
//! implementation used by the fuzz tests in rope.zig: same mutating/reading
//! semantics (insert/delete/length/lineCount/bytes plus anchors with the
//! identical shift rules) over a plain growable byte array and a flat anchor
//! list. Deliberately unoptimized — every op may allocate — because that is
//! the oracle's value. Range/Gravity/Anchor types are shared with rope.zig so
//! both implementations accept identical arguments.

const std = @import("std");
const rope = @import("rope.zig");

pub const GapOracle = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    anchors: std.ArrayList(AnchorEntry) = .empty,
    next_anchor_id: u32 = 1,

    const AnchorEntry = struct {
        id: u32,
        gravity: rope.Gravity,
        offset: usize,
    };

    pub fn init(allocator: std.mem.Allocator) GapOracle {
        return .{ .gpa = allocator };
    }

    pub fn deinit(self: *GapOracle) void {
        self.buf.deinit(self.gpa);
        self.anchors.deinit(self.gpa);
        self.* = undefined;
    }

    /// Same contract as Rope.insert: OutOfBounds for at > length,
    /// InvalidUtf8 for non-UTF-8 text, empty insert is a no-op.
    pub fn insert(self: *GapOracle, at: usize, text: []const u8) !void {
        if (at > self.buf.items.len) return error.OutOfBounds;
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        if (text.len == 0) return;
        try self.buf.insertSlice(self.gpa, at, text);
        self.shiftAnchorsInsert(at, text.len);
    }

    /// Same contract as Rope.delete, including rope-level codepoint
    /// splitting: raw bytes are removed without alignment checks.
    pub fn delete(self: *GapOracle, range: rope.Range) !void {
        const len = self.buf.items.len;
        if (range.start > range.end or range.end > len) return error.OutOfBounds;
        if (range.start == range.end) return;
        const n = range.end - range.start;
        std.mem.copyForwards(u8, self.buf.items[range.start..], self.buf.items[range.end..]);
        self.buf.shrinkRetainingCapacity(len - n);
        self.shiftAnchorsDelete(range.start, range.end);
    }

    pub fn length(self: *const GapOracle) usize {
        return self.buf.items.len;
    }

    pub fn lineCount(self: *const GapOracle) usize {
        return std.mem.countScalar(u8, self.buf.items, '\n') + 1;
    }

    /// Fresh copy of the whole content; caller frees.
    pub fn bytes(self: *const GapOracle, allocator: std.mem.Allocator) ![]u8 {
        return allocator.dupe(u8, self.buf.items);
    }

    /// Deep copy of buffer and anchor table, mirroring Rope.snapshot for
    /// snapshot-comparison in the fuzz tests.
    pub fn snapshot(self: *const GapOracle) GapOracle {
        var snap = self.*;
        snap.buf = self.buf.clone(self.gpa) catch @panic("out of memory cloning oracle buffer");
        snap.anchors = self.anchors.clone(self.gpa) catch @panic("out of memory cloning oracle anchor table");
        return snap;
    }

    pub fn createAnchor(self: *GapOracle, offset: usize, gravity: rope.Gravity) !rope.Rope.Anchor {
        if (offset > self.buf.items.len) return error.OutOfBounds;
        const id = self.next_anchor_id;
        self.next_anchor_id += 1;
        self.anchors.append(self.gpa, .{ .id = id, .gravity = gravity, .offset = offset }) catch |err| {
            self.next_anchor_id -= 1;
            return err;
        };
        return .{ .id = id, .gravity = gravity };
    }

    pub fn anchorOffset(self: *const GapOracle, anchor: rope.Rope.Anchor) usize {
        var result: usize = 0;
        var found = false;
        for (self.anchors.items) |entry| {
            if (entry.id == anchor.id) {
                result = entry.offset;
                found = true;
            }
        }
        std.debug.assert(found);
        return result;
    }

    pub fn moveAnchor(self: *GapOracle, anchor: rope.Rope.Anchor, new_offset: usize) !void {
        if (new_offset > self.buf.items.len) return error.OutOfBounds;
        for (self.anchors.items) |*entry| {
            if (entry.id == anchor.id) {
                entry.offset = new_offset;
                return;
            }
        }
        unreachable;
    }

    pub fn destroyAnchor(self: *GapOracle, anchor: rope.Rope.Anchor) void {
        for (self.anchors.items, 0..) |entry, i| {
            if (entry.id == anchor.id) {
                _ = self.anchors.swapRemove(i);
                return;
            }
        }
        unreachable;
    }

    /// Shift rules for insert of `n` bytes at `at`:
    ///   offset <  at: unchanged
    ///   offset >  at: offset += n
    ///   offset == at: gravity.left stays; gravity.right += n
    fn shiftAnchorsInsert(self: *GapOracle, at: usize, n: usize) void {
        for (self.anchors.items) |*entry| {
            if (entry.offset > at) {
                entry.offset += n;
            } else if (entry.offset == at and entry.gravity == .right) {
                entry.offset += n;
            }
        }
    }

    /// Shift rules for delete of [s, e) (n = e - s):
    ///   offset <= s:    unchanged
    ///   offset >= e:    offset -= n   (offset == e lands at s)
    ///   s < offset < e: clamp to s
    fn shiftAnchorsDelete(self: *GapOracle, s: usize, e: usize) void {
        const n = e - s;
        for (self.anchors.items) |*entry| {
            if (entry.offset >= e) {
                entry.offset -= n;
            } else if (entry.offset > s) {
                entry.offset = s;
            }
        }
    }
};
