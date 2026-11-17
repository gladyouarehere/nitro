//! ui/batcher — arena quad batcher (Phase 1, GOAL "Quad batcher" item).
//!
//! Pure CPU module: zero imports beyond std, zero knowledge of SDL/Vulkan/
//! harness. The integration layer calls `quad`/`glyph` with plain pixel-space
//! values; `finish` freezes the frame into GPU-consumable slices.
//!
//! Frame-path contract (perf rule #2): the dynamic output arrays use the
//! allocator handed to `init` — upstream that is a per-frame arena, so a
//! frame is `reset arena → Batcher.init/reset → emit quads → finish →
//! submit`. The scissor stack is bounded inline storage and never allocates.
//! The only allocations inside emit are output capacity growth
//! (ensureUnusedCapacity); there is no O(n) rescanning per quad. Emitting
//! functions cannot fail (their API is frozen as `void`): growth failure and
//! the u16 index-limit overflow both `@panic` — on the frame path OOM is not
//! recoverable anyway.
//!
//! Draw-op coalescing: consecutive quads with the SAME `(pipeline, scissor)`
//! form one `DrawOp` (greedy run). A change of pipeline or of active scissor
//! closes the current op and opens a new one; ops are emitted in draw order.
//! The ACTIVE scissor is used verbatim — scissor intersection is the caller's
//! responsibility in v1 (`pushScissor`/`popScissor` is a plain stack; nesting
//! values do not compose). The implicit base scissor is the full framebuffer
//! (`base_scissor` = {0, 0, inf, inf}).
//!
//! Index type: `u16` ⇒ at most 16384 quads per `finish()` batch (4 vertices
//! each); emitting more panics. `finish` drains the batcher, so calling
//! `finish` again after emitting starts fresh indices/ops — large frames can
//! flush multiple batches if ever needed.
//!
//! Memory ownership: `finish` returns slices with toOwned semantics — the
//! slices are owned by the allocator (with a per-frame arena: reclaimed at
//! the arena reset; with a raw allocator: the caller frees them). After
//! `finish` the batcher itself owns nothing and is empty until more quads
//! are emitted or `reset` is called.

const std = @import("std");

/// One vertex of a quad. Frozen layout the Vulkan pipelines compile against:
/// 20 bytes, pos @0, uv @8, color @16 (R8G8B8A8_UNORM attr).
pub const Vertex = extern struct {
    /// Screen pixels, y-down.
    pos: [2]f32,
    /// Text: glyph-job index and corner ordinal; solid ignores these lanes.
    uv: [2]f32,
    /// RGBA.
    color: [4]u8,
};

/// Pixel-space rectangle, y-down: `x`/`y` top-left, `w`/`h` extents.
pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

pub const Pipeline = enum { solid, text, image };

/// One draw call: a coalesced run of quads sharing pipeline and scissor,
/// drawn as `indices[first_index .. first_index + index_count]`.
pub const DrawOp = struct {
    pipeline: Pipeline,
    scissor: Rect,
    first_index: u32,
    index_count: u32,
};

/// Frozen frame output of `finish`.
pub const image_capacity_bytes = 16 * 1024 * 1024;
pub const Image = struct { width: u32, height: u32, pixels: []const u32, id: u64 };

pub const Batch = struct {
    image: ?Image = null,
    ops: []const DrawOp,
    vertices: []const Vertex,
    indices: []const u16,
    glyphs: []const GlyphJob,
};

/// GPU compute input; screen rectangle plus source/destination curve ranges.
pub const GlyphJob = extern struct {
    rect: [4]f32,
    first: u32,
    count: u32,
    output: u32,
    pad: u32 = 0,
};

const UvRect = struct { u0: f32, v0: f32, u1: f32, v1: f32 };
pub const max_frame_curves: u32 = 524288;

/// Maximum number of simultaneously active scissors. Scissor nesting is
/// caller-controlled and deliberately bounded so push/pop never allocate.
pub const max_scissor_depth: usize = 16;

