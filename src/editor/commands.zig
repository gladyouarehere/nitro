//! editor/commands — typed transaction layer over the buffer rope (decision #15).
//!
//! All buffer mutations flow through `History.apply`: a `Transaction` is a list of
//! typed `EditOp`s applied atomically against the bound rope. Every successful
//! apply/undo/redo records per-op inverse data so undo/redo restore byte-exact
//! content, and bumps a monotonic generation counter (risk #6: stale async
//! results are dropped by generation comparison, never by assumption).
//!
//! Atomicity discipline (applies to apply/undo/redo alike): validate first,
//! then mutate under an O(1) rope snapshot — any failure rolls the buffer back
//! to the pre-operation state, leaving content, stacks, and generation
//! untouched.

const std = @import("std");
const rope = @import("../buffer/rope.zig");

const testing = std.testing;

/// One typed buffer edit. Byte offsets refer to the buffer state produced by
/// the preceding ops of the same transaction (sequential frames).
pub const EditOp = union(enum) {
    insert: struct { at: usize, text: []const u8 },
    delete: struct { start: usize, end: usize }, // byte offsets, start <= end
};

/// Optional hook invoked once per successfully applied forward/inverse op
/// (apply, undo, redo) with the byte range the op rewrote and the inserted
/// bytes (empty for deletes). Runs on the caller's thread — the frame thread
/// for the editor loop — and must NOT mutate the rope; it observes. The
/// syntax layer uses this to derive TSInputEdits for incremental parsing.
pub const MutationObserver = struct {
    ctx: *anyopaque,
    onMutation: *const fn (ctx: *anyopaque, start: usize, old_end: usize, new_end: usize, inserted: []const u8) void,
};

/// Caller-owned ops/text; apply() copies everything it needs before returning.
pub const Transaction = struct { ops: []const EditOp, label: []const u8 = "" };

/// Per-op record kept on a history entry; `text` is an owned byte copy:
/// for inserts the inserted bytes, for deletes the deleted bytes captured
/// from the rope in the frame before the delete ran (so the inverse insert
/// restores them byte-exactly, and a redo's delete end derives from
/// `start + text.len`, which equals the original end).
const OpRecord = union(enum) {
    insert: struct { at: usize, text: []const u8 },
    delete: struct { start: usize, text: []const u8 },
};

/// One undo step: the whole transaction's records plus its label. The
/// inverse transaction is derived from the records on the fly (see
/// `execEntry`), so a single list serves both undo and redo.
const Entry = struct {
    records: []OpRecord,
    /// Every owned heap byte buffer referenced by `records`; freed wholesale.
    texts: [][]u8,
    label: []u8,
};

