//! editor/highlight — tree-sitter incremental syntax highlighting (decision #7).
//!
//! A single `Highlighter` owns all tree-sitter C state (parser, tree, query,
//! query cursor) plus a private copy of the source bytes. That state lives
//! entirely on ONE worker thread (GOAL.md decision #12): the frame thread
//! never parses, it only
//!
//!   1. receives per-op mutation events through the command layer's
//!      `MutationObserver` (decision #15 — every mutation flows through the
//!      transaction layer, so observing it observes every mutation),
//!   2. coalesces them into `TSInputEdit` records (byte range + inserted
//!      bytes, the form `ts_tree_edit` consumes) and hands them to the
//!      worker through a bounded lock-free SPSC ring, and
//!   3. drains a results ring of token spans, dropping everything whose
//!      generation does not equal the current display generation
//!      (GOAL.md risk #6: stale async results are dropped by comparison).
//!
//! The worker keeps ONE tree across requests: each request's edits are folded
//! in with `ts_tree_edit` and the next parse reuses the edited tree, so
//! unchanged subtrees are reused — that is the incremental parse. The result
//! is byte-for-byte identical to a from-scratch parse (tree-sitter's
//! documented invariant); the property test below holds the worker to it.
//!
//! Threading/memory notes:
//!   - The rope is NOT shared with the worker (its refcounts are not atomic).
//!     The worker owns its own byte buffer; the frame thread transfers
//!     ownership of a full byte copy on seed/repair and, per edit, the tiny
//!     inserted text. Cross-thread heap frees (stale results) go through the
//!     same thread-safe allocator instance.
//!   - Frame-path contract (perf rule #2): steady-state frames only memcpy
//!     into pre-sized ring slots and allocate per-line kind arrays from the
//!     frame arena. Ring overflow (worker stalled for 8 requests) or an
//!     insert too big for the inline record falls back to a full reparse,
//!     which is the one path that may allocate on an input frame — the frame
//!     then ships a fresh byte copy (`provideFullSource`). Documented and
//!     rare; normal typing never hits it.
//!   - Wakeup: the worker polls the lock-free ring with a short adaptive
//!     sleep (see `workerMain`); the frame push itself is pure atomics and
//!     never blocks or locks.

const std = @import("std");
const state_mod = @import("state.zig");
const Range = @import("../buffer/rope.zig").Range;

const ts = @import("c_tree_sitter");

/// Exported by the vendored grammars' parser.c (vendor/tree-sitter-c,
/// vendor/tree-sitter-scheme, vendor/tree-sitter-clojure, see vendor/VENDOR.md);
/// linked statically into the editor binary.
extern fn tree_sitter_c() ?*const ts.TSLanguage;
extern fn tree_sitter_cpp() ?*const ts.TSLanguage;
extern fn tree_sitter_python() ?*const ts.TSLanguage;
extern fn tree_sitter_scheme() ?*const ts.TSLanguage;
extern fn tree_sitter_clojure() ?*const ts.TSLanguage;
/// Semantic token classes; `none` renders in the default text color.
pub const TokenKind = enum(u8) { none, comment, keyword, type, string, number, function, constant };

/// One highlighted byte range over the document the worker last parsed.
pub const TokenSpan = struct { start: usize, end: usize, kind: TokenKind };
pub const SyntaxSpan = struct {
    start: usize,
    end: usize,
    kind: enum { error_node, missing, suite_colon, definition },
    indent_columns: usize = 0,
};

pub const Grammar = struct {
    library: ?[]const u8 = null,
    symbol: ?[:0]const u8 = null,
    query: []const u8 = highlights_scm,
    /// Which statically-linked grammar answers when `library` is null.
    builtin: Builtin = .c,
};

pub const Builtin = enum { c, cpp, python, scheme, clojure };
pub const cpp_highlights = @embedFile("../extensions/c/highlights.scm") ++ "\n" ++ @embedFile("../extensions/c/cpp-highlights.scm");

/// Maps standard tree-sitter highlight capture families to nitro's compact
/// token palette. Qualifiers such as `@keyword.return` and
/// `@function.method.call` intentionally inherit their root capture. Unknown
/// captures (especially `@variable`, which would repaint every identifier)
/// stay unpainted.
fn kindForCapture(name: []const u8) ?TokenKind {
    const family = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
    if (std.mem.eql(u8, family, "keyword")) return .keyword;
    if (std.mem.eql(u8, family, "type") or std.mem.eql(u8, family, "module")) return .type;
    if (std.mem.eql(u8, family, "string") or std.mem.eql(u8, family, "character")) return .string;
    if (std.mem.eql(u8, family, "number") or std.mem.eql(u8, family, "float")) return .number;
    if (std.mem.eql(u8, family, "comment")) return .comment;
    if (std.mem.eql(u8, family, "function") or std.mem.eql(u8, family, "method") or std.mem.eql(u8, family, "constructor")) return .function;
    if (std.mem.eql(u8, family, "constant") or std.mem.eql(u8, family, "boolean")) return .constant;
    return null;
}

/// Minimal predicate-free adaptation of tree-sitter-c 0.24.2's
/// `queries/highlights.scm` (upstream also colors ALL-CAPS identifiers via a
/// `#match?` regex predicate this query engine does not evaluate — that rule
/// is dropped — and the operator/delimiter/property/label/variable rules are
/// omitted because unpainted text IS the default color). Captures are exactly
/// the set `kindForCapture` maps.
const highlights_scm = @embedFile("../extensions/c/highlights.scm");

// ---------------------------------------------------------------------------
// Handoff records
// ---------------------------------------------------------------------------

/// One buffer mutation, expressed the way `ts_tree_edit` wants it: the byte
/// range it rewrote plus the bytes inserted there (empty for a delete).
pub const Edit = struct { start: usize, old_end: usize, new_end: usize, text: []const u8 };

/// Inline (ring-slot) form of an edit: offsets fit u32 (buffers up to 4 GiB)
/// and inserted text is copied into the slot, so a request is self-contained
/// the moment it is pushed. An insert bigger than `max_inline_text` — or a
/// request needing more than `max_request_edits` records — falls back to a
/// full reparse instead (the frame thread then ships fresh bytes).
const max_request_edits = 64;
const max_inline_text = 32;

const EdRec = struct {
    start: u32,
    old_end: u32,
    text_len: u8,
    text: [max_inline_text]u8,
};

const PreviewJob = struct {
    const max_bytes = 1024 * 1024;
    const Cut = struct { at: usize, removed: usize };

    bytes: [max_bytes]u8 = undefined,
    composite: [max_bytes]u8 = undefined,
    composite_len: usize = 0,
    base: usize = 0,
    request_id: i64 = 0,
    cuts: [@import("diff.zig").max_runs]Cut = undefined,
    len: usize = 0,
    cut_count: usize = 0,
    revision: ?u64 = null,
    ready: std.atomic.Value(bool) = .init(true),
    result: ?[]TokenSpan = null,
    displayed: [max_bytes]u8 = undefined,
    displayed_len: usize = 0,
    displayed_request: i64 = 0,
    displayed_revision: ?u64 = null,
    displayed_tokens: ?[]TokenSpan = null,

    fn projectTokens(self: *PreviewJob, bytes: []const u8, previous: []const u8) void {
        const tokens = self.displayed_tokens orelse return;
        const max_common = @min(previous.len, bytes.len);
        const first = std.mem.findDiff(u8, previous, bytes) orelse return;
        var suffix: usize = 0;
        while (suffix < max_common - first and previous[previous.len - suffix - 1] == bytes[bytes.len - suffix - 1]) : (suffix += 1) {}
        shiftTokens(tokens, self.base + first, self.base + previous.len - suffix, bytes.len - suffix - first);
    }

    fn compositeOffset(self: *const PreviewJob, offset: usize, after: bool) usize {
        var lo: usize = 0;
        var hi = self.cut_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.cuts[mid].at < offset or (after and self.cuts[mid].at == offset)) lo = mid + 1 else hi = mid;
        }
        return offset + if (lo == 0) 0 else self.cuts[lo - 1].removed;
    }
};

pub const SyntaxCheck = enum { pending, valid, invalid };
const CEditCheck = struct {
    const body_open = "\nvoid nitro_edit_preview(void) {\n";
    const body_close = "\n}\n";

    bytes: [@import("streaming.zig").max_edit_bytes + body_open.len + body_close.len]u8 = undefined,
    len: usize = 0,
    request_id: ?i64 = null,
    ready: std.atomic.Value(bool) = .init(true),
    valid: bool = false,
};

const Request = struct {
    generation: u64,
    preview: ?*PreviewJob = null,
    c_edit_check: ?*CEditCheck = null,
    /// Full reparse: `seed` replaces the worker's whole byte buffer and the
    /// tree is discarded (the chained edits are superseded by it).
    full: bool = false,
    /// Owned by the worker once pushed; freed by it on consumption. Set only
    /// for `full` requests.
    seed: ?[]u8 = null,
    edits: [max_request_edits]EdRec = undefined,
    edit_count: usize = 0,
};

const Result = struct {
    generation: u64,
    /// Allocated with the highlighter's allocator; freed by whoever drops it.
    tokens: []TokenSpan,
    syntax: []SyntaxSpan,
};

