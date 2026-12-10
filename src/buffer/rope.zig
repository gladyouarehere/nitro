//! Persistent sum-tree rope with O(1) snapshots and byte-offset anchors.
//!
//! Structure: immutable, refcounted nodes. Leaves hold at most
//! `max_leaf_bytes` bytes; internal nodes hold at most `max_children`
//! children and carry the subtree summary `{bytes, newlines}`. Every edit
//! path-copies (persistent, never mutates a shared node), so a `snapshot()`
//! is O(1) — a refcount bump plus an anchor-table copy — and old versions
//! stay valid until dropped.
//!
//! Complexity: byte offsets resolve to positions via subtree byte weights in
//! O(depth); insert/delete/anchor ops never scan full content. `slice()` and
//! `bytes()` are the only O(n) paths. Anchor shifts are O(A) per edit.
//!
//! Ownership: every `*Node` held is a +1 reference, released via
//! `releaseNode` or transferred to a new parent node. `deinit` releases the
//! rope's root reference and frees its anchor table. `Rope` is a value type
//! sharing persistent nodes — use `snapshot()` to copy one; a naive struct
//! copy of a live rope double-frees on `deinit`.

const std = @import("std");
const gap_oracle = @import("gap_oracle.zig");

const Allocator = std.mem.Allocator;

/// Byte range [start, end), with start <= end.
pub const Range = struct { start: usize, end: usize };

/// Anchor gravity at its byte offset.
pub const Gravity = enum { left, right };

const max_leaf_bytes = 512;
const max_children = 16;

const Node = struct {
    refs: u32,
    bytes: usize,
    newlines: usize,
    data: Data,

    const Data = union(enum) {
        leaf: []u8,
        internal: []*Node,
    };
};

fn retainNode(node: *Node) void {
    node.refs += 1;
}

fn releaseNode(gpa: std.mem.Allocator, node: *Node) void {
    node.refs -= 1;
    if (node.refs != 0) return;
    switch (node.data) {
        .leaf => |buf| gpa.free(buf),
        .internal => |children| {
            for (children) |child| releaseNode(gpa, child);
            gpa.free(children);
        },
    }
    gpa.destroy(node);
}

/// Takes ownership of `buf` (also on error).
fn newLeaf(gpa: std.mem.Allocator, buf: []u8) Allocator.Error!*Node {
    const node = gpa.create(Node) catch |err| {
        gpa.free(buf);
        return err;
    };
    node.* = .{
        .refs = 1,
        .bytes = buf.len,
        .newlines = std.mem.countScalar(u8, buf, '\n'),
        .data = .{ .leaf = buf },
    };
    return node;
}

/// Retains each child; the slice itself is copied. On failure nothing is
/// retained, so the caller keeps its references and must release them.
fn makeInternal(gpa: std.mem.Allocator, children: []const *Node) Allocator.Error!*Node {
    var bytes: usize = 0;
    var newlines: usize = 0;
    for (children) |child| {
        bytes += child.bytes;
        newlines += child.newlines;
    }
    const copy = try gpa.alloc(*Node, children.len);
    @memcpy(copy, children);
    const node = gpa.create(Node) catch |err| {
        gpa.free(copy);
        return err;
    };
    for (copy) |child| retainNode(child);
    node.* = .{
        .refs = 1,
        .bytes = bytes,
        .newlines = newlines,
        .data = .{ .internal = copy },
    };
    return node;
}

/// Builds a balanced internal tree over `nodes`. Takes +1 references for the
/// nodes it places into the tree; the caller keeps its own.
fn buildBalanced(gpa: std.mem.Allocator, nodes: []const *Node) Allocator.Error!?*Node {
    if (nodes.len == 0) return null;
    if (nodes.len == 1) {
        retainNode(nodes[0]);
        return nodes[0];
    }
    if (nodes.len <= max_children) return try makeInternal(gpa, nodes);
    var groups: std.ArrayList(*Node) = .empty;
    defer {
        for (groups.items) |group| releaseNode(gpa, group);
        groups.deinit(gpa);
    }
    var i: usize = 0;
    while (i < nodes.len) : (i += max_children) {
        const end = @min(i + max_children, nodes.len);
        const group = try buildBalanced(gpa, nodes[i..end]);
        groups.append(gpa, group.?) catch |err| {
            releaseNode(gpa, group.?);
            return err;
        };
    }
    return try makeInternal(gpa, groups.items);
}

