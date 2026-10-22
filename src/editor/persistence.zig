//! Crash-safe, explicit-save persistence for file-backed editor buffers.
//!
//! The owner thread only captures/releases O(1) rope snapshots and exchanges
//! fixed-size messages with the worker. The worker owns every filesystem call
//! and every full-content materialization in threaded mode. A snapshot crosses
//! back in its completion unchanged: rope node refcounts are never touched by
//! the worker.
//!
//! Nothing is written to disk between explicit saves: `note` pins the newest
//! generation in memory (O(1)) and `poll` only drains worker acknowledgements.
//! `flush` performs the whole durability protocol — WAL write-ahead, wait
//! durable, checkpoint the source, wait applied, WAL removed — and is invoked
//! by the owner (Ctrl+S / --save-frame, or a scripted run's batch-driver
//! exit). Teardown never writes: `destroy` releases everything without
//! touching the filesystem, so an internal error or a discarded close
//! leaves the source exactly as the last explicit save left it, while a
//! WAL from a crashed session still recovers through `load`.

const std = @import("std");
const builtin = @import("builtin");
const rope_mod = @import("../buffer/rope.zig");
const spsc = @import("../core/spsc.zig");
const notebook = @import("notebook.zig");

const Rope = rope_mod.Rope;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const ContentHash = [32]u8;

pub const LoadResult = struct {
    /// Editable text: notebook sources are projected to Python percent cells.
    bytes: []u8,
    /// Hash of the actual source bytes on disk, never of a notebook projection.
    base_hash: ContentHash,
    recovered: bool,
};

const magic = "NITROWAL";
const version: u16 = 2;
const session_id_len: usize = 16;
const header_len: usize = 108;
const max_payload_bytes: usize = 16 * 1024 * 1024;
// The editable projection includes a base64 preservation capsule plus cell
// delimiters and commented Markdown. Bound materialization separately from
// the actual JSON payload limit, which is enforced again after serialization.
const max_notebook_projection_bytes: usize = 4 * max_payload_bytes;
const request_capacity = 8;
const completion_capacity = 8;
const worker_idle_ns: u64 = 250_000;

const SessionId = [session_id_len]u8;

const ParsedRecord = struct {
    base_hash: ContentHash,
    generation: u64,
    payload_hash: ContentHash,
    session_id: SessionId,
    payload: []const u8,
};

fn contentHash(bytes: []const u8) ContentHash {
    var digest: ContentHash = undefined;
    Sha256.hash(bytes, &digest, .{});
    return digest;
}

// A newly created notebook can be zero bytes before its first explicit save.
// Project it as an empty notebook while retaining the hash of those real bytes.
const empty_notebook = "{\"cells\":[],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}";

fn projectNotebook(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    return notebook.toPython(allocator, if (raw.len == 0) empty_notebook else raw);
}

/// Takes ownership on success only; ordinary files retain their original allocation.
fn projectOwnedSource(allocator: std.mem.Allocator, path: []const u8, raw: []u8) ![]u8 {
    if (!notebook.isNotebook(path)) return raw;
    const projected = try projectNotebook(allocator, raw);
    allocator.free(raw);
    return projected;
}

fn payloadByteLimit(limit: std.Io.Limit) usize {
    if (limit == .unlimited) return max_payload_bytes;
    return @min(@backingInt(limit), max_payload_bytes);
}

fn sourceReadLimit(limit: std.Io.Limit) std.Io.Limit {
    return .limited(payloadByteLimit(limit) + 1);
}

fn walPayloadReadLimit(limit: std.Io.Limit) std.Io.Limit {
    return sourceReadLimit(limit);
}

fn journalReadLimit(limit: std.Io.Limit) std.Io.Limit {
    // Reader.allocRemaining accepts an inclusive maximum in Zig 0.17.
    return .limited(payloadByteLimit(limit) + header_len);
}

fn parseRecord(bytes: []const u8, payload_limit: std.Io.Limit) !ParsedRecord {
    if (bytes.len < header_len) return error.InvalidJournal;
    if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return error.InvalidJournal;
    if (std.mem.readInt(u16, bytes[8..][0..2], .little) != version) return error.UnsupportedJournal;
    if (std.mem.readInt(u16, bytes[10..][0..2], .little) != header_len) return error.UnsupportedJournal;

    const payload_len_u64 = std.mem.readInt(u64, bytes[52..][0..8], .little);
    if (payload_len_u64 > std.math.maxInt(usize)) return error.JournalTooLarge;
    const payload_len: usize = @intCast(payload_len_u64);
    if (payload_limit != .unlimited and payload_len >= @backingInt(payload_limit))
        return error.JournalTooLarge;
    if (payload_len != bytes.len - header_len) return error.InvalidJournal;

    const payload = bytes[header_len..];
    const expected_hash: ContentHash = bytes[60..92].*;
    const actual_hash = contentHash(payload);
    if (!std.mem.eql(u8, &expected_hash, &actual_hash)) return error.InvalidJournal;

    return .{
        .base_hash = bytes[12..44].*,
        .generation = std.mem.readInt(u64, bytes[44..][0..8], .little),
        .payload_hash = expected_hash,
        .session_id = bytes[92..108].*,
        .payload = payload,
    };
}

fn makePath(allocator: std.mem.Allocator, path: []const u8, suffix: []const u8) ![]u8 {
    return std.mem.concat(allocator, u8, &.{ path, suffix });
}

/// Identity of the bytes on disk, cheap enough to re-read on a timer. An
/// atomic-replace save (which is what nitro and most tools do) swaps the inode,
/// so inode is part of the stamp, not just mtime and size.
pub const SourceStamp = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime_ns: i128,

    pub fn eql(self: SourceStamp, other: SourceStamp) bool {
        return self.inode == other.inode and
            self.size == other.size and
            self.mtime_ns == other.mtime_ns;
    }
};

/// The current stamp of `path`, or null when it cannot be read at all — a file
/// that vanished is not an edit to adopt, so callers leave the buffer alone.
pub fn sourceStamp(io: std.Io, path: []const u8) ?SourceStamp {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    if (stat.kind != .file) return null;
    return .{ .inode = stat.inode, .size = stat.size, .mtime_ns = stat.mtime.nanoseconds };
}

/// Editable bytes on disk right now, with no WAL involvement. Notebook JSON
/// is projected to Python; use `readSourceWithHash` when adopting an external
/// write so its exact raw source identity travels with the projection.
pub fn readSource(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    limit: std.Io.Limit,
) ![]u8 {
    var file = try openRegularFile(io, path);
    defer file.close(io);
    const raw = try readOpenedSourceAlloc(allocator, io, file, limit);
    errdefer allocator.free(raw);
    return projectOwnedSource(allocator, path, raw);
}

/// Reads and hashes the same raw bytes before projection, avoiding a second
/// filesystem read (and its race) when an external edit rebases the journal.
pub fn readSourceWithHash(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    limit: std.Io.Limit,
) !LoadResult {
    var file = try openRegularFile(io, path);
    defer file.close(io);
    const raw = try readOpenedSourceAlloc(allocator, io, file, limit);
    errdefer allocator.free(raw);
    const hash = contentHash(raw);
    return .{
        .bytes = try projectOwnedSource(allocator, path, raw),
        .base_hash = hash,
        .recovered = false,
    };
}

/// Loads raw source/WAL bytes, then exposes editable text (Python percent cells
/// for notebooks). All conflict, payload-size, and checksum checks use raw disk
/// bytes. Invalid, unsupported, oversized, or conflicting WALs are left untouched.
/// A valid WAL already matching the source is stale and removed after projection.
pub fn load(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    limit: std.Io.Limit,
) !LoadResult {
    const cwd = std.Io.Dir.cwd();
    var source_file = try openOrCreateRegularFile(io, path);
    defer source_file.close(io);
    const source = try readOpenedSourceAlloc(allocator, io, source_file, limit);
    errdefer allocator.free(source);
    const source_hash = contentHash(source);

    const wal_path = try makePath(allocator, path, ".nitro-wal");
    defer allocator.free(wal_path);
    const wal_bytes = readRegularPathAlloc(
        allocator,
        io,
        wal_path,
        journalReadLimit(limit),
        error.JournalTooLarge,
    ) catch |err| switch (err) {
        error.FileNotFound => return .{
            .bytes = try projectOwnedSource(allocator, path, source),
            .base_hash = source_hash,
            .recovered = false,
        },
        else => return err,
    };
    defer allocator.free(wal_bytes);

    const record = try parseRecord(wal_bytes, walPayloadReadLimit(limit));
    if (std.mem.eql(u8, &source_hash, &record.payload_hash)) {
        // Validate/project before unlinking: even a checksum-valid WAL must
        // not hide an unsupported or malformed notebook.
        const projected = if (notebook.isNotebook(path)) try notebook.toPython(allocator, source) else null;
        errdefer if (projected) |bytes| allocator.free(bytes);
        const wal_fingerprint = contentHash(wal_bytes);
        try requirePathFingerprint(
            io,
            wal_path,
            wal_fingerprint,
            journalReadLimit(limit),
            error.JournalTooLarge,
        );
        try cwd.deleteFile(io, wal_path);
        try syncParent(io, wal_path);
        if (projected != null) allocator.free(source);
        return .{ .bytes = projected orelse source, .base_hash = source_hash, .recovered = false };
    }
    if (!std.mem.eql(u8, &source_hash, &record.base_hash)) return error.SourceConflict;

    const projected = if (notebook.isNotebook(path))
        try notebook.toPython(allocator, record.payload)
    else
        try allocator.dupe(u8, record.payload);
    allocator.free(source);
    return .{ .bytes = projected, .base_hash = source_hash, .recovered = true };
}

