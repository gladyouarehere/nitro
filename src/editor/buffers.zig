//! Inactive documents own their complete editor state, including undo and cursors.
const std = @import("std");
const rope_mod = @import("../buffer/rope.zig");
const State = @import("state.zig").EditorState;
const Highlighter = @import("highlight.zig").Highlighter;
const commands_mod = @import("commands.zig");
const Persistence = @import("persistence.zig");
const run_mod = @import("run.zig");
const Journal = Persistence.Journal;
const Rope = rope_mod.Rope;

pub const Buffer = struct {
    path: ?[]u8,
    state: State,
    highlight: *Highlighter,
    /// Stable horizontal tab position for this buffer. Inactive buffers are
    /// kept sorted by this slot; the runner merges the active buffer into the
    /// same order when drawing and hit-testing.
    tab_slot: usize = 0,
    /// Null when this buffer cannot be written: it has no path, or another
    /// nitro session holds the file's lock. `read_only` says which.
    journal: ?*Journal,
    modified: bool,
    /// The file exists and was loaded, but another session owns writing it;
    /// `retakeLock` clears it once that session dies.
    read_only: bool = false,
    /// The source's identity when this buffer last matched it. A parked
    /// buffer whose file moved on is reloaded when it comes back to the
    /// foreground.
    stamp: ?Persistence.SourceStamp = null,

    /// Re-takes this buffer's session lock after the owning session died, and
    /// brings the buffer back onto the file so edits save again.
    ///
    /// Only a buffer left read-only by `AlreadyOpenElsewhere` retakes anything.
    /// Whether the lock is free is decided by attempting it — a live owner's
    /// `flock` denies the attempt, a dead owner's is released by the kernel no
    /// matter that its lock file lingers — never by stat'ing the lock file.
    /// On retake the buffer adopts the retaken bytes, the plain source or the
    /// dead session's recovered WAL payload, through ONE `changedRange`-
    /// narrowed transaction exactly like the runner's `adoptExternalChange`:
    /// another writer's bytes are never silently discarded, and what the
    /// buffer held is one Ctrl+Z away. `modified` then follows the external
    /// conventions: a plain adoption matches the file, so it is false; a
    /// recovered WAL payload differs from the file until an explicit save, so
    /// it is true. `stamp` is refreshed from disk either way.
    ///
    /// If the retaken content cannot be applied, the fresh journal is
    /// released, the buffer stays read-only, and the caller's next check
    /// retries the whole retake.
    pub fn retakeLock(
        self: *Buffer,
        allocator: std.mem.Allocator,
        io: std.Io,
        limit: std.Io.Limit,
    ) !RetakeOutcome {
        if (!self.read_only or self.path == null) return .held;
        const retaken = switch (try Persistence.retakeLock(allocator, io, self.path.?, limit)) {
            .held => return .held,
            .retaken => |it| it,
        };
        // `adoptBytes` copies into the rope; the read payload never outlives
        // this call on any exit path.
        defer allocator.free(retaken.bytes);
        const adopted = adoptBytes(allocator, &self.state, self.highlight, retaken.bytes) catch |err| {
            retaken.journal.destroy();
            return err;
        };
        self.journal = retaken.journal;
        self.read_only = false;
        self.modified = retaken.recovered;
        self.stamp = Persistence.sourceStamp(io, self.path.?);
        return .{ .retaken = .{ .adopted = adopted, .recovered = retaken.recovered } };
    }
};