/// Chunks `data` into fresh leaves of at most `max_leaf_bytes` bytes and
/// balances them. `data` is borrowed.
fn buildChunked(gpa: std.mem.Allocator, data: []const u8) Allocator.Error!?*Node {
    if (data.len == 0) return null;
    var chunks: std.ArrayList(*Node) = .empty;
    defer {
        for (chunks.items) |chunk| releaseNode(gpa, chunk);
        chunks.deinit(gpa);
    }
    var pos: usize = 0;
    while (pos < data.len) {
        const len = @min(max_leaf_bytes, data.len - pos);
        const buf = try gpa.alloc(u8, len);
        @memcpy(buf, data[pos..][0..len]);
        const leaf = try newLeaf(gpa, buf); // owns `buf`, frees it on error
        chunks.append(gpa, leaf) catch |err| {
            releaseNode(gpa, leaf);
            return err;
        };
        pos += len;
    }
    return try buildBalanced(gpa, chunks.items);
}

/// Returns the new subtree with `text` inserted at `at`. The result owns its
/// children; the caller keeps its reference to `node_opt`.
fn insertNode(gpa: std.mem.Allocator, node_opt: ?*Node, at: usize, text: []const u8) Allocator.Error!?*Node {
    const node = node_opt orelse return try buildChunked(gpa, text);
    switch (node.data) {
        .leaf => |old| {
            const combined = try gpa.alloc(u8, old.len + text.len);
            defer gpa.free(combined);
            @memcpy(combined[0..at], old[0..at]);
            @memcpy(combined[at..][0..text.len], text);
            @memcpy(combined[at + text.len ..], old[at..]);
            return try buildChunked(gpa, combined);
        },
        .internal => |children| {
            var off: usize = 0;
            var idx: usize = children.len - 1;
            var found = false;
            for (children, 0..) |child, j| {
                if (at < off + child.bytes) {
                    idx = j;
                    found = true;
                    break;
                }
                off += child.bytes;
            }
            // `at == length` (append): the loop consumed every child, so
            // `off` is the total; the insert belongs at the END of the last
            // child, i.e. at `last.bytes` within it — not at its start.
            if (!found) off -= children[idx].bytes;
            const child_new = try insertNode(gpa, children[idx], at - off, text);
            var kids: std.ArrayList(*Node) = .empty;
            defer {
                for (kids.items) |kid| releaseNode(gpa, kid);
                kids.deinit(gpa);
            }
            for (children, 0..) |child, j| {
                if (j == idx) {
                    if (child_new) |replaced| {
                        kids.append(gpa, replaced) catch |err| {
                            releaseNode(gpa, replaced);
                            return err;
                        };
                    }
                } else {
                    retainNode(child);
                    kids.append(gpa, child) catch |err| {
                        releaseNode(gpa, child);
                        return err;
                    };
                }
            }
            return switch (kids.items.len) {
                0 => null,
                1 => blk: {
                    retainNode(kids.items[0]);
                    break :blk kids.items[0];
                },
                else => try makeInternal(gpa, kids.items),
            };
        },
    }
}

/// Returns the new subtree with [start, end) removed. The result owns its
/// children; the caller keeps its reference to `node`.
fn deleteNode(gpa: std.mem.Allocator, node: *Node, start: usize, end: usize) Allocator.Error!?*Node {
    switch (node.data) {
        .leaf => |old| {
            const new_len = old.len - (end - start);
            if (new_len == 0) return null;
            const buf = try gpa.alloc(u8, new_len);
            @memcpy(buf[0..start], old[0..start]);
            @memcpy(buf[start..], old[end..]);
            return try newLeaf(gpa, buf); // owns `buf`, frees it on error
        },
        .internal => |children| {
            var kids: std.ArrayList(*Node) = .empty;
            defer {
                for (kids.items) |kid| releaseNode(gpa, kid);
                kids.deinit(gpa);
            }
            var off: usize = 0;
            for (children) |child| {
                const child_start = off;
                off += child.bytes;
                const child_end = off;
                if (child_end <= start or child_start >= end) {
                    retainNode(child);
                    kids.append(gpa, child) catch |err| {
                        releaseNode(gpa, child);
                        return err;
                    };
                    continue;
                }
                const local_start = if (start > child_start) start - child_start else 0;
                const local_end = @min(end, child_end) - child_start;
                const replaced = try deleteNode(gpa, child, local_start, local_end);
                if (replaced) |kept| {
                    kids.append(gpa, kept) catch |err| {
                        releaseNode(gpa, kept);
                        return err;
                    };
                }
            }
            return switch (kids.items.len) {
                0 => null,
                1 => blk: {
                    retainNode(kids.items[0]);
                    break :blk kids.items[0];
                },
                else => try makeInternal(gpa, kids.items),
            };
        },
    }
}