pub const Batcher = struct {
    allocator: std.mem.Allocator,

    vertices: std.ArrayList(Vertex) = .empty,
    indices: std.ArrayList(u16) = .empty,
    ops: std.ArrayList(DrawOp) = .empty,
    glyphs: std.ArrayList(GlyphJob) = .empty,
    curve_count: u32 = 0,
    image_source: ?Image = null,
    scissor_stack: [max_scissor_depth]Rect = undefined,
    scissor_len: usize = 0,

    /// The DrawOp being coalesced. `first_index` is an absolute index into
    /// the `indices` list as of `finish` time (index 0 = the batch start).
    op_open: bool = false,
    op_pipeline: Pipeline = .solid,
    op_scissor: Rect = base_scissor,
    op_first: u32 = 0,
    op_index_count: u32 = 0,

    /// Implicit scissor when the push/pop stack is empty.
    pub const base_scissor: Rect = .{ .x = 0, .y = 0, .w = std.math.inf(f32), .h = std.math.inf(f32) };

    /// Dynamic output arrays allocate from `allocator`; scissors stay inline.
    pub fn init(allocator: std.mem.Allocator) Batcher {
        return .{ .allocator = allocator };
    }

    /// Frees the dynamic output arrays. The inline scissor stack owns no
    /// allocation.
    pub fn deinit(self: *Batcher) void {
        self.vertices.deinit(self.allocator);
        self.indices.deinit(self.allocator);
        self.ops.deinit(self.allocator);
        self.glyphs.deinit(self.allocator);
    }

    /// Starts a fresh frame WITHOUT freeing anything: dynamic lists are
    /// cleared with capacity retained (the upstream arena does its own
    /// resetting; this only restarts the internal offsets/cursors). Also
    /// unwinds the inline scissor stack and closes any coalesced op.
    pub fn reset(self: *Batcher) void {
        self.vertices.clearRetainingCapacity();
        self.indices.clearRetainingCapacity();
        self.ops.clearRetainingCapacity();
        self.glyphs.clearRetainingCapacity();
        self.curve_count = 0;
        self.image_source = null;
        self.scissor_len = 0;
        self.op_open = false;
        self.op_pipeline = .solid;
        self.op_scissor = base_scissor;
        self.op_first = 0;
        self.op_index_count = 0;
    }

    /// Solid quad: uv = (0, 0) on every corner.
    pub fn quad(self: *Batcher, r: Rect, color: [4]u8) void {
        self.emit(.solid, r, .{ .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0 }, color);
    }

    /// One document bitmap per batch; pixels remain worker-owned through draw.
    pub fn image(self: *Batcher, r: Rect, source: Image) void {
        std.debug.assert(source.pixels.len == @as(usize, source.width) * source.height);
        std.debug.assert(source.pixels.len * 4 + 8 <= image_capacity_bytes);
        if (self.image_source) |previous| std.debug.assert(previous.id == source.id);
        self.image_source = source;
        self.emit(.image, r, .{ .u0 = 0, .v0 = 0, .u1 = 1, .v1 = 1 }, .{ 255, 255, 255, 255 });
    }

    /// Exact outline instance. Compute transforms its curves once, shared by
    /// all covered fragments. The one-pixel AA guard is added by text.vert.
    pub fn glyph(self: *Batcher, r: Rect, first: u32, count: u32, color: [4]u8) void {
        if (count == 0 or r.w <= 0 or r.h <= 0) return;
        if (count > max_frame_curves - self.curve_count)
            @panic("batcher: analytic curve capacity exceeded");
        const job: f32 = @floatFromInt(self.glyphs.items.len);
        self.glyphs.append(self.allocator, .{
            .rect = .{ r.x, r.y, r.w, r.h },
            .first = first,
            .count = count,
            .output = self.curve_count,
        }) catch @panic("batcher: OOM growing glyph jobs");
        self.curve_count += count;
        self.emit(.text, r, .{ .u0 = job, .v0 = 0, .u1 = job, .v1 = 1 }, color);
    }

    /// Scissor stack push. The active scissor applies verbatim to all quads
    /// emitted while it is on top (no intersection — see module docs).
    /// Exceeding `max_scissor_depth` is a caller bug.
    pub fn pushScissor(self: *Batcher, r: Rect) void {
        if (self.scissor_len == max_scissor_depth) {
            @panic("batcher: maximum scissor depth exceeded");
        }
        self.scissor_stack[self.scissor_len] = r;
        self.scissor_len += 1;
    }

    /// Scissor stack pop. Popping the empty stack is a caller bug.
    pub fn popScissor(self: *Batcher) void {
        if (std.debug.runtime_safety and self.scissor_len == 0) {
            @panic("batcher: popScissor without matching pushScissor");
        }
        self.scissor_len -= 1;
    }

    /// Freezes the current frame into a `Batch`. The returned slices are
    /// allocator-owned (toOwned semantics — see module docs); with a
    /// per-frame arena they need no freeing. The batcher is drained by this
    /// call: calling `finish` again immediately yields empty slices until
    /// more quads are emitted or `reset` is called. Emits in draw order.
    /// How much of each list has been emitted so far. Two marks bracket a
    /// region of the frame that `fingerprintExcluding` can leave out.
    pub const Mark = struct {
        ops: usize,
        vertices: usize,
        indices: usize,
        glyphs: usize,
    };

    pub fn mark(self: *const Batcher) Mark {
        return .{
            .ops = self.ops.items.len,
            .vertices = self.vertices.items.len,
            .indices = self.indices.items.len,
            .glyphs = self.glyphs.items.len,
        };
    }

    /// Hashes everything emitted this frame except the `from`..`to` region.
    /// The caller uses it to ask "would this frame look like the last one",
    /// excluding a part whose content is derived from drawing itself — a
    /// live frame-time readout can never match its own previous value, and
    /// would keep the editor redrawing forever to display that fact.
    pub fn fingerprintExcluding(self: *const Batcher, from: Mark, to: Mark) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hashSpan(&hasher, DrawOp, self.ops.items, from.ops, to.ops);
        hashSpan(&hasher, Vertex, self.vertices.items, from.vertices, to.vertices);
        hashSpan(&hasher, u16, self.indices.items, from.indices, to.indices);
        hashSpan(&hasher, GlyphJob, self.glyphs.items, from.glyphs, to.glyphs);
        if (self.image_source) |source| hasher.update(std.mem.asBytes(&source.id));
        return hasher.final();
    }

    fn hashSpan(hasher: *std.hash.Wyhash, comptime T: type, items: []const T, from: usize, to: usize) void {
        const head = @min(from, items.len);
        const tail = @min(to, items.len);
        hashItems(hasher, T, items[0..head]);
        hashItems(hasher, T, items[tail..]);
    }

    fn hashItems(hasher: *std.hash.Wyhash, comptime T: type, items: []const T) void {
        // Bulk-hash only layouts whose bytes are all field bytes. `DrawOp` is
        // an ordinary struct holding an enum and a `Rect`, so it carries
        // padding the compiler never writes — hashing that padding reads
        // whatever the frame arena held there last, which changes whenever an
        // earlier part of the frame changes SIZE. That produced a redraw about
        // nine times a second on a completely still screen.
        if (comptime isTightlyPacked(T)) {
            hasher.update(std.mem.sliceAsBytes(items));
        } else {
            for (items) |item| hashValue(hasher, T, item);
        }
    }

    fn isTightlyPacked(comptime T: type) bool {
        return switch (@typeInfo(T)) {
            .@"struct" => |info| blk: {
                if (info.layout == .auto) break :blk false;
                var total: usize = 0;
                for (info.field_types) |Field| {
                    if (!isTightlyPacked(Field)) break :blk false;
                    total += @sizeOf(Field);
                }
                break :blk total == @sizeOf(T);
            },
            .array => |info| isTightlyPacked(info.child),
            .int, .float => true,
            else => false,
        };
    }

    fn hashValue(hasher: *std.hash.Wyhash, comptime T: type, value: T) void {
        switch (@typeInfo(T)) {
            .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Field| {
                hashValue(hasher, Field, @field(value, name));
            },
            .array => |info| for (value) |element| hashValue(hasher, info.child, element),
            .@"enum" => {
                const tag = @backingInt(value);
                hasher.update(std.mem.asBytes(&tag));
            },
            else => hasher.update(std.mem.asBytes(&value)),
        }
    }

    pub fn finish(self: *Batcher) !Batch {
        // Flush any coalesced op still open at end of frame.
        self.closeOp();
        const batch: Batch = .{
            .image = self.image_source,
            .ops = try self.ops.toOwnedSlice(self.allocator),
            .vertices = try self.vertices.toOwnedSlice(self.allocator),
            .indices = try self.indices.toOwnedSlice(self.allocator),
            .glyphs = try self.glyphs.toOwnedSlice(self.allocator),
        };
        // Post-finish, emit starts a fresh batch: the drained lists are
        // empty, so op state must not carry stale first_index values.
        self.op_open = false;
        self.op_first = 0;
        self.op_index_count = 0;
        self.curve_count = 0;
        self.image_source = null;
        return batch;
    }

    /// The scissor quads emitted right now are clipped by.
    pub fn activeScissor(self: *const Batcher) Rect {
        return if (self.scissor_len > 0)
            self.scissor_stack[self.scissor_len - 1]
        else
            base_scissor;
    }

    /// Closes the pending coalesced op, if one is open.
    fn closeOp(self: *Batcher) void {
        if (!self.op_open) return;
        self.ops.append(self.allocator, .{
            .pipeline = self.op_pipeline,
            .scissor = self.op_scissor,
            .first_index = self.op_first,
            .index_count = self.op_index_count,
        }) catch @panic("batcher: OOM growing op list");
        self.op_open = false;
    }

    /// Solid band from (x0,y0) to (x1,y1), `width` pixels across. The solid
    /// pipeline draws any convex quad without culling, so connectors and
    /// curves (as short segments) need no extra GPU pipeline.
    pub fn segment(self: *Batcher, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, color: [4]u8) void {
        const dx = x1 - x0;
        const dy = y1 - y0;
        const len = @sqrt(dx * dx + dy * dy);
        if (!(len > 1e-4) or !(width > 0)) return;
        const nx = -dy / len * width * 0.5;
        const ny = dx / len * width * 0.5;
        self.emitCorners(.solid, .{
            .{ x0 + nx, y0 + ny }, .{ x1 + nx, y1 + ny },
            .{ x1 - nx, y1 - ny }, .{ x0 - nx, y0 - ny },
        }, .{ .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0 }, color);
    }

    /// Quads emitted since the last reset/finish; callers drawing unbounded
    /// content check it against `max_quads` instead of hitting the panic.
    pub fn quadCount(self: *const Batcher) usize {
        return self.vertices.items.len / 4;
    }

    pub const max_quads: usize = (std.math.maxInt(u16) + 1) / 4;

    /// Core emit for both pipelines. Geometry (frozen): 4 vertices
    /// v0..v3 = (x0,y0),(x1,y0),(x1,y1),(x0,y1) and 6 indices
    /// 0,1,2,0,2,3 — CW winding in y-down pixel space.
    fn emit(self: *Batcher, pipeline: Pipeline, r: Rect, uv: UvRect, color: [4]u8) void {
        const x0 = r.x;
        const y0 = r.y;
        const x1 = r.x + r.w;
        const y1 = r.y + r.h;
        self.emitCorners(pipeline, .{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } }, uv, color);
    }

    fn emitCorners(self: *Batcher, pipeline: Pipeline, corners: [4][2]f32, uv: UvRect, color: [4]u8) void {
        const scissor = self.activeScissor();
        if (self.op_open and (pipeline != self.op_pipeline or !std.meta.eql(scissor, self.op_scissor))) {
            self.closeOp();
        }
        if (!self.op_open) {
            self.op_open = true;
            self.op_pipeline = pipeline;
            self.op_scissor = scissor;
            self.op_first = @intCast(self.indices.items.len);
            self.op_index_count = 0;
        }

        // u16 index budget: 4 vertices per quad, 16384 quads per finish.
        const base_len = self.vertices.items.len;
        if (base_len + 4 > std.math.maxInt(u16) + 1) {
            @panic("batcher: u16 index overflow — more than 16384 quads in one finish; finish/flush earlier");
        }
        const base: u16 = @intCast(base_len);

        self.vertices.ensureUnusedCapacity(self.allocator, 4) catch @panic("batcher: OOM growing vertex buffer");
        self.vertices.appendSliceAssumeCapacity(&.{
            .{ .pos = corners[0], .uv = .{ uv.u0, uv.v0 }, .color = color },
            .{ .pos = corners[1], .uv = .{ uv.u1, uv.v0 }, .color = color },
            .{ .pos = corners[2], .uv = .{ uv.u1, uv.v1 }, .color = color },
            .{ .pos = corners[3], .uv = .{ uv.u0, uv.v1 }, .color = color },
        });
        self.indices.ensureUnusedCapacity(self.allocator, 6) catch @panic("batcher: OOM growing index buffer");
        self.indices.appendSliceAssumeCapacity(&.{
            base, base + 1, base + 2,
            base, base + 2, base + 3,
        });
        self.op_index_count += 6;
    }
};

