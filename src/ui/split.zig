//! Mouse-resizable pane splits for framework programs.
//!
//! A program describes its layout by nesting `Split`s. Each split owns one
//! divider and the live extent of the pane it sizes, so a pane becomes
//! mouse-resizable by declaring its minimums here instead of hand-rolling a
//! drag state machine in the program loop. Panes that only reserve space set
//! `resizable = false`; everything else gets a pointer handle by default.

const std = @import("std");
const Rect = @import("batcher.zig").Rect;

/// What a split divides: `columns` places panes side by side, `rows` stacks
/// them above one another.
pub const Axis = enum { columns, rows };

/// The pane whose extent the split owns: a drag changes this pane's size and
/// the other pane takes the remainder.
pub const Sized = enum { first, second };

pub const Limits = struct {
    /// Hard minimums for both panes, in drawable pixels.
    min_first: f32 = 0,
    min_second: f32 = 0,
    /// Bounds for the automatic extent of the sized pane. They apply only
    /// while the split has never been dragged, so a user can still choose a
    /// size outside the default range.
    auto_min: f32 = 0,
    auto_max: f32 = std.math.inf(f32),
    /// Space reserved between the panes; the divider is centered in it.
    gap: f32 = 0,
};

pub const Parts = struct {
    first: Rect,
    second: Rect,
    /// One-pixel divider line, centered in `gap` and spanning the region.
    divider: Rect,
};

pub const Split = struct {
    axis: Axis,
    /// Automatic share of the region given to the sized pane (0..1).
    fraction: f32,
    sized: Sized = .first,
    limits: Limits = .{},
    /// A non-resizable pane still lays out; it just has no divider handle.
    resizable: bool = true,
    /// Pointer tolerance on the first and second sides of the divider.
    hit_first: f32 = 4,
    hit_second: f32 = 4,
    /// Set by a drag; null returns to the automatic size.
    manual: ?f32 = null,
    /// Pointer distance from the divider line while dragging.
    drag_offset: ?f32 = null,

    fn region(self: *const Split, bounds: Rect) f32 {
        const extent = if (self.axis == .columns) bounds.w else bounds.h;
        return @max(0, extent - self.limits.gap);
    }

    fn hardBounds(self: *const Split, bounds: Rect) struct { smallest: f32, largest: f32 } {
        const total = self.region(bounds);
        const smallest = if (self.sized == .first) self.limits.min_first else self.limits.min_second;
        const other = if (self.sized == .first) self.limits.min_second else self.limits.min_first;
        return .{ .smallest = smallest, .largest = @max(smallest, total - other) };
    }

    /// Extent of the sized pane: the drag, else the automatic share clamped
    /// to the declared auto range, then both clamped to the hard minimums.
    pub fn sizedExtent(self: *const Split, bounds: Rect) f32 {
        const total = self.region(bounds);
        const hard = self.hardBounds(bounds);
        const share = std.math.clamp(self.fraction, 0, 1);
        const auto = std.math.clamp(total * share, self.limits.auto_min, self.limits.auto_max);
        const extent = std.math.clamp(self.manual orelse auto, hard.smallest, hard.largest);
        // A window smaller than both minimums cannot honor them; never emit a
        // negative pane rectangle.
        return std.math.clamp(extent, 0, total);
    }

    pub fn parts(self: *const Split, bounds: Rect) Parts {
        const total = self.region(bounds);
        const sized_extent = self.sizedExtent(bounds);
        const first_extent = if (self.sized == .first) sized_extent else total - sized_extent;
        const start = if (self.axis == .columns) bounds.x else bounds.y;
        const line = start + first_extent + self.limits.gap * 0.5;
        return .{
            .first = if (self.axis == .columns)
                .{ .x = bounds.x, .y = bounds.y, .w = first_extent, .h = bounds.h }
            else
                .{ .x = bounds.x, .y = bounds.y, .w = bounds.w, .h = first_extent },
            .second = if (self.axis == .columns)
                .{ .x = bounds.x + first_extent + self.limits.gap, .y = bounds.y, .w = total - first_extent, .h = bounds.h }
            else
                .{ .x = bounds.x, .y = bounds.y + first_extent + self.limits.gap, .w = bounds.w, .h = total - first_extent },
            .divider = if (self.axis == .columns)
                .{ .x = line, .y = bounds.y, .w = 1, .h = bounds.h }
            else
                .{ .x = bounds.x, .y = line, .w = bounds.w, .h = 1 },
        };
    }

    pub fn hit(self: *const Split, bounds: Rect, px: f32, py: f32) bool {
        if (!self.resizable) return false;
        const divider = self.parts(bounds).divider;
        return switch (self.axis) {
            .columns => py >= bounds.y and py <= bounds.y + bounds.h and
                px >= divider.x - self.hit_first and px <= divider.x + self.hit_second,
            .rows => px >= bounds.x and px <= bounds.x + bounds.w and
                py >= divider.y - self.hit_first and py <= divider.y + self.hit_second,
        };
    }

    /// Claims a pointer press on the divider and freezes the live size.
    pub fn beginDrag(self: *Split, bounds: Rect, px: f32, py: f32) bool {
        if (!self.hit(bounds, px, py)) return false;
        const divider = self.parts(bounds).divider;
        self.manual = self.sizedExtent(bounds);
        self.drag_offset = if (self.axis == .columns) px - divider.x else py - divider.y;
        return true;
    }

    /// Moves the divider so the pointer keeps its grab offset, clamped to the
    /// hard minimums. No effect unless a drag is active.
    pub fn dragTo(self: *Split, bounds: Rect, px: f32, py: f32) void {
        const offset = self.drag_offset orelse return;
        const total = self.region(bounds);
        const start = if (self.axis == .columns) bounds.x else bounds.y;
        const line = (if (self.axis == .columns) px else py) - offset;
        const first_extent = std.math.clamp(line - start - self.limits.gap * 0.5, 0, total);
        const sized_extent = if (self.sized == .first) first_extent else total - first_extent;
        const hard = self.hardBounds(bounds);
        self.manual = std.math.clamp(sized_extent, hard.smallest, hard.largest);
    }

    pub fn endDrag(self: *Split) void {
        self.drag_offset = null;
    }
};