/// Bounded SPSC ring with monotonic head/tail counters (no wraparound
/// ambiguity; slots are indexed modulo capacity). Producer and consumer each
/// touch one index with acquire/release. `push` returning false means FULL —
/// the producer decides what dropping means for its payload.
fn SpScRing(comptime T: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        slots: [capacity]T = undefined,
        head: std.atomic.Value(u64) = .init(0), // producer: next write slot
        tail: std.atomic.Value(u64) = .init(0), // consumer: next read slot

        pub fn push(self: *Self, item: T) bool {
            const h = self.head.load(.acquire);
            const t = self.tail.load(.acquire);
            if (h - t == capacity) return false;
            self.slots[@intCast(h % capacity)] = item;
            self.head.store(h + 1, .release);
            return true;
        }

        pub fn pop(self: *Self) ?T {
            const t = self.tail.load(.acquire);
            const h = self.head.load(.acquire);
            if (t == h) return null;
            const item = self.slots[@intCast(t % capacity)];
            self.tail.store(t + 1, .release);
            return item;
        }
    };
}

const request_capacity = 8;
const result_capacity = 8;
/// Worker idle poll: tight while work is arriving (typing freshness), backing
/// off when the highlighter is idle. The ring itself is lock-free; the poll
/// replaces a semaphore because Zig 0.16 has no Io-free semaphore primitive
/// and `std.Io.Semaphore` would put a mutex on the frame thread's post path.
/// Worst-case highlight freshness on the first keystroke after idle: 2ms plus
/// parse time.
const idle_poll_min_ns: u64 = 50_000; // 50µs
const idle_poll_max_ns: u64 = 2_000_000; // 2ms

/// Clock sleep without an Io instance (worker-thread idle wait).
extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;