test "segment emits a band of the requested width around its axis" {
    var b = Batcher.init(std.testing.allocator);
    defer b.deinit();
    b.segment(0, 0, 10, 0, 2, .{ 9, 9, 9, 255 });
    b.segment(5, 5, 5, 5, 2, .{ 9, 9, 9, 255 }); // degenerate: nothing
    try std.testing.expectEqual(@as(usize, 1), b.quadCount());
    const expected = [_][2]f32{ .{ 0, 1 }, .{ 10, 1 }, .{ 10, -1 }, .{ 0, -1 } };
    for (b.vertices.items, expected) |vertex, pos| try std.testing.expectEqual(pos, vertex.pos);
}

const testing = std.testing;

test "Vertex frozen layout: 20 bytes, pos/uv/color at 0/8/16" {
    try testing.expectEqual(@as(usize, 20), @sizeOf(Vertex));
    try testing.expectEqual(@as(usize, 0), @offsetOf(Vertex, "pos"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(Vertex, "uv"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(Vertex, "color"));
}

test "quad emits exact vertices and indices under the base scissor" {
    var b = Batcher.init(testing.allocator);
    defer b.deinit();
    b.quad(.{ .x = 10, .y = 20, .w = 30, .h = 40 }, .{ 1, 2, 3, 4 });

    const batch = try b.finish();
    defer {
        testing.allocator.free(batch.ops);
        testing.allocator.free(batch.vertices);
        testing.allocator.free(batch.indices);
    }

    try testing.expectEqual(@as(usize, 1), batch.ops.len);
    try testing.expectEqual(Pipeline.solid, batch.ops[0].pipeline);
    try testing.expectEqual(Batcher.base_scissor, batch.ops[0].scissor);
    try testing.expectEqual(@as(u32, 0), batch.ops[0].first_index);
    try testing.expectEqual(@as(u32, 6), batch.ops[0].index_count);

    const color: [4]u8 = .{ 1, 2, 3, 4 };
    const expected = [_]Vertex{
        .{ .pos = .{ 10, 20 }, .uv = .{ 0, 0 }, .color = color },
        .{ .pos = .{ 40, 20 }, .uv = .{ 0, 0 }, .color = color },
        .{ .pos = .{ 40, 60 }, .uv = .{ 0, 0 }, .color = color },
        .{ .pos = .{ 10, 60 }, .uv = .{ 0, 0 }, .color = color },
    };
    try testing.expectEqualSlices(Vertex, &expected, batch.vertices);

    const expected_idx = [_]u16{ 0, 1, 2, 0, 2, 3 };
    try testing.expectEqualSlices(u16, &expected_idx, batch.indices);
}

test "two quads with the same scissor coalesce into one op spanning 12 indices" {
    var b = Batcher.init(testing.allocator);
    defer b.deinit();
    b.quad(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ 255, 0, 0, 255 });
    b.quad(.{ .x = 7, .y = 0, .w = 5, .h = 5 }, .{ 0, 255, 0, 255 });

    const batch = try b.finish();
    defer {
        testing.allocator.free(batch.ops);
        testing.allocator.free(batch.vertices);
        testing.allocator.free(batch.indices);
    }

    try testing.expectEqual(@as(usize, 1), batch.ops.len);
    try testing.expectEqual(@as(u32, 0), batch.ops[0].first_index);
    try testing.expectEqual(@as(u32, 12), batch.ops[0].index_count);
    try testing.expectEqual(@as(usize, 8), batch.vertices.len);
    try testing.expectEqual(@as(usize, 12), batch.indices.len);
}

test "pipeline change splits ops: quad then glyph" {
    var b = Batcher.init(testing.allocator);
    defer b.deinit();
    b.quad(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 });
    b.glyph(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, 0, 1, .{ 2, 2, 2, 255 });

    const batch = try b.finish();
    defer {
        testing.allocator.free(batch.ops);
        testing.allocator.free(batch.vertices);
        testing.allocator.free(batch.indices);
        testing.allocator.free(batch.glyphs);
    }

    try testing.expectEqual(@as(usize, 2), batch.ops.len);
    try testing.expectEqual(Pipeline.solid, batch.ops[0].pipeline);
    try testing.expectEqual(@as(u32, 0), batch.ops[0].first_index);
    try testing.expectEqual(@as(u32, 6), batch.ops[0].index_count);
    try testing.expectEqual(Pipeline.text, batch.ops[1].pipeline);
    try testing.expectEqual(@as(u32, 6), batch.ops[1].first_index);
    try testing.expectEqual(@as(u32, 6), batch.ops[1].index_count);
}