/// Appends the bytes of [start, end) to `out` in order.
fn collect(node: *const Node, gpa: std.mem.Allocator, start: usize, end: usize, out: *std.ArrayList(u8)) Allocator.Error!void {
    switch (node.data) {
        .leaf => |buf| try out.appendSlice(gpa, buf[start..end]),
        .internal => |children| {
            var off: usize = 0;
            for (children) |child| {
                const child_start = off;
                off += child.bytes;
                const child_end = off;
                if (child_end > start and child_start < end) {
                    const local_start = if (start > child_start) start - child_start else 0;
                    const local_end = @min(end, child_end) - child_start;
                    try collect(child, gpa, local_start, local_end, out);
                }
            }
        },
    }
}

fn matches(node: *const Node, start: usize, expected: []const u8) bool {
    switch (node.data) {
        .leaf => |buf| return std.mem.eql(u8, buf[start..][0..expected.len], expected),
        .internal => |children| {
            var skip = start;
            var remaining = expected;
            for (children) |child| {
                if (skip >= child.bytes) {
                    skip -= child.bytes;
                    continue;
                }
                const count = @min(remaining.len, child.bytes - skip);
                if (!matches(child, skip, remaining[0..count])) return false;
                remaining = remaining[count..];
                if (remaining.len == 0) return true;
                skip = 0;
            }
            unreachable;
        },
    }
}

fn countNodes(node: *const Node) usize {
    switch (node.data) {
        .leaf => return 1,
        .internal => |children| {
            var n: usize = 1;
            for (children) |child| n += countNodes(child);
            return n;
        },
    }
}

const AnchorEntry = struct {
    id: u32,
    gravity: Gravity,
    offset: usize,
};