fn sleepNs(ns: u64) void {
    if (@import("builtin").os.tag == .windows) {
        Sleep(@intCast(@max(ns / 1_000_000, 1)));
        return;
    }
    const req: std.c.timespec = .{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    _ = std.c.nanosleep(&req, null);
}

// ---------------------------------------------------------------------------
// Highlighter
// ---------------------------------------------------------------------------

pub const Highlighter = struct {
    allocator: std.mem.Allocator,

    // -- C state: worker thread only (once the thread exists) ---------------
    parser: *ts.TSParser,
    initialized: bool = false,
    startup: ?Grammar = null,
    library: ?std.DynLib = null,
    query: *ts.TSQuery,
    query_cursor: *ts.TSQueryCursor,
    tree: ?*ts.TSTree = null,
    source: std.ArrayList(u8) = .empty,

    // -- handoff (frame thread <-> worker) ----------------------------------
    requests: SpScRing(Request, request_capacity) = .{},
    results: SpScRing(Result, result_capacity) = .{},
    /// Frame -> worker: set by `destroy` to end the poll loop.
    stop: std.atomic.Value(bool) = .init(false),
    /// Spawned by `create` when `threaded`; joined by `destroy`.
    worker: ?std.Thread = null,
    /// Worker -> frame: set at init and whenever the worker loses confidence
    /// in its byte buffer (edit without a tree, failed parse); cleared once a
    /// full request is processed. Read via `needsFullSource`.
    needs_source: std.atomic.Value(bool) = .init(true),

    // -- frame-thread state (only the frame thread touches these) -----------
    pending: std.ArrayList(EdRec) = .empty,
    /// Set when a mutation cannot be represented as a chained inline record
    /// (oversized insert, ring pressure, OOM): the chained edits are unusable
    /// and the next request must be a full reparse.
    pending_overflow: bool = false,
    need_seed: bool = false,
    unsent_seed: ?[]u8 = null,
    /// A push was rejected (ring full); retry on the next `schedule`.
    unsent: bool = false,
    /// Idle-poll backoff for the worker (see `workerMain`).
    idle_poll_ns: u64 = idle_poll_min_ns,
    scheduled_gen: u64 = 0,
    /// Newest collected result; tokens are borrowed until the next
    /// `collect`/`destroy` (the frame derives per-line kind arrays from them,
    /// so nothing token-sized is copied per frame).
    current: ?Result = null,
    /// `current` was shifted through every edit since its parse (see
    /// `noteMutation`), so it still lines up with the text and keeps painting
    /// until the reparse for the new generation lands. Without this every
    /// keystroke rendered the whole document unpainted for a frame or more.
    current_shifted: bool = false,
    preview_job: ?*PreviewJob = null,
    c_edit_check: ?*CEditCheck = null,

    /// Heap-allocates the highlighter: the worker thread borrows the pointer,
    /// so a `Highlighter` must not move once running. `threaded` spawns the
    /// parse worker, which also loads/compiles its grammar and query. The
    /// startup inputs are copied before returning; tests pass `false` and drive `processRequests`
    /// synchronously for determinism.
    pub fn create(allocator: std.mem.Allocator, threaded: bool) !*Highlighter {
        return createGrammar(allocator, threaded, .{});
    }

    pub fn createGrammar(allocator: std.mem.Allocator, threaded: bool, grammar: Grammar) !*Highlighter {
        const self = try allocator.create(Highlighter);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .parser = undefined,
            .query = undefined,
            .query_cursor = undefined,
        };
        errdefer self.releaseParser();
        errdefer self.freeStartup();
        if (threaded) {
            self.startup = try copyGrammar(allocator, grammar);
            self.worker = try std.Thread.spawn(.{}, workerMain, .{self});
        } else try self.prepare(grammar);
        return self;
    }

    fn prepare(self: *Highlighter, grammar: Grammar) !void {
        self.parser = ts.ts_parser_new() orelse return error.ParserInitFailed;
        errdefer ts.ts_parser_delete(self.parser);
        var library: ?std.DynLib = null;
        errdefer if (@import("builtin").os.tag != .windows) if (library) |*lib| lib.close();
        const language = if (grammar.library) |path| blk: {
            // Zig 0.16's std.DynLib has no Windows backend. The shipped
            // grammars below remain native built-ins on every platform; only
            // user-supplied dynamic grammar packages are unavailable here.
            if (@import("builtin").os.tag == .windows) return error.LanguageMissing;
            library = try std.DynLib.open(path);
            const symbol = grammar.symbol orelse return error.LanguageMissing;
            const entry = library.?.lookup(*const fn () callconv(.c) ?*const ts.TSLanguage, symbol) orelse return error.LanguageMissing;
            break :blk entry() orelse return error.LanguageMissing;
        } else switch (grammar.builtin) {
            .c => tree_sitter_c() orelse return error.LanguageMissing,
            .cpp => tree_sitter_cpp() orelse return error.LanguageMissing,
            .python => tree_sitter_python() orelse return error.LanguageMissing,
            .scheme => tree_sitter_scheme() orelse return error.LanguageMissing,
            .clojure => tree_sitter_clojure() orelse return error.LanguageMissing,
        };
        if (!ts.ts_parser_set_language(self.parser, language)) return error.LanguageMissing;

        var error_offset: u32 = 0;
        var query_error_type: c_uint = ts.TSQueryErrorNone;
        self.query = ts.ts_query_new(
            language,
            grammar.query.ptr,
            @intCast(grammar.query.len),
            &error_offset,
            @ptrCast(&query_error_type),
        ) orelse {
            std.debug.print(
                "tree-sitter: highlights query failed to compile at byte {d} ({s})\n",
                .{ error_offset, queryErrorName(query_error_type) },
            );
            return error.QueryCompileFailed;
        };
        errdefer ts.ts_query_delete(self.query);
        self.query_cursor = ts.ts_query_cursor_new() orelse return error.QueryCursorFailed;
        errdefer ts.ts_query_cursor_delete(self.query_cursor);

        self.library = library;
        self.initialized = true;
    }

    fn copyGrammar(allocator: std.mem.Allocator, grammar: Grammar) !Grammar {
        const query = try allocator.dupe(u8, grammar.query);
        errdefer allocator.free(query);
        const library = if (grammar.library) |path| try allocator.dupe(u8, path) else null;
        errdefer if (library) |path| allocator.free(path);
        const symbol = if (grammar.symbol) |name| try allocator.dupeSentinel(u8, name, 0) else null;
        return .{ .query = query, .library = library, .symbol = symbol, .builtin = grammar.builtin };
    }

    fn freeStartup(self: *Highlighter) void {
        if (self.startup) |grammar| {
            self.allocator.free(grammar.query);
            if (grammar.library) |path| self.allocator.free(path);
            if (grammar.symbol) |symbol| self.allocator.free(symbol);
            self.startup = null;
        }
    }

    fn releaseParser(self: *Highlighter) void {
        if (!self.initialized) return;
        ts.ts_query_cursor_delete(self.query_cursor);
        ts.ts_query_delete(self.query);
        ts.ts_parser_delete(self.parser);
        if (@import("builtin").os.tag != .windows) if (self.library) |*lib| lib.close();
        self.library = null;
        self.initialized = false;
    }

    /// Stops the worker (if any) and frees everything. Joins before any free
    /// the worker could race with.
    pub fn destroy(self: *Highlighter) void {
        if (self.worker) |w| {
            self.stop.store(true, .release);
            w.join();
            self.worker = null;
        }
        if (self.current) |res| self.freeResult(res);
        self.current = null;
        while (self.results.pop()) |res| self.freeResult(res);
        // A queued full-reparse request owns its seed until the worker consumes
        // it; the worker is joined above, so nothing else will ever free these.
        while (self.requests.pop()) |req| {
            if (req.seed) |seed| self.allocator.free(seed);
        }
        if (self.unsent_seed) |seed| self.allocator.free(seed);
        self.unsent_seed = null;
        if (self.preview_job) |job| {
            if (job.result) |spans| self.allocator.free(spans);
            if (job.displayed_tokens) |spans| self.allocator.free(spans);
            self.allocator.destroy(job);
        }
        if (self.c_edit_check) |job| self.allocator.destroy(job);
        self.pending.deinit(self.allocator);
        self.source.deinit(self.allocator);
        if (self.tree) |t| ts.ts_tree_delete(t);
        self.tree = null;
        self.releaseParser();
        self.freeStartup();
        self.allocator.destroy(self);
    }

    // -- frame thread ---------------------------------------------------------

    /// Installs this highlighter as the editor state's mutation observer.
    /// Call before the first mutation.
    pub fn observe(self: *Highlighter, editor_state: *state_mod.EditorState) void {
        editor_state.setMutationObserver(.{ .ctx = self, .onMutation = onMutationTrampoline });
    }

    fn onMutationTrampoline(
        ctx: *anyopaque,
        start: usize,
        old_end: usize,
        new_end: usize,
        inserted: []const u8,
    ) void {
        const self: *Highlighter = @ptrCast(@alignCast(ctx));
        self.noteMutation(start, old_end, new_end, inserted);
    }

    /// Frame thread, from the command layer's observer: records one buffer
    /// mutation for the next request. An oversized insert, a full pending
    /// list, or OOM poisons the chain -> full reparse (see struct docs).
    fn noteMutation(self: *Highlighter, start: usize, old_end: usize, new_end: usize, inserted: []const u8) void {
        _ = new_end; // derivable: start + inserted.len
        if (self.current) |current| {
            shiftTokens(current.tokens, start, old_end, inserted.len);
            shiftSyntax(current.syntax, start, old_end, inserted.len);
            self.current_shifted = true;
        }
        if (self.pending_overflow) return; // chain already unusable
        if (inserted.len > max_inline_text or
            self.pending.items.len == max_request_edits or
            start > std.math.maxInt(u32) or old_end > std.math.maxInt(u32))
        {
            self.pending_overflow = true;
            return;
        }
        var rec: EdRec = .{
            .start = @intCast(start),
            .old_end = @intCast(old_end),
            .text_len = @intCast(inserted.len),
            .text = undefined,
        };
        @memcpy(rec.text[0..inserted.len], inserted);
        self.pending.append(self.allocator, rec) catch {
            self.pending_overflow = true;
        };
    }

    /// True when the caller must ship a full byte copy before the next
    /// `schedule` can push anything: first seed, poisoned chain, or the worker
    /// signaled a lost source (failed parse / missing tree).
    pub fn needsFullSource(self: *const Highlighter) bool {
        return self.need_seed or self.pending_overflow or self.needs_source.load(.acquire);
    }

    /// Transfers ownership of `bytes` (the exact current buffer content) to
    /// the highlighter for the next full request. Supersedes any poisoned
    /// edit chain.
    pub fn provideFullSource(self: *Highlighter, bytes: []u8) void {
        if (self.unsent_seed) |old| self.allocator.free(old);
        self.unsent_seed = bytes;
        self.need_seed = true;
        self.pending_overflow = false;
        self.unsent = false;
        self.pending.clearRetainingCapacity();
    }

    /// Frame thread, once per frame after mutations were applied: pushes one
    /// request when there is anything new. Never blocks; a full ring or a
    /// missing seed just defers to the next frame (pending edits are retained
    /// and merged, so no edit is ever lost).
    pub fn schedule(self: *Highlighter, generation: u64) void {
        if (self.needsFullSource()) {
            // Full reparse path; requires the frame to have called
            // `provideFullSource` first, otherwise wait for it.
            const seed = self.unsent_seed orelse return;
            const req: Request = .{ .generation = generation, .full = true, .seed = seed };
            if (!self.requests.push(req)) return; // keep the seed; retry next frame
            self.unsent_seed = null;
            self.need_seed = false;
            self.pending_overflow = false;
            self.pending.clearRetainingCapacity();
            self.unsent = false;
            self.scheduled_gen = generation;
            return;
        }
        if (!self.unsent and generation == self.scheduled_gen) return;
        if (self.pending.items.len == 0) return; // every gen bump comes with edits

        var req: Request = .{ .generation = generation, .edit_count = self.pending.items.len };
        for (self.pending.items, 0..) |rec, i| req.edits[i] = rec;
        if (!self.requests.push(req)) {
            self.unsent = true;
            return;
        }
        self.pending.clearRetainingCapacity();
        self.unsent = false;
        self.scheduled_gen = generation;
    }
    /// Frame thread: drains the results ring. Results whose generation does
    /// not equal `display_generation` are freed and dropped (risk #6); the
    /// newest matching one becomes `tokens()`. A previously kept result whose
    /// generation no longer matches the display generation is dropped too —
    /// stale tokens are never rendered.
    pub fn collect(self: *Highlighter, display_generation: u64) void {
        while (self.results.pop()) |res| {
            if (res.generation == display_generation) {
                if (self.current) |old| {
                    if (old.generation == res.generation and !self.current_shifted) {
                        self.freeResult(res);
                        continue;
                    }
                    self.freeResult(old);
                }
                self.current = res;
                self.current_shifted = false;
            } else {
                self.freeResult(res);
            }
        }
        // An older result shifted through the edits since still lines up
        // and keeps painting; an unshifted one would paint the wrong bytes.
        if (self.current) |res| {
            if (res.generation != display_generation and !self.current_shifted) {
                self.freeResult(res);
                self.current = null;
            }
        }
    }

    /// Borrowed highlight tokens for the display generation passed to the
    /// last `collect`, or null when nothing matches (render unpainted).
    pub fn tokens(self: *const Highlighter) ?[]const TokenSpan {
        return if (self.current) |res| res.tokens else null;
    }
    /// Structure decisions (Python indentation) need the exact parse, so a
    /// shifted result is not offered here.
    pub fn syntax(self: *const Highlighter, generation: u64) []const SyntaxSpan {
        return self.exactSyntax(generation) orelse &.{};
    }

    /// An empty result means the parse finished with no collected spans.
    pub fn exactSyntax(self: *const Highlighter, generation: u64) ?[]const SyntaxSpan {
        const current = self.current orelse return null;
        return if (current.generation == generation and !self.current_shifted) current.syntax else null;
    }

    /// Reserve the worker's preview input once, at explicit edit startup.
    pub fn preparePreview(self: *Highlighter) !void {
        if (self.preview_job != null) return;
        const job = try self.allocator.create(PreviewJob);
        job.* = .{};
        self.preview_job = job;
    }

    pub fn prepareCEditCheck(self: *Highlighter) !void {
        if (self.c_edit_check != null) return;
        const job = try self.allocator.create(CEditCheck);
        job.* = .{};
        self.c_edit_check = job;
    }

    /// Validate only generated fragments, so syntax errors already present
    /// elsewhere in the source cannot discard an otherwise valid proposal.
    pub fn checkCEdit(self: *Highlighter, request_id: i64, file_scope: []const u8, body: []const u8) SyntaxCheck {
        const job = self.c_edit_check orelse return .invalid;
        if (!job.ready.load(.acquire)) return .pending;
        if (job.request_id == request_id) return if (job.valid) .valid else .invalid;
        const slices = [_][]const u8{ file_scope, CEditCheck.body_open, body, CEditCheck.body_close };
        job.len = 0;
        for (slices) |slice| {
            if (slice.len > job.bytes.len - job.len) return .invalid;
            @memcpy(job.bytes[job.len..][0..slice.len], slice);
            job.len += slice.len;
        }
        job.request_id = request_id;
        job.ready.store(false, .monotonic);
        if (!self.requests.push(.{ .generation = 0, .c_edit_check = job })) {
            job.request_id = null;
            job.ready.store(true, .monotonic);
        }
        return .pending;
    }

    /// The mailbox takes one snapshot at a time. Doomed diff bytes are
    /// removed before parsing, and the worker maps tokens back across the gaps.
    pub fn previewTokens(self: *Highlighter, request_id: i64, revision: u64, bytes: []const u8, base: usize, deleted: []const Range) []const TokenSpan {
        const job = self.preview_job orelse return &.{};
        if (bytes.len > job.bytes.len or deleted.len > job.cuts.len) return &.{};
        if (job.displayed_request != request_id) {
            if (job.displayed_tokens) |spans| self.allocator.free(spans);
            job.displayed_tokens = null;
            job.displayed_request = request_id;
            job.displayed_revision = null;
        }
        const ready = job.ready.load(.acquire);
        if (ready and job.result != null and job.request_id == request_id) {
            if (job.displayed_tokens) |spans| self.allocator.free(spans);
            job.displayed_tokens = job.result;
            job.result = null;
            job.projectTokens(bytes, job.composite[0..job.composite_len]);
        } else if (job.displayed_revision != revision) {
            job.projectTokens(bytes, job.displayed[0..job.displayed_len]);
        }
        if (job.displayed_revision != revision) {
            @memcpy(job.displayed[0..bytes.len], bytes);
            job.displayed_len = bytes.len;
            job.displayed_revision = revision;
        }
        const visible_spans = job.displayed_tokens orelse &.{};
        if (!ready or (job.request_id == request_id and job.revision == revision)) return visible_spans;

        if (job.result) |spans| self.allocator.free(spans);
        job.result = null;
        var source_at: usize = 0;
        var output_at: usize = 0;
        for (deleted, 0..) |range, i| {
            const keep = bytes[source_at .. range.start - base];
            @memcpy(job.bytes[output_at..][0..keep.len], keep);
            output_at += keep.len;
            source_at = range.end - base;
            job.cuts[i] = .{ .at = output_at, .removed = source_at - output_at };
        }
        const tail = bytes[source_at..];
        @memcpy(job.bytes[output_at..][0..tail.len], tail);
        job.len = output_at + tail.len;
        job.cut_count = deleted.len;
        @memcpy(job.composite[0..bytes.len], bytes);
        job.composite_len = bytes.len;
        job.base = base;
        job.request_id = request_id;
        job.revision = revision;
        job.ready.store(false, .monotonic);
        if (!self.requests.push(.{ .generation = 0, .preview = job })) {
            job.revision = null;
            job.ready.store(true, .monotonic);
        }
        return visible_spans;
    }

    pub fn previewPending(self: *const Highlighter) bool {
        const job = self.preview_job orelse return false;
        return !job.ready.load(.acquire) or job.result != null;
    }

    fn highlightPreview(self: *Highlighter, job: *PreviewJob) void {
        defer job.ready.store(true, .release);
        const bytes = job.bytes[0..job.len];
        const tree = ts.ts_parser_parse_string_encoding(self.parser, null, bytes.ptr, @intCast(bytes.len), ts.TSInputEncodingUTF8) orelse return;
        defer ts.ts_tree_delete(tree);
        const spans = self.collectCaptures(tree, bytes) catch return;
        for (spans) |*span| {
            span.start = job.base + job.compositeOffset(span.start, true);
            span.end = job.base + job.compositeOffset(span.end, false);
        }
        job.result = spans;
    }

    fn validateCEdit(self: *Highlighter, job: *CEditCheck) void {
        defer job.ready.store(true, .release);
        job.valid = false;
        const tree = ts.ts_parser_parse_string_encoding(self.parser, null, &job.bytes, @intCast(job.len), ts.TSInputEncodingUTF8) orelse return;
        defer ts.ts_tree_delete(tree);
        job.valid = !ts.ts_node_has_error(ts.ts_tree_root_node(tree));
    }

    fn freeResult(self: *Highlighter, result: Result) void {
        self.allocator.free(result.tokens);
        self.allocator.free(result.syntax);
    }
    fn workerMain(self: *Highlighter) void {
        if (self.stop.load(.acquire)) return;
        if (self.startup) |grammar| {
            self.prepare(grammar) catch |err| {
                std.debug.print("nitro: syntax preparation failed ({s}); using the default grammar\n", .{@errorName(err)});
                self.prepare(.{}) catch return;
            };
            self.freeStartup();
        }
        while (!self.stop.load(.acquire)) {
            if (self.requests.head.load(.acquire) != self.requests.tail.load(.acquire)) {
                self.idle_poll_ns = idle_poll_min_ns;
                self.processRequests() catch {
                    // The byte buffer and the tree may now disagree with
                    // every future chained request; force a full reseed.
                    self.needs_source.store(true, .release);
                };
            } else {
                sleepNs(self.idle_poll_ns);
                self.idle_poll_ns = @min(self.idle_poll_ns * 2, idle_poll_max_ns);
            }
        }
    }

    /// Applies EVERY queued request in order (chained `ts_tree_edit`s + source
    /// splices), parsing after each full request and once at the end, then
    /// runs the highlights query and publishes one result per parse, stamped
    /// with that parse's newest request generation. Runs on the worker thread;
    /// tests call it directly with `threaded = false`.
    pub fn processRequests(self: *Highlighter) !void {
        var chained_gen: u64 = 0;
        var have_chained = false;
        while (self.requests.pop()) |req| {
            if (req.preview) |job| {
                self.highlightPreview(job);
            } else if (req.c_edit_check) |job| {
                self.validateCEdit(job);
            } else if (req.full) {
                const seed = req.seed.?;
                self.source.clearRetainingCapacity();
                try self.source.appendSlice(self.allocator, seed);
                self.allocator.free(seed);
                if (self.tree) |t| ts.ts_tree_delete(t);
                self.tree = null;
                try self.parseAndPublish(req.generation);
            } else {
                for (req.edits[0..req.edit_count]) |rec| try self.applyEdit(rec);
                chained_gen = req.generation;
                have_chained = true;
            }
        }
        if (have_chained) try self.parseAndPublish(chained_gen);
    }

    /// Splices one record into the worker's byte buffer and folds the same
    /// change into the tree. Inconsistent records abort with `error.Desync`
    /// (the caller falls back to a full reseed) rather than parsing lies.
    fn applyEdit(self: *Highlighter, rec: EdRec) !void {
        const len = self.source.items.len;
        const start: usize = rec.start;
        const old_end: usize = rec.old_end;
        const text = rec.text[0..rec.text_len];
        const new_end = start + text.len;
        if (start > len or old_end < start or old_end > len or new_end > std.math.maxInt(u32)) {
            return error.Desync;
        }
        const start_point = pointAt(self.source.items, start);
        const old_end_point = pointAt(self.source.items, old_end);

        try self.source.replaceRange(self.allocator, start, old_end - start, text);

        const t = self.tree orelse return error.Desync;
        ts.ts_tree_edit(t, &.{
            .start_byte = rec.start,
            .old_end_byte = rec.old_end,
            .new_end_byte = @intCast(new_end),
            .start_point = start_point,
            .old_end_point = old_end_point,
            .new_end_point = pointAt(self.source.items, new_end),
        });
    }

    fn parseAndPublish(self: *Highlighter, generation: u64) !void {
        const bytes: []const u8 = self.source.items;
        const new_tree = ts.ts_parser_parse_string_encoding(
            self.parser,
            self.tree,
            if (bytes.len == 0) "" else bytes.ptr,
            @intCast(bytes.len),
            ts.TSInputEncodingUTF8,
        ) orelse return error.ParseFailed;
        if (self.tree) |t| ts.ts_tree_delete(t);
        self.tree = new_tree;
        self.needs_source.store(false, .release);

        const spans = try self.collectCaptures(new_tree, bytes);
        errdefer self.allocator.free(spans);
        const structure = try self.collectSyntax();
        // Only the newest result matters; if the ring is full the frame has
        // already missed everything older anyway.
        const result: Result = .{ .generation = generation, .tokens = spans, .syntax = structure };
        if (!self.results.push(result)) {
            self.freeResult(result);
        }
    }

    /// Extract error/missing nodes and real suite delimiters on the parse
    /// worker. The UI receives immutable, generation-tagged byte ranges.
    fn collectSyntax(self: *Highlighter) ![]SyntaxSpan {
        var spans: std.ArrayList(SyntaxSpan) = .empty;
        errdefer spans.deinit(self.allocator);
        var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(self.tree.?));
        defer ts.ts_tree_cursor_delete(&cursor);
        while (true) {
            const node = ts.ts_tree_cursor_current_node(&cursor);
            const kind = std.mem.span(ts.ts_node_type(node));
            const missing = ts.ts_node_is_missing(node);
            if (missing or ts.ts_node_is_error(node)) {
                try spans.append(self.allocator, .{
                    .start = ts.ts_node_start_byte(node),
                    .end = ts.ts_node_end_byte(node),
                    .kind = if (missing) .missing else .error_node,
                });
            } else if (std.mem.eql(u8, kind, "function_definition") or std.mem.eql(u8, kind, "class_definition")) {
                const parent = ts.ts_node_parent(node);
                const definition = if (!ts.ts_node_is_null(parent) and std.mem.eql(u8, std.mem.span(ts.ts_node_type(parent)), "decorated_definition"))
                    parent
                else
                    node;
                try spans.append(self.allocator, .{
                    .start = ts.ts_node_start_byte(definition),
                    .end = ts.ts_node_end_byte(definition),
                    .kind = .definition,
                });
            } else if (std.mem.eql(u8, kind, ":")) {
                const parent = ts.ts_node_parent(node);
                var child: u32 = 0;
                while (child < ts.ts_node_named_child_count(parent)) : (child += 1) {
                    const sibling = ts.ts_node_named_child(parent, child);
                    if (std.mem.eql(u8, std.mem.span(ts.ts_node_type(sibling)), "block")) {
                        try spans.append(self.allocator, .{
                            .start = ts.ts_node_start_byte(node),
                            .end = ts.ts_node_end_byte(node),
                            .kind = .suite_colon,
                            .indent_columns = @import("python_indent.zig").prefix(self.source.items, ts.ts_node_start_byte(parent)).columns + 4,
                        });
                        break;
                    }
                }
            }
            if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
            while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
                if (!ts.ts_tree_cursor_goto_parent(&cursor)) return spans.toOwnedSlice(self.allocator);
            }
        }
    }

    /// The C query API intentionally leaves predicate evaluation to the host.
    /// Standard highlight queries use predicates for identifiers such as Lua's
    /// `self`, built-in names, and constants. Applying their captures without
    /// evaluating the predicate paints every identifier in the match. We support
    /// the exact-name predicates and reject regex/unknown predicates rather than
    /// silently widening their scope.
    fn queryString(self: *Highlighter, value_id: u32) []const u8 {
        var len: u32 = 0;
        const ptr = ts.ts_query_string_value_for_id(self.query, value_id, &len);
        return ptr[0..len];
    }

    fn captureText(bytes: []const u8, match: *const ts.TSQueryMatch, capture_id: u32) ?[]const u8 {
        if (match.capture_count == 0 or match.captures == null) return null;
        for (match.captures[0..match.capture_count]) |capture| {
            if (capture.index != capture_id) continue;
            const start: usize = ts.ts_node_start_byte(capture.node);
            const end: usize = ts.ts_node_end_byte(capture.node);
            if (end <= bytes.len) return bytes[start..end];
            return null;
        }
        return null;
    }

    fn predicatesMatch(self: *Highlighter, bytes: []const u8, match: *const ts.TSQueryMatch) bool {
        var step_count: u32 = 0;
        const steps = ts.ts_query_predicates_for_pattern(self.query, match.pattern_index, &step_count) orelse return true;
        var index: usize = 0;
        while (index < step_count) {
            if (steps[index].type == ts.TSQueryPredicateStepTypeDone) {
                index += 1;
                continue;
            }
            if (steps[index].type != ts.TSQueryPredicateStepTypeString) return false;
            const operator = self.queryString(steps[index].value_id);
            index += 1;

            var capture_id: ?u32 = null;
            var values: [16][]const u8 = undefined;
            var value_count: usize = 0;
            while (index < step_count and steps[index].type != ts.TSQueryPredicateStepTypeDone) : (index += 1) {
                switch (steps[index].type) {
                    ts.TSQueryPredicateStepTypeCapture => {
                        if (capture_id == null) capture_id = steps[index].value_id;
                    },
                    ts.TSQueryPredicateStepTypeString => {
                        if (value_count == values.len) return false;
                        values[value_count] = self.queryString(steps[index].value_id);
                        value_count += 1;
                    },
                    ts.TSQueryPredicateStepTypeDone => unreachable,
                    else => return false,
                }
            }
            if (index < step_count) index += 1;
            const text = (if (capture_id) |id| captureText(bytes, match, id) else null) orelse return false;
            if (std.mem.eql(u8, operator, "eq?")) {
                if (value_count != 1 or !std.mem.eql(u8, text, values[0])) return false;
            } else if (std.mem.eql(u8, operator, "any-of?")) {
                var found = false;
                for (values[0..value_count]) |value| {
                    if (std.mem.eql(u8, text, value)) {
                        found = true;
                        break;
                    }
                }
                if (!found) return false;
            } else {
                return false;
            }
        }
        return true;
    }

    /// Runs the highlights query over the current tree and returns the captured
    /// spans sorted ascending by start (equal starts: longer span first, so the
    /// more specific shorter span wins the overlap in `lineKinds`).
    fn collectCaptures(self: *Highlighter, tree: *ts.TSTree, bytes: []const u8) ![]TokenSpan {
        var spans: std.ArrayList(TokenSpan) = .empty;
        errdefer spans.deinit(self.allocator);

        ts.ts_query_cursor_exec(self.query_cursor, self.query, ts.ts_tree_root_node(tree));
        var match: ts.TSQueryMatch = undefined;
        while (ts.ts_query_cursor_next_match(self.query_cursor, &match)) {
            if (!self.predicatesMatch(bytes, &match)) continue;
            for (match.captures[0..match.capture_count]) |cap| {
                var name_len: u32 = 0;
                const name_ptr = ts.ts_query_capture_name_for_id(self.query, cap.index, &name_len);
                const kind = kindForCapture(name_ptr[0..name_len]) orelse continue;
                const start: usize = ts.ts_node_start_byte(cap.node);
                const end: usize = ts.ts_node_end_byte(cap.node);
                if (end > start) try spans.append(self.allocator, .{ .start = start, .end = end, .kind = kind });
            }
        }

        const out = try spans.toOwnedSlice(self.allocator);
        std.mem.sort(TokenSpan, out, {}, tokenLessThan);
        return out;
    }
};

