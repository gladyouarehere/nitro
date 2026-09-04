const std = @import("std");

pub const Spring = struct {
    value: f32,
    velocity: f32,
    target: f32,
    angular_frequency: f32,

    pub const Options = struct {
        frequency_hz: f32 = 12.0,
    };

    pub const max_frequency_hz: f32 = 60.0;
    pub const max_dt_seconds: f32 = 1.0 / 15.0;
    pub const position_epsilon: f32 = 1.0 / 1024.0;
    pub const velocity_epsilon: f32 = 1.0 / 1024.0;

    pub fn init(initial_value: f32, options: Options) Spring {
        std.debug.assert(std.math.isFinite(initial_value));
        std.debug.assert(std.math.isFinite(options.frequency_hz));
        std.debug.assert(options.frequency_hz > 0.0);
        std.debug.assert(options.frequency_hz <= max_frequency_hz);

        return .{
            .value = initial_value,
            .velocity = 0.0,
            .target = initial_value,
            .angular_frequency = 2.0 * std.math.pi * options.frequency_hz,
        };
    }

    pub fn snap(self: *Spring, value: f32) void {
        std.debug.assert(std.math.isFinite(value));
        self.value = value;
        self.velocity = 0.0;
        self.target = value;
    }

    pub fn retarget(self: *Spring, target: f32) void {
        std.debug.assert(std.math.isFinite(target));
        self.target = target;
    }

    pub fn step(self: *Spring, dt_seconds: f32) void {
        if (self.atRest() or !std.math.isFinite(dt_seconds) or dt_seconds <= 0.0) return;

        const dt = @min(dt_seconds, max_dt_seconds);
        const displacement = self.value - self.target;
        const junction = self.velocity + self.angular_frequency * displacement;
        const decay = @exp(-self.angular_frequency * dt);

        self.value = self.target + (displacement + junction * dt) * decay;
        self.velocity = (self.velocity - self.angular_frequency * junction * dt) * decay;

        if (@abs(self.value - self.target) <= position_epsilon and
            @abs(self.velocity) <= velocity_epsilon)
        {
            self.snap(self.target);
        }
    }

    pub fn atRest(self: *const Spring) bool {
        return self.value == self.target and self.velocity == 0.0;
    }
};

const testing = std.testing;

fn expectSameState(expected: Spring, actual: Spring) !void {
    try testing.expectEqual(expected.value, actual.value);
    try testing.expectEqual(expected.velocity, actual.velocity);
    try testing.expectEqual(expected.target, actual.target);
    try testing.expectEqual(expected.angular_frequency, actual.angular_frequency);
}