/// Re-take this file after a parked buffer needs to become writable.
/// The probe is only a save-lock check: it prevents reading the source and WAL
/// while another session is in the middle of its save. A lock file left by a
/// dead session is harmless because the kernel releases its flock.
///
/// A live journal does not reserve this lock. Journal instances are writable
/// concurrently and contend only when they enter a save operation.
///
/// On success the returned journal is writable and `bytes` (the caller owns
/// and frees) is what the file plus its recovery rules say the buffer must
/// hold — exactly the rules `load` applies at session open:
///
///  * no WAL: the source itself;
///  * a stale WAL whose payload already matches the source: the source, and
///    the WAL is removed (after a re-read fingerprint check);
///  * a valid WAL whose payload differs but whose base hash still matches
///    the source: the dead session's unsaved payload, with `recovered` set —
///    the WAL stays on disk until the retaking session's first save
///    atomically replaces it, so a crash of this session in between still
///    recovers the same bytes;
///  * an invalid, unsupported, oversized, or conflicting WAL (its base no
///    longer matches the source): an error, nothing touched.
///
/// A save currently in progress yields `.held`; callers can retry after it
/// finishes. Whether a save is active is decided by attempting the flock,
/// never by stat'ing the lock file.
pub const Retake = union(enum) {
    held,
    retaken: struct {
        journal: *Journal,
        bytes: []u8,
        recovered: bool,
    },
};

pub fn retakeLock(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    limit: std.Io.Limit,
) !Retake {
    // Probe before touching anything else, so a save currently in progress
    // is neither read nor cleaned. The probe releases its descriptor before
    // loading; the returned journal acquires the lock only when it saves.
    const lock_path = try makePath(allocator, path, ".nitro-lock");
    defer allocator.free(lock_path);
    var probe = acquireSessionLock(io, lock_path) catch |err| switch (namedLockError(err)) {
        error.AlreadyOpenElsewhere => return .held,
        else => return err,
    };
    probe.close(io);

    const loaded = try load(allocator, io, path, limit);
    const journal = Journal.create(allocator, io, path, loaded.base_hash, true) catch |err| {
        allocator.free(loaded.bytes);
        if (err == error.AlreadyOpenElsewhere) return .held;
        return err;
    };
    return .{ .retaken = .{
        .journal = journal,
        .bytes = loaded.bytes,
        .recovered = loaded.recovered,
    } };
}

const WalWork = struct {
    snapshot: Rope,
    generation: u64,
};

const CheckpointRequest = struct {
    generation: u64,
    base_hash: ContentHash,
    payload_hash: ContentHash,
    session_id: SessionId,
};

const Request = union(enum) {
    wal: WalWork,
    checkpoint: CheckpointRequest,
    /// The source on disk was replaced by something outside this session and
    /// the buffer adopted it. Later WAL records must describe recovery from
    /// THAT content, not from what the file held when the session opened.
    rebase: ContentHash,
    shutdown,
};

const CheckpointResult = struct {
    request: CheckpointRequest,
    applied: bool,
    err: ?anyerror,
};

const Completion = union(enum) {
    wal: struct {
        work: WalWork,
        base_hash: ?ContentHash,
        payload_hash: ?ContentHash,
        err: ?anyerror,
    },
    checkpoint: CheckpointResult,
    shutdown,
};

