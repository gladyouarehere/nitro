//! Headless interaction model for the editor's AI surfaces.
//!
//! Ctrl-K is an inline action: its result is an explicit replacement/insert
//! payload and never mutates a rope. Ctrl-L is conversational chat: completed
//! turns are retained in a byte-bounded history. Both surfaces use the same
//! request/context/sequence guards, so a late worker event can only be dropped.
//! All methods here are owner-thread state transitions; the AI client and its
//! blocking IO remain outside this module.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Persistent buffers are reserved at setup. Chunk ingestion uses only the
/// reserved stream capacity and therefore does not allocate on a frame path.
pub const max_prompt_bytes: usize = 16 * 1024;
pub const max_stream_bytes: usize = 256 * 1024;
pub const max_chunk_bytes: usize = 8 * 1024;
pub const max_chat_history_bytes: usize = 128 * 1024;
pub const max_chat_turns: usize = 64;

pub const Error = error{
    PromptTooLarge,
    StreamTooLarge,
    ChunkTooLarge,
    InvalidUtf8,
    SequenceMismatch,
    UnknownRequest,
    InvalidTarget,
    HistoryEntryTooLarge,
    OutOfMemory,
};

/// The two distinct AI surfaces. Inline actions must produce editor bytes;
/// chat responses are prose and are never implicitly interpreted as edits.
pub const Surface = enum { @"inline", chat };
pub const InlineKind = enum { replace, insert };
pub const Phase = enum { idle, waiting, streaming, complete, cancelled, failed };

/// Byte range and line identity captured when Ctrl-K was submitted. `start ==
/// end` is valid and is the explicit insert form; a replacement may also be an
/// empty result, which deletes the target when the caller applies it.
pub const LineTarget = struct {
    line: usize,
    start: usize,
    end: usize,
    kind: InlineKind,

    pub fn init(line: usize, start: usize, end: usize, kind: InlineKind) LineTarget {
        return .{ .line = line, .start = start, .end = end, .kind = kind };
    }

    pub fn isInsert(self: LineTarget) bool {
        return self.kind == .insert;
    }
};

/// A request is tagged with both the editor document generation and this
/// interaction's monotonically increasing context generation. The latter
/// prevents an event from a superseded request being accepted even if a
/// provider (or a test double) accidentally reuses an id.
pub const ContextTag = struct {
    document_generation: u64,
    context_generation: u64,
};
pub const RequestView = struct {
    id: i64,
    surface: Surface,
    inline_kind: ?InlineKind,
    prompt: []const u8,
    target: ?LineTarget,
    context: ContextTag,
};

pub const Request = RequestView;

/// Borrowed, explicit action returned to the editor integration layer. The
/// bytes point into this model and remain valid until the next interaction
/// mutation (or `acknowledgeApply`). A consumer must apply this through its
/// transaction layer; this module deliberately has no rope dependency.
pub const ApplyAction = struct {
    request_id: i64,
    context: ContextTag,
    target: LineTarget,
    kind: InlineKind,
    text: []const u8,
};

pub const ApplyPayload = ApplyAction;

/// Owned variant for integrations that need to enqueue an action. The caller
/// owns `text` and must call `deinit` exactly once.
pub const OwnedApplyAction = struct {
    allocator: Allocator,
    request_id: i64,
    context: ContextTag,
    target: LineTarget,
    kind: InlineKind,
    text: []u8,
    pub fn deinit(self: *OwnedApplyAction) void {
        self.allocator.free(self.text);
        self.* = undefined;
    }
};

pub const ChatRole = enum { user, assistant };

/// Borrowed view of one retained chat turn.
pub const ChatTurn = struct {
    role: ChatRole,
    content: []const u8,
};

const StoredTurn = struct {
    role: ChatRole,
    content: []u8,
};

const Active = struct {
    id: i64,
    surface: Surface,
    inline_kind: ?InlineKind,
    target: ?LineTarget,
    context: ContextTag,
    next_seq: u32 = 0,
    phase: Phase = .waiting,
    apply_claimed: bool = false,
};