/// Undo/redo history for one rope. Owns its stacks and all recorded text;
/// does NOT own the bound buffer. All allocation goes through `allocator`.
pub const History = struct {
    allocator: std.mem.Allocator,
    /// Bound buffer, not owned by the History.
    buffer: *rope.Rope,
    undo_stack: std.ArrayList(Entry) = .empty,
    redo_stack: std.ArrayList(Entry) = .empty,
    gen: u64 = 0,
    /// Optional per-op mutation hook (see `MutationObserver`). Not owned.
    observer: ?MutationObserver = null,

    pub fn init(allocator: std.mem.Allocator, buffer: *rope.Rope) History {
        return .{ .allocator = allocator, .buffer = buffer };
    }

    /// Frees all recorded entries and stacks. The bound buffer is untouched.
    pub fn deinit(self: *History) void {
        for (self.undo_stack.items) |entry| self.freeEntry(entry);
        for (self.redo_stack.items) |entry| self.freeEntry(entry);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
    }

    /// Monotonic buffer-generation counter (risk #6). Starts at 0; +1 on every
    /// successful apply/undo/redo; never reused; failed operations leave it
    /// unchanged. Compare instead of trusting async results.
    pub fn generation(self: *const History) u64 {
        return self.gen;
    }

    /// Forgets every recorded transaction, keeping the buffer and the
    /// generation counter. The current text becomes the floor undo stops at.
    pub fn clearUndo(self: *History) void {
        for (self.undo_stack.items) |entry| self.freeEntry(entry);
        for (self.redo_stack.items) |entry| self.freeEntry(entry);
        self.undo_stack.clearRetainingCapacity();
        self.redo_stack.clearRetainingCapacity();
    }

    pub fn canUndo(self: *const History) bool {
        return self.undo_stack.items.len > 0;
    }

    pub fn canRedo(self: *const History) bool {
        return self.redo_stack.items.len > 0;
    }

    /// Applies a whole transaction atomically: validate first (bounds against
    /// sequential-frame lengths + UTF-8 of every insert text), pre-allocate
    /// all retained memory, then mutate under an O(1) snapshot. Any failure
    /// means zero mutation, unchanged stacks, and unchanged generation.
    /// A successful apply discards the redo branch and bumps the generation.
    pub fn apply(self: *History, tx: Transaction) !void {
        try self.validateTx(tx);
        // Reserve the undo slot before mutating so the post-mutation tail
        // below cannot fail and leave a mutation without a record.
        try self.undo_stack.ensureUnusedCapacity(self.allocator, 1);
        const entry = try self.applyForward(tx);
        // A fresh apply clears the redo stack (its entries become unreachable).
        for (self.redo_stack.items) |discarded| self.freeEntry(discarded);
        self.redo_stack.clearRetainingCapacity();
        self.undo_stack.appendAssumeCapacity(entry);
        self.gen += 1;
    }

    /// Fires the mutation observer, if installed. Called only AFTER the rope
    /// op succeeded, with offsets valid in the frame the op just produced.
    fn notify(self: *History, start: usize, old_end: usize, new_end: usize, inserted: []const u8) void {
        if (self.observer) |o| o.onMutation(o.ctx, start, old_end, new_end, inserted);
    }

    /// Undoes one whole transaction by running its inverse (reverse op order:
    /// insert -> delete of the inserted span, delete -> re-insert of the
    /// captured text). Returns false (no mutation, no generation bump) if the
    /// undo stack is empty.
    pub fn undo(self: *History) !bool {
        if (self.undo_stack.items.len == 0) return false;
        const entry = self.undo_stack.items[self.undo_stack.items.len - 1];
        try self.redo_stack.ensureUnusedCapacity(self.allocator, 1);
        try self.execEntry(entry, true);
        _ = self.undo_stack.pop();
        self.redo_stack.appendAssumeCapacity(entry);
        self.gen += 1;
        return true;
    }

    /// Re-applies the most recently undone transaction's forward ops in
    /// original order, moving the entry back onto the undo stack. Returns
    /// false (no mutation, no generation bump) if the redo stack is empty.
    pub fn redo(self: *History) !bool {
        if (self.redo_stack.items.len == 0) return false;
        const entry = self.redo_stack.items[self.redo_stack.items.len - 1];
        try self.undo_stack.ensureUnusedCapacity(self.allocator, 1);
        try self.execEntry(entry, false);
        _ = self.redo_stack.pop();
        self.undo_stack.appendAssumeCapacity(entry);
        self.gen += 1;
        return true;
    }

    /// Whole-transaction validation without touching the rope: bounds are
    /// checked against simulated sequential-frame lengths (the buffer length
    /// plus the net delta of the ops before each one), and every insert text
    /// is UTF-8 validated.
    fn validateTx(self: *const History, tx: Transaction) !void {
        var cur_len = self.buffer.length();
        for (tx.ops) |op| switch (op) {
            .insert => |ins| {
                if (!std.unicode.utf8ValidateSlice(ins.text)) return error.InvalidUtf8;
                if (ins.at > cur_len) return error.OutOfBounds;
                cur_len += ins.text.len;
            },
            .delete => |del| {
                if (del.start > del.end or del.end > cur_len) return error.OutOfBounds;
                cur_len -= del.end - del.start;
            },
        };
    }

    /// Runs the forward ops against the rope, capturing per-op inverse data,
    /// and returns the retained entry. Atomic: on any error the buffer is
    /// rolled back to the pre-transaction snapshot and nothing is retained.
    fn applyForward(self: *History, tx: Transaction) !Entry {
        const label = try self.allocator.dupe(u8, tx.label);
        errdefer self.allocator.free(label);

        const records = try self.allocator.alloc(OpRecord, tx.ops.len);
        errdefer self.allocator.free(records);

        var owned: std.ArrayList([]u8) = .empty;
        errdefer {
            for (owned.items) |text| self.allocator.free(text);
            owned.deinit(self.allocator);
        }

        // Pre-allocate everything reachable without touching the rope: the
        // label and one owned copy per insert text. Insert records are filled
        // here; delete records get their placeholder now and their captured
        // text during mutation.
        for (tx.ops, 0..) |op, i| switch (op) {
            .insert => |ins| {
                const copy = try self.allocator.dupe(u8, ins.text);
                owned.append(self.allocator, copy) catch |err| {
                    self.allocator.free(copy);
                    return err;
                };
                records[i] = .{ .insert = .{ .at = ins.at, .text = copy } };
            },
            .delete => |del| records[i] = .{ .delete = .{ .start = del.start, .text = "" } },
        };

        // Mutate under an O(1) snapshot: any failure rolls the buffer back to
        // this state, keeping the operation atomic (see the errdefer below).
        var snap = self.buffer.snapshot();
        errdefer {
            self.buffer.deinit();
            self.buffer.* = snap;
        }

        for (tx.ops, 0..) |op, i| switch (op) {
            .insert => |ins| {
                try self.buffer.insert(ins.at, ins.text);
                self.notify(ins.at, ins.at, ins.at + ins.text.len, ins.text);
            },
            .delete => |del| {
                // Capture the deleted bytes BEFORE the delete, in this op's frame.
                const captured = try self.buffer.slice(self.allocator, .{ .start = del.start, .end = del.end });
                owned.append(self.allocator, captured) catch |err| {
                    self.allocator.free(captured);
                    return err;
                };
                records[i] = .{ .delete = .{ .start = del.start, .text = captured } };
                try self.buffer.delete(.{ .start = del.start, .end = del.end });
                self.notify(del.start, del.end, del.start, "");
            },
        };

        const texts = try owned.toOwnedSlice(self.allocator);
        snap.deinit();
        return .{ .records = records, .texts = texts, .label = label };
    }

    /// Executes an entry's records against the rope. `reverse` selects the
    /// inverse transaction: records are applied last-to-first and each op is
    /// inverted (insert -> delete of the inserted span; delete -> insert of
    /// the captured text). This is valid because when the inverse of record i
    /// runs, the buffer is exactly in the state right after forward op i.
    /// Atomic: on any error the buffer is rolled back to the pre-call
    /// snapshot. Only OOM can fail here — every op was validated against its
    /// exact sequential frame when the entry was first applied, and undo/redo
    /// replay byte-identical frames.
    fn execEntry(self: *History, entry: Entry, reverse: bool) !void {
        var snap = self.buffer.snapshot();
        errdefer {
            self.buffer.deinit();
            self.buffer.* = snap;
        }
        if (reverse) {
            var i: usize = entry.records.len;
            while (i > 0) {
                i -= 1;
                try self.execInverse(entry.records[i]);
            }
        } else {
            for (entry.records) |rec| try self.execForward(rec);
        }
        snap.deinit();
    }

    fn execForward(self: *History, rec: OpRecord) !void {
        switch (rec) {
            .insert => |ins| {
                try self.buffer.insert(ins.at, ins.text);
                self.notify(ins.at, ins.at, ins.at + ins.text.len, ins.text);
            },
            .delete => |del| {
                try self.buffer.delete(.{ .start = del.start, .end = del.start + del.text.len });
                self.notify(del.start, del.start + del.text.len, del.start, "");
            },
        }
    }

    fn execInverse(self: *History, rec: OpRecord) !void {
        switch (rec) {
            .insert => |ins| {
                try self.buffer.delete(.{ .start = ins.at, .end = ins.at + ins.text.len });
                self.notify(ins.at, ins.at + ins.text.len, ins.at, "");
            },
            .delete => |del| {
                try self.buffer.insert(del.start, del.text);
                self.notify(del.start, del.start, del.start + del.text.len, del.text);
            },
        }
    }

    fn freeEntry(self: *History, entry: Entry) void {
        for (entry.texts) |text| self.allocator.free(text);
        self.allocator.free(entry.texts);
        self.allocator.free(entry.records);
        self.allocator.free(entry.label);
    }
};