const ErrorKind = enum { wal, checkpoint };
const ErrorEvent = struct {
    kind: ErrorKind,
    generation: u64,
    err: anyerror,
};
/// Heap-stable asynchronous write-ahead journal. Once `create` returns, the
/// pointer must remain at the same address until `destroy`.
pub const Journal = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    wal_path: []u8,
    lock_path: []u8,
    wal_tmp_path: []u8,
    source_tmp_path: []u8,
    /// Held only while this journal is executing a save operation.
    session_lock: ?std.Io.File = null,
    session_id: SessionId,
    threaded: bool,

    requests: spsc.Spsc(Request, request_capacity) = .{},
    completions: spsc.Spsc(Completion, completion_capacity) = .{},
    thread: ?std.Thread = null,

    // Owner-thread state.
    pending: ?WalWork = null,
    wal_inflight: usize = 0,
    latest_generation: ?u64 = null,
    durable_generation: ?u64 = null,
    durable_payload_hash: ?ContentHash = null,
    durable_base_hash: ?ContentHash = null,
    durable_snapshot: ?WalWork = null,
    checkpointed_generation: ?u64 = null,
    checkpoint_inflight: ?CheckpointRequest = null,
    /// A rebase the owner could not enqueue yet (request ring full); `poll`
    /// keeps trying. Dropping it would leave the WAL describing a source that
    /// no longer exists, which is exactly when recovery matters.
    wanted_base_hash: ?ContentHash = null,
    error_event: ?ErrorEvent = null,
    shutdown_seen: bool = false,

    // Worker-only state after the thread starts.
    worker_base_hash: ContentHash,
    worker_exit: bool = false,

    pub fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        base_hash: ContentHash,
        threaded: bool,
    ) !*Journal {
        var session_id: SessionId = undefined;
        try io.randomSecure(&session_id);
        const session_hex = std.fmt.bytesToHex(session_id, .lower);

        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        const wal_path = try makePath(allocator, path, ".nitro-wal");
        errdefer allocator.free(wal_path);
        const lock_path = try makePath(allocator, path, ".nitro-lock");
        errdefer allocator.free(lock_path);
        const wal_tmp_path = try makeUniquePath(allocator, path, ".nitro-wal.tmp-", &session_hex);
        errdefer allocator.free(wal_tmp_path);
        const source_tmp_path = try makeUniquePath(allocator, path, ".nitro-tmp-", &session_hex);
        errdefer allocator.free(source_tmp_path);

        var source = try openRegularFile(io, path);
        defer source.close(io);
        const source_metadata = try metadataForOpenFile(io, source);
        try restrictExistingWal(io, wal_path, restrictedWalPermissions(source_metadata.stat.permissions));

        const self = try allocator.create(Journal);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .path = owned_path,
            .wal_path = wal_path,
            .lock_path = lock_path,
            .wal_tmp_path = wal_tmp_path,
            .source_tmp_path = source_tmp_path,
            .session_id = session_id,
            .threaded = threaded,
            .worker_base_hash = base_hash,
        };
        if (threaded) self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        return self;
    }

    /// Pins the changed generation in O(1): one immutable content snapshot is
    /// retained on the owner thread (the newest wins; superseded snapshots are
    /// released here). No filesystem call and no worker message occurs —
    /// between explicit saves the journal only holds memory.
    pub fn note(self: *Journal, buffer: *const Rope, generation: u64) void {
        if (self.latest_generation) |latest| {
            if (generation <= latest) return;
        }

        const work: WalWork = .{
            .snapshot = buffer.contentSnapshot(),
            .generation = generation,
        };
        self.latest_generation = generation;
        if (self.pending) |*old| old.snapshot.deinit();
        self.pending = work;
    }

    /// Adopt raw source bytes as this session's recovery base. Never pass a
    /// notebook's editable Python projection here: external adoption uses
    /// `readSourceWithHash` and `rebaseHash` to preserve exact disk identity.
    pub fn rebase(self: *Journal, source: []const u8) void {
        self.rebaseHash(contentHash(source));
    }

    /// Adopts the raw-byte hash obtained alongside an external projection.
    /// This owner-thread operation enqueues only a fixed-size worker message.
    pub fn rebaseHash(self: *Journal, base_hash: ContentHash) void {
        self.wanted_base_hash = base_hash;
        self.pushRebase();
    }

    fn pushRebase(self: *Journal) void {
        const base_hash = self.wanted_base_hash orelse return;
        self.requests.push(.{ .rebase = base_hash }) catch return;
        self.wanted_base_hash = null;
    }

    pub fn poll(self: *Journal) !void {
        self.pushRebase();
        _ = self.drainAllCompletions();
        if (self.error_event) |event| {
            self.error_event = null;
            return event.err;
        }
    }

    /// Clean-shutdown barrier. It may block, but all snapshot traversal and IO
    /// still occur on the worker when threaded. The newest generation is first
    /// made durable in the WAL, then atomically checkpointed to the source.
    /// The save lock covers the complete WAL/checkpoint critical section.
    pub fn flush(self: *Journal) !void {
        const target = self.latest_generation orelse return;
        if (self.checkpointed_generation != null and self.checkpointed_generation.? >= target) return;

        try self.acquireSaveLock();
        defer self.releaseSaveLock();
        try self.flushWalOnlyLocked(target);

        while (self.checkpointed_generation == null or self.checkpointed_generation.? < target) {
            _ = self.scheduleCheckpoint();
            self.blockingStep();
            if (self.error_event) |event| {
                self.error_event = null;
                if (event.kind == .checkpoint and event.generation == target) return event.err;
            }
        }
    }

    fn acquireSaveLock(self: *Journal) !void {
        if (self.session_lock != null) return error.AlreadyOpenElsewhere;
        self.session_lock = acquireSessionLock(self.io, self.lock_path) catch |err| return namedLockError(err);
    }

    fn releaseSaveLock(self: *Journal) void {
        if (self.session_lock) |*lock| {
            lock.close(self.io);
            self.session_lock = null;
        }
    }

    /// Flushes the newest generation to a durable WAL, without checkpointing
    /// the source. The save lock is held for the entire operation.
    pub fn flushWalOnly(self: *Journal) !void {
        const target = self.latest_generation orelse return;
        try self.acquireSaveLock();
        defer self.releaseSaveLock();
        try self.flushWalOnlyLocked(target);
    }

    fn flushWalOnlyLocked(self: *Journal, target: u64) !void {
        self.error_event = null;
        var retried = false;
        while (self.durable_generation == null or self.durable_generation.? < target) {
            _ = self.submitPending();
            self.blockingStep();
            if (self.error_event) |event| {
                self.error_event = null;
                if (event.kind == .wal and event.generation == target and self.pending != null and !retried) {
                    retried = true;
                    continue;
                }
                if (event.generation >= target) return event.err;
            }
        }
    }

    /// Joins the worker and releases every owner-held snapshot WITHOUT
    /// writing anything: teardown is never a save (explicit-save model), so
    /// an internal error, a discarded close, or a dropped session leaves the
    /// source byte-identical to the last explicit save. A WAL left on disk
    /// by an earlier crashed session is untouched and still recovers on the
    /// next `load`.
    pub fn destroy(self: *Journal) void {
        if (self.pending) |*work| work.snapshot.deinit();
        self.pending = null;
        while (self.requests.pop()) |request| switch (request) {
            .wal => |work| {
                var snapshot = work.snapshot;
                snapshot.deinit();
            },
            else => {},
        };
        self.shutdownWorker();
        _ = self.drainAllCompletions();
        if (self.durable_snapshot) |*work| work.snapshot.deinit();
        self.durable_snapshot = null;
        const allocator = self.allocator;
        self.releaseSaveLock();
        allocator.free(self.source_tmp_path);
        allocator.free(self.wal_tmp_path);
        allocator.free(self.lock_path);
        allocator.free(self.wal_path);
        allocator.free(self.path);
        allocator.destroy(self);
    }

    fn rememberError(self: *Journal, event: ErrorEvent) void {
        if (self.error_event == null) self.error_event = event;
    }

    fn drainOneCompletion(self: *Journal) bool {
        const completion = self.completions.pop() orelse return false;
        switch (completion) {
            .wal => |done| {
                std.debug.assert(self.wal_inflight > 0);
                self.wal_inflight -= 1;
                if (done.err) |err| {
                    if (self.latest_generation != null and done.work.generation == self.latest_generation.? and
                        (self.durable_generation == null or self.durable_generation.? < done.work.generation))
                    {
                        if (self.pending) |*old| old.snapshot.deinit();
                        self.pending = done.work;
                    } else {
                        var snapshot = done.work.snapshot;
                        snapshot.deinit();
                    }
                    self.rememberError(.{ .kind = .wal, .generation = done.work.generation, .err = err });
                } else {
                    if (self.durable_generation == null or done.work.generation > self.durable_generation.?) {
                        if (self.durable_snapshot) |*old| old.snapshot.deinit();
                        self.durable_snapshot = done.work;
                        self.durable_generation = done.work.generation;
                        self.durable_payload_hash = done.payload_hash.?;
                        self.durable_base_hash = done.base_hash.?;
                    } else {
                        var snapshot = done.work.snapshot;
                        snapshot.deinit();
                    }
                }
            },
            .checkpoint => |done| {
                self.checkpoint_inflight = null;
                if (done.err) |err| {
                    self.rememberError(.{
                        .kind = .checkpoint,
                        .generation = done.request.generation,
                        .err = err,
                    });
                } else if (done.applied) {
                    if (self.checkpointed_generation == null or
                        done.request.generation > self.checkpointed_generation.?)
                    {
                        self.checkpointed_generation = done.request.generation;
                    }
                    if (self.durable_snapshot) |*durable| {
                        if (durable.generation <= done.request.generation) {
                            durable.snapshot.deinit();
                            self.durable_snapshot = null;
                        }
                    }
                }
            },
            .shutdown => self.shutdown_seen = true,
        }
        return true;
    }

    fn drainAllCompletions(self: *Journal) bool {
        var any = false;
        while (self.drainOneCompletion()) any = true;
        return any;
    }

    fn submitPending(self: *Journal) bool {
        if (self.pending == null) return false;
        const work = self.pending.?;
        self.requests.push(.{ .wal = work }) catch return false;
        self.pending = null;
        self.wal_inflight += 1;
        return true;
    }

    fn scheduleCheckpoint(self: *Journal) bool {
        const generation = self.latest_generation orelse return false;
        if (self.checkpointed_generation != null and self.checkpointed_generation.? >= generation) return false;
        if (self.durable_generation == null or self.durable_generation.? < generation) return false;
        if (self.pending != null or self.checkpoint_inflight != null) return false;
        const request: CheckpointRequest = .{
            .generation = generation,
            .base_hash = self.durable_base_hash.?,
            .payload_hash = self.durable_payload_hash.?,
            .session_id = self.session_id,
        };
        self.requests.push(.{ .checkpoint = request }) catch return false;
        self.checkpoint_inflight = request;
        return true;
    }

    fn blockingStep(self: *Journal) void {
        if (self.threaded) {
            _ = self.drainAllCompletions();
            sleepNs(worker_idle_ns);
            _ = self.drainAllCompletions();
        } else {
            _ = self.processOne();
            _ = self.drainAllCompletions();
        }
    }

    fn shutdownWorker(self: *Journal) void {
        if (self.threaded) {
            while (true) {
                self.requests.push(.shutdown) catch {
                    _ = self.drainAllCompletions();
                    sleepNs(worker_idle_ns);
                    continue;
                };
                break;
            }
            while (!self.shutdown_seen) {
                _ = self.drainAllCompletions();
                if (!self.shutdown_seen) sleepNs(worker_idle_ns);
            }
            if (self.thread) |thread| thread.join();
            self.thread = null;
        } else {
            while (self.processOne()) _ = self.drainAllCompletions();
        }
    }

    fn workerMain(self: *Journal) void {
        while (true) {
            if (!self.processOne()) {
                sleepNs(worker_idle_ns);
                continue;
            }
            // `worker_exit` is written and read only by the worker. The
            // shutdown completion is published before this loop returns.
            if (self.worker_exit) return;
        }
    }

    fn processOne(self: *Journal) bool {
        const request = self.requests.pop() orelse return false;
        switch (request) {
            .wal => |work| {
                const durable = self.writeWal(&work.snapshot, work.generation) catch |err| {
                    self.pushCompletion(.{ .wal = .{
                        .work = work,
                        .base_hash = null,
                        .payload_hash = null,
                        .err = err,
                    } });
                    return true;
                };
                self.pushCompletion(.{ .wal = .{
                    .work = work,
                    .base_hash = durable.base_hash,
                    .payload_hash = durable.payload_hash,
                    .err = null,
                } });
            },
            .checkpoint => |checkpoint_request| {
                const applied = self.checkpoint(checkpoint_request) catch |err| {
                    self.pushCompletion(.{ .checkpoint = .{
                        .request = checkpoint_request,
                        .applied = false,
                        .err = err,
                    } });
                    return true;
                };
                self.pushCompletion(.{ .checkpoint = .{
                    .request = checkpoint_request,
                    .applied = applied,
                    .err = null,
                } });
            },
            .rebase => |base_hash| self.worker_base_hash = base_hash,
            .shutdown => {
                self.worker_exit = true;
                self.pushCompletion(.shutdown);
            },
        }
        return true;
    }

    fn pushCompletion(self: *Journal, completion: Completion) void {
        while (true) {
            self.completions.push(completion) catch {
                sleepNs(worker_idle_ns);
                continue;
            };
            return;
        }
    }

    const DurableWal = struct {
        base_hash: ContentHash,
        payload_hash: ContentHash,
    };

    fn writeWal(self: *Journal, snapshot: *const Rope, generation: u64) !DurableWal {
        const is_notebook = notebook.isNotebook(self.path);
        const snapshot_limit = if (is_notebook) max_notebook_projection_bytes else max_payload_bytes;
        if (snapshot.length() > snapshot_limit) return error.PayloadTooLarge;
        const python = try snapshot.bytes(std.heap.page_allocator);
        defer std.heap.page_allocator.free(python);
        const payload = if (is_notebook)
            try notebook.toNotebook(std.heap.page_allocator, python)
        else
            python;
        defer if (is_notebook) std.heap.page_allocator.free(payload);
        if (payload.len > max_payload_bytes) return error.PayloadTooLarge;
        const payload_hash = contentHash(payload);

        var header: [header_len]u8 = undefined;
        @memcpy(header[0..8], magic);
        std.mem.writeInt(u16, header[8..][0..2], version, .little);
        std.mem.writeInt(u16, header[10..][0..2], header_len, .little);
        header[12..44].* = self.worker_base_hash;
        std.mem.writeInt(u64, header[44..][0..8], generation, .little);
        std.mem.writeInt(u64, header[52..][0..8], @intCast(payload.len), .little);
        header[60..92].* = payload_hash;
        header[92..108].* = self.session_id;

        const source_metadata = try readSourceMetadata(self.io, self.path);
        const wal_permissions = restrictedWalPermissions(source_metadata.stat.permissions);
        const prior_fingerprint = try self.validWalFingerprint();
        const tmp_identity = try writeSyncedTemp(
            self.io,
            self.wal_tmp_path,
            &.{ &header, payload },
            wal_permissions,
        );
        const cwd = std.Io.Dir.cwd();
        errdefer deleteOwnedTemp(self.io, self.wal_tmp_path, tmp_identity) catch {};
        try self.requireWalFingerprint(prior_fingerprint);
        try cwd.rename(self.wal_tmp_path, cwd, self.wal_path, self.io);
        try syncParent(self.io, self.wal_path);
        return .{ .base_hash = self.worker_base_hash, .payload_hash = payload_hash };
    }

    fn validWalFingerprint(self: *Journal) !?ContentHash {
        const bytes = readRegularPathAlloc(
            std.heap.page_allocator,
            self.io,
            self.wal_path,
            .limited(header_len + max_payload_bytes + 1),
            error.JournalTooLarge,
        ) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer std.heap.page_allocator.free(bytes);
        const record = try parseRecord(bytes, .limited(max_payload_bytes + 1));
        if (notebook.isNotebook(self.path)) {
            const projected = try notebook.toPython(std.heap.page_allocator, record.payload);
            std.heap.page_allocator.free(projected);
        }
        if (!std.mem.eql(u8, &record.base_hash, &self.worker_base_hash) and
            !std.mem.eql(u8, &record.payload_hash, &self.worker_base_hash))
        {
            return error.JournalConflict;
        }
        return contentHash(bytes);
    }

    fn requireWalFingerprint(self: *Journal, expected: ?ContentHash) !void {
        const actual = try self.validWalFingerprint();
        if (expected == null or actual == null) {
            if (expected != null or actual != null) return error.JournalConflict;
            return;
        }
        if (!std.mem.eql(u8, &expected.?, &actual.?)) return error.JournalConflict;
    }

    fn requireCheckpointWal(self: *Journal, request: CheckpointRequest) !void {
        const wal_bytes = readRegularPathAlloc(
            std.heap.page_allocator,
            self.io,
            self.wal_path,
            .limited(header_len + max_payload_bytes + 1),
            error.JournalTooLarge,
        ) catch |err| switch (err) {
            error.FileNotFound => return error.JournalConflict,
            else => return err,
        };
        defer std.heap.page_allocator.free(wal_bytes);
        const record = try parseRecord(wal_bytes, .limited(max_payload_bytes + 1));
        if (record.generation != request.generation or
            !std.mem.eql(u8, &record.base_hash, &request.base_hash) or
            !std.mem.eql(u8, &record.payload_hash, &request.payload_hash) or
            !std.mem.eql(u8, &record.session_id, &request.session_id))
        {
            return error.JournalConflict;
        }
    }

    fn checkpoint(self: *Journal, request: CheckpointRequest) !bool {
        const cwd = std.Io.Dir.cwd();
        const wal_bytes = readRegularPathAlloc(
            std.heap.page_allocator,
            self.io,
            self.wal_path,
            .limited(header_len + max_payload_bytes + 1),
            error.JournalTooLarge,
        ) catch |err| switch (err) {
            error.FileNotFound => {
                const current_hash = try readRegularPathHash(self.io, self.path);
                if (!std.mem.eql(u8, &current_hash, &request.payload_hash))
                    return error.JournalConflict;
                self.worker_base_hash = request.payload_hash;
                return true;
            },
            else => return err,
        };
        defer std.heap.page_allocator.free(wal_bytes);
        const record = try parseRecord(wal_bytes, .limited(max_payload_bytes + 1));
        if (record.generation != request.generation or
            !std.mem.eql(u8, &record.base_hash, &request.base_hash) or
            !std.mem.eql(u8, &record.payload_hash, &request.payload_hash) or
            !std.mem.eql(u8, &record.session_id, &request.session_id))
        {
            return error.JournalConflict;
        }

        var source_file = openRegularFile(self.io, self.path) catch |err| switch (err) {
            error.FileNotFound => return error.SourceConflict,
            else => return err,
        };
        defer source_file.close(self.io);
        const source_metadata = try metadataForOpenFile(self.io, source_file);
        const source = try readOpenedSourceAlloc(
            std.heap.page_allocator,
            self.io,
            source_file,
            .unlimited,
        );
        defer std.heap.page_allocator.free(source);
        const source_hash = contentHash(source);

        if (std.mem.eql(u8, &source_hash, &record.payload_hash)) {
            self.worker_base_hash = record.payload_hash;
            try self.requireCheckpointWal(request);
            try cwd.deleteFile(self.io, self.wal_path);
            try syncParent(self.io, self.wal_path);
            return true;
        }
        if (!std.mem.eql(u8, &source_hash, &record.base_hash)) return error.SourceConflict;

        const tmp_identity = try writeSourceTemp(
            self.io,
            self.source_tmp_path,
            record.payload,
            source_metadata,
        );
        errdefer deleteOwnedTemp(self.io, self.source_tmp_path, tmp_identity) catch {};

        // The durable WAL is bound to this exact request, and source identity
        // and bytes are rechecked last, immediately before replacement.
        try self.requireCheckpointWal(request);
        try requireSourceUnchanged(self.io, self.path, source_metadata.identity, source_hash);
        try cwd.rename(self.source_tmp_path, cwd, self.path, self.io);
        self.worker_base_hash = record.payload_hash;
        try syncParent(self.io, self.path);
        // Deletion follows the durable source rename. A crash before this
        // unlink leaves a valid stale WAL which `load` recognizes and cleans.
        try self.requireCheckpointWal(request);
        try cwd.deleteFile(self.io, self.wal_path);
        try syncParent(self.io, self.wal_path);
        return true;
    }
};