test "Spring frozen layout is four f32 values" {
    try testing.expectEqual(@as(usize, 16), @sizeOf(Spring));
    try testing.expectEqual(@as(usize, 0), @offsetOf(Spring, "value"));
    try testing.expectEqual(@as(usize, 4), @offsetOf(Spring, "velocity"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(Spring, "target"));
    try testing.expectEqual(@as(usize, 12), @offsetOf(Spring, "angular_frequency"));
}

test "init and snap produce exact settled state" {
    var spring = Spring.init(3.25, .{});
    try testing.expectEqual(@as(f32, 3.25), spring.value);
    try testing.expectEqual(@as(f32, 0.0), spring.velocity);
    try testing.expectEqual(@as(f32, 3.25), spring.target);
    try testing.expectEqual(@as(f32, 2.0 * std.math.pi) * @as(f32, 12.0), spring.angular_frequency);
    try testing.expect(spring.atRest());

    spring.retarget(-8.5);
    spring.step(0.01);
    spring.snap(7.0);
    try testing.expectEqual(@as(f32, 7.0), spring.value);
    try testing.expectEqual(@as(f32, 0.0), spring.velocity);
    try testing.expectEqual(@as(f32, 7.0), spring.target);
    try testing.expect(spring.atRest());
}

test "step response from rest never overshoots in either direction" {
    var ascending = Spring.init(-4.0, .{ .frequency_hz = 3.0 });
    ascending.retarget(9.0);
    var previous_ascending = ascending.value;

    var descending = Spring.init(9.0, .{ .frequency_hz = 3.0 });
    descending.retarget(-4.0);
    var previous_descending = descending.value;

    for (0..120) |_| {
        ascending.step(1.0 / 120.0);
        try testing.expect(ascending.value >= previous_ascending);
        try testing.expect(ascending.value <= ascending.target);
        previous_ascending = ascending.value;

        descending.step(1.0 / 120.0);
        try testing.expect(descending.value <= previous_descending);
        try testing.expect(descending.value >= descending.target);
        previous_descending = descending.value;
    }
}

test "closed form is equivalent across timestep partitions before snapping" {
    var whole = Spring.init(-100.0, .{ .frequency_hz = 2.0 });
    whole.retarget(100.0);
    var partitioned = whole;

    whole.step(0.05);
    for (0..5) |_| partitioned.step(0.01);

    try testing.expect(@abs(whole.value - whole.target) > Spring.position_epsilon);
    try testing.expect(@abs(partitioned.velocity) > Spring.velocity_epsilon);
    try testing.expectApproxEqAbs(whole.value, partitioned.value, 0.0001);
    try testing.expectApproxEqAbs(whole.velocity, partitioned.velocity, 0.001);
}

test "retarget preserves position and velocity continuity" {
    var spring = Spring.init(0.0, .{ .frequency_hz = 4.0 });
    spring.retarget(20.0);
    spring.step(0.025);
    const value = spring.value;
    const velocity = spring.velocity;
    const angular_frequency = spring.angular_frequency;

    spring.retarget(-10.0);
    try testing.expectEqual(value, spring.value);
    try testing.expectEqual(velocity, spring.velocity);
    try testing.expectEqual(@as(f32, -10.0), spring.target);
    try testing.expectEqual(angular_frequency, spring.angular_frequency);
}

test "step converges and canonicalizes to exact rest" {
    var spring = Spring.init(0.0, .{});
    spring.retarget(100.0);

    for (0..1000) |_| {
        spring.step(1.0 / 240.0);
        if (spring.atRest()) break;
    }

    try testing.expect(spring.atRest());
    try testing.expectEqual(@as(f32, 100.0), spring.value);
    try testing.expectEqual(@as(f32, 0.0), spring.velocity);
    try testing.expectEqual(@as(f32, 100.0), spring.target);
}

test "canonicalization requires both rest thresholds" {
    const target: f32 = 10.0;

    var moving = Spring.init(target, .{});
    moving.value = target + Spring.position_epsilon / 2.0;
    moving.velocity = Spring.velocity_epsilon * 2.0;
    moving.step(0.0000001);
    try testing.expect(!moving.atRest());

    var displaced = Spring.init(target, .{});
    displaced.value = target + Spring.position_epsilon * 2.0;
    displaced.velocity = Spring.velocity_epsilon / 2.0;
    displaced.step(0.0000001);
    try testing.expect(!displaced.atRest());

    var near_rest = Spring.init(target, .{});
    near_rest.value = target + Spring.position_epsilon / 2.0;
    near_rest.velocity = Spring.velocity_epsilon / 2.0;
    near_rest.step(0.0000001);
    try testing.expect(near_rest.atRest());
    try testing.expectEqual(target, near_rest.value);
    try testing.expectEqual(@as(f32, 0.0), near_rest.velocity);
}

test "settled spring is inert" {
    var spring = Spring.init(42.0, .{});
    const settled = spring;
    spring.step(Spring.max_dt_seconds);
    try expectSameState(settled, spring);
}

test "step ignores invalid time and caps oversized time" {
    var baseline = Spring.init(0.0, .{ .frequency_hz = 6.0 });
    baseline.retarget(10.0);

    const invalid_dts = [_]f32{
        0.0,
        -0.01,
        std.math.nan(f32),
        std.math.inf(f32),
        -std.math.inf(f32),
    };
    for (invalid_dts) |dt| {
        var spring = baseline;
        spring.step(dt);
        try expectSameState(baseline, spring);
    }

    var capped = baseline;
    capped.step(Spring.max_dt_seconds);
    var oversized = baseline;
    oversized.step(Spring.max_dt_seconds * 100.0);
    try expectSameState(capped, oversized);
}