pub const Rope = struct {
    gpa: std.mem.Allocator,
    root: ?*Node,
    anchors: std.ArrayList(AnchorEntry) = .empty,
    next_anchor_id: u32 = 1,

    /// Anchor handle: id is unique within the rope that created it and stays
    /// valid across snapshots of that rope.
    pub const Anchor = struct { id: u32, gravity: Gravity };

    pub fn init(allocator: std.mem.Allocator) Rope {
        return .{ .gpa = allocator, .root = null };
    }

    pub fn deinit(self: *Rope) void {
        if (self.root) |root| releaseNode(self.gpa, root);
        self.anchors.deinit(self.gpa);
        self.* = undefined;
    }

    /// Validated UTF-8 insert at byte offset; appends when at == length.
    ///
    /// Anchor shifts: anchor offset < at is unchanged; > at moves by
    /// text.len; == at stays for gravity.left and moves by text.len for
    /// gravity.right. Inserting "" is a successful no-op. The insert may
    /// split codepoints at chunk boundaries internally; content stays valid
    /// UTF-8 overall.
    pub fn insert(self: *Rope, at: usize, text: []const u8) !void {
        if (at > self.length()) return error.OutOfBounds;
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        if (text.len == 0) return;
        const new_root = try insertNode(self.gpa, self.root, at, text);
        if (self.root) |old| releaseNode(self.gpa, old);
        self.root = new_root;
        self.shiftAnchorsInsert(at, text.len);
    }

    /// Deletes [range.start, range.end).
    ///
    /// Anchor shifts with n = range.end - range.start: offset <= start is
    /// unchanged; >= end moves left by n (offset == end lands at start);
    /// start < offset < end clamps to start. Deleting empty range is a
    /// successful no-op. Rope-level deletion may split a codepoint — callers
    /// keep character alignment; the resulting bytes are served as-is.
    pub fn delete(self: *Rope, range: Range) !void {
        const len = self.length();
        if (range.start > range.end or range.end > len) return error.OutOfBounds;
        if (range.start == range.end) return;
        const new_root = try deleteNode(self.gpa, self.root.?, range.start, range.end);
        if (self.root) |old| releaseNode(self.gpa, old);
        self.root = new_root;
        self.shiftAnchorsDelete(range.start, range.end);
    }

    /// Content length in bytes.
    pub fn length(self: *const Rope) usize {
        return if (self.root) |root| root.bytes else 0;
    }

    /// Newline count + 1; at least 1 even for an empty rope.
    pub fn lineCount(self: *const Rope) usize {
        const newlines = if (self.root) |root| root.newlines else 0;
        return newlines + 1;
    }

    /// Fresh copy of [range.start, range.end); caller frees.
    pub fn slice(self: *const Rope, allocator: std.mem.Allocator, range: Range) ![]u8 {
        if (range.start > range.end or range.end > self.length()) return error.OutOfBounds;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.ensureTotalCapacity(allocator, range.end - range.start);
        if (self.root) |root| try collect(root, allocator, range.start, range.end, &out);
        return out.toOwnedSlice(allocator);
    }

    /// Fresh copy of the whole content; caller frees.
    pub fn bytes(self: *const Rope, allocator: std.mem.Allocator) ![]u8 {
        return self.slice(allocator, .{ .start = 0, .end = self.length() });
    }

    /// Compares a byte range in place, including ranges spanning leaves.
    pub fn matchesAt(self: *const Rope, start: usize, expected: []const u8) bool {
        const len = self.length();
        if (start > len or expected.len > len - start) return false;
        if (expected.len == 0) return true;
        return matches(self.root.?, start, expected);
    }

    /// O(1): value copy sharing all nodes; refcounts bumped. The snapshot
    /// owns a copy of the anchor table, so anchors on the original and the
    /// snapshot evolve independently after the copy. Independent of the
    /// original: mutate either freely. Drop it with deinit().
    pub fn snapshot(self: *const Rope) Rope {
        var snap = self.*;
        if (self.root) |root| retainNode(root);
        snap.anchors = self.anchors.clone(snap.gpa) catch @panic("out of memory cloning rope anchor table");
        return snap;
    }

    /// O(1), allocation-free snapshot of content only. The immutable root is
    /// retained, while the anchor table is deliberately left empty.
    ///
    /// Node refcounts are non-atomic: both this retain and the matching
    /// `deinit()` must run on the rope's owner thread. Between those calls, a
    /// worker may safely perform const, read-only traversal or materialize
    /// bytes, but must not mutate, retain, release, snapshot, or deinitialize
    /// this value.
    pub fn contentSnapshot(self: *const Rope) Rope {
        if (self.root) |root| retainNode(root);
        return .{
            .gpa = self.gpa,
            .root = self.root,
            .anchors = .empty,
        };
    }

    /// Number of tree nodes currently reachable from this rope (debug/stat
    /// helper for the node-accounting checks in GOAL.md risk #2).
    pub fn nodeCount(self: *const Rope) usize {
        return if (self.root) |root| countNodes(root) else 0;
    }

    /// Creates an anchor at `offset` (<= length). The anchor does not move
    /// on its own; see insert/delete for the shift rules.
    pub fn createAnchor(self: *Rope, offset: usize, gravity: Gravity) !Anchor {
        if (offset > self.length()) return error.OutOfBounds;
        const id = self.next_anchor_id;
        self.next_anchor_id += 1;
        self.anchors.append(self.gpa, .{ .id = id, .gravity = gravity, .offset = offset }) catch |err| {
            self.next_anchor_id -= 1;
            return err;
        };
        return .{ .id = id, .gravity = gravity };
    }

    /// Current byte offset of `anchor`. Asserts the anchor exists on this
    /// rope.
    pub fn anchorOffset(self: *const Rope, anchor: Anchor) usize {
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

    /// Moves `anchor` to `new_offset` (<= length), keeping its gravity.
    /// Asserts the anchor exists on this rope.
    pub fn moveAnchor(self: *Rope, anchor: Anchor, new_offset: usize) !void {
        if (new_offset > self.length()) return error.OutOfBounds;
        for (self.anchors.items) |*entry| {
            if (entry.id == anchor.id) {
                entry.offset = new_offset;
                return;
            }
        }
        unreachable;
    }

    /// Removes `anchor` from this rope's table. Asserts the anchor exists.
    pub fn destroyAnchor(self: *Rope, anchor: Anchor) void {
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
    fn shiftAnchorsInsert(self: *Rope, at: usize, n: usize) void {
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
    fn shiftAnchorsDelete(self: *Rope, s: usize, e: usize) void {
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

const AnchorPair = struct {
    rope_anchor: Rope.Anchor,
    oracle_anchor: Rope.Anchor, // GapOracle shares the rope anchor type
};

/// Deterministic random text: concatenation of 0..8 pool fragments (mixing
/// ASCII, 2/3/4-byte UTF-8, and '\n'), written into `buf`.
fn randomText(rnd: std.Random, buf: []u8, pool: []const []const u8) []const u8 {
    var i: usize = 0;
    const frag_count = rnd.uintAtMost(usize, 8);
    for (0..frag_count) |_| {
        const frag = pool[rnd.uintLessThan(usize, pool.len)];
        if (i + frag.len > buf.len) break;
        @memcpy(buf[i..][0..frag.len], frag);
        i += frag.len;
    }
    return buf[0..i];
}

test "insert: append, prepend, middle" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try r.insert(0, "hello");
    try r.insert(5, " world");
    try r.insert(0, "say ");
    try r.insert(4, ",");
    try std.testing.expectEqual(@as(usize, 16), r.length());
    try std.testing.expectEqual(@as(usize, 1), r.lineCount());
    const got = try r.bytes(a);
    defer a.free(got);
    try std.testing.expectEqualStrings("say ,hello world", got);
}

test "insert: empty text is a no-op, bounds checked first" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try r.insert(0, "hi");
    try r.insert(2, "");
    try std.testing.expectEqual(@as(usize, 2), r.length());
    try std.testing.expectError(error.OutOfBounds, r.insert(3, ""));
    try std.testing.expectError(error.OutOfBounds, r.insert(3, "x"));
    const got = try r.bytes(a);
    defer a.free(got);
    try std.testing.expectEqualStrings("hi", got);
}

test "insert: rejects invalid UTF-8" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try std.testing.expectError(error.InvalidUtf8, r.insert(0, "\xff"));
    try std.testing.expectError(error.InvalidUtf8, r.insert(0, "abc\xe2\x82")); // truncated 3-byte
    try std.testing.expectError(error.InvalidUtf8, r.insert(0, "\x80")); // stray continuation
    try std.testing.expectEqual(@as(usize, 0), r.length());
}

test "insert: large text builds chunked leaves" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    const big = try a.alloc(u8, 10_000);
    defer a.free(big);
    for (big, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
    try r.insert(0, big);
    try std.testing.expectEqual(@as(usize, 10_000), r.length());
    const got = try r.bytes(a);
    defer a.free(got);
    try std.testing.expectEqualSlices(u8, big, got);
    // Middle insert into the chunked tree.
    try r.insert(5000, "MIDDLE");
    // Delete spanning many chunks: [100, 9000) of big[0..5000] ++ "MIDDLE" ++ big[5000..].
    try r.delete(.{ .start = 100, .end = 9000 });
    try std.testing.expectEqual(@as(usize, 1106), r.length());
    const expected = try a.alloc(u8, 1106);
    defer a.free(expected);
    @memcpy(expected[0..100], big[0..100]);
    // content2 index 9000 maps to big index 8994 (5000 bytes of big + 6 of "MIDDLE" removed).
    @memcpy(expected[100..], big[8994..10000]);
    const got_after = try r.bytes(a);
    defer a.free(got_after);
    try std.testing.expectEqualSlices(u8, expected, got_after);
}

test "delete: start, middle, end, and empty rope" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try r.insert(0, "hello world");
    try r.delete(.{ .start = 0, .end = 6 }); // start: "world"
    try r.delete(.{ .start = 4, .end = 5 }); // end: "worl"
    try r.delete(.{ .start = 1, .end = 3 }); // middle: "wl"
    const got = try r.bytes(a);
    defer a.free(got);
    try std.testing.expectEqualStrings("wl", got);
    try r.delete(.{ .start = 0, .end = 0 }); // empty range no-op
    try r.delete(.{ .start = 0, .end = 2 }); // everything
    try std.testing.expectEqual(@as(usize, 0), r.length());
    try std.testing.expectEqual(@as(usize, 1), r.lineCount());
    try std.testing.expectError(error.OutOfBounds, r.delete(.{ .start = 1, .end = 1 }));
}

test "delete: bounds errors" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try r.insert(0, "hello");
    try std.testing.expectError(error.OutOfBounds, r.delete(.{ .start = 3, .end = 2 }));
    try std.testing.expectError(error.OutOfBounds, r.delete(.{ .start = 0, .end = 6 }));
    try std.testing.expectError(error.OutOfBounds, r.delete(.{ .start = 6, .end = 6 }));
}

