//! Bounded headless presentation model for the AI workspace view.
//!
//! This module intentionally owns no prompt, document, or context bytes.  The
//! producer supplies scalar summaries and lengths, and renderers consume
//! scalar snapshots without borrowing mutable worker state or allocating.

pub const max_timeline_entries: usize = 64;

pub const Surface = enum { @"inline", chat };
pub const Phase = enum { idle, waiting, streaming, complete, failed, cancelled, review };
pub const TimelineKind = enum { request, stream_revision, review };

/// A compact description of the context used for the active request. `root`
/// is a caller-owned stable identity (for example, a root generation or hash),
/// rather than a path slice, so the model remains borrowed-free.
pub const ContextSummary = struct {
    root: u64 = 0,
    cache_files: usize = 0,
    cache_bytes: usize = 0,
    selected_files: usize = 0,
    selected_bytes: usize = 0,
    omitted: usize = 0,
};

pub const TargetSummary = struct {
    line: usize = 0,
    start: usize = 0,
    end: usize = 0,
};

/// Scalar request identity shown alongside the current context and target.
pub const Request = struct {
    id: i64,
    surface: Surface,
    phase: Phase,
    document_generation: u64,
    context_generation: u64,
};
pub const RequestSummary = Request;
pub const RequestView = Request;

pub const TimelineEntry = struct {
    sequence: u64,
    kind: TimelineKind,
    old_bytes: usize = 0,
    new_bytes: usize = 0,
    hunk_count: usize = 0,
    accepted: usize = 0,
    rejected: usize = 0,
};

pub const Snapshot = struct {
    /// Null after `clear`; otherwise the active request identity and phase.
    request: ?Request,
    /// Alias useful to renderers that name this field explicitly.
    current_request: ?Request,
    context: ContextSummary,
    target: TargetSummary,
    prompt_len: usize,
    stream_len: usize,
    timeline_count: usize,
    timeline_index: usize,
    selected_entry: ?TimelineEntry,
};

pub const Workspace = struct {
    request: ?Request = null,
    context: ContextSummary = .{},
    target: TargetSummary = .{},
    prompt_len: usize = 0,
    stream_len: usize = 0,

    timeline: [max_timeline_entries]TimelineEntry = undefined,
    timeline_len: usize = 0,
    selected_index: usize = 0,
    next_sequence: u64 = 0,

    /// No allocation is needed: every field is inline and timeline capacity is
    /// fixed at compile time.
    pub fn init() Workspace {
        return .{};
    }

    pub fn deinit(_: *Workspace) void {}

    pub fn beginRequest(
        self: *Workspace,
        request_id: i64,
        surface: Surface,
        phase: Phase,
        document_generation: u64,
        context_generation: u64,
        prompt_len: usize,
        target: TargetSummary,
        context: ContextSummary,
    ) void {
        self.request = .{
            .id = request_id,
            .surface = surface,
            .phase = phase,
            .document_generation = document_generation,
            .context_generation = context_generation,
        };
        self.context = context;
        self.target = target;
        self.prompt_len = prompt_len;
        self.stream_len = 0;
        self.timeline_len = 0;
        self.selected_index = 0;
        self.append(.{ .sequence = self.sequence(), .kind = .request });
    }

    pub fn setPhase(self: *Workspace, phase: Phase) void {
        if (self.request) |*request| request.phase = phase;
    }

    pub fn setStreamLength(self: *Workspace, length: usize) void {
        self.stream_len = length;
    }

    pub fn setContext(self: *Workspace, context: ContextSummary) void {
        self.context = context;
    }

    pub fn setTarget(self: *Workspace, target: TargetSummary) void {
        self.target = target;
    }

    /// Records the newest cumulative stream revision. Consecutive revisions
    /// replace one another so a rapid stream cannot consume timeline slots;
    /// a review or request entry starts a new timeline position.
    pub fn recordRevision(self: *Workspace, old_bytes: usize, new_bytes: usize, hunk_count: usize) void {
        const entry = TimelineEntry{
            .sequence = self.sequence(),
            .kind = .stream_revision,
            .old_bytes = old_bytes,
            .new_bytes = new_bytes,
            .hunk_count = hunk_count,
        };
        if (self.timeline_len > 0 and self.timeline[self.timeline_len - 1].kind == .stream_revision) {
            self.timeline[self.timeline_len - 1] = entry;
            return;
        }
        self.append(entry);
    }

    pub fn recordReview(self: *Workspace, hunk_count: usize, accepted: usize, rejected: usize) void {
        self.append(.{
            .sequence = self.sequence(),
            .kind = .review,
            .hunk_count = hunk_count,
            .accepted = accepted,
            .rejected = rejected,
        });
    }

    /// Moves the selected entry by `delta`, clamping at either end. Returns
    /// false for an empty timeline or when clamping leaves the selection put.
    pub fn scrub(self: *Workspace, delta: isize) bool {
        if (self.timeline_len == 0) return false;
        const old = self.selected_index;
        if (delta > 0) {
            const amount: usize = @intCast(delta);
            self.selected_index = @min(self.timeline_len - 1, old +| amount);
        } else if (delta < 0) {
            if (delta == std.math.minInt(isize)) {
                self.selected_index = 0;
            } else {
                const amount: usize = @intCast(-delta);
                self.selected_index = old -| amount;
            }
        }
        return self.selected_index != old;
    }

    pub fn selected(self: *const Workspace) ?TimelineEntry {
        if (self.timeline_len == 0) return null;
        return self.timeline[self.selected_index];
    }

    pub fn snapshot(self: *const Workspace) Snapshot {
        return .{
            .request = self.request,
            .current_request = self.request,
            .context = self.context,
            .target = self.target,
            .prompt_len = self.prompt_len,
            .stream_len = self.stream_len,
            .timeline_count = self.timeline_len,
            .timeline_index = self.selected_index,
            .selected_entry = self.selected(),
        };
    }

    pub fn clear(self: *Workspace) void {
        self.request = null;
        self.context = .{};
        self.target = .{};
        self.prompt_len = 0;
        self.stream_len = 0;
        self.timeline_len = 0;
        self.selected_index = 0;
    }

    pub fn timelineCount(self: *const Workspace) usize {
        return self.timeline_len;
    }

    fn sequence(self: *Workspace) u64 {
        if (self.next_sequence != std.math.maxInt(u64)) self.next_sequence += 1;
        return self.next_sequence;
    }

    fn append(self: *Workspace, entry: TimelineEntry) void {
        if (self.timeline_len == max_timeline_entries) {
            std.mem.copyForwards(TimelineEntry, self.timeline[0 .. max_timeline_entries - 1], self.timeline[1..max_timeline_entries]);
            self.timeline[max_timeline_entries - 1] = entry;
            self.timeline_len = max_timeline_entries;
        } else {
            self.timeline[self.timeline_len] = entry;
            self.timeline_len += 1;
        }
        // The active presentation follows new events. Scrubbing remains an
        // explicit action by the renderer/user.
        self.selected_index = self.timeline_len - 1;
    }
};