const FileIdentity = struct {
    inode: std.Io.File.INode,
    device_major: u32 = 0,
    device_minor: u32 = 0,
};

const SourceMetadata = struct {
    stat: std.Io.File.Stat,
    identity: FileIdentity,
    uid: ?std.Io.File.Uid = null,
    gid: ?std.Io.File.Gid = null,
};

fn makeUniquePath(
    allocator: std.mem.Allocator,
    path: []const u8,
    prefix: []const u8,
    session_hex: []const u8,
) ![]u8 {
    return std.mem.concat(allocator, u8, &.{ path, prefix, session_hex });
}

fn openRegularFile(io: std.Io, path: []const u8) !std.Io.File {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{
        .allow_directory = false,
        .follow_symlinks = false,
    });
    // zig 0.16.0 std bug (Io/Threaded.zig dirOpenFileWtf16): with
    // follow_symlinks=false the NT handle is opened .IO = .ASYNCHRONOUS but
    // the File is reported nonblocking=false, so a synchronous read returns
    // PENDING and hits `unreachable`. The handle IS asynchronous — record it
    // so reads take the APC path.
    if (builtin.os.tag == .windows) file.flags.nonblocking = true;
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.UnsupportedSourceType;
    return file;
}

fn openOrCreateRegularFile(io: std.Io, path: []const u8) !std.Io.File {
    return openRegularFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {
            var file = std.Io.Dir.cwd().createFile(io, path, .{
                .read = true,
                .exclusive = true,
                .permissions = .default_file,
            }) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => return openRegularFile(io, path),
                else => return create_err,
            };
            errdefer file.close(io);
            const stat = try file.stat(io);
            if (stat.kind != .file) return error.UnsupportedSourceType;
            return file;
        },
        else => return err,
    };
}

fn metadataForOpenFile(io: std.Io, file: std.Io.File) !SourceMetadata {
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.UnsupportedSourceType;
    var result: SourceMetadata = .{
        .stat = stat,
        .identity = .{ .inode = stat.inode },
    };
    if (builtin.os.tag == .linux) {
        var linux_stat: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(
            file.handle,
            "",
            std.os.linux.AT.EMPTY_PATH | std.os.linux.AT.SYMLINK_NOFOLLOW,
            std.os.linux.STATX.BASIC_STATS,
            &linux_stat,
        );
        if (std.os.linux.errno(rc) != .SUCCESS) return error.SourceMetadataUnavailable;
        result.identity.device_major = linux_stat.dev_major;
        result.identity.device_minor = linux_stat.dev_minor;
        result.uid = @intCast(linux_stat.uid);
        result.gid = @intCast(linux_stat.gid);
    }
    return result;
}

fn readSourceMetadata(io: std.Io, path: []const u8) !SourceMetadata {
    var file = try openRegularFile(io, path);
    defer file.close(io);
    return metadataForOpenFile(io, file);
}

fn readOpenedFileAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    limit: std.Io.Limit,
    too_large: anyerror,
) ![]u8 {
    var file_reader = file.reader(io, &.{});
    return file_reader.interface.allocRemaining(allocator, limit) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
        error.StreamTooLong => return too_large,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

fn readOpenedSourceAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    limit: std.Io.Limit,
) ![]u8 {
    const bytes = try readOpenedFileAlloc(
        allocator,
        io,
        file,
        sourceReadLimit(limit),
        error.SourceTooLarge,
    );
    if (bytes.len > payloadByteLimit(limit)) {
        allocator.free(bytes);
        return error.SourceTooLarge;
    }
    return bytes;
}

fn readRegularSourcePathAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    limit: std.Io.Limit,
) ![]u8 {
    var file = try openRegularFile(io, path);
    defer file.close(io);
    return readOpenedSourceAlloc(allocator, io, file, limit);
}

fn readRegularPathAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    limit: std.Io.Limit,
    too_large: anyerror,
) ![]u8 {
    var file = try openRegularFile(io, path);
    defer file.close(io);
    return readOpenedFileAlloc(allocator, io, file, limit, too_large);
}

fn readRegularPathHash(io: std.Io, path: []const u8) !ContentHash {
    const bytes = try readRegularSourcePathAlloc(
        std.heap.page_allocator,
        io,
        path,
        .unlimited,
    );
    defer std.heap.page_allocator.free(bytes);
    return contentHash(bytes);
}

fn requirePathFingerprint(
    io: std.Io,
    path: []const u8,
    expected: ContentHash,
    limit: std.Io.Limit,
    too_large: anyerror,
) !void {
    const bytes = try readRegularPathAlloc(
        std.heap.page_allocator,
        io,
        path,
        limit,
        too_large,
    );
    defer std.heap.page_allocator.free(bytes);
    const actual = contentHash(bytes);
    if (!std.mem.eql(u8, &actual, &expected)) return error.JournalConflict;
}

fn sameIdentity(a: FileIdentity, b: FileIdentity) bool {
    return a.inode == b.inode and
        a.device_major == b.device_major and
        a.device_minor == b.device_minor;
}

fn requireSourceUnchanged(
    io: std.Io,
    path: []const u8,
    expected_identity: FileIdentity,
    expected_hash: ContentHash,
) !void {
    var file = openRegularFile(io, path) catch |err| switch (err) {
        error.FileNotFound => return error.SourceConflict,
        else => return err,
    };
    defer file.close(io);
    const metadata = try metadataForOpenFile(io, file);
    if (!sameIdentity(metadata.identity, expected_identity)) return error.SourceConflict;
    const bytes = try readOpenedSourceAlloc(
        std.heap.page_allocator,
        io,
        file,
        .unlimited,
    );
    defer std.heap.page_allocator.free(bytes);
    const actual_hash = contentHash(bytes);
    if (!std.mem.eql(u8, &actual_hash, &expected_hash)) return error.SourceConflict;
}

fn privatePermissions() std.Io.File.Permissions {
    if (@import("builtin").os.tag == .windows) return .default_file;
    if (std.posix.mode_t != u0) return .fromMode(0o600);
    return .default_file;
}

fn restrictedWalPermissions(source: std.Io.File.Permissions) std.Io.File.Permissions {
    if (@import("builtin").os.tag == .windows) return source;
    if (std.posix.mode_t != u0) return .fromMode(source.toMode() & 0o600);
    return source;
}

fn permissionsWithoutPrivilegeBits(source: std.Io.File.Permissions) std.Io.File.Permissions {
    if (@import("builtin").os.tag == .windows) return source;
    if (std.posix.mode_t != u0)
        return .fromMode(source.toMode() & ~@as(std.posix.mode_t, 0o6000));
    return source;
}