test "delete: may split a codepoint at rope level" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try r.insert(0, "h\xc3\xa9llo"); // h é l l o
    try r.delete(.{ .start = 1, .end = 2 }); // removes é's lead byte only
    try std.testing.expectEqual(@as(usize, 5), r.length());
    const got = try r.bytes(a);
    defer a.free(got);
    try std.testing.expectEqualStrings("h\xa9llo", got);
}

test "lineCount: empty, single, multi-line, trailing newline" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 1), r.lineCount()); // empty rope
    try r.insert(0, "abc");
    try std.testing.expectEqual(@as(usize, 1), r.lineCount());
    try r.insert(3, "\n");
    try std.testing.expectEqual(@as(usize, 2), r.lineCount()); // trailing newline
    try r.insert(3, "x\ny\n");
    try std.testing.expectEqual(@as(usize, 4), r.lineCount());
    // Removing one of the newlines drops the count by one.
    try r.delete(.{ .start = 4, .end = 5 });
    try std.testing.expectEqual(@as(usize, 3), r.lineCount());
}

test "slice: ranges and errors" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try r.insert(0, "hello\nworld");
    try std.testing.expectError(error.OutOfBounds, r.slice(a, .{ .start = 6, .end = 5 }));
    try std.testing.expectError(error.OutOfBounds, r.slice(a, .{ .start = 0, .end = 12 }));
    const head = try r.slice(a, .{ .start = 0, .end = 5 });
    defer a.free(head);
    try std.testing.expectEqualStrings("hello", head);
    const tail = try r.slice(a, .{ .start = 6, .end = 11 });
    defer a.free(tail);
    try std.testing.expectEqualStrings("world", tail);
    const empty = try r.slice(a, .{ .start = 3, .end = 3 });
    defer a.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    const whole = try r.bytes(a);
    defer a.free(whole);
    try std.testing.expectEqualStrings("hello\nworld", whole);
}