const std = @import("std");

test "request reset records a fresh request entry" {
    var model = Workspace.init();
    defer model.deinit();
    model.beginRequest(7, .chat, .waiting, 3, 4, 128, .{ .line = 9, .start = 20, .end = 25 }, .{ .root = 11, .selected_files = 2 });
    model.recordRevision(25, 32, 1);
    model.beginRequest(8, .@"inline", .streaming, 5, 6, 64, .{ .line = 2, .start = 4, .end = 4 }, .{});

    const view = model.snapshot();
    try std.testing.expectEqual(@as(?i64, 8), if (view.request) |request| request.id else null);
    try std.testing.expectEqual(Surface.@"inline", view.request.?.surface);
    try std.testing.expectEqual(@as(usize, 1), view.timeline_count);
    try std.testing.expectEqual(TimelineKind.request, view.selected_entry.?.kind);
    try std.testing.expectEqual(@as(usize, 0), view.stream_len);
}

test "timeline retains newest entries at fixed capacity" {
    var model = Workspace.init();
    defer model.deinit();
    model.beginRequest(1, .chat, .waiting, 0, 0, 0, .{}, .{});
    for (0..max_timeline_entries + 8) |index| {
        model.recordReview(index, index, 0);
    }
    try std.testing.expectEqual(max_timeline_entries, model.snapshot().timeline_count);
    try std.testing.expectEqual(max_timeline_entries - 1, model.snapshot().timeline_index);
    try std.testing.expectEqual(@as(usize, max_timeline_entries + 7), model.selected().?.hunk_count);
    try std.testing.expect(model.selected().?.sequence > 1);
}

test "selection clamps and scrubs" {
    var model = Workspace.init();
    defer model.deinit();
    model.beginRequest(1, .chat, .waiting, 0, 0, 0, .{}, .{});
    model.recordReview(1, 1, 0);
    model.recordReview(2, 1, 1);
    try std.testing.expect(model.scrub(-100));
    try std.testing.expectEqual(@as(usize, 0), model.snapshot().timeline_index);
    try std.testing.expect(!model.scrub(-1));
    try std.testing.expect(model.scrub(100));
    try std.testing.expectEqual(@as(usize, 2), model.snapshot().timeline_index);
    try std.testing.expect(!model.scrub(100));
    try std.testing.expectEqual(@as(usize, 2), model.snapshot().timeline_index);
}

test "context, phase, and presentation lengths update" {
    var model = Workspace.init();
    defer model.deinit();
    model.beginRequest(4, .chat, .waiting, 1, 2, 9, .{}, .{ .root = 5, .cache_files = 7 });
    model.setPhase(.streaming);
    model.setStreamLength(123);
    model.setContext(.{ .root = 6, .selected_bytes = 88, .omitted = 3 });
    model.setTarget(.{ .line = 12, .start = 30, .end = 40 });

    const view = model.snapshot();
    try std.testing.expectEqual(Phase.streaming, view.request.?.phase);
    try std.testing.expectEqual(@as(usize, 123), view.stream_len);
    try std.testing.expectEqual(@as(u64, 6), view.context.root);
    try std.testing.expectEqual(@as(usize, 88), view.context.selected_bytes);
    try std.testing.expectEqual(@as(usize, 12), view.target.line);
}