const testing = std.testing;

test "automatic column split honors fraction, auto range and minimums" {
    const bounds = Rect{ .x = 100, .y = 0, .w = 1000, .h = 500 };
    var split = Split{ .axis = .columns, .fraction = 0.3, .limits = .{ .auto_min = 320, .auto_max = 520 } };
    const parts = split.parts(bounds);
    try testing.expectEqual(@as(f32, 320), parts.first.w);
    try testing.expectEqual(@as(f32, 680), parts.second.w);
    try testing.expectEqual(@as(f32, 420), parts.divider.x);

    // The automatic range yields to a hard minimum on the other pane.
    split.limits.min_second = 900;
    const clamped = split.parts(bounds);
    try testing.expectEqual(@as(f32, 100), clamped.first.w);
    try testing.expectEqual(@as(f32, 900), clamped.second.w);
}

test "row split reserves its gap and centers the divider there" {
    const split = Split{
        .axis = .rows,
        .fraction = 0.5,
        .limits = .{ .gap = 16, .min_second = 100 },
    };
    const parts = split.parts(.{ .x = 0, .y = 0, .w = 300, .h = 516 });
    try testing.expectEqual(@as(f32, 250), parts.first.h);
    try testing.expectEqual(@as(f32, 266), parts.second.y);
    try testing.expectEqual(@as(f32, 250), parts.second.h);
    try testing.expectEqual(@as(f32, 258), parts.divider.y);
}

test "dragging sets a manual size inside the hard bounds" {
    const bounds = Rect{ .x = 0, .y = 0, .w = 800, .h = 600 };
    var split = Split{
        .axis = .columns,
        .sized = .second,
        .fraction = 0.4,
        .limits = .{ .min_first = 200, .min_second = 240, .gap = 20 },
        .hit_first = 10,
        .hit_second = 10,
    };
    try testing.expectEqual(@as(f32, 312), split.sizedExtent(bounds)); // (800-20)*0.4
    try testing.expect(split.hit(bounds, 800 - 312 - 10 + 4, 300));
    try testing.expect(!split.hit(bounds, 0, 300));
    try testing.expect(split.beginDrag(bounds, 800 - 312 - 10, 300));
    split.dragTo(bounds, 800 - 312 - 10, 300);
    try testing.expectEqual(@as(f32, 312), split.manual.?);
    split.dragTo(bounds, 800 - 240 - 10, 300);
    try testing.expectEqual(@as(f32, 240), split.manual.?);
    // Dragging past a pane's minimum clamps instead of inverting it.
    split.dragTo(bounds, 0, 300);
    try testing.expectEqual(@as(f32, 580), split.manual.?); // room for min_first + gap
    split.dragTo(bounds, 800, 300);
    try testing.expectEqual(@as(f32, 240), split.manual.?); // min_second
    split.endDrag();
    try testing.expectEqual(@as(?f32, null), split.drag_offset);
}

test "a window smaller than both minimums still yields valid rectangles" {
    const parts = (Split{
        .axis = .columns,
        .fraction = 0.5,
        .limits = .{ .min_first = 300, .min_second = 300, .gap = 20 },
    }).parts(.{ .x = 0, .y = 0, .w = 100, .h = 50 });
    try testing.expect(parts.first.w >= 0 and parts.second.w >= 0);
    try testing.expectEqual(@as(f32, 80), parts.first.w + parts.second.w);
}

test "non-resizable panes lay out but own no pointer handle" {
    const bounds = Rect{ .x = 0, .y = 0, .w = 400, .h = 300 };
    var split = Split{ .axis = .columns, .fraction = 0.25, .resizable = false };
    const parts = split.parts(bounds);
    try testing.expectEqual(@as(f32, 100), parts.first.w);
    try testing.expect(!split.hit(bounds, parts.divider.x, 150));
    try testing.expect(!split.beginDrag(bounds, parts.divider.x, 150));
}