fn restrictExistingWal(
    io: std.Io,
    wal_path: []const u8,
    permissions: std.Io.File.Permissions,
) !void {
    // On Windows the requested permissions ARE the source's (the
    // restrictedWalPermissions guard above passes them through; NT ACLs have
    // no mode bits to narrow), and narrowing needs WRITE_DAC on a read-only
    // handle — an API-level failure for a semantic no-op. Skip it.
    if (@import("builtin").os.tag == .windows) return;
    var wal = openRegularFile(io, wal_path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer wal.close(io);
    try wal.setPermissions(io, permissions);
}

/// Save lock held for one critical section only. Multiple journals may be
/// live for a source; this flock serializes their WAL/checkpoint operations.
pub const SessionLockError = error{AlreadyOpenElsewhere};

fn acquireSessionLock(io: std.Io, lock_path: []const u8) !std.Io.File {
    const cwd = std.Io.Dir.cwd();
    var lock_file = cwd.createFile(io, lock_path, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .lock = .exclusive,

        .lock_nonblocking = true,
        .permissions = privatePermissions(),
    }) catch |err| switch (err) {
        error.PathAlreadyExists => try cwd.openFile(io, lock_path, .{
            .mode = .read_write,
            .allow_directory = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .follow_symlinks = false,
        }),
        else => return err,
    };
    errdefer lock_file.close(io);
    const stat = try lock_file.stat(io);
    if (stat.kind != .file) return error.UnsupportedLockType;
    return lock_file;
}

/// `acquireSessionLock` reports a held save lock as `WouldBlock`, an errno name
/// that reads like something to retry. It is not: another editor is saving.
fn namedLockError(err: anyerror) anyerror {
    return if (err == error.WouldBlock) error.AlreadyOpenElsewhere else err;
}

fn writeSyncedTemp(
    io: std.Io,
    tmp_path: []const u8,
    parts: []const []const u8,
    permissions: std.Io.File.Permissions,
) !FileIdentity {
    const cwd = std.Io.Dir.cwd();
    var file = try cwd.createFile(io, tmp_path, .{
        .read = true,
        .exclusive = true,
        .permissions = permissions,
    });
    defer file.close(io);
    const identity = (try metadataForOpenFile(io, file)).identity;
    errdefer deleteOwnedTemp(io, tmp_path, identity) catch {};
    for (parts) |part| try file.writeStreamingAll(io, part);
    try file.sync(io);
    return identity;
}

fn writeSourceTemp(
    io: std.Io,
    tmp_path: []const u8,
    payload: []const u8,
    source_metadata: SourceMetadata,
) !FileIdentity {
    const cwd = std.Io.Dir.cwd();
    var file = try cwd.createFile(io, tmp_path, .{
        .read = true,
        .exclusive = true,
        .permissions = privatePermissions(),
    });
    defer file.close(io);
    const identity = (try metadataForOpenFile(io, file)).identity;
    errdefer deleteOwnedTemp(io, tmp_path, identity) catch {};
    try file.writeStreamingAll(io, payload);
    var permissions = source_metadata.stat.permissions;
    if (source_metadata.uid != null or source_metadata.gid != null) {
        file.setOwner(io, source_metadata.uid, source_metadata.gid) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => {
                permissions = permissionsWithoutPrivilegeBits(permissions);
            },
            else => return err,
        };
    }
    try file.setPermissions(io, permissions);
    try file.sync(io);
    return identity;
}

fn deleteOwnedTemp(io: std.Io, path: []const u8, expected: FileIdentity) !void {
    var file = openRegularFile(io, path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close(io);
    const actual = try metadataForOpenFile(io, file);
    if (!sameIdentity(expected, actual.identity)) return error.TempConflict;
    try std.Io.Dir.cwd().deleteFile(io, path);
}

fn syncParent(io: std.Io, path: []const u8) !void {
    // Zig 0.16's std.Io has file sync but no directory-sync operation. The
    // project is Linux-first, so use an fd opened for real directory access.
    if (builtin.os.tag != .linux) return;
    const parent = std.fs.path.dirname(path) orelse ".";
    var dir = try std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true });
    defer dir.close(io);
    while (true) switch (std.os.linux.errno(std.os.linux.fsync(dir.handle))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.DirectorySyncFailed,
    };
}

extern "kernel32" fn Sleep(milliseconds: std.os.windows.DWORD) callconv(.winapi) void;

fn sleepNs(ns: u64) void {
    if (builtin.os.tag == .windows) {
        Sleep(@intCast(ns / 1_000_000));
        return;
    }
    var request: std.os.linux.timespec = .{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    var remaining: std.os.linux.timespec = undefined;
    _ = std.os.linux.nanosleep(&request, &remaining);
}

fn testPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    var dir_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &dir_path);
    return std.mem.concat(allocator, u8, &.{ dir_path[0..n], "/", name });
}

fn testWrite(path: []const u8, bytes: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
}

fn testRead(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1024 * 1024));
}

fn testExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch return false;
    return true;
}

fn testWriteRecord(
    path: []const u8,
    base_hash: ContentHash,
    generation: u64,
    session_id: SessionId,
    payload: []const u8,
) !void {
    var header: [header_len]u8 = undefined;
    @memcpy(header[0..8], magic);
    std.mem.writeInt(u16, header[8..][0..2], version, .little);
    std.mem.writeInt(u16, header[10..][0..2], header_len, .little);
    header[12..44].* = base_hash;
    std.mem.writeInt(u64, header[44..][0..8], generation, .little);
    std.mem.writeInt(u64, header[52..][0..8], @intCast(payload.len), .little);
    header[60..92].* = contentHash(payload);
    header[92..108].* = session_id;

    var file = try std.Io.Dir.cwd().createFile(std.testing.io, path, .{
        .permissions = privatePermissions(),
    });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, &header);
    try file.writeStreamingAll(std.testing.io, payload);
    try file.sync(std.testing.io);
}

test "persistence creates and loads an absent source as an empty file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "missing.txt");
    defer allocator.free(path);

    const loaded = try load(allocator, std.testing.io, path, .limited(1024 * 1024));
    defer allocator.free(loaded.bytes);
    try std.testing.expectEqual(@as(usize, 0), loaded.bytes.len);
    try std.testing.expectEqual(contentHash(""), loaded.base_hash);
    try std.testing.expect(!loaded.recovered);

    try std.testing.expect(testExists(path));
    const stat = try std.Io.Dir.cwd().statFile(std.testing.io, path, .{
        .follow_symlinks = false,
    });
    try std.testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    const source = try testRead(allocator, path);
    defer allocator.free(source);
    try std.testing.expectEqual(@as(usize, 0), source.len);
}

test "persistence syncs a real parent directory descriptor" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "directory-sync.txt");
    defer allocator.free(path);
    try testWrite(path, "source");
    try syncParent(std.testing.io, path);
}

test "persistence allows concurrent journals and serializes save locks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "locked.txt");
    defer allocator.free(path);
    const lock_path = try makePath(allocator, path, ".nitro-lock");
    defer allocator.free(lock_path);
    try testWrite(path, "source");

    const first = try Journal.create(
        allocator,
        std.testing.io,
        path,
        contentHash("source"),
        false,
    );
    defer first.destroy();
    const second = try Journal.create(
        allocator,
        std.testing.io,
        path,
        contentHash("source"),
        false,
    );
    defer second.destroy();

    var first_rope = Rope.init(allocator);
    defer first_rope.deinit();
    try first_rope.insert(0, "first");
    first.note(&first_rope, 1);

    {
        var held = try acquireSessionLock(std.testing.io, lock_path);
        defer held.close(std.testing.io);
        try std.testing.expectError(error.AlreadyOpenElsewhere, first.flushWalOnly());
        try std.testing.expect(first.session_lock == null);
    }

    try first.flushWalOnly();
    try std.testing.expect(first.session_lock == null);

    var second_rope = Rope.init(allocator);
    defer second_rope.deinit();
    try second_rope.insert(0, "second");
    second.note(&second_rope, 1);
    try second.flushWalOnly();
    try std.testing.expect(second.session_lock == null);
}

test "persistence refuses source and temporary symlinks" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "source.txt");
    defer allocator.free(path);
    const source_link = try testPath(allocator, &tmp, "source-link.txt");
    defer allocator.free(source_link);
    const victim = try testPath(allocator, &tmp, "victim.txt");
    defer allocator.free(victim);
    try testWrite(path, "base");
    try testWrite(victim, "untouched");
    try std.Io.Dir.cwd().symLink(std.testing.io, path, source_link, .{});
    try std.testing.expectError(error.SymLinkLoop, Journal.create(
        allocator,
        std.testing.io,
        source_link,
        contentHash("base"),
        false,
    ));

    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "edited");
    const journal = try Journal.create(
        allocator,
        std.testing.io,
        path,
        contentHash("base"),
        false,
    );
    try std.Io.Dir.cwd().symLink(std.testing.io, victim, journal.wal_tmp_path, .{});
    journal.note(&rope, 1);
    try std.testing.expectError(error.PathAlreadyExists, journal.flush());
    const victim_after = try testRead(allocator, victim);
    defer allocator.free(victim_after);
    try std.testing.expectEqualStrings("untouched", victim_after);
    const temp_stat = try std.Io.Dir.cwd().statFile(
        std.testing.io,
        journal.wal_tmp_path,
        .{ .follow_symlinks = false },
    );
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, temp_stat.kind);
    journal.destroy();
}

test "persistence checkpoint preserves source mode" {
    if (@import("builtin").os.tag == .windows or std.posix.mode_t == u0) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "mode.txt");
    defer allocator.free(path);
    try testWrite(path, "before");
    var source_file = try openRegularFile(std.testing.io, path);
    try source_file.setPermissions(std.testing.io, .fromMode(0o640));
    source_file.close(std.testing.io);

    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "after");
    const journal = try Journal.create(
        allocator,
        std.testing.io,
        path,
        contentHash("before"),
        false,
    );
    defer journal.destroy();
    journal.note(&rope, 1);
    try journal.flush();

    const stat = try std.Io.Dir.cwd().statFile(std.testing.io, path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o640), stat.permissions.toMode() & 0o7777);
}