pub const Buffers = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Buffer) = .empty,

    pub fn init(allocator: std.mem.Allocator) Buffers {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Buffers) void {
        for (self.items.items) |*buffer| {
            if (buffer.journal) |journal| journal.destroy();
            buffer.highlight.destroy();
            buffer.state.deinit();
            if (buffer.path) |path| self.allocator.free(path);
        }
        self.items.deinit(self.allocator);
    }

    pub fn find(self: *const Buffers, path: []const u8) ?usize {
        for (self.items.items, 0..) |buffer, i| {
            if (buffer.path) |name| if (std.mem.eql(u8, name, path)) return i;
        }
        return null;
    }
    /// Inserts an inactive buffer into its stable tab order. Callers reserve
    /// capacity before transferring ownership; this operation never allocates.
    pub fn insertByTabSlot(self: *Buffers, buffer: Buffer) void {
        var index: usize = 0;
        while (index < self.items.items.len and
            self.items.items[index].tab_slot < buffer.tab_slot)
        {
            index += 1;
        }
        const old_len = self.items.items.len;
        self.items.items.len = old_len + 1;
        std.mem.copyBackwards(
            Buffer,
            self.items.items[index + 1 .. old_len + 1],
            self.items.items[index..old_len],
        );
        self.items.items[index] = buffer;
    }

    pub fn modified(self: *const Buffers) bool {
        for (self.items.items) |buffer| if (buffer.modified) return true;
        return false;
    }
};

/// What retaking a buffer's session lock did.
pub const RetakeOutcome = union(enum) {
    /// A live session still owns the file — or nothing here was read-only to
    /// retake. The buffer is unchanged and the caller says nothing.
    held,
    /// The lock is ours again: `journal` owns it from now on and `read_only`
    /// is cleared, so saving works. `recovered` is true when the buffer now
    /// holds the dead session's WAL payload, which differs from the file
    /// until an explicit save; `adopted` is true when the buffer text was
    /// replaced by one transaction.
    retaken: struct { adopted: bool, recovered: bool },
};

/// Applies caller-provided bytes to `state` the way the runner's
/// `adoptExternalChange` applies the file: ONE transaction through the
/// command layer, narrowed by `changedRange` to the bytes that actually
/// differ, cursor kept where the text still reaches, full source re-seeded
/// into the highlighter. Returns false when the text already matched, so
/// nothing moved. The display is the caller's concern: a parked buffer has
/// none, and the runner refreshes on the paths where one matters.
pub fn adoptBytes(
    allocator: std.mem.Allocator,
    state: *State,
    highlight: *Highlighter,
    bytes: []const u8,
) !bool {
    const current = try state.buffer.bytes(allocator);
    defer allocator.free(current);
    if (std.mem.eql(u8, current, bytes)) return false;

    const range = run_mod.changedRange(current, bytes);
    var ops: [2]commands_mod.EditOp = undefined;
    var count: usize = 0;
    if (range.old_end > range.start) {
        ops[count] = .{ .delete = .{ .start = range.start, .end = range.old_end } };
        count += 1;
    }
    if (range.new_end > range.start) {
        ops[count] = .{ .insert = .{ .at = range.start, .text = bytes[range.start..range.new_end] } };
        count += 1;
    }
    const cursor = state.cursor;
    try state.applyTransaction(
        .{ .ops = ops[0..count], .label = "reload from disk" },
        .{ .undo_cursor = cursor, .redo_cursor = @min(cursor, bytes.len) },
    );
    try state.cursorTo(@min(cursor, bytes.len));
    const owned = try allocator.dupe(u8, bytes);
    highlight.provideFullSource(owned); // takes ownership
    highlight.schedule(state.history.generation());
    return true;
}

fn testPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    var dir_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &dir_path);
    return std.mem.concat(allocator, u8, &.{ dir_path[0..n], "/", name });
}

fn testWrite(path: []const u8, bytes: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
}

fn testExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch return false;
    return true;
}