fn expectContent(hist: *const History, expected: []const u8) !void {
    const actual = try hist.buffer.bytes(testing.allocator);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "single-op apply/undo/redo round trip is byte exact" {
    var buf = rope.Rope.init(testing.allocator);
    defer buf.deinit();
    try buf.insert(0, "hello world");
    var hist = History.init(testing.allocator, &buf);
    defer hist.deinit();

    // Insert round trip.
    try hist.apply(.{ .ops = &.{.{ .insert = .{ .at = 5, .text = "," } }}, .label = "comma" });
    try expectContent(&hist, "hello, world");
    try testing.expect(try hist.undo());
    try expectContent(&hist, "hello world");
    try testing.expect(try hist.redo());
    try expectContent(&hist, "hello, world");

    // Delete round trip.
    try hist.apply(.{ .ops = &.{.{ .delete = .{ .start = 5, .end = 6 } }} });
    try expectContent(&hist, "hello world");
    try testing.expect(try hist.undo());
    try expectContent(&hist, "hello, world");
    try testing.expect(try hist.redo());
    try expectContent(&hist, "hello world");
}

test "generation is monotonic; failures leave it and content untouched" {
    var buf = rope.Rope.init(testing.allocator);
    defer buf.deinit();
    var hist = History.init(testing.allocator, &buf);
    defer hist.deinit();
    try testing.expectEqual(@as(u64, 0), hist.generation());

    try hist.apply(.{ .ops = &.{.{ .insert = .{ .at = 0, .text = "abc" } }} });
    try testing.expectEqual(@as(u64, 1), hist.generation());
    try testing.expect(try hist.undo());
    try testing.expectEqual(@as(u64, 2), hist.generation());

    try testing.expect(try hist.redo());
    try testing.expectEqual(@as(u64, 3), hist.generation());
    try expectContent(&hist, "abc");

    // Failed transaction: generation and content unchanged.
    const bad = Transaction{ .ops = &.{.{ .delete = .{ .start = 0, .end = 100 } }} };
    try testing.expectError(error.OutOfBounds, hist.apply(bad));
    try testing.expectEqual(@as(u64, 3), hist.generation());
    try expectContent(&hist, "abc");

    // Empty stacks: undo/redo return false without bumping.
    var buf2 = rope.Rope.init(testing.allocator);
    defer buf2.deinit();
    var fresh = History.init(testing.allocator, &buf2);
    defer fresh.deinit();
    try testing.expectEqual(false, try fresh.undo());
    try testing.expectEqual(false, try fresh.redo());
    try testing.expectEqual(@as(u64, 0), fresh.generation());
    try testing.expectEqual(false, fresh.canUndo());
    try testing.expectEqual(false, fresh.canRedo());
}

test "multi-op transaction shifts offsets; undo/redo byte exact" {
    var buf = rope.Rope.init(testing.allocator);
    defer buf.deinit();
    try buf.insert(0, "hello world");
    var hist = History.init(testing.allocator, &buf);
    defer hist.deinit();

    // "hello world" -> "abchello world" -> "ab world" -> "ab woXYrld".
    try hist.apply(.{ .ops = &.{
        .{ .insert = .{ .at = 0, .text = "abc" } },
        .{ .delete = .{ .start = 2, .end = 8 } },
        .{ .insert = .{ .at = 5, .text = "XY" } },
    } });
    try expectContent(&hist, "ab woXYrld");
    try testing.expect(try hist.undo());
    try expectContent(&hist, "hello world");
    try testing.expect(try hist.redo());
    try expectContent(&hist, "ab woXYrld");
}

test "fresh apply clears the redo stack; undo reaches only the pre-apply state" {
    var buf = rope.Rope.init(testing.allocator);
    defer buf.deinit();
    var hist = History.init(testing.allocator, &buf);
    defer hist.deinit();

    try hist.apply(.{ .ops = &.{.{ .insert = .{ .at = 0, .text = "A" } }} }); // "A"
    try hist.apply(.{ .ops = &.{.{ .insert = .{ .at = 0, .text = "B" } }} }); // "BA"
    try testing.expect(try hist.undo()); // "A"
    try expectContent(&hist, "A");
    try testing.expect(hist.canRedo());

    try hist.apply(.{ .ops = &.{.{ .insert = .{ .at = 0, .text = "C" } }} }); // "CA"
    try expectContent(&hist, "CA");
    try testing.expectEqual(false, hist.canRedo());

    // Only the fresh apply is undone; the cleared redo branch is unreachable.
    try testing.expect(try hist.undo());
    try expectContent(&hist, "A");
    try testing.expect(try hist.undo());
    try expectContent(&hist, "");
    try testing.expectEqual(false, try hist.undo());
}

test "out-of-bounds op anywhere fails the whole transaction with zero mutation" {
    var buf = rope.Rope.init(testing.allocator);
    defer buf.deinit();
    try buf.insert(0, "hello");
    var hist = History.init(testing.allocator, &buf);
    defer hist.deinit();

    // The first op is valid on its own; the OOB second op must still reject
    // the whole transaction without applying anything.
    try testing.expectError(error.OutOfBounds, hist.apply(.{ .ops = &.{
        .{ .insert = .{ .at = 5, .text = "XY" } },
        .{ .delete = .{ .start = 0, .end = 100 } },
    } }));
    try expectContent(&hist, "hello");
    try testing.expectEqual(@as(u64, 0), hist.generation());
    try testing.expectEqual(false, hist.canUndo());
}

test "invalid UTF-8 insert text is rejected with zero mutation" {
    var buf = rope.Rope.init(testing.allocator);
    defer buf.deinit();
    try buf.insert(0, "hello");
    var hist = History.init(testing.allocator, &buf);
    defer hist.deinit();

    try testing.expectError(error.InvalidUtf8, hist.apply(.{ .ops = &.{
        .{ .insert = .{ .at = 0, .text = "ok" } },
        .{ .insert = .{ .at = 0, .text = "\xff\xfe" } },
    } }));
    try expectContent(&hist, "hello");
    try testing.expectEqual(@as(u64, 0), hist.generation());
    try testing.expectEqual(false, hist.canUndo());

    // Truncated multi-byte sequence is also rejected.
    try testing.expectError(error.InvalidUtf8, hist.apply(.{ .ops = &.{
        .{ .insert = .{ .at = 0, .text = "e2\x82" } },
    } }));
    try expectContent(&hist, "hello");
    try testing.expectEqual(@as(u64, 0), hist.generation());
}

const ObsRec = struct { start: usize, old_end: usize, new_end: usize, text: []const u8 };
fn expectObs(rec: ObsRec, start: usize, old_end: usize, new_end: usize, text: []const u8) !void {
    try testing.expectEqual(start, rec.start);
    try testing.expectEqual(old_end, rec.old_end);
    try testing.expectEqual(new_end, rec.new_end);
    try testing.expectEqualStrings(text, rec.text);
}

test "mutation observer sees apply, undo and redo ops" {
    var buf = rope.Rope.init(testing.allocator);
    defer buf.deinit();
    var hist = History.init(testing.allocator, &buf);
    defer hist.deinit();

    var records: std.ArrayList(ObsRec) = .empty;
    defer records.deinit(testing.allocator);
    hist.observer = .{
        .ctx = &records,
        .onMutation = struct {
            fn on(ctx: *anyopaque, start: usize, old_end: usize, new_end: usize, inserted: []const u8) void {
                const r: *std.ArrayList(ObsRec) = @ptrCast(@alignCast(ctx));
                r.append(std.testing.allocator, .{
                    .start = start,
                    .old_end = old_end,
                    .new_end = new_end,
                    .text = inserted,
                }) catch unreachable;
            }
        }.on,
    };

    try hist.apply(.{ .ops = &.{.{ .insert = .{ .at = 0, .text = "ab" } }} });
    try hist.apply(.{ .ops = &.{.{ .delete = .{ .start = 1, .end = 2 } }} });
    try testing.expectEqual(@as(usize, 2), records.items.len);
    try expectObs(records.items[0], 0, 0, 2, "ab");
    try expectObs(records.items[1], 1, 2, 1, "");

    records.clearRetainingCapacity();
    try testing.expect(try hist.undo()); // re-inserts "b"
    try testing.expectEqual(@as(usize, 1), records.items.len);
    try expectObs(records.items[0], 1, 1, 2, "b");

    records.clearRetainingCapacity();
    try testing.expect(try hist.redo()); // deletes "b" again
    try testing.expectEqual(@as(usize, 1), records.items.len);
    try expectObs(records.items[0], 1, 2, 1, "");
}