test "persistence ownership fallback strips only set-id mode bits" {
    if (@import("builtin").os.tag == .windows or std.posix.mode_t == u0) return error.SkipZigTest;

    const group_writable = permissionsWithoutPrivilegeBits(.fromMode(0o640));
    try std.testing.expectEqual(
        @as(std.posix.mode_t, 0o640),
        group_writable.toMode() & 0o7777,
    );
    const executable = permissionsWithoutPrivilegeBits(.fromMode(0o755));
    try std.testing.expectEqual(
        @as(std.posix.mode_t, 0o755),
        executable.toMode() & 0o7777,
    );
    const privileged = permissionsWithoutPrivilegeBits(.fromMode(0o6755));
    try std.testing.expectEqual(
        @as(std.posix.mode_t, 0o755),
        privileged.toMode() & 0o7777,
    );
}

test "persistence source size boundary matches journal payload boundary" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "source-boundary.txt");
    defer allocator.free(path);
    const lock_path = try makePath(allocator, path, ".nitro-lock");
    defer allocator.free(lock_path);

    var source_file = try std.Io.Dir.cwd().createFile(std.testing.io, path, .{});
    try source_file.setLength(std.testing.io, max_payload_bytes);
    source_file.close(std.testing.io);

    {
        const loaded = try load(
            allocator,
            std.testing.io,
            path,
            .limited(max_payload_bytes),
        );
        defer allocator.free(loaded.bytes);
        try std.testing.expectEqual(max_payload_bytes, loaded.bytes.len);
        try std.testing.expect(!loaded.recovered);
    }

    source_file = try std.Io.Dir.cwd().openFile(std.testing.io, path, .{
        .mode = .read_write,
    });
    try source_file.setLength(std.testing.io, max_payload_bytes + 1);
    source_file.close(std.testing.io);
    try std.testing.expectError(
        error.SourceTooLarge,
        load(allocator, std.testing.io, path, .unlimited),
    );
    try std.testing.expect(!testExists(lock_path));
}

test "persistence rejects oversized journal before materializing it" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "oversized.txt");
    defer allocator.free(path);
    const wal_path = try makePath(allocator, path, ".nitro-wal");
    defer allocator.free(wal_path);
    try testWrite(path, "base");
    var wal_file = try std.Io.Dir.cwd().createFile(std.testing.io, wal_path, .{
        .permissions = privatePermissions(),
    });
    try wal_file.setLength(std.testing.io, header_len + max_payload_bytes + 1);
    wal_file.close(std.testing.io);

    try std.testing.expectError(
        error.JournalTooLarge,
        load(allocator, std.testing.io, path, .unlimited),
    );
}

test "persistence binds checkpoint to exact WAL payload and terminates conflict" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "exact.txt");
    defer allocator.free(path);
    const wal_path = try makePath(allocator, path, ".nitro-wal");
    defer allocator.free(wal_path);
    try testWrite(path, "base");

    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "expected");
    const journal = try Journal.create(
        allocator,
        std.testing.io,
        path,
        contentHash("base"),
        false,
    );
    journal.note(&rope, 7);
    try journal.flushWalOnly();
    try testWriteRecord(wal_path, contentHash("base"), 7, journal.session_id, "other");

    try std.testing.expectError(error.JournalConflict, journal.flush());
    try std.testing.expect(journal.durable_snapshot != null);
    try std.testing.expectError(error.JournalConflict, journal.flush());
    const preserved = try testRead(allocator, wal_path);
    defer allocator.free(preserved);
    const record = try parseRecord(preserved, .limited(max_payload_bytes + 1));
    try std.testing.expectEqualStrings("other", record.payload);
    journal.destroy();
}

test "persistence flush retries a colliding temporary and a later flush succeeds" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "retry.txt");
    defer allocator.free(path);
    try testWrite(path, "base");

    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "latest");
    const journal = try Journal.create(
        allocator,
        std.testing.io,
        path,
        contentHash("base"),
        false,
    );
    try testWrite(journal.wal_tmp_path, "collision");
    journal.note(&rope, 1);
    // The one in-call retry hits the same collision; the flush fails with the
    // failed work still pinned for a later attempt.
    try std.testing.expectError(error.PathAlreadyExists, journal.flush());
    try std.testing.expect(journal.pending != null);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, journal.wal_tmp_path);

    try journal.flush();
    try std.testing.expectEqual(@as(?u64, 1), journal.durable_generation);
    try std.testing.expect(journal.pending == null);
    journal.destroy();
}
test "persistence recovers byte-exact content from the crash window WAL" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "document.txt");
    defer allocator.free(path);
    try testWrite(path, "base\n");

    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "edited \xf0\x9f\x8c\x8d\nsecond line\n");
    const journal = try Journal.create(allocator, std.testing.io, path, contentHash("base\n"), false);
    journal.note(&rope, 1);
    try journal.flushWalOnly();

    const source_before = try testRead(allocator, path);
    defer allocator.free(source_before);
    try std.testing.expectEqualStrings("base\n", source_before);
    journal.destroy();

    const loaded = try load(allocator, std.testing.io, path, .limited(1024 * 1024));
    defer allocator.free(loaded.bytes);
    try std.testing.expect(loaded.recovered);
    try std.testing.expectEqualStrings("edited \xf0\x9f\x8c\x8d\nsecond line\n", loaded.bytes);
}

test "explicit save: poll never persists, flush checkpoints exactly once" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "explicit.txt");
    defer allocator.free(path);
    const wal_path = try makePath(allocator, path, ".nitro-wal");
    defer allocator.free(wal_path);
    try testWrite(path, "old");

    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "new");
    const journal = try Journal.create(allocator, std.testing.io, path, contentHash("old"), false);
    defer journal.destroy();
    journal.note(&rope, 1);

    // Repeated polls, far past the old autosave debounce, leave the disk
    // completely untouched: no WAL, no checkpoint, no error.
    var ticks: usize = 0;
    while (ticks < 100) : (ticks += 1) try journal.poll();
    try std.testing.expectEqual(@as(?u64, null), journal.checkpointed_generation);
    try std.testing.expect(!testExists(wal_path));
    const untouched = try testRead(allocator, path);
    defer allocator.free(untouched);
    try std.testing.expectEqualStrings("old", untouched);

    // One explicit save applies exactly one checkpoint and removes the WAL.
    try journal.flush();
    try std.testing.expectEqual(@as(?u64, 1), journal.checkpointed_generation);
    try std.testing.expectEqual(@as(?u64, 1), journal.durable_generation);
    try std.testing.expect(journal.durable_snapshot == null);
    try std.testing.expect(!testExists(wal_path));
    const saved = try testRead(allocator, path);
    defer allocator.free(saved);
    try std.testing.expectEqualStrings("new", saved);

    // A double flush is a no-op: nothing left to make durable.
    try journal.flush();
    try std.testing.expectEqual(@as(?u64, 1), journal.checkpointed_generation);
    const again = try testRead(allocator, path);
    defer allocator.free(again);
    try std.testing.expectEqualStrings("new", again);
}

test "persistence flush checkpoints exact latest UTF-8 and removes WAL" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "flush.txt");
    defer allocator.free(path);
    const wal_path = try makePath(allocator, path, ".nitro-wal");
    defer allocator.free(wal_path);
    try testWrite(path, "seed");

    const expected = "Gr\xc3\xbc\xc3\x9fe, \xe4\xb8\x96\xe7\x95\x8c \xf0\x9f\x91\x8b\n";
    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, expected);
    const journal = try Journal.create(allocator, std.testing.io, path, contentHash("seed"), false);
    defer journal.destroy();
    journal.note(&rope, 9);
    try journal.flush();

    const actual = try testRead(allocator, path);
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expect(!testExists(wal_path));
}

test "persistence preserves corrupt and externally conflicted journals" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "conflict.txt");
    defer allocator.free(path);
    const wal_path = try makePath(allocator, path, ".nitro-wal");
    defer allocator.free(wal_path);
    try testWrite(path, "base");

    const torn = "NITROWAL\x01\x00torn";
    try testWrite(wal_path, torn);
    try std.testing.expectError(error.InvalidJournal, load(allocator, std.testing.io, path, .limited(1024 * 1024)));
    const torn_after = try testRead(allocator, wal_path);
    defer allocator.free(torn_after);
    try std.testing.expectEqualStrings(torn, torn_after);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, wal_path);

    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "journal edit");
    const journal = try Journal.create(allocator, std.testing.io, path, contentHash("base"), false);
    journal.note(&rope, 1);
    try journal.flushWalOnly();
    journal.destroy();
    const wal_before = try testRead(allocator, wal_path);
    defer allocator.free(wal_before);

    const corrupt = try allocator.dupe(u8, wal_before);
    defer allocator.free(corrupt);
    corrupt[corrupt.len - 1] ^= 0xff;
    try testWrite(wal_path, corrupt);
    try std.testing.expectError(error.InvalidJournal, load(allocator, std.testing.io, path, .limited(1024 * 1024)));
    const corrupt_after = try testRead(allocator, wal_path);
    defer allocator.free(corrupt_after);
    try std.testing.expectEqualSlices(u8, corrupt, corrupt_after);
    try testWrite(wal_path, wal_before);

    try testWrite(path, "external edit");
    try std.testing.expectError(error.SourceConflict, load(allocator, std.testing.io, path, .limited(1024 * 1024)));
    const source_after = try testRead(allocator, path);
    defer allocator.free(source_after);
    try std.testing.expectEqualStrings("external edit", source_after);
    const wal_after = try testRead(allocator, wal_path);
    defer allocator.free(wal_after);
    try std.testing.expectEqualSlices(u8, wal_before, wal_after);
}