test "analytic glyph jobs pack exact source and destination curve ranges" {
    var b = Batcher.init(testing.allocator);
    defer b.deinit();
    b.glyph(.{ .x = 10.25, .y = 20.5, .w = 7.75, .h = 12.5 }, 40, 6, .{ 1, 2, 3, 4 });
    b.glyph(.{ .x = 30, .y = 40, .w = 9, .h = 14 }, 100, 11, .{ 5, 6, 7, 8 });

    const batch = try b.finish();
    defer {
        testing.allocator.free(batch.ops);
        testing.allocator.free(batch.vertices);
        testing.allocator.free(batch.indices);
        testing.allocator.free(batch.glyphs);
    }

    try testing.expectEqual(@as(usize, 2), batch.glyphs.len);
    try testing.expectEqual(GlyphJob{
        .rect = .{ 10.25, 20.5, 7.75, 12.5 },
        .first = 40,
        .count = 6,
        .output = 0,
    }, batch.glyphs[0]);
    try testing.expectEqual(GlyphJob{
        .rect = .{ 30, 40, 9, 14 },
        .first = 100,
        .count = 11,
        .output = 6,
    }, batch.glyphs[1]);
    // The float UV lane carries exact job indices to text.vert; all indices
    // up to the batcher's 16,384-quad ceiling are exactly representable.
    for (batch.vertices[0..4]) |vertex| try testing.expectEqual(@as(f32, 0), vertex.uv[0]);
    for (batch.vertices[4..8]) |vertex| try testing.expectEqual(@as(f32, 1), vertex.uv[0]);
}