fn queryErrorName(code: c_uint) []const u8 {
    return switch (code) {
        ts.TSQueryErrorNone => "none",
        ts.TSQueryErrorSyntax => "syntax",
        ts.TSQueryErrorNodeType => "node type",
        ts.TSQueryErrorField => "field",
        ts.TSQueryErrorCapture => "capture",
        ts.TSQueryErrorStructure => "structure",
        ts.TSQueryErrorLanguage => "language",
        else => "unknown",
    };
}

/// Sort order for token spans: start ascending; equal starts put the LONGER
/// span first so `lineKinds`' last-writer-wins overlap rule prefers the
/// shorter (more specific) span.
fn tokenLessThan(_: void, a: TokenSpan, b: TokenSpan) bool {
    if (a.start != b.start) return a.start < b.start;
    if (a.end != b.end) return a.end > b.end;
    return @backingInt(a.kind) > @backingInt(b.kind);
}

/// TSPoint for a byte offset: row counts newlines, column counts bytes since
/// the last newline. O(offset) — parse-worker cost, never frame cost.
fn pointAt(bytes: []const u8, offset: usize) ts.TSPoint {
    const clamped = @min(offset, bytes.len);
    var row: u32 = 0;
    var line_start: usize = 0;
    for (bytes[0..clamped], 0..) |b, i| {
        if (b == '\n') {
            row += 1;
            line_start = i + 1;
        }
    }
    return .{ .row = row, .column = @intCast(clamped - line_start) };
}