test "persistence coalesces rapid generations to latest recovery and checkpoint" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "rapid.txt");
    defer allocator.free(path);
    try testWrite(path, "zero");

    var rope = Rope.init(allocator);
    defer rope.deinit();
    const journal = try Journal.create(allocator, std.testing.io, path, contentHash("zero"), false);
    for (1..21) |generation| {
        try rope.insert(rope.length(), if (generation % 2 == 0) "\xce\xb2" else "a");
        journal.note(&rope, @intCast(generation));
    }
    try journal.flushWalOnly();
    journal.destroy();

    const recovered = try load(allocator, std.testing.io, path, .limited(1024 * 1024));
    defer allocator.free(recovered.bytes);
    const expected = try rope.bytes(allocator);
    defer allocator.free(expected);
    try std.testing.expect(recovered.recovered);
    try std.testing.expectEqualSlices(u8, expected, recovered.bytes);

    var recovered_rope = Rope.init(allocator);
    defer recovered_rope.deinit();
    try recovered_rope.insert(0, recovered.bytes);
    const checkpoint = try Journal.create(allocator, std.testing.io, path, recovered.base_hash, false);
    defer checkpoint.destroy();
    checkpoint.note(&recovered_rope, 20);
    try checkpoint.flush();
    const source = try testRead(allocator, path);
    defer allocator.free(source);
    try std.testing.expectEqualSlices(u8, expected, source);
}

test "persistence removes clean stale WAL after completed source replacement" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "stale.txt");
    defer allocator.free(path);
    const wal_path = try makePath(allocator, path, ".nitro-wal");
    defer allocator.free(wal_path);
    try testWrite(path, "before");

    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "after \xe2\x9c\x93");
    const journal = try Journal.create(allocator, std.testing.io, path, contentHash("before"), false);
    journal.note(&rope, 1);
    try journal.flushWalOnly();
    journal.destroy();
    try std.testing.expect(testExists(wal_path));

    try testWrite(path, "after \xe2\x9c\x93");
    const loaded = try load(allocator, std.testing.io, path, .limited(1024 * 1024));
    defer allocator.free(loaded.bytes);
    try std.testing.expect(!loaded.recovered);
    try std.testing.expectEqualStrings("after \xe2\x9c\x93", loaded.bytes);
    try std.testing.expect(!testExists(wal_path));
}

test "explicit save: destroy writes nothing and preserves a crash WAL" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "teardown.txt");
    defer allocator.free(path);
    const wal_path = try makePath(allocator, path, ".nitro-wal");
    defer allocator.free(wal_path);
    try testWrite(path, "saved");

    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "unsaved typing");

    // Unsaved work at teardown: no checkpoint, no WAL, source untouched.
    const journal = try Journal.create(allocator, std.testing.io, path, contentHash("saved"), false);
    journal.note(&rope, 1);
    journal.destroy();
    const after = try testRead(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("saved", after);
    try std.testing.expect(!testExists(wal_path));

    // A WAL from an earlier crashed session must survive teardown, so the
    // next `load` can still recover it.
    const crashed = try Journal.create(allocator, std.testing.io, path, contentHash("saved"), false);
    crashed.note(&rope, 1);
    try crashed.flushWalOnly();
    crashed.destroy();
    try std.testing.expect(testExists(wal_path));
    const source_after_crash = try testRead(allocator, path);
    defer allocator.free(source_after_crash);
    try std.testing.expectEqualStrings("saved", source_after_crash);

    const recovered = try load(allocator, std.testing.io, path, .limited(1024 * 1024));
    defer allocator.free(recovered.bytes);
    try std.testing.expect(recovered.recovered);
    try std.testing.expectEqualStrings("unsaved typing", recovered.bytes);
}

test "persistence retakes a released lock and recovers the dead session's WAL" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "retake.txt");
    defer allocator.free(path);
    const wal_path = try makePath(allocator, path, ".nitro-wal");
    defer allocator.free(wal_path);
    try testWrite(path, "base\n");

    // A session that crashed holding the lock: its WAL survives teardown and
    // its flock died with the process.
    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "unsaved \xf0\x9f\x8c\x8d");
    const dead = try Journal.create(allocator, std.testing.io, path, contentHash("base\n"), false);
    dead.note(&rope, 1);
    try dead.flushWalOnly();
    dead.destroy();
    try std.testing.expect(testExists(wal_path));

    const retaken = try retakeLock(allocator, std.testing.io, path, .limited(1024 * 1024));
    switch (retaken) {
        .held => return error.TestUnexpectedResult,
        .retaken => |taken| {
            defer taken.journal.destroy();
            defer allocator.free(taken.bytes);
            try std.testing.expect(taken.recovered);
            try std.testing.expectEqualStrings("unsaved \xf0\x9f\x8c\x8d", taken.bytes);
            // A recoverable WAL stays on disk: the retaking session's first
            // save replaces it, so a crash in between still recovers it.
            try std.testing.expect(testExists(wal_path));

            // The retaken journal's base is the source the WAL recovers from,
            // so its own first save checkpoints cleanly and clears the WAL.
            taken.journal.note(&rope, 1);
            try taken.journal.flush();
            try std.testing.expect(!testExists(wal_path));
            const saved = try testRead(allocator, path);
            defer allocator.free(saved);
            try std.testing.expectEqualStrings("unsaved \xf0\x9f\x8c\x8d", saved);
        },
    }
}

test "persistence retakes while another journal is live" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "held.txt");
    defer allocator.free(path);
    try testWrite(path, "source");

    const owner = try Journal.create(allocator, std.testing.io, path, contentHash("source"), false);
    defer owner.destroy();

    switch (try retakeLock(allocator, std.testing.io, path, .limited(1024 * 1024))) {
        .held => return error.TestUnexpectedResult,
        .retaken => |taken| {
            defer taken.journal.destroy();
            defer allocator.free(taken.bytes);
            try std.testing.expect(!taken.recovered);
            try std.testing.expectEqualStrings("source", taken.bytes);
        },
    }
}

test "persistence retake removes a stale WAL and adopts the source" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "stale-retake.txt");
    defer allocator.free(path);
    const wal_path = try makePath(allocator, path, ".nitro-wal");
    defer allocator.free(wal_path);
    try testWrite(path, "before");

    var rope = Rope.init(allocator);
    defer rope.deinit();
    try rope.insert(0, "after");
    const dead = try Journal.create(allocator, std.testing.io, path, contentHash("before"), false);
    dead.note(&rope, 1);
    try dead.flushWalOnly();
    dead.destroy();

    // The source reached the WAL's payload without the WAL being unlinked —
    // the crash window after a completed checkpoint.
    try testWrite(path, "after");
    const retaken = try retakeLock(allocator, std.testing.io, path, .limited(1024 * 1024));
    switch (retaken) {
        .held => return error.TestUnexpectedResult,
        .retaken => |taken| {
            defer taken.journal.destroy();
            defer allocator.free(taken.bytes);
            try std.testing.expect(!taken.recovered);
            try std.testing.expectEqualStrings("after", taken.bytes);
            try std.testing.expect(!testExists(wal_path));
        },
    }
}

test "persistence retake refuses a WAL whose base no longer matches the source" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(allocator, &tmp, "conflict-retake.txt");
    defer allocator.free(path);
    const wal_path = try makePath(allocator, path, ".nitro-wal");
    defer allocator.free(wal_path);
    try testWrite(path, "external edit");
    try testWriteRecord(wal_path, contentHash("older base"), 1, @as([16]u8, @splat(0)), "moved");

    try std.testing.expectError(
        error.SourceConflict,
        retakeLock(allocator, std.testing.io, path, .limited(1024 * 1024)),
    );
    // Nothing touched: the WAL is left for a recovery that matches its base.
    const preserved = try testRead(allocator, wal_path);
    defer allocator.free(preserved);
    const record = try parseRecord(preserved, .limited(max_payload_bytes + 1));
    try std.testing.expectEqualStrings("moved", record.payload);
}

const test_notebook =
    \\{
    \\  "cells": [
    \\    {"cell_type":"markdown","metadata":{"tag":"keep"},"source":["# Heading\n"]},
    \\    {"cell_type":"code","metadata":{},"execution_count":7,"outputs":[{"output_type":"stream","name":"stdout","text":["old output\n"]}],"source":["value = 1\n"]}
    \\  ],
    \\  "metadata": {"kernelspec":{"name":"python3","display_name":"Python 3","language":"python"},"custom":{"keep":true}},
    \\  "nbformat": 4,
    \\  "nbformat_minor": 5
    \\}
;

fn testEditedNotebookRope(allocator: std.mem.Allocator, projection: []const u8) !Rope {
    var rope = Rope.init(allocator);
    errdefer rope.deinit();
    try rope.insert(0, projection);
    const offset = std.mem.indexOf(u8, projection, "value = 1") orelse return error.TestUnexpectedResult;
    try rope.insert(offset + "value = 1".len, " + 1");
    return rope;
}

test "notebook persistence projects source while retaining the exact raw source hash" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp, "source.ipynb");
    defer a.free(path);
    try testWrite(path, test_notebook);
    const expected = try notebook.toPython(a, test_notebook);
    defer a.free(expected);

    const loaded = try load(a, std.testing.io, path, .unlimited);
    defer a.free(loaded.bytes);
    try std.testing.expectEqualStrings(expected, loaded.bytes);
    try std.testing.expectEqual(contentHash(test_notebook), loaded.base_hash);
    try std.testing.expect(!loaded.recovered);
    const external = try readSourceWithHash(a, std.testing.io, path, .unlimited);
    defer a.free(external.bytes);
    try std.testing.expectEqualStrings(expected, external.bytes);
    try std.testing.expectEqual(loaded.base_hash, external.base_hash);
    const plain_read = try readSource(a, std.testing.io, path, .unlimited);
    defer a.free(plain_read);
    try std.testing.expectEqualStrings(expected, plain_read);
    const raw = try testRead(a, path);
    defer a.free(raw);
    try std.testing.expectEqualStrings(test_notebook, raw);
}