test "scissor change splits ops with correct index ranges" {
    var b = Batcher.init(testing.allocator);
    defer b.deinit();
    const s1: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };
    const s2: Rect = .{ .x = 100, .y = 0, .w = 100, .h = 100 };
    b.pushScissor(s1);
    b.quad(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 });
    b.pushScissor(s2);
    b.quad(.{ .x = 100, .y = 0, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 });
    b.popScissor();
    b.quad(.{ .x = 0, .y = 5, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 });
    b.popScissor();

    const batch = try b.finish();
    defer {
        testing.allocator.free(batch.ops);
        testing.allocator.free(batch.vertices);
        testing.allocator.free(batch.indices);
    }

    // s1 run, s2 run, then back to s1 — never merged with the first run.
    try testing.expectEqual(@as(usize, 3), batch.ops.len);
    try testing.expectEqual(s1, batch.ops[0].scissor);
    try testing.expectEqual(@as(u32, 0), batch.ops[0].first_index);
    try testing.expectEqual(@as(u32, 6), batch.ops[0].index_count);
    try testing.expectEqual(s2, batch.ops[1].scissor);
    try testing.expectEqual(@as(u32, 6), batch.ops[1].first_index);
    try testing.expectEqual(@as(u32, 6), batch.ops[1].index_count);
    try testing.expectEqual(s1, batch.ops[2].scissor);
    try testing.expectEqual(@as(u32, 12), batch.ops[2].first_index);
    try testing.expectEqual(@as(u32, 6), batch.ops[2].index_count);
    try testing.expectEqual(@as(usize, 18), batch.indices.len);
}