test "anchor shift matrix: insert" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try r.insert(0, "0123456789");
    const at_left = try r.createAnchor(2, .left);
    const at_right = try r.createAnchor(2, .right);
    const after = try r.createAnchor(4, .left);
    const before = try r.createAnchor(1, .left);
    defer {
        r.destroyAnchor(at_left);
        r.destroyAnchor(at_right);
        r.destroyAnchor(after);
        r.destroyAnchor(before);
    }
    try r.insert(2, "XY");
    try std.testing.expectEqual(@as(usize, 2), r.anchorOffset(at_left)); // == at, left: stays
    try std.testing.expectEqual(@as(usize, 4), r.anchorOffset(at_right)); // == at, right: += n
    try std.testing.expectEqual(@as(usize, 6), r.anchorOffset(after)); // > at: += n
    try std.testing.expectEqual(@as(usize, 1), r.anchorOffset(before)); // < at: unchanged
}

test "anchor shift matrix: delete" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try r.insert(0, "0123456789");
    const before = try r.createAnchor(1, .left); // <= s: unchanged
    const at_start = try r.createAnchor(2, .right); // == s: unchanged
    const inside = try r.createAnchor(3, .right); // s < offset < e: clamp to s
    const at_end = try r.createAnchor(5, .left); // == e: lands at s
    const beyond = try r.createAnchor(7, .left); // >= e: -= n
    defer {
        r.destroyAnchor(before);
        r.destroyAnchor(at_start);
        r.destroyAnchor(inside);
        r.destroyAnchor(at_end);
        r.destroyAnchor(beyond);
    }
    try r.delete(.{ .start = 2, .end = 5 }); // n = 3
    try std.testing.expectEqual(@as(usize, 1), r.anchorOffset(before));
    try std.testing.expectEqual(@as(usize, 2), r.anchorOffset(at_start));
    try std.testing.expectEqual(@as(usize, 2), r.anchorOffset(inside));
    try std.testing.expectEqual(@as(usize, 2), r.anchorOffset(at_end));
    try std.testing.expectEqual(@as(usize, 4), r.anchorOffset(beyond));
}

test "anchor: create/move/destroy and validation" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    const anchor = try r.createAnchor(0, .left);
    try r.insert(0, "hello");
    try std.testing.expectEqual(@as(usize, 0), r.anchorOffset(anchor));
    try r.moveAnchor(anchor, 5);
    try std.testing.expectEqual(@as(usize, 5), r.anchorOffset(anchor));
    try std.testing.expectError(error.OutOfBounds, r.createAnchor(6, .left));
    try std.testing.expectError(error.OutOfBounds, r.moveAnchor(anchor, 6));
    r.destroyAnchor(anchor);
    const second = try r.createAnchor(3, .right); // ids keep advancing after destroy
    try std.testing.expect(second.id != anchor.id);
    r.destroyAnchor(second);
}

test "snapshot: original mutations do not leak into snapshot" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try r.insert(0, "hello");
    var s1 = r.snapshot();
    defer s1.deinit();
    try r.insert(5, " world");
    const s1_bytes = try s1.bytes(a);
    defer a.free(s1_bytes);
    try std.testing.expectEqualStrings("hello", s1_bytes);
    const r_bytes = try r.bytes(a);
    defer a.free(r_bytes);
    try std.testing.expectEqualStrings("hello world", r_bytes);
}

test "snapshot: independently mutable, snapshot-of-snapshot" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try r.insert(0, "hello");
    var s1 = r.snapshot();
    defer s1.deinit();
    try s1.insert(0, "S");
    var s2 = s1.snapshot();
    defer s2.deinit();
    try s1.delete(.{ .start = 0, .end = 1 });
    try s2.insert(s2.length(), "!");
    const s1_bytes = try s1.bytes(a);
    defer a.free(s1_bytes);
    try std.testing.expectEqualStrings("hello", s1_bytes);
    const s2_bytes = try s2.bytes(a);
    defer a.free(s2_bytes);
    try std.testing.expectEqualStrings("Shello!", s2_bytes);
    const r_bytes = try r.bytes(a);
    defer a.free(r_bytes);
    try std.testing.expectEqualStrings("hello", r_bytes);
}