test "notebook persistence initializes a zero-byte new notebook on explicit save" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp, "new.ipynb");
    defer a.free(path);
    const loaded = try load(a, std.testing.io, path, .unlimited);
    defer a.free(loaded.bytes);
    try std.testing.expectEqual(contentHash(""), loaded.base_hash);
    const expected = try notebook.toPython(a, empty_notebook);
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, loaded.bytes);
    const before = try testRead(a, path);
    defer a.free(before);
    try std.testing.expectEqual(@as(usize, 0), before.len);
    var rope = Rope.init(a);
    defer rope.deinit();
    try rope.insert(0, loaded.bytes);
    const journal = try Journal.create(a, std.testing.io, path, loaded.base_hash, false);
    defer journal.destroy();
    journal.note(&rope, 1);
    try journal.flush();
    const raw = try testRead(a, path);
    defer a.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 4), parsed.value.object.get("nbformat").?.integer);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("cells").?.array.items.len);
}

test "notebook WAL stores JSON and recovery retake checkpoints raw JSON" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp, "recover.ipynb");
    defer a.free(path);
    const wal_path = try makePath(a, path, ".nitro-wal");
    defer a.free(wal_path);
    try testWrite(path, test_notebook);
    const loaded = try load(a, std.testing.io, path, .unlimited);
    defer a.free(loaded.bytes);
    var rope = try testEditedNotebookRope(a, loaded.bytes);
    defer rope.deinit();
    const python = try rope.bytes(a);
    defer a.free(python);
    const expected_raw = try notebook.toNotebook(a, python);
    defer a.free(expected_raw);
    const expected_projection = try notebook.toPython(a, expected_raw);
    defer a.free(expected_projection);
    const dead = try Journal.create(a, std.testing.io, path, loaded.base_hash, false);
    defer dead.destroy();
    dead.note(&rope, 1);
    try dead.flushWalOnly();
    const wal = try testRead(a, wal_path);
    defer a.free(wal);
    const record = try parseRecord(wal, .limited(max_payload_bytes + 1));
    try std.testing.expectEqualStrings(expected_raw, record.payload);
    try std.testing.expectEqual(contentHash(test_notebook), record.base_hash);
    try std.testing.expectEqual(contentHash(expected_raw), record.payload_hash);
    try std.testing.expectEqual(@as(u64, @intCast(expected_raw.len)), std.mem.readInt(u64, wal[52..][0..8], .little));
    const untouched = try testRead(a, path);
    defer a.free(untouched);
    try std.testing.expectEqualStrings(test_notebook, untouched);
    const recovered = try load(a, std.testing.io, path, .unlimited);
    defer a.free(recovered.bytes);
    try std.testing.expect(recovered.recovered);
    try std.testing.expectEqualStrings(expected_projection, recovered.bytes);
    try std.testing.expectEqual(loaded.base_hash, recovered.base_hash);
    switch (try retakeLock(a, std.testing.io, path, .unlimited)) {
        .held => return error.TestUnexpectedResult,
        .retaken => |taken| {
            defer taken.journal.destroy();
            defer a.free(taken.bytes);
            try std.testing.expect(taken.recovered);
            try std.testing.expectEqualStrings(expected_projection, taken.bytes);
            var recovered_rope = Rope.init(a);
            defer recovered_rope.deinit();
            try recovered_rope.insert(0, taken.bytes);
            taken.journal.note(&recovered_rope, 1);
            try taken.journal.flush();
            const saved = try testRead(a, path);
            defer a.free(saved);
            try std.testing.expectEqualStrings(expected_raw, saved);
            try std.testing.expect(!testExists(wal_path));
        },
    }
}

test "notebook stale WAL is projected before removal" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp, "stale.ipynb");
    defer a.free(path);
    const wal_path = try makePath(a, path, ".nitro-wal");
    defer a.free(wal_path);
    try testWrite(path, test_notebook);
    try testWriteRecord(wal_path, contentHash(empty_notebook), 4, @as([16]u8, @splat(0)), test_notebook);
    const loaded = try load(a, std.testing.io, path, .unlimited);
    defer a.free(loaded.bytes);
    const expected = try notebook.toPython(a, test_notebook);
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, loaded.bytes);
    try std.testing.expectEqual(contentHash(test_notebook), loaded.base_hash);
    try std.testing.expect(!loaded.recovered);
    try std.testing.expect(!testExists(wal_path));
}

test "notebook external adoption rebases using the exact whitespace-sensitive raw hash" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp, "adopt.ipynb");
    defer a.free(path);
    try testWrite(path, test_notebook);
    const journal = try Journal.create(a, std.testing.io, path, contentHash(test_notebook), false);
    defer journal.destroy();
    const external_raw = try std.mem.concat(a, u8, &.{ "\n ", test_notebook, "\n" });
    defer a.free(external_raw);
    try testWrite(path, external_raw);
    const adopted = try readSourceWithHash(a, std.testing.io, path, .unlimited);
    defer a.free(adopted.bytes);
    try std.testing.expectEqual(contentHash(external_raw), adopted.base_hash);
    try std.testing.expect(!std.mem.eql(u8, &adopted.base_hash, &contentHash(test_notebook)));
    journal.rebaseHash(adopted.base_hash);
    var rope = try testEditedNotebookRope(a, adopted.bytes);
    defer rope.deinit();
    const python = try rope.bytes(a);
    defer a.free(python);
    const expected_raw = try notebook.toNotebook(a, python);
    defer a.free(expected_raw);
    journal.note(&rope, 1);
    try journal.flush();
    const saved = try testRead(a, path);
    defer a.free(saved);
    try std.testing.expectEqualStrings(expected_raw, saved);
}

test "notebook raw source conflicts preserve external bytes and the durable JSON WAL" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp, "conflict.ipynb");
    defer a.free(path);
    const wal_path = try makePath(a, path, ".nitro-wal");
    defer a.free(wal_path);
    try testWrite(path, test_notebook);
    const projection = try notebook.toPython(a, test_notebook);
    defer a.free(projection);
    var rope = try testEditedNotebookRope(a, projection);
    defer rope.deinit();
    const journal = try Journal.create(a, std.testing.io, path, contentHash(test_notebook), false);
    defer journal.destroy();
    journal.note(&rope, 1);
    try journal.flushWalOnly();
    const wal_before = try testRead(a, wal_path);
    defer a.free(wal_before);
    const external_raw = try std.mem.concat(a, u8, &.{ test_notebook, "\n" });
    defer a.free(external_raw);
    try testWrite(path, external_raw);
    try std.testing.expectError(error.SourceConflict, journal.flush());
    try std.testing.expectError(error.SourceConflict, load(a, std.testing.io, path, .unlimited));
    const source_after = try testRead(a, path);
    defer a.free(source_after);
    try std.testing.expectEqualStrings(external_raw, source_after);
    const wal_after = try testRead(a, wal_path);
    defer a.free(wal_after);
    try std.testing.expectEqualStrings(wal_before, wal_after);
}

test "notebook corrupt unsupported source and stale WAL are never overwritten or cleaned" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp, "invalid.ipynb");
    defer a.free(path);
    const wal_path = try makePath(a, path, ".nitro-wal");
    defer a.free(wal_path);
    const invalid_sources = [_]struct { raw: []const u8, err: anyerror }{
        .{ .raw = "{", .err = error.InvalidNotebookJson },
        .{ .raw = "{\"cells\":[],\"metadata\":{},\"nbformat\":3,\"nbformat_minor\":0}", .err = error.UnsupportedNotebookFormat },
    };
    for (invalid_sources) |case| {
        const invalid = case.raw;
        const expected_error = case.err;
        try testWrite(path, invalid);
        try std.testing.expectError(expected_error, load(a, std.testing.io, path, .unlimited));
        try std.testing.expectError(expected_error, readSourceWithHash(a, std.testing.io, path, .unlimited));
        const source = try testRead(a, path);
        defer a.free(source);
        try std.testing.expectEqualStrings(invalid, source);

        // Its checksum may be valid, but a notebook payload must decode before
        // a stale record can be removed.
        try testWriteRecord(wal_path, contentHash(test_notebook), 1, @as([16]u8, @splat(0)), invalid);
        const wal_before = try testRead(a, wal_path);
        defer a.free(wal_before);
        try std.testing.expectError(expected_error, load(a, std.testing.io, path, .unlimited));
        const wal_after = try testRead(a, wal_path);
        defer a.free(wal_after);
        try std.testing.expectEqualStrings(wal_before, wal_after);
        try std.Io.Dir.cwd().deleteFile(std.testing.io, wal_path);
    }
}

test "notebook corrupt unsupported recovery payload cannot be adopted or replaced by a save" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp, "invalid-wal.ipynb");
    defer a.free(path);
    const wal_path = try makePath(a, path, ".nitro-wal");
    defer a.free(wal_path);
    try testWrite(path, test_notebook);
    const projection = try notebook.toPython(a, test_notebook);
    defer a.free(projection);
    var rope = try testEditedNotebookRope(a, projection);
    defer rope.deinit();
    const invalid_payloads = [_]struct { raw: []const u8, err: anyerror }{
        .{ .raw = "", .err = error.InvalidNotebookJson },
        .{ .raw = "{", .err = error.InvalidNotebookJson },
        .{ .raw = "{\"cells\":[],\"metadata\":{},\"nbformat\":3,\"nbformat_minor\":0}", .err = error.UnsupportedNotebookFormat },
    };
    for (invalid_payloads) |case| {
        const invalid = case.raw;
        const expected_error = case.err;
        try testWriteRecord(wal_path, contentHash(test_notebook), 1, @as([16]u8, @splat(0)), invalid);
        const wal_before = try testRead(a, wal_path);
        defer a.free(wal_before);
        try std.testing.expectError(expected_error, load(a, std.testing.io, path, .unlimited));
        try std.testing.expectError(expected_error, retakeLock(a, std.testing.io, path, .unlimited));
        const journal = try Journal.create(a, std.testing.io, path, contentHash(test_notebook), false);
        defer journal.destroy();
        journal.note(&rope, 1);
        try std.testing.expectError(expected_error, journal.flushWalOnly());
        const wal_after = try testRead(a, wal_path);
        defer a.free(wal_after);
        try std.testing.expectEqualStrings(wal_before, wal_after);
        const source = try testRead(a, path);
        defer a.free(source);
        try std.testing.expectEqualStrings(test_notebook, source);
        try std.Io.Dir.cwd().deleteFile(std.testing.io, wal_path);
    }
}