pub const Interaction = struct {
    allocator: Allocator,
    prompt_buf: std.ArrayList(u8) = .empty,
    request_prompt: std.ArrayList(u8) = .empty,
    stream_buf: std.ArrayList(u8) = .empty,
    history: std.ArrayList(StoredTurn) = .empty,
    prompt_cursor: usize = 0,
    history_byte_count: usize = 0,
    context_counter: u64 = 0,
    active: ?Active = null,
    stale_chunks: u64 = 0,
    sequence_errors: u64 = 0,
    cancelled_requests: u64 = 0,

    /// Reserves all persistent capacities up front. The capacities are bounds,
    /// not hints: all stream appends after init are assume-capacity appends.
    pub fn init(allocator: Allocator) !Interaction {
        var self: Interaction = .{ .allocator = allocator };
        errdefer self.deinit();
        try self.prompt_buf.ensureTotalCapacity(allocator, max_prompt_bytes);
        try self.request_prompt.ensureTotalCapacity(allocator, max_prompt_bytes);
        try self.stream_buf.ensureTotalCapacity(allocator, max_stream_bytes);
        try self.history.ensureTotalCapacity(allocator, max_chat_turns);
        return self;
    }

    pub fn deinit(self: *Interaction) void {
        for (self.history.items) |turn| self.allocator.free(turn.content);
        self.history.deinit(self.allocator);
        self.stream_buf.deinit(self.allocator);
        self.request_prompt.deinit(self.allocator);
        self.prompt_buf.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn phase(self: *const Interaction) Phase {
        return if (self.active) |active_request| active_request.phase else .idle;
    }

    pub fn surface(self: *const Interaction) ?Surface {
        return if (self.active) |active_request| active_request.surface else null;
    }

    pub fn isInline(self: *const Interaction) bool {
        return self.surface() == .@"inline";
    }

    pub fn isChat(self: *const Interaction) bool {
        return self.surface() == .chat;
    }

    pub fn prompt(self: *const Interaction) []const u8 {
        return self.prompt_buf.items;
    }

    pub fn promptCursor(self: *const Interaction) usize {
        return self.prompt_cursor;
    }

    pub fn setPrompt(self: *Interaction, text: []const u8) !void {
        try validateText(text, max_prompt_bytes, error.PromptTooLarge);
        self.prompt_buf.clearRetainingCapacity();
        self.prompt_buf.appendSliceAssumeCapacity(text);
        self.prompt_cursor = text.len;
    }

    pub fn clearPrompt(self: *Interaction) void {
        self.prompt_buf.clearRetainingCapacity();
        self.prompt_cursor = 0;
    }

    /// Inserts at the prompt cursor. Cursor movement is codepoint aligned, and
    /// invalid UTF-8 is rejected before any state is changed.
    pub fn insertPrompt(self: *Interaction, text: []const u8) !void {
        try validateText(text, max_prompt_bytes -| self.prompt_buf.items.len, error.PromptTooLarge);
        const at = self.prompt_cursor;
        const old_len = self.prompt_buf.items.len;
        self.prompt_buf.items.len = old_len + text.len;
        std.mem.copyBackwards(u8, self.prompt_buf.items[at + text.len ..], self.prompt_buf.items[at..old_len]);
        @memcpy(self.prompt_buf.items[at .. at + text.len], text);
        self.prompt_cursor = at + text.len;
    }

    pub fn backspacePrompt(self: *Interaction) void {
        if (self.prompt_cursor == 0) return;
        const boundary = previousBoundary(self.prompt_buf.items, self.prompt_cursor);
        const n = self.prompt_buf.items.len;
        std.mem.copyForwards(u8, self.prompt_buf.items[boundary..], self.prompt_buf.items[self.prompt_cursor..n]);
        self.prompt_buf.items.len = n - (self.prompt_cursor - boundary);
        self.prompt_cursor = boundary;
    }

    pub fn deletePrompt(self: *Interaction) void {
        if (self.prompt_cursor >= self.prompt_buf.items.len) return;
        const end = nextBoundary(self.prompt_buf.items, self.prompt_cursor);
        const n = self.prompt_buf.items.len;
        std.mem.copyForwards(u8, self.prompt_buf.items[self.prompt_cursor..], self.prompt_buf.items[end..n]);
        self.prompt_buf.items.len = n - (end - self.prompt_cursor);
    }

    pub fn movePromptLeft(self: *Interaction) void {
        self.prompt_cursor = previousBoundary(self.prompt_buf.items, self.prompt_cursor);
    }

    pub fn movePromptRight(self: *Interaction) void {
        self.prompt_cursor = nextBoundary(self.prompt_buf.items, self.prompt_cursor);
    }

    pub fn activeRequestId(self: *const Interaction) ?i64 {
        return if (self.active) |active_request| active_request.id else null;
    }

    pub fn context(self: *const Interaction) ?ContextTag {
        return if (self.active) |active_request| active_request.context else null;
    }

    pub fn currentLineTarget(self: *const Interaction) ?LineTarget {
        return if (self.active) |active_request| active_request.target else null;
    }

    pub fn contextGeneration(self: *const Interaction) u64 {
        return self.context_counter;
    }
    /// Returns the immutable request data needed to route to ai.Client. The
    /// returned slices are borrowed; route/copy them before another mutation.
    pub fn request(self: *const Interaction) ?RequestView {
        const active = self.active orelse return null;
        return .{
            .id = active.id,
            .surface = active.surface,
            .inline_kind = active.inline_kind,
            .prompt = self.request_prompt.items,
            .target = active.target,
            .context = active.context,
        };
    }

    pub const pendingRequest = request;

    pub fn beginInline(self: *Interaction, request_id: i64, document_generation: u64, target: LineTarget, prompt_text: []const u8) !void {
        if (target.start > target.end) return error.InvalidTarget;
        if (target.kind == .insert and target.start != target.end) return error.InvalidTarget;
        try validateText(prompt_text, max_prompt_bytes, error.PromptTooLarge);
        self.start(request_id, .@"inline", target.kind, target, document_generation, prompt_text);
    }

    pub fn beginInlineFromPrompt(self: *Interaction, request_id: i64, document_generation: u64, target: LineTarget) !void {
        return self.beginInline(request_id, document_generation, target, self.prompt_buf.items);
    }

    pub fn beginInlineReplace(self: *Interaction, request_id: i64, document_generation: u64, line: usize, range_start: usize, end: usize, prompt_text: []const u8) !void {
        return self.beginInline(request_id, document_generation, .{ .line = line, .start = range_start, .end = end, .kind = .replace }, prompt_text);
    }

    pub fn beginInlineInsert(self: *Interaction, request_id: i64, document_generation: u64, line: usize, at: usize, prompt_text: []const u8) !void {
        return self.beginInline(request_id, document_generation, .{ .line = line, .start = at, .end = at, .kind = .insert }, prompt_text);
    }

    pub fn beginChat(self: *Interaction, request_id: i64, document_generation: u64, prompt_text: []const u8) !void {
        try validateText(prompt_text, max_prompt_bytes, error.PromptTooLarge);
        // The user turn is retained before the worker request is routed. A
        // canceled request still records what the user asked, as normal chat
        // clients do, but it can never become an editor apply payload.
        try self.appendTurn(.user, prompt_text);
        self.start(request_id, .chat, null, null, document_generation, prompt_text);
    }

    pub fn beginChatFromPrompt(self: *Interaction, request_id: i64, document_generation: u64) !void {
        return self.beginChat(request_id, document_generation, self.prompt_buf.items);
    }

    fn start(self: *Interaction, request_id: i64, surface_value: Surface, inline_kind: ?InlineKind, target: ?LineTarget, document_generation: u64, prompt_text: []const u8) void {
        self.cancelIfActive();
        self.context_counter +%= 1;
        if (self.context_counter == 0) self.context_counter = 1;
        self.request_prompt.clearRetainingCapacity();
        self.request_prompt.appendSliceAssumeCapacity(prompt_text);
        self.stream_buf.clearRetainingCapacity();
        self.active = .{
            .id = request_id,
            .surface = surface_value,
            .inline_kind = inline_kind,
            .target = target,
            .context = .{ .document_generation = document_generation, .context_generation = self.context_counter },
        };
    }

    fn cancelIfActive(self: *Interaction) void {
        if (self.active) |*active| {
            if (active.phase == .waiting or active.phase == .streaming) {
                active.phase = .cancelled;
                self.cancelled_requests += 1;
            }
        }
    }

    /// Appends an AI chunk after checking request id, context generation,
    /// strictly increasing sequence, per-chunk bound and total stream bound.
    /// False means the event was stale and was deliberately dropped.
    pub fn appendChunk(self: *Interaction, request_id: i64, seq: u32, document_generation: u64, chunk: []const u8) Error!bool {
        if (self.active == null) {
            self.stale_chunks += 1;
            return false;
        }
        const active = &self.active.?;
        if (active.id != request_id or (active.phase != .waiting and active.phase != .streaming) or active.context.document_generation != document_generation) {
            self.stale_chunks += 1;
            return false;
        }
        if (chunk.len > max_chunk_bytes) {
            active.phase = .failed;
            return error.ChunkTooLarge;
        }
        if (seq != active.next_seq) {
            self.sequence_errors += 1;
            active.phase = .failed;
            return error.SequenceMismatch;
        }
        if (chunk.len > max_stream_bytes -| self.stream_buf.items.len) {
            active.phase = .failed;
            return error.StreamTooLarge;
        }
        self.stream_buf.appendSliceAssumeCapacity(chunk);
        active.next_seq += 1;
        active.phase = .streaming;
        return true;
    }

    /// Full-tag form for integrations that retain the context tag alongside
    /// protocol events. It avoids trusting a document generation alone.
    pub fn appendChunkTagged(self: *Interaction, request_id: i64, seq: u32, tag: ContextTag, chunk: []const u8) Error!bool {
        const active = self.active orelse {
            self.stale_chunks += 1;
            return false;
        };
        if (!std.meta.eql(active.context, tag)) {
            self.stale_chunks += 1;
            return false;
        }
        return self.appendChunk(request_id, seq, tag.document_generation, chunk);
    }

    pub const appendChunkWithContext = appendChunkTagged;

    pub fn streamedText(self: *const Interaction) []const u8 {
        return self.stream_buf.items;
    }

    pub fn nextSequence(self: *const Interaction) u32 {
        return if (self.active) |active| active.next_seq else 0;
    }

    /// Marks a stream complete. Inline streams become eligible for an
    /// explicit apply payload; chat streams append their assistant turn.
    pub fn complete(self: *Interaction, request_id: i64, document_generation: u64) Error!bool {
        if (self.active == null) return false;
        const active = &self.active.?;
        if (active.id != request_id or active.context.document_generation != document_generation or (active.phase != .waiting and active.phase != .streaming)) {
            self.stale_chunks += 1;
            return false;
        }
        if (!std.unicode.utf8ValidateSlice(self.stream_buf.items)) {
            active.phase = .failed;
            return error.InvalidUtf8;
        }
        if (active.surface == .chat) try self.appendTurn(.assistant, self.stream_buf.items);
        active.phase = .complete;
        return true;
    }

    pub fn completeTagged(self: *Interaction, request_id: i64, tag: ContextTag) Error!bool {
        const active = self.active orelse {
            self.stale_chunks += 1;
            return false;
        };
        if (!std.meta.eql(active.context, tag)) {
            self.stale_chunks += 1;
            return false;
        }
        return self.complete(request_id, tag.document_generation);
    }

    pub const finish = complete;

    /// Explicitly drops a request and returns its id for a best-effort
    /// ai.Client.cancel call. No editor action is produced after cancellation.
    pub fn cancel(self: *Interaction) ?i64 {
        if (self.active == null) return null;
        const active = &self.active.?;
        if (active.phase == .cancelled) return null;
        if (active.phase == .waiting or active.phase == .streaming) {
            const id = active.id;
            self.cancelled_requests += 1;
            active.phase = .cancelled;
            return id;
        }
        return null;
    }

    /// Invalidates an interaction whose document context changed. The return
    /// value is the request id that should be canceled on the AI client.
    pub fn invalidate(self: *Interaction, document_generation: u64) ?i64 {
        if (self.active == null) return null;
        const active = &self.active.?;
        if (active.context.document_generation == document_generation) return null;
        if (active.phase == .waiting or active.phase == .streaming) return self.cancel();
        // A completed inline payload is just as stale as a live stream once
        // the document moves; make it unapplyable even though no worker
        // cancellation is needed anymore.
        if (active.phase == .complete) active.phase = .cancelled;
        return null;
    }

    pub fn hasApply(self: *const Interaction) bool {
        const active = self.active orelse return false;
        return active.surface == .@"inline" and active.phase == .complete;
    }

    /// Returns a borrowed apply action. `acknowledgeApply` must be called once
    /// the editor has committed the action through its transaction layer.
    pub fn applyAction(self: *Interaction) ?ApplyAction {
        if (self.active == null) return null;
        const active = &self.active.?;
        if (active.surface != .@"inline" or active.phase != .complete) return null;
        const target = active.target orelse return null;
        return .{ .request_id = active.id, .context = active.context, .target = target, .kind = target.kind, .text = self.stream_buf.items };
    }

    pub const takeApplyView = applyAction;

    /// Copies an apply action for a queue or another owner. Calling this does
    /// not acknowledge the interaction; the caller still owns the copy and
    /// must acknowledge (or discard) the source explicitly.
    pub fn copyApplyAction(self: *const Interaction, allocator: Allocator) !?OwnedApplyAction {
        const active = self.active orelse return null;
        if (active.surface != .@"inline" or active.phase != .complete) return null;
        const target = active.target orelse return null;
        const copy = try allocator.dupe(u8, self.stream_buf.items);
        return .{ .allocator = allocator, .request_id = active.id, .context = active.context, .target = target, .kind = target.kind, .text = copy };
    }

    pub fn acknowledgeApply(self: *Interaction) void {
        if (self.active == null) return;
        const active = &self.active.?;
        if (active.phase == .complete and active.surface == .@"inline") {
            self.active = null;
            self.stream_buf.clearRetainingCapacity();
            self.request_prompt.clearRetainingCapacity();
        }
    }

    pub fn appendTurn(self: *Interaction, role: ChatRole, content: []const u8) !void {
        try validateText(content, max_chat_history_bytes, error.HistoryEntryTooLarge);
        if (content.len > max_chat_history_bytes) return error.HistoryEntryTooLarge;
        while (self.history.items.len > 0 and
            (self.history_byte_count + content.len > max_chat_history_bytes or self.history.items.len >= max_chat_turns))
        {
            const old = self.history.orderedRemove(0);
            self.history_byte_count -= old.content.len;
            self.allocator.free(old.content);
        }
        const owned = self.allocator.dupe(u8, content) catch |err| return err;
        errdefer self.allocator.free(owned);
        self.history.appendAssumeCapacity(.{ .role = role, .content = owned });
        self.history_byte_count += owned.len;
    }

    pub fn historyCount(self: *const Interaction) usize {
        return self.history.items.len;
    }

    pub fn historyBytes(self: *const Interaction) usize {
        return self.history_byte_count;
    }

    pub fn historyAt(self: *const Interaction, index: usize) ?ChatTurn {
        if (index >= self.history.items.len) return null;
        const turn = self.history.items[index];
        return .{ .role = turn.role, .content = turn.content };
    }

    pub fn clearHistory(self: *Interaction) void {
        for (self.history.items) |turn| self.allocator.free(turn.content);
        self.history.clearRetainingCapacity();
        self.history_byte_count = 0;
    }
};

fn validateText(text: []const u8, limit: usize, too_large: Error) Error!void {
    if (text.len > limit) return too_large;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
}

fn previousBoundary(bytes: []const u8, cursor: usize) usize {
    var at = @min(cursor, bytes.len);
    if (at == 0) return 0;
    at -= 1;
    while (at > 0 and (bytes[at] & 0xc0) == 0x80) at -= 1;
    return at;
}

fn nextBoundary(bytes: []const u8, cursor: usize) usize {
    var at = @min(cursor, bytes.len);
    if (at >= bytes.len) return bytes.len;
    at += 1;
    while (at < bytes.len and (bytes[at] & 0xc0) == 0x80) at += 1;
    return at;
}

test "streaming accepts ordered chunks and emits an explicit inline apply" {
    var model = try Interaction.init(std.testing.allocator);
    defer model.deinit();
    try model.beginInline(7, 3, .{ .line = 4, .start = 10, .end = 16, .kind = .replace }, "rewrite");
    try std.testing.expect(try model.appendChunk(7, 0, 3, "new "));
    try std.testing.expect(try model.appendChunk(7, 1, 3, "text"));
    try std.testing.expect(try model.complete(7, 3));
    const action = model.applyAction() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(4, action.target.line);
    try std.testing.expectEqualStrings("new text", action.text);
    model.acknowledgeApply();
    try std.testing.expectEqual(Phase.idle, model.phase());
}

test "stale ids, generations, and sequence gaps cannot enter the stream" {
    var model = try Interaction.init(std.testing.allocator);
    defer model.deinit();
    try model.beginInline(9, 2, LineTarget.init(0, 0, 0, .insert), "x");
    try std.testing.expect(!(try model.appendChunk(8, 0, 2, "stale")));
    try std.testing.expect(!(try model.appendChunk(9, 0, 1, "stale")));
    try std.testing.expectError(error.SequenceMismatch, model.appendChunk(9, 2, 2, "gap"));
    try std.testing.expectEqual(@as(usize, 0), model.streamedText().len);
    try std.testing.expectEqual(@as(u64, 2), model.stale_chunks);
}

test "cancellation prevents completion and apply" {
    var model = try Interaction.init(std.testing.allocator);
    defer model.deinit();
    try model.beginInline(4, 1, LineTarget.init(2, 5, 9, .replace), "fix");
    try std.testing.expectEqual(@as(?i64, 4), model.cancel());
    try std.testing.expect(!(try model.appendChunk(4, 0, 1, "ignored")));
    try std.testing.expect(!(try model.complete(4, 1)));
    try std.testing.expect(model.applyAction() == null);
}

test "line target metadata distinguishes insert from replacement" {
    var model = try Interaction.init(std.testing.allocator);
    defer model.deinit();
    const target = LineTarget.init(12, 44, 44, .insert);
    try model.beginInline(21, 8, target, "add");
    const request = model.request() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Surface.@"inline", request.surface);
    try std.testing.expectEqual(InlineKind.insert, request.inline_kind.?);
    try std.testing.expect(request.target.?.isInsert());
}

test "chat history remains bounded by bytes and keeps newest turns" {
    var model = try Interaction.init(std.testing.allocator);
    defer model.deinit();
    try model.appendTurn(.user, "old");
    try model.appendTurn(.assistant, "reply");
    // Force byte eviction without depending on a particular turn count.
    const large: [max_chat_history_bytes - 2]u8 = @splat('z');
    try model.appendTurn(.user, &large);
    try std.testing.expect(model.historyBytes() <= max_chat_history_bytes);
    try std.testing.expect(model.historyCount() <= max_chat_turns);
    try std.testing.expectEqualStrings("zz", model.historyAt(model.historyCount() - 1).?.content[large.len - 2 ..]);
}

test "prompt editing is bounded and codepoint aware" {
    var model = try Interaction.init(std.testing.allocator);
    defer model.deinit();
    try model.setPrompt("a🙂c");
    model.movePromptLeft();
    model.backspacePrompt();
    try std.testing.expectEqualStrings("ac", model.prompt());
    try model.insertPrompt("!");
    try std.testing.expectEqualStrings("a!c", model.prompt());
}