test "3-level scissor nesting applies the active scissor verbatim" {
    var b = Batcher.init(testing.allocator);
    defer b.deinit();
    const s1: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 100 };
    const s2: Rect = .{ .x = 20, .y = 20, .w = 50, .h = 50 };
    const s3: Rect = .{ .x = 25, .y = 25, .w = 10, .h = 10 };

    b.pushScissor(s1);
    b.pushScissor(s2);
    b.pushScissor(s3);
    b.quad(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 }); // innermost wins
    b.popScissor();
    b.quad(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 }); // s2 now
    b.popScissor();
    b.quad(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 }); // s1 now
    b.popScissor();
    b.quad(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 }); // base now

    const batch = try b.finish();
    defer {
        testing.allocator.free(batch.ops);
        testing.allocator.free(batch.vertices);
        testing.allocator.free(batch.indices);
    }

    try testing.expectEqual(@as(usize, 4), batch.ops.len);
    try testing.expectEqual(s3, batch.ops[0].scissor);
    try testing.expectEqual(s2, batch.ops[1].scissor);
    try testing.expectEqual(s1, batch.ops[2].scissor);
    try testing.expectEqual(Batcher.base_scissor, batch.ops[3].scissor);
}

test "scissor push and pop use only bounded inline storage" {
    var b = Batcher.init(testing.failing_allocator);
    defer b.deinit();

    var depth: usize = 0;
    while (depth < max_scissor_depth) : (depth += 1) {
        const coordinate: f32 = @floatFromInt(depth);
        b.pushScissor(.{ .x = coordinate, .y = coordinate, .w = 10, .h = 10 });
        try testing.expectEqual(depth + 1, b.scissor_len);
    }

    while (depth > 0) {
        depth -= 1;
        const coordinate: f32 = @floatFromInt(depth);
        try testing.expectEqual(
            Rect{ .x = coordinate, .y = coordinate, .w = 10, .h = 10 },
            b.activeScissor(),
        );
        b.popScissor();
    }
    try testing.expectEqual(Batcher.base_scissor, b.activeScissor());
}