// ---------------------------------------------------------------------------
// Frame-side mapping (pure; allocation is the caller's arena)
// ---------------------------------------------------------------------------

/// Per-codepoint token kinds for one display line. `tokens` are byte spans
/// over the parsed document; `line` starts at document byte `line_start`.
/// A codepoint is painted by the LAST sorted span that covers any of its
/// bytes (see `tokenLessThan`: shorter, more specific spans sort later).
/// Invalid UTF-8 degrades gracefully (continuation bytes add no codepoint);
/// display lines are valid UTF-8 in practice — the rope enforces it.
/// Maps a byte offset through one edit that replaced [start, old_end) with
/// `inserted_len` bytes: before the edit it stays, after it moves by the
/// length change, inside the removed range it collapses to the edit start.
/// At the edit point itself, `after` decides which side text inserted there
/// lands on: span starts move past it, span ends stay before it, so typing
/// next to a token never paints the new text with the token's colour.
fn shiftOffset(offset: usize, start: usize, old_end: usize, inserted_len: usize, after: bool) usize {
    if (offset < start or (offset == start and !after)) return offset;
    if (offset >= old_end) return offset - (old_end - start) + inserted_len;
    return start;
}

fn shiftTokens(spans: []TokenSpan, start: usize, old_end: usize, inserted_len: usize) void {
    for (spans) |*span| {
        span.start = shiftOffset(span.start, start, old_end, inserted_len, true);
        span.end = @max(span.start, shiftOffset(span.end, start, old_end, inserted_len, false));
    }
}

fn shiftSyntax(spans: []SyntaxSpan, start: usize, old_end: usize, inserted_len: usize) void {
    for (spans) |*span| {
        span.start = shiftOffset(span.start, start, old_end, inserted_len, true);
        span.end = @max(span.start, shiftOffset(span.end, start, old_end, inserted_len, false));
    }
}

test "tokens shift through inserts and deletes instead of vanishing" {
    var spans = [_]TokenSpan{
        .{ .start = 0, .end = 3, .kind = .keyword },
        .{ .start = 4, .end = 9, .kind = .function },
        .{ .start = 12, .end = 15, .kind = .number },
    };
    // Insert 2 bytes at 4 (before the second token).
    shiftTokens(&spans, 4, 4, 2);
    try std.testing.expectEqual(@as(usize, 3), spans[0].end);
    try std.testing.expectEqual(@as(usize, 6), spans[1].start);
    try std.testing.expectEqual(@as(usize, 14), spans[2].start);
    // Delete [6, 8): the second token loses its first two bytes.
    shiftTokens(&spans, 6, 8, 0);
    try std.testing.expectEqual(@as(usize, 6), spans[1].start);
    try std.testing.expectEqual(@as(usize, 9), spans[1].end);
    try std.testing.expectEqual(@as(usize, 12), spans[2].start);
}