test "snapshot: anchor table is per-rope" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    try r.insert(0, "hello");
    const anchor = try r.createAnchor(5, .right);
    var s = r.snapshot();
    defer s.deinit();
    try r.moveAnchor(anchor, 0);
    try std.testing.expectEqual(@as(usize, 0), r.anchorOffset(anchor));
    try std.testing.expectEqual(@as(usize, 5), s.anchorOffset(anchor)); // snapshot's copy unmoved
    r.destroyAnchor(anchor);
    try std.testing.expectEqual(@as(usize, 5), s.anchorOffset(anchor)); // still lives in snapshot
}

test "content snapshot pins byte-exact content without anchors across source edits" {
    const a = std.testing.allocator;
    var source = Rope.init(a);
    defer source.deinit();

    var original: [max_leaf_bytes + 37]u8 = undefined;
    for (&original, 0..) |*byte, i| {
        byte.* = 'a' + @as(u8, @intCast(i % 26));
    }
    original[17] = 0;
    original[max_leaf_bytes + 3] = '\n';

    try source.insert(0, &original);
    _ = try source.createAnchor(17, .right);

    var saved = source.contentSnapshot();
    defer saved.deinit();
    try std.testing.expectEqual(@as(usize, 0), saved.anchors.items.len);

    try source.delete(.{ .start = 8, .end = 29 });
    try source.insert(source.length(), "source changed");
    try std.testing.expect(source.length() != saved.length());

    const saved_bytes = try saved.bytes(a);
    defer a.free(saved_bytes);
    try std.testing.expectEqualSlices(u8, &original, saved_bytes);
}

test "content snapshot creation performs no allocator work after setup" {
    const a = std.testing.allocator;
    var source = Rope.init(a);
    defer source.deinit();

    try source.insert(0, "persist me");
    _ = try source.createAnchor(4, .left);

    const owning_allocator = source.gpa;
    source.gpa = std.testing.failing_allocator;
    var saved = source.contentSnapshot();
    source.gpa = owning_allocator;
    saved.gpa = owning_allocator;
    defer saved.deinit();

    try std.testing.expectEqual(source.root, saved.root);
    try std.testing.expectEqual(@as(usize, 0), saved.anchors.items.len);
    try std.testing.expectEqual(source.length(), saved.length());
}

test "snapshot churn: refcounts reclaim under testing allocator" {
    const a = std.testing.allocator;
    var r = Rope.init(a);
    defer r.deinit();
    for (0..300) |_| {
        try r.insert(r.length(), "0123456789\n");
        var s1 = r.snapshot();
        var s2 = s1.snapshot();
        try r.insert(0, "x");
        try s2.delete(.{ .start = 0, .end = @min(4, s2.length()) });
        try std.testing.expect(s2.nodeCount() > 0);
        s2.deinit();
        s1.deinit();
    }
    try std.testing.expect(r.nodeCount() > 0);
    const r_bytes = try r.bytes(a);
    defer a.free(r_bytes);
    try std.testing.expectEqual(@as(usize, 3600), r_bytes.len);
}