test "finish twice: second finish yields empty slices until refill" {
    var b = Batcher.init(testing.allocator);
    defer b.deinit();
    b.quad(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 });

    const first = try b.finish();
    defer {
        testing.allocator.free(first.ops);
        testing.allocator.free(first.vertices);
        testing.allocator.free(first.indices);
    }
    try testing.expectEqual(@as(usize, 1), first.ops.len);

    // Drained: an immediate second finish produces a valid empty batch.
    const second = try b.finish();
    defer {
        testing.allocator.free(second.ops);
        testing.allocator.free(second.vertices);
        testing.allocator.free(second.indices);
    }
    try testing.expectEqual(@as(usize, 0), second.ops.len);
    try testing.expectEqual(@as(usize, 0), second.vertices.len);
    try testing.expectEqual(@as(usize, 0), second.indices.len);

    // Refill without reset: fresh batch restarts indices/ops at 0.
    b.quad(.{ .x = 1, .y = 1, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 });
    const third = try b.finish();
    defer {
        testing.allocator.free(third.ops);
        testing.allocator.free(third.vertices);
        testing.allocator.free(third.indices);
    }
    try testing.expectEqual(@as(usize, 1), third.ops.len);
    try testing.expectEqual(@as(u32, 0), third.ops[0].first_index);
    try testing.expectEqual(@as(u32, 6), third.ops[0].index_count);
}