pub fn lineKinds(
    allocator: std.mem.Allocator,
    tokens: []const TokenSpan,
    line: []const u8,
    line_start: usize,
) ![]TokenKind {
    var cp_count: usize = 0;
    for (line) |b| {
        if ((b & 0xC0) != 0x80) cp_count += 1;
    }
    const kinds = try allocator.alloc(TokenKind, cp_count);
    @memset(kinds, .none);

    var cp: usize = 0;
    var byte: usize = 0;
    var tok: usize = 0;
    while (byte < line.len) {
        const cp_start = line_start + byte;
        var cp_end_byte = byte + 1;
        while (cp_end_byte < line.len and (line[cp_end_byte] & 0xC0) == 0x80) cp_end_byte += 1;
        const cp_end = line_start + cp_end_byte;

        while (tok < tokens.len and tokens[tok].end <= cp_start) tok += 1;
        var kind: TokenKind = .none;
        var j = tok;
        while (j < tokens.len and tokens[j].start < cp_end) : (j += 1) {
            if (tokens[j].end > cp_start) kind = tokens[j].kind;
        }
        kinds[cp] = kind;
        cp += 1;
        byte = cp_end_byte;
    }
    return kinds;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Deterministic fixed C source exercising every capture class plus
/// multi-byte UTF-8 inside a comment and a string literal.
const sample_c =
    \\#include <stdio.h>
    \\
    \\/* counts lines — héllo 日本語 */
    \\#define MAX_LINES 42
    \\
    \\typedef struct {
    \\    const char *name;
    \\    int lines;
    \\} File;
    \\
    \\static int count_lines(const char *path, unsigned limit) {
    \\    FILE *fp = fopen(path, "r");
    \\    if (fp == NULL) return -1;
    \\    int n = 0;
    \\    char buf[256];
    \\    while (fgets(buf, sizeof buf, fp) != NULL) {
    \\        n += 1; /* counting héllo */
    \\    }
    \\    fclose(fp);
    \\    return n;
    \\}
    \\
    \\int main(int argc, char **argv) {
    \\    if (argc < 2) {
    \\        printf("usage: %s <file> — 日本\n", argv[0]);
    \\        return 1;
    \\    }
    \\    int total = count_lines(argv[1], 3.5e2);
    \\    printf("lines: %d (0x%x)\n", total, total);
    \\    return 0;
    \\}
    \\
;

/// Byte offset of the first occurrence of `needle`.
fn offsetOf(source: []const u8, needle: []const u8) usize {
    return std.mem.indexOf(u8, source, needle).?;
}

/// Asserts a token exactly covers `source[at..at+len]` with kind `kind`.
fn expectSpan(tokens: []const TokenSpan, at: usize, len: usize, kind: TokenKind) !void {
    for (tokens) |t| {
        if (t.start == at and t.end == at + len) {
            try testing.expectEqual(kind, t.kind);
            return;
        }
    }
    std.debug.print("no token exactly covers [{d},{d})\n", .{ at, at + len });
    return error.SpanMissing;
}

/// Asserts NO token paints the given byte range (identifier fallback).
fn expectUnpainted(tokens: []const TokenSpan, at: usize, len: usize) !void {
    for (tokens) |t| {
        if (t.start <= at and at + len <= t.end) return error.UnexpectedlyPainted;
    }
}

/// Seeds `h` from `st`'s content the way the frame loop does: observes the
/// state, ships a full byte copy, and processes synchronously.
fn seedSync(h: *Highlighter, st: *state_mod.EditorState, source: []const u8) !void {
    h.observe(st);
    h.provideFullSource(try testing.allocator.dupe(u8, source));
    h.schedule(st.history.generation());
    try h.processRequests();
    h.collect(st.history.generation());
}

/// From-scratch tokens for `content`: a fresh highlighter seeded with the full
/// bytes. Returned slice is owned by the caller.
fn reparseTokens(allocator: std.mem.Allocator, generation: u64, content: []const u8) ![]TokenSpan {
    var ref = try Highlighter.create(allocator, false);
    defer ref.destroy();
    ref.provideFullSource(try allocator.dupe(u8, content));
    ref.schedule(generation);
    try ref.processRequests();
    ref.collect(generation);
    const tokens = ref.tokens() orelse return error.NoTokens;
    return allocator.dupe(TokenSpan, tokens);
}

test "kindForCapture maps standard query capture families" {
    try testing.expectEqual(TokenKind.keyword, kindForCapture("keyword.return").?);
    try testing.expectEqual(TokenKind.type, kindForCapture("type.builtin").?);
    try testing.expectEqual(TokenKind.type, kindForCapture("module").?);
    try testing.expectEqual(TokenKind.string, kindForCapture("string.escape").?);
    try testing.expectEqual(TokenKind.number, kindForCapture("float").?);
    try testing.expectEqual(TokenKind.comment, kindForCapture("comment.documentation").?);
    try testing.expectEqual(TokenKind.function, kindForCapture("function.method.call").?);
    try testing.expectEqual(TokenKind.function, kindForCapture("constructor").?);
    try testing.expectEqual(TokenKind.constant, kindForCapture("boolean").?);
    try testing.expectEqual(@as(?TokenKind, null), kindForCapture("variable"));
    try testing.expectEqual(@as(?TokenKind, null), kindForCapture("nonsense"));
}

test "the vendored C grammar and highlights query initialize" {
    var h = try Highlighter.create(testing.allocator, false);
    defer h.destroy();
    try testing.expect(ts.ts_parser_language(h.parser) != null);
}

test "the vendored Python grammar and highlights query initialize" {
    var h = try Highlighter.createGrammar(testing.allocator, false, .{
        .builtin = .python,
        .query = @embedFile("../extensions/python/highlights.scm"),
    });
    defer h.destroy();
    try testing.expect(ts.ts_parser_language(h.parser) != null);
}

test "the vendored scheme grammar and highlights query initialize" {
    var h = try Highlighter.createGrammar(testing.allocator, false, .{ .builtin = .scheme, .query = @embedFile("../extensions/scheme/highlights.scm") });
    defer h.destroy();
    try testing.expect(ts.ts_parser_language(h.parser) != null);
}
test "the vendored clojure grammar and highlights query initialize" {
    var h = try Highlighter.createGrammar(testing.allocator, false, .{
        .builtin = .clojure,
        .query = @embedFile("../extensions/clojure/highlights.scm"),
    });
    defer h.destroy();
    try testing.expect(ts.ts_parser_language(h.parser) != null);
}

test "highlight predicates keep identifier captures narrow" {
    const query =
        \\((identifier) @constant
        \\  (#eq? @constant "main"))
    ;
    var st = state_mod.EditorState.init(testing.allocator);
    defer st.deinit();
    const source = "int main(void) { int value = 0; return value; }\n";
    try st.insertText(source);
    var h = try Highlighter.createGrammar(testing.allocator, false, .{ .query = query });
    defer h.destroy();
    try seedSync(h, &st, source);
    const tokens = h.tokens() orelse return error.NoTokens;
    try expectSpan(tokens, offsetOf(source, "main"), "main".len, .constant);
    try expectUnpainted(tokens, offsetOf(source, "value"), "value".len);
}

test "staged syntax ignores doomed bytes and projects tokens back onto the composite" {
    const highlighter = try Highlighter.create(testing.allocator, false);
    defer highlighter.destroy();
    try highlighter.preparePreview();
    // The logical source is `return 42;`. The composite contains two
    // obsolete characters in the middle of its keyword.
    const source = "retX!urn 42;";
    const cuts = [_]Range{.{ .start = 103, .end = 105 }};
    try testing.expectEqual(@as(usize, 0), highlighter.previewTokens(1, 1, source, 100, &cuts).len);
    try highlighter.processRequests();
    const spans = highlighter.previewTokens(1, 1, source, 100, &cuts);
    try testing.expectEqualSlices(TokenSpan, &.{
        .{ .start = 100, .end = 108, .kind = .keyword },
        .{ .start = 109, .end = 111, .kind = .number },
    }, spans);
    const still_visible = highlighter.previewTokens(1, 2, "retX!urn 421;", 100, &cuts);
    try testing.expectEqual(@as(usize, 100), still_visible[0].start);
    try testing.expectEqual(@as(usize, 108), still_visible[0].end);
}

test "highlights a fixed C snippet" {
    var st = state_mod.EditorState.init(testing.allocator);
    defer st.deinit();
    try st.insertText(sample_c);
    var h = try Highlighter.create(testing.allocator, false);
    defer h.destroy();
    try seedSync(h, &st, sample_c);
    const tokens = h.tokens() orelse return error.NoTokens;

    try expectSpan(tokens, offsetOf(sample_c, "/* counts"), "/* counts lines — héllo 日本語 */".len, .comment);
    try expectSpan(tokens, offsetOf(sample_c, "<stdio.h>"), "<stdio.h>".len, .string);
    try expectSpan(tokens, offsetOf(sample_c, "typedef"), "typedef".len, .keyword);
    try expectSpan(tokens, offsetOf(sample_c, "static"), "static".len, .keyword);
    try expectSpan(tokens, offsetOf(sample_c, "struct"), "struct".len, .keyword);
    try expectSpan(tokens, offsetOf(sample_c, "} File;") + 2, "File".len, .type);
    try expectSpan(tokens, offsetOf(sample_c, "int lines;"), "int".len, .type);
    try expectSpan(tokens, offsetOf(sample_c, "unsigned"), "unsigned".len, .type);
    try expectSpan(tokens, offsetOf(sample_c, "count_lines"), "count_lines".len, .function);
    try expectSpan(tokens, offsetOf(sample_c, "int main") + 4, "main".len, .function);
    try expectSpan(tokens, offsetOf(sample_c, "fopen"), "fopen".len, .function);
    try expectSpan(tokens, offsetOf(sample_c, "NULL"), "NULL".len, .constant);
    try expectSpan(tokens, offsetOf(sample_c, "256"), "256".len, .number);
    try expectSpan(tokens, offsetOf(sample_c, "3.5e2"), "3.5e2".len, .number);
    // Identifiers with no capture stay unpainted.
    try expectUnpainted(tokens, offsetOf(sample_c, "buf[256]"), "buf".len);
}

test "C highlights directives qualifiers and boolean constants with shared C++ query" {
    const source =
        \\#include <stdbool.h>
        \\#ifndef DEMO_H
        \\#define DEMO_H
        \\#define LIMIT 42
        \\#define SCALE(x) ((x) * 2)
        \\#if defined(DEMO_H)
        \\static _Atomic int counter;
        \\thread_local int local_count;
        \\enum State { READY, DONE };
        \\_Noreturn void stop(void);
        \\_Alignas(16) char data[32];
        \\bool enabled = true;
        \\bool disabled = false;
        \\int inspect(const int *restrict input) {
        \\    register int value = _Generic(*input, int: 1, default: 0);
        \\    return value + _Alignof(int);
        \\}
        \\#else
        \\int fallback;
        \\#endif
        \\#endif
        \\
    ;
    var st = state_mod.EditorState.init(testing.allocator);
    defer st.deinit();
    try st.insertText(source);
    for ([_]Builtin{ .c, .cpp }) |builtin| {
        const h = try Highlighter.createGrammar(testing.allocator, false, .{
            .builtin = builtin,
            .query = if (builtin == .cpp) cpp_highlights else @embedFile("../extensions/c/highlights.scm"),
        });
        defer h.destroy();
        try seedSync(h, &st, source);
        const tokens = h.tokens() orelse return error.NoTokens;
        for ([_][]const u8{ "#include", "#ifndef", "#define", "#else", "#endif", "defined", "static", "_Atomic", "thread_local", "_Noreturn", "_Alignas", "const", "restrict", "register", "_Generic", "_Alignof" }) |keyword| {
            try expectSpan(tokens, offsetOf(source, keyword), keyword.len, .keyword);
        }
        try expectSpan(tokens, offsetOf(source, "#if defined"), 3, .keyword);
        for ([_][]const u8{ "LIMIT", "READY", "DONE", "true", "false" }) |constant| try expectSpan(tokens, offsetOf(source, constant), constant.len, .constant);
        try expectSpan(tokens, offsetOf(source, "SCALE"), 5, .function);
        try expectSpan(tokens, offsetOf(source, "inspect"), 7, .function);
        try expectUnpainted(tokens, offsetOf(source, "enabled"), 7);
    }
}

test "bundled C++ highlights templates lambdas concepts and raw strings" {
    const source = "#include <vector>\nnamespace demo {\ntemplate<typename T> concept Sized = requires(T x) { x.size(); };\nclass Counter { public: constexpr int value() const { return 42; } };\nauto f = [](int x) { return x + 1; };\nauto text = R\"(raw string)\";\nauto empty = nullptr;\nbool ready = true;\n}\n";
    var st = state_mod.EditorState.init(testing.allocator);
    defer st.deinit();
    try st.insertText(source);
    const h = try Highlighter.createGrammar(testing.allocator, false, .{ .builtin = .cpp, .query = cpp_highlights });
    defer h.destroy();
    try seedSync(h, &st, source);
    const tokens = h.tokens() orelse return error.NoTokens;
    for ([_][]const u8{ "namespace", "template", "typename", "concept", "requires", "class", "public", "constexpr", "return" }) |keyword| try expectSpan(tokens, offsetOf(source, keyword), keyword.len, .keyword);
    try expectSpan(tokens, offsetOf(source, "<vector>"), "<vector>".len, .string);
    try expectSpan(tokens, offsetOf(source, "R\"(raw string)\""), "R\"(raw string)\"".len, .string);
    try expectSpan(tokens, offsetOf(source, "42"), 2, .number);
    try expectSpan(tokens, offsetOf(source, "nullptr"), 7, .constant);
    try expectSpan(tokens, offsetOf(source, "true"), 4, .constant);
    try expectSpan(tokens, offsetOf(source, "value"), 5, .function);
}

test "highlights a fixed Python snippet without system packages" {
    const source =
        \\import math
        \\
        \\class Greeter:
        \\    def greet(self, name: str) -> str:
        \\        # typed greeting
        \\        return print(f"hello {name}", 42)
        \\
    ;
    var st = state_mod.EditorState.init(testing.allocator);
    defer st.deinit();
    try st.insertText(source);
    var h = try Highlighter.createGrammar(testing.allocator, false, .{
        .builtin = .python,
        .query = @embedFile("../extensions/python/highlights.scm"),
    });
    defer h.destroy();
    try seedSync(h, &st, source);
    const tokens = h.tokens() orelse return error.NoTokens;

    try expectSpan(tokens, offsetOf(source, "import"), "import".len, .keyword);
    try expectSpan(tokens, offsetOf(source, "Greeter"), "Greeter".len, .type);
    try expectSpan(tokens, offsetOf(source, "greet"), "greet".len, .function);
    try expectSpan(tokens, offsetOf(source, "# typed"), "# typed greeting".len, .comment);
    try expectSpan(tokens, offsetOf(source, "f\"hello"), "f\"hello {name}\"".len, .string);
    try expectSpan(tokens, offsetOf(source, "print"), "print".len, .function);
    try expectSpan(tokens, offsetOf(source, "42"), "42".len, .number);
}

test "highlights advanced Python control flow and annotations" {
    const source =
        \\from dataclasses import dataclass
        \\
        \\@dataclass
        \\class Worker:
        \\    async def run(self, limit: int = 42) -> list[str]:
        \\        # preserve the branch shape while streaming
        \\        match limit:
        \\            case 0:
        \\                return []
        \\            case count if count > 0:
        \\                return [f"item-{count}"]
    ;
    var st = state_mod.EditorState.init(testing.allocator);
    defer st.deinit();
    try st.insertText(source);
    var h = try Highlighter.createGrammar(testing.allocator, false, .{
        .builtin = .python,
        .query = @embedFile("../extensions/python/highlights.scm"),
    });
    defer h.destroy();
    try seedSync(h, &st, source);
    const tokens = h.tokens() orelse return error.NoTokens;

    try expectSpan(tokens, offsetOf(source, "from"), "from".len, .keyword);
    try expectSpan(tokens, offsetOf(source, "@dataclass"), "@dataclass".len, .function);
    try expectSpan(tokens, offsetOf(source, "Worker"), "Worker".len, .type);
    try expectSpan(tokens, offsetOf(source, "async"), "async".len, .keyword);
    try expectSpan(tokens, offsetOf(source, "run"), "run".len, .function);
    try expectSpan(tokens, offsetOf(source, "int"), "int".len, .type);
    try expectSpan(tokens, offsetOf(source, "42"), "42".len, .number);
    try expectSpan(tokens, offsetOf(source, "# preserve"), "# preserve the branch shape while streaming".len, .comment);
    try expectSpan(tokens, offsetOf(source, "match"), "match".len, .keyword);
    try expectSpan(tokens, offsetOf(source, "case 0"), "case".len, .keyword);
    try expectSpan(tokens, offsetOf(source, "return []"), "return".len, .keyword);
    try expectSpan(tokens, offsetOf(source, "f\"item"), "f\"item-{count}\"".len, .string);
}

test "TSInputEdit chain stays correct across multi-byte UTF-8 edits" {
    var st = state_mod.EditorState.init(testing.allocator);
    defer st.deinit();
    try st.insertText(sample_c);
    var h = try Highlighter.create(testing.allocator, false);
    defer h.destroy();
    try seedSync(h, &st, sample_c);

    // Insert right after a 2-byte codepoint inside the multi-byte comment.
    const hello_at = offsetOf(sample_c, "héllo");
    try st.cursorTo(hello_at + "h".len + 2); // after 'é'
    try st.insertText("XXé");
    // Delete one whole 2-byte codepoint of the 日本 run inside the string.
    const jp_at = offsetOf(sample_c, "日本");
    try st.cursorTo(jp_at + 1); // after 日 (bytes: 日=3, 本=3)
    try st.deleteForward();
    // Backspace right at a codepoint boundary after a 4-byte codepoint.
    try st.cursorTo(offsetOf(sample_c, "0x%x"));
    try st.insertText("🚀");
    try st.backspace();

    const gen = st.history.generation();
    h.schedule(gen);
    try h.processRequests();
    h.collect(gen);

    const bytes = try st.buffer.bytes(testing.allocator);
    defer testing.allocator.free(bytes);
    const got = h.tokens() orelse return error.NoTokens;
    const expected = try reparseTokens(testing.allocator, gen, bytes);
    defer testing.allocator.free(expected);

    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |a, b| try testing.expectEqual(a, b);
}

test "incremental parse matches from-scratch reparse after randomized edits" {
    var st = state_mod.EditorState.init(testing.allocator);
    defer st.deinit();
    try st.insertText(sample_c);
    var h = try Highlighter.create(testing.allocator, false);
    defer h.destroy();
    try seedSync(h, &st, sample_c);

    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rand = prng.random();
    const snippets = [_][]const u8{ "a", "{", "}", "int", "/*", "*/", "é", "日本", "\"", "0", " ", "\n", "x1", "struct" };

    var iter: usize = 0;
    while (iter < 120) : (iter += 1) {
        const roll = rand.uintLessThan(usize, 100);
        if (roll < 45) {
            try st.insertText(snippets[rand.uintLessThan(usize, snippets.len)]);
        } else if (roll < 70) {
            try st.backspace();
        } else if (roll < 85) {
            try st.deleteForward();
        } else {
            try st.moveCursor(rand.intRangeAtMost(isize, -3, 3));
        }
        const gen = st.history.generation();
        h.schedule(gen);
        try h.processRequests();
        h.collect(gen);
        const bytes = try st.buffer.bytes(testing.allocator);
        defer testing.allocator.free(bytes);
        const got = h.tokens() orelse return error.Desync;
        const expected = try reparseTokens(testing.allocator, gen, bytes);
        defer testing.allocator.free(expected);

        if (expected.len != got.len) {
            std.debug.print("incremental/full token mismatch at iter={d} (len {d} vs {d}, cursor {d}); content:\n{s}\ninc:\n", .{
                iter,
                got.len,
                expected.len,
                st.cursor,
                bytes,
            });
            for (got) |t| std.debug.print("  [{d},{d}) {s}\n", .{ t.start, t.end, @tagName(t.kind) });
            std.debug.print("full:\n", .{});
            for (expected) |t| std.debug.print("  [{d},{d}) {s}\n", .{ t.start, t.end, @tagName(t.kind) });
            return error.Diverged;
        }
        for (expected, got) |a, b| {
            if (a.start != b.start or a.end != b.end or a.kind != b.kind) {
                std.debug.print("incremental/full token span mismatch at iter={d}:\n{s}\ninc:\n", .{ iter, bytes });
                for (got) |t| std.debug.print("  [{d},{d}) {s}\n", .{ t.start, t.end, @tagName(t.kind) });
                std.debug.print("full:\n", .{});
                for (expected) |t| std.debug.print("  [{d},{d}) {s}\n", .{ t.start, t.end, @tagName(t.kind) });
                return error.Diverged;
            }
        }
    }
}

test "collect drops results by generation comparison (risk #6)" {
    var st = state_mod.EditorState.init(testing.allocator);
    defer st.deinit();
    try st.insertText(sample_c);
    var h = try Highlighter.create(testing.allocator, false);
    defer h.destroy();
    try seedSync(h, &st, sample_c);

    // Two more generations, nothing collected in between.
    try st.insertText("x");
    try st.insertText("y");
    h.schedule(st.history.generation());
    try h.processRequests();

    // Current display generation matches the newest published result.
    h.collect(st.history.generation());
    try testing.expect(h.tokens() != null);

    // A display generation that can never be matched drops everything.
    h.collect(st.history.generation() + 100);
    try testing.expect(h.tokens() == null);
}

test "lineKinds maps spans to per-codepoint kinds across UTF-8" {
    const line = "int x; // héllo"; // 16 bytes, 15 codepoints
    const tokens = [_]TokenSpan{
        .{ .start = 0, .end = 3, .kind = .type },
        .{ .start = 4, .end = 5, .kind = .function },
        .{ .start = 7, .end = 15, .kind = .comment },
    };
    const kinds = try lineKinds(testing.allocator, &tokens, line, 0);
    defer testing.allocator.free(kinds);
    // The comment span covers bytes 7..15, i.e. everything up to the final
    // 'l'; the trailing 'o' codepoint stays unpainted. é (2 bytes) is one
    // codepoint.
    try testing.expectEqualSlices(TokenKind, &.{
        .type,    .type,    .type,    .none,    .function,
        .none,    .none,    .comment, .comment, .comment,
        .comment, .comment, .comment, .comment, .none,
    }, kinds);

    // A line offset into the document: spans before it paint nothing.
    const kinds2 = try lineKinds(testing.allocator, &tokens, line, 40);
    defer testing.allocator.free(kinds2);
    for (kinds2) |k| try testing.expectEqual(TokenKind.none, k);
}

test "lineKinds: later sorted spans override earlier overlapping ones" {
    const line = "abcd";
    const tokens = [_]TokenSpan{
        .{ .start = 0, .end = 4, .kind = .keyword },
        .{ .start = 1, .end = 3, .kind = .string }, // overlap, sorts later
    };
    const kinds = try lineKinds(testing.allocator, &tokens, line, 0);
    defer testing.allocator.free(kinds);
    try testing.expectEqualSlices(TokenKind, &.{ .keyword, .string, .string, .keyword }, kinds);
}

test "threaded worker publishes tokens for the current generation" {
    var st = state_mod.EditorState.init(testing.allocator);
    defer st.deinit();
    try st.insertText(sample_c);
    var h = try Highlighter.create(testing.allocator, true);
    defer h.destroy();
    h.provideFullSource(try testing.allocator.dupe(u8, sample_c));
    h.observe(&st);
    h.schedule(st.history.generation()); // full seed request

    // One edit through the real command layer, then wait (bounded) for the
    // worker to publish tokens for the new generation. Re-schedule every
    // "frame" like the real loop, so a push deferred while the worker was
    // still consuming the seed gets retried.
    try st.insertText("int");
    const gen = st.history.generation();
    var waited_ms: u64 = 0;
    while (waited_ms < 5000) : (waited_ms += 5) {
        h.schedule(gen);
        h.collect(gen);
        if (h.tokens() != null) break;
        sleepNs(5 * std.time.ns_per_ms);
    }
    try testing.expect(h.tokens() != null);
    // "int" was typed at the cursor (end of document): the incremental
    // chain must have painted it as a type.
    try expectSpan(h.tokens().?, sample_c.len, "int".len, .type);
}

test "threaded preparation owns a temporary custom query until it is compiled" {
    const a = testing.allocator;
    const query = try a.dupe(u8, "(integer) @constant");
    const h = try Highlighter.createGrammar(a, true, .{ .builtin = .python, .query = query });
    defer h.destroy();
    // File-backed extension queries are released as soon as create returns.
    @memset(query, ' ');
    a.free(query);
    const source = "value = 42\n";
    h.provideFullSource(try a.dupe(u8, source));
    h.schedule(7);
    for (0..1000) |_| {
        h.collect(7);
        if (h.tokens() != null) break;
        sleepNs(5 * std.time.ns_per_ms);
    }
    try testing.expect(h.tokens() != null);
    try expectSpan(h.tokens().?, 8, 2, .constant);
}

test "Python missing colon publishes syntax error without LSP and clears on repair" {
    const source = "def add(x, y) -> int\n    return x + y\n";
    const h = try Highlighter.createGrammar(testing.allocator, false, .{ .builtin = .python, .query = @embedFile("../extensions/python/highlights.scm") });
    defer h.destroy();
    h.provideFullSource(try testing.allocator.dupe(u8, source));
    h.schedule(1);
    try h.processRequests();
    h.collect(1);
    var errors: usize = 0;
    for (h.syntax(1)) |span| {
        if (span.kind == .error_node or span.kind == .missing) errors += 1;
    }
    try testing.expect(errors > 0);
    try testing.expectEqual(@as(usize, 0), h.syntax(2).len);
    h.provideFullSource(try testing.allocator.dupe(u8, "def add(x, y) -> int:\n\treturn x + y\n"));
    h.schedule(2);
    try h.processRequests();
    h.collect(2);
    const repaired = h.syntax(2);
    try testing.expectEqual(@as(usize, 2), repaired.len);
    try testing.expectEqual(.definition, repaired[0].kind);
    try testing.expectEqual(.suite_colon, repaired[1].kind);
}

test "completed C fragments check helpers and statements on the syntax worker" {
    const h = try Highlighter.create(testing.allocator, false);
    defer h.destroy();
    try h.prepareCEditCheck();
    const helper = "static int read_byte(FILE *f) { return fgetc(f); }\n";
    const body = "int byte = read_byte(input);";
    try testing.expectEqual(SyntaxCheck.pending, h.checkCEdit(1, helper, body));
    try h.processRequests();
    try testing.expectEqual(SyntaxCheck.valid, h.checkCEdit(1, helper, body));

    try testing.expectEqual(SyntaxCheck.pending, h.checkCEdit(2, "here is some made up code\n", body));
    try h.processRequests();
    try testing.expectEqual(SyntaxCheck.invalid, h.checkCEdit(2, "", ""));
    try testing.expectEqual(SyntaxCheck.pending, h.checkCEdit(3, "", "int byte = ;"));
    try h.processRequests();
    try testing.expectEqual(SyntaxCheck.invalid, h.checkCEdit(3, "", ""));
}