fn testHash(bytes: []const u8) Persistence.ContentHash {
    var digest: Persistence.ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn testDestroyBuffer(buffer: *Buffer, allocator: std.mem.Allocator) void {
    if (buffer.journal) |journal| journal.destroy();
    buffer.highlight.destroy();
    buffer.state.deinit();
    if (buffer.path) |path| allocator.free(path);
}

/// Builds a read-only buffer in place. `EditorState` carries self-referential
/// pointers, so the runner's convention applies: construct, then `observe` to
/// rebind — never move one after binding.
fn testInitBuffer(buffer: *Buffer, allocator: std.mem.Allocator, path: []const u8, text: []const u8) !void {
    const highlight = try Highlighter.create(allocator, false);
    errdefer highlight.destroy();
    buffer.* = .{
        .path = try allocator.dupe(u8, path),
        .state = State.init(allocator),
        .highlight = highlight,
        .journal = null,
        .modified = false,
        .read_only = true,
    };
    errdefer testDestroyBuffer(buffer, allocator);
    try buffer.state.insertText(text);
    buffer.highlight.observe(&buffer.state);
}

test "buffers retakes a released lock and adopts the file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "retake.txt");
    defer allocator.free(path);
    try testWrite(path, "rewritten by someone else");

    var buffer: Buffer = undefined;
    try testInitBuffer(&buffer, allocator, path, "my stale copy");
    defer testDestroyBuffer(&buffer, allocator);

    const outcome = try buffer.retakeLock(allocator, std.testing.io, .limited(1024 * 1024));
    const retaken = switch (outcome) {
        .held => return error.TestUnexpectedResult,
        .retaken => |it| it,
    };
    try std.testing.expect(retaken.adopted);
    try std.testing.expect(!retaken.recovered);
    try std.testing.expect(!buffer.read_only);
    try std.testing.expect(buffer.journal != null);
    try std.testing.expect(!buffer.modified);
    try std.testing.expect(buffer.stamp != null);
    const text = try buffer.state.buffer.bytes(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("rewritten by someone else", text);
}

test "buffers retake while another live session has a journal" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "held.txt");
    defer allocator.free(path);
    try testWrite(path, "theirs");
    const owner = try Persistence.Journal.create(allocator, std.testing.io, path, testHash("theirs"), false);
    defer owner.destroy();

    var buffer: Buffer = undefined;
    try testInitBuffer(&buffer, allocator, path, "mine");
    defer testDestroyBuffer(&buffer, allocator);

    const outcome = try buffer.retakeLock(allocator, std.testing.io, .limited(1024 * 1024));
    const retaken = switch (outcome) {
        .held => return error.TestUnexpectedResult,
        .retaken => |it| it,
    };
    try std.testing.expect(retaken.adopted);
    try std.testing.expect(!retaken.recovered);
    try std.testing.expect(!buffer.read_only);
    try std.testing.expect(buffer.journal != null);
    const text = try buffer.state.buffer.bytes(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("theirs", text);
}

test "buffers retake recovers the dead session's WAL as modified" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "recovered.txt");
    defer allocator.free(path);
    try testWrite(path, "base\n");

    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "recovered edit\n");
    const dead = try Persistence.Journal.create(allocator, std.testing.io, path, testHash("base\n"), false);
    dead.note(&rope, 1);
    try dead.flushWalOnly();
    dead.destroy();

    var buffer: Buffer = undefined;
    try testInitBuffer(&buffer, allocator, path, "base\n");
    defer testDestroyBuffer(&buffer, allocator);

    const outcome = try buffer.retakeLock(allocator, std.testing.io, .limited(1024 * 1024));
    const retaken = switch (outcome) {
        .held => return error.TestUnexpectedResult,
        .retaken => |it| it,
    };
    try std.testing.expect(retaken.adopted);
    try std.testing.expect(retaken.recovered);
    try std.testing.expect(buffer.modified);
    try std.testing.expect(!buffer.read_only);
    const text = try buffer.state.buffer.bytes(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("recovered edit\n", text);
}

test "buffers retake with matching text only clears read-only" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "matching.txt");
    defer allocator.free(path);
    try testWrite(path, "same");

    var buffer: Buffer = undefined;
    try testInitBuffer(&buffer, allocator, path, "same");
    defer testDestroyBuffer(&buffer, allocator);

    const outcome = try buffer.retakeLock(allocator, std.testing.io, .limited(1024 * 1024));
    const retaken = switch (outcome) {
        .held => return error.TestUnexpectedResult,
        .retaken => |it| it,
    };
    try std.testing.expect(!retaken.adopted);
    try std.testing.expect(!retaken.recovered);
    try std.testing.expect(!buffer.modified);
    try std.testing.expect(!buffer.read_only);
}
