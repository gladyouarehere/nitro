//! Inactive documents own their complete editor state, including undo and cursors.
const std = @import("std");
const State = @import("state.zig").EditorState;
const Highlighter = @import("highlight.zig").Highlighter;
const Persistence = @import("persistence.zig");
const Journal = Persistence.Journal;

pub const Buffer = struct {
    path: ?[]u8,
    state: State,
    highlight: *Highlighter,
    /// Null when this buffer cannot be written: it has no path, or another
    /// nitro session holds the file's lock. `read_only` says which.
    journal: ?*Journal,
    modified: bool,
    /// The file exists and was loaded, but another session owns writing it.
    read_only: bool = false,
    /// The source's identity when this buffer last matched it. A parked buffer
    /// whose file moved on is reloaded when it comes back to the foreground.
    stamp: ?Persistence.SourceStamp = null,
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

    pub fn modified(self: *const Buffers) bool {
        for (self.items.items) |buffer| if (buffer.modified) return true;
        return false;
    }
};