test "fuzz: rope agrees with gap-buffer oracle" {
    const a = std.testing.allocator;
    const seeds = [_]u64{ 1, 42, 0xC0FFEE, 0xDEADBEEF };
    const frag_pool = [_][]const u8{
        "a", "Z", "9", "\n", " ",
        "é",
        "ü",
        "ß",
        "ÿ",
        "日",
        "本",
        "語",
        "😀",
        "🚀",
    };
    const ops: usize = 2500;

    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rnd = prng.random();

        var r = Rope.init(a);
        defer r.deinit();
        var o = gap_oracle.GapOracle.init(a);
        defer o.deinit();

        var pairs: std.ArrayList(AnchorPair) = .empty;
        defer pairs.deinit(a);
        var snaps: std.ArrayList(Rope) = .empty;
        defer {
            for (snaps.items) |*snap| snap.deinit();
            snaps.deinit(a);
        }
        var osnaps: std.ArrayList(gap_oracle.GapOracle) = .empty;
        defer {
            for (osnaps.items) |*snap| snap.deinit();
            osnaps.deinit(a);
        }

        for (0..ops) |_| {
            switch (rnd.uintLessThan(u8, 16)) {
                0...6 => { // random insert
                    var text_buf: [64]u8 = undefined;
                    const text = randomText(rnd, &text_buf, &frag_pool);
                    const at = rnd.uintAtMost(usize, r.length());
                    try r.insert(at, text);
                    try o.insert(at, text);
                },
                7...10 => { // random delete (sometimes empty)
                    const len = r.length();
                    const s = rnd.uintAtMost(usize, len);
                    const e = s + rnd.uintAtMost(usize, len - s);
                    try r.delete(.{ .start = s, .end = e });
                    try o.delete(.{ .start = s, .end = e });
                },
                11 => { // snapshot create
                    try snaps.append(a, r.snapshot());
                    try osnaps.append(a, o.snapshot());
                    if (snaps.items.len > 8) {
                        snaps.items[0].deinit();
                        osnaps.items[0].deinit();
                        _ = snaps.swapRemove(0);
                        _ = osnaps.swapRemove(0);
                    }
                },
                12 => { // compare a live snapshot against its oracle copy
                    if (snaps.items.len > 0) {
                        const i = rnd.uintLessThan(usize, snaps.items.len);
                        const sb = try snaps.items[i].bytes(a);
                        defer a.free(sb);
                        const ob = try osnaps.items[i].bytes(a);
                        defer a.free(ob);
                        try std.testing.expectEqual(osnaps.items[i].length(), snaps.items[i].length());
                        try std.testing.expectEqual(osnaps.items[i].lineCount(), snaps.items[i].lineCount());
                        try std.testing.expectEqualSlices(u8, ob, sb);
                    }
                },
                13 => {
                    if (pairs.items.len < 24) { // anchor create
                        const off = rnd.uintAtMost(usize, r.length());
                        const gravity: Gravity = if (rnd.boolean()) .left else .right;
                        const ra = try r.createAnchor(off, gravity);
                        const oa = try o.createAnchor(off, gravity);
                        pairs.append(a, .{ .rope_anchor = ra, .oracle_anchor = oa }) catch |err| {
                            r.destroyAnchor(ra);
                            o.destroyAnchor(oa);
                            return err;
                        };
                    } else { // table full: move instead
                        const pi = rnd.uintLessThan(usize, pairs.items.len);
                        const off = rnd.uintAtMost(usize, r.length());
                        try r.moveAnchor(pairs.items[pi].rope_anchor, off);
                        try o.moveAnchor(pairs.items[pi].oracle_anchor, off);
                    }
                },
                14 => { // anchor move
                    if (pairs.items.len > 0) {
                        const pi = rnd.uintLessThan(usize, pairs.items.len);
                        const off = rnd.uintAtMost(usize, r.length());
                        try r.moveAnchor(pairs.items[pi].rope_anchor, off);
                        try o.moveAnchor(pairs.items[pi].oracle_anchor, off);
                    }
                },
                else => { // anchor destroy
                    if (pairs.items.len > 0) {
                        const pi = rnd.uintLessThan(usize, pairs.items.len);
                        r.destroyAnchor(pairs.items[pi].rope_anchor);
                        o.destroyAnchor(pairs.items[pi].oracle_anchor);
                        _ = pairs.swapRemove(pi);
                    }
                },
            }

            // After EVERY op: full agreement with the oracle.
            const rb = try r.bytes(a);
            defer a.free(rb);
            const ob = try o.bytes(a);
            defer a.free(ob);
            try std.testing.expectEqual(o.length(), r.length());
            try std.testing.expectEqual(o.lineCount(), r.lineCount());
            try std.testing.expectEqualSlices(u8, ob, rb);
            for (pairs.items) |pair| {
                try std.testing.expectEqual(o.anchorOffset(pair.oracle_anchor), r.anchorOffset(pair.rope_anchor));
            }
        }
    }
}
test "append at end of a multi-leaf rope lands at length (regression)" {
    // A single insert larger than max_leaf_bytes builds a multi-leaf tree;
    // appending at `length` used to target the LAST child's START instead of
    // its end, silently corrupting the middle of the document.
    const testing = std.testing;
    var r = Rope.init(testing.allocator);
    defer r.deinit();
    const seed = &@as([500]u8, @splat('a')) ++ "bcdef"; // 505 bytes -> leaves 500 + 5
    try r.insert(0, seed);
    try testing.expectEqual(@as(usize, 505), r.length());
    try r.insert(r.length(), "X");
    const bytes = try r.bytes(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(seed ++ "X", bytes);
    // And an insert at an interior boundary stays correct.
    try r.insert(500, "Y");
    const bytes2 = try r.bytes(testing.allocator);
    defer testing.allocator.free(bytes2);
    try testing.expectEqualStrings(&@as([500]u8, @splat('a')) ++ "YbcdefX", bytes2);
}