test "reset mid-flow restarts counters and clears nested scissors" {
    var b = Batcher.init(testing.allocator);
    defer b.deinit();
    b.pushScissor(.{ .x = 0, .y = 0, .w = 10, .h = 10 });
    b.quad(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 });
    b.pushScissor(.{ .x = 1, .y = 1, .w = 8, .h = 8 });

    b.reset();
    try testing.expectEqual(@as(usize, 0), b.scissor_len);

    b.quad(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ 1, 1, 1, 255 });
    const batch = try b.finish();
    defer {
        testing.allocator.free(batch.ops);
        testing.allocator.free(batch.vertices);
        testing.allocator.free(batch.indices);
    }

    try testing.expectEqual(@as(usize, 1), batch.ops.len);
    try testing.expectEqual(@as(u32, 0), batch.ops[0].first_index);
    try testing.expectEqual(Batcher.base_scissor, batch.ops[0].scissor); // stack unwound by reset
    try testing.expectEqualSlices(u16, &.{ 0, 1, 2, 0, 2, 3 }, batch.indices);
}

test "10k quads in one finish: sane counts, no index overflow" {
    var b = Batcher.init(testing.allocator);
    defer b.deinit();
    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        const x: f32 = @floatFromInt(i % 1000);
        b.quad(.{ .x = x, .y = @floatFromInt(i / 1000), .w = 4, .h = 8 }, .{ @intCast(i % 256), 0, 0, 255 });
    }

    const batch = try b.finish();
    defer {
        testing.allocator.free(batch.ops);
        testing.allocator.free(batch.vertices);
        testing.allocator.free(batch.indices);
    }

    try testing.expectEqual(@as(usize, 1), batch.ops.len); // all coalesce under one scissor
    try testing.expectEqual(@as(u32, 0), batch.ops[0].first_index);
    try testing.expectEqual(@as(u32, 60_000), batch.ops[0].index_count);
    try testing.expectEqual(@as(usize, 40_000), batch.vertices.len);
    try testing.expectEqual(@as(usize, 60_000), batch.indices.len);
    // First index of the batch is 0; the last quad (base 39996) ends with
    // index 39999 — the largest value the u16 batch ever carries.
    try testing.expectEqual(@as(u16, 0), batch.indices[0]);
    try testing.expectEqual(@as(u16, 39_999), batch.indices[batch.indices.len - 1]);
}

test "document image metadata survives finish and resets for subsequent frames" {
    var b = Batcher.init(testing.allocator);
    defer b.deinit();
    const pixels = [2]u32{ 0xff0000ff, 0xff00ff00 };
    b.image(.{ .x = 20, .y = 30, .w = 200, .h = 100 }, .{ .width = 2, .height = 1, .pixels = &pixels, .id = 41 });
    const batch = try b.finish();
    defer testing.allocator.free(batch.ops);
    defer testing.allocator.free(batch.vertices);
    defer testing.allocator.free(batch.indices);
    defer testing.allocator.free(batch.glyphs);
    try testing.expectEqual(@as(u64, 41), batch.image.?.id);
    try testing.expectEqual(Pipeline.image, batch.ops[0].pipeline);
    try testing.expectEqual([2]f32{ 1, 1 }, batch.vertices[2].uv);
    try testing.expect(b.image_source == null);
}
