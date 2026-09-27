//! Pointer-owned scrolling. Keyboard focus is deliberately absent from routing.
const std = @import("std");
const Spring = @import("../ui/spring.zig").Spring;

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    pub fn contains(self: Rect, x: f32, y: f32) bool {
        return self.w > 0 and self.h > 0 and x >= self.x and x < self.x + self.w and y >= self.y and y < self.y + self.h;
    }
};

pub const Surface = enum { none, picker, completion, terminal, tree, chat, document };
// A mouse notch arrives as one full row-step request, while a touchpad
// normally sends several fractional requests. Give the former more frames to
// cross its larger distance; keep the responsive spring for precise input.
pub fn tuneWheelSpring(spring: *Spring, delta: f32) void {
    if (!std.math.isFinite(delta) or delta == 0) return;
    const notch = @abs(delta) >= 0.95 and @abs(delta - @round(delta)) < 0.01;
    const hz: f32 = if (notch) 7 else 12;
    spring.angular_frequency = 2 * std.math.pi * hz;
}

pub const Viewports = struct {
    picker: ?Rect = null,
    completion: ?Rect = null,
    terminal: ?Rect = null,
    tree: ?Rect = null,
    chat: ?Rect = null,
    document: Rect,

    pub fn at(self: Viewports, x: f32, y: f32) Surface {
        inline for (.{ .picker, .completion, .terminal, .chat, .tree }) |surface| {
            if (@field(self, @tagName(surface))) |rect| if (rect.contains(x, y)) return surface;
        }
        return if (self.document.contains(x, y)) .document else .none;
    }
};

pub const Scroll = struct {
    spring: Spring = Spring.init(0, .{}),
    pub fn clamp(self: *Scroll, extent: f32, height: f32) void {
        const maximum = @max(0, extent - @max(0, height));
        self.spring.target = std.math.clamp(self.spring.target, 0, maximum);
        if (self.spring.value < 0 or self.spring.value > maximum) self.spring.snap(std.math.clamp(self.spring.value, 0, maximum));
    }
    pub fn wheel(self: *Scroll, delta: f32, row_height: f32, extent: f32, height: f32) void {
        if (!std.math.isFinite(delta)) return;
        tuneWheelSpring(&self.spring, delta);
        self.spring.retarget(@max(0, self.spring.target - delta * row_height * 3));
        self.clamp(extent, height);
    }
    pub fn step(self: *Scroll, dt: f32) void {
        self.spring.step(dt);
        // Large pixel offsets have a coarser f32 spacing than Spring's
        // absolute epsilon. Settle below a hundredth of a visible pixel.
        if (@abs(self.spring.value - self.spring.target) < 0.01 and @abs(self.spring.velocity) < 0.1) self.spring.snap(self.spring.target);
    }
    pub fn reveal(self: *Scroll, row: usize, row_height: f32, height: f32) void {
        const top = @as(f32, @floatFromInt(row)) * row_height;
        if (top < self.spring.target) self.spring.retarget(top) else if (top + row_height > self.spring.target + height) self.spring.retarget(@max(0, top + row_height - height));
    }
};

pub fn listWheel(current: usize, remainder: *f32, delta: f32, count: usize, capacity: usize) usize {
    if (!std.math.isFinite(delta)) return current;
    remainder.* -= delta * 3;
    const whole = @trunc(remainder.*);
    remainder.* -= whole;
    const target = std.math.clamp(@as(f64, @floatFromInt(current)) + whole, 0, @as(f64, @floatFromInt(count -| capacity)));
    return @intFromFloat(target);
}

/// UTF-8-safe bounded wrapping, preserving explicit newlines and empty rows.
pub const Rows = struct {
    text: []const u8,
    columns: usize,
    offset: usize = 0,
    done: bool = false,
    pub fn next(self: *Rows) ?[]const u8 {
        if (self.done) return null;
        const start = self.offset;
        var columns: usize = 0;
        while (self.offset < self.text.len) {
            if (self.text[self.offset] == '\n') {
                const end = self.offset;
                self.offset += 1;
                return self.text[start..end];
            }
            if (columns == @max(1, self.columns)) break;
            self.offset += 1;
            while (self.offset < self.text.len and self.text[self.offset] & 0xc0 == 0x80) self.offset += 1;
            columns += 1;
        }
        const end = self.offset;
        if (self.offset == self.text.len) self.done = true;
        // A newline immediately after a full wrapped row ends that row.
        if (!self.done and self.text[self.offset] == '\n') self.offset += 1;
        return self.text[start..end];
    }
};

test "hover chooses the topmost visible surface and respects boundaries" {
    const view = Viewports{
        .document = .{ .x = 0, .y = 20, .w = 1000, .h = 700 },
        .tree = .{ .x = 0, .y = 20, .w = 300, .h = 500 },
        .chat = .{ .x = 700, .y = 20, .w = 300, .h = 500 },
        .terminal = .{ .x = 0, .y = 520, .w = 1000, .h = 200 },
        .picker = .{ .x = 350, .y = 40, .w = 400, .h = 200 },
    };
    try std.testing.expectEqual(Surface.tree, view.at(10, 300));
    try std.testing.expectEqual(Surface.document, view.at(300, 300));
    try std.testing.expectEqual(Surface.chat, view.at(800, 300));
    try std.testing.expectEqual(Surface.terminal, view.at(10, 520));
    try std.testing.expectEqual(Surface.picker, view.at(710, 80));
    try std.testing.expectEqual(Surface.none, view.at(20, 720));
}

test "fractional scroll reaches the final row and reclamps after folding or resizing" {
    var scroll: Scroll = .{};
    scroll.wheel(-0.125, 30, 3000, 155);
    try std.testing.expectEqual(@as(f32, 11.25), scroll.spring.target);
    scroll.wheel(-1000, 30, 3000, 155);
    try std.testing.expectEqual(@as(f32, 2845), scroll.spring.target);
    for (0..100) |_| scroll.step(1.0 / 120.0);
    try std.testing.expect(scroll.spring.atRest());
    scroll.clamp(60, 155);
    try std.testing.expectEqual(@as(f32, 0), scroll.spring.value);
    scroll.reveal(99, 30, 155);
    try std.testing.expectEqual(@as(f32, 2845), scroll.spring.target);
}

test "mouse notches spread their larger move while fractional input stays responsive" {
    var wheel = Spring.init(0, .{});
    tuneWheelSpring(&wheel, -1);
    wheel.retarget(90);
    wheel.step(1.0 / 60.0);
    try std.testing.expect(wheel.value > 0 and wheel.value < 20);
    var precise = Spring.init(0, .{});
    tuneWheelSpring(&precise, -0.125);
    precise.retarget(90);
    precise.step(1.0 / 60.0);
    try std.testing.expect(precise.value > wheel.value);
}

test "wrapped rows preserve UTF-8 newlines empty rows and full-width endings" {
    var rows = Rows{ .text = "αβγ\n\nabcde\nz", .columns = 3 };
    for ([_][]const u8{ "αβγ", "", "abc", "de", "z" }) |expected| try std.testing.expectEqualStrings(expected, rows.next().?);
    try std.testing.expect(rows.next() == null);
    var trailing = Rows{ .text = "abc\n", .columns = 3 };
    try std.testing.expectEqualStrings("abc", trailing.next().?);
    try std.testing.expectEqualStrings("", trailing.next().?);
    try std.testing.expect(trailing.next() == null);
}
