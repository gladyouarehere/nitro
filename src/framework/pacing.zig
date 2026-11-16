//! framework/pacing — display-refresh pacing shared by every Nitro program.
//!
//! MAILBOX never blocks the presenter, so an animating app would render as
//! fast as the GPU allows. These pure helpers decide how long to wait for the
//! next refresh, with no editor or renderer state.

const std = @import("std");

/// Nanoseconds between display refreshes, or 0 when the rate is unusable.
pub fn refreshPeriodNs(vsync_hz: f32) u64 {
    if (!std.math.isFinite(vsync_hz) or vsync_hz <= 1 or vsync_hz > 1000) return 0;
    return @intFromFloat(@as(f64, std.time.ns_per_s) / @as(f64, vsync_hz));
}

/// Advances `target` — the time the next frame should START — by one refresh
/// period and returns how long to wait for it, in milliseconds.
///
/// The wait has to come off a running target rather than off the frame just
/// finished: a frame's duration already CONTAINS the previous wait, so pacing
/// against it would alternate a full period with none and average out at twice
/// the refresh rate. A frame that overran by more than a period gives up on
/// catching up and re-bases, so a slow patch cannot bank a debt of instant
/// frames. Input may wake before the target; those extra frames share its
/// deadline.
pub fn paceFrame(target: *u64, now_ns: u64, period_ns: u64) i32 {
    if (period_ns == 0) return 0;
    if (target.* <= now_ns) {
        if (target.* + period_ns < now_ns) target.* = now_ns;
        target.* += period_ns;
    }
    if (target.* <= now_ns) return 0;
    return @intCast(@min((target.* - now_ns) / std.time.ns_per_ms, 16));
}

const testing = std.testing;

test "frame pacing holds one refresh period per frame and never banks a debt" {
    try testing.expectEqual(@as(u64, 4_166_666), refreshPeriodNs(240));
    try testing.expectEqual(@as(u64, 8_333_333), refreshPeriodNs(120));
    try testing.expectEqual(@as(u64, 16_666_666), refreshPeriodNs(60));
    // An unusable refresh rate disables pacing rather than inventing one.
    for ([_]f32{ 0, 1, -60, 2000, std.math.nan(f32), std.math.inf(f32) }) |bad| {
        try testing.expectEqual(@as(u64, 0), refreshPeriodNs(bad));
    }

    const period = refreshPeriodNs(120);
    const start: u64 = 1_000_000_000;
    var target: u64 = 0;
    // First frame: nothing to catch up to, so the target is one period out.
    try testing.expectEqual(@as(i32, 8), paceFrame(&target, start, period));
    try testing.expectEqual(start + period, target);

    // On schedule: the frame began at the target and spent 400us working, so
    // the wait is the REST of the period, not another whole one. Pacing off
    // the frame's own duration (which contains the previous wait) is what would
    // double the rate, so this is the case that matters.
    const work: u64 = 400_000;
    var now = target + work;
    try testing.expectEqual(@as(i32, 7), paceFrame(&target, now, period));
    try testing.expectEqual(start + 2 * period, target);

    // A frame that used the whole period waits not at all...
    now = target + period;
    try testing.expectEqual(@as(i32, 0), paceFrame(&target, now, period));
    // ...and one that fell far behind re-bases instead of owing free frames.
    now = target + 10 * period;
    try testing.expectEqual(@as(i32, 8), paceFrame(&target, now, period));
    try testing.expectEqual(now + period, target);

    // A very slow display cannot stall the loop past the idle timeout.
    var slow: u64 = 0;
    try testing.expectEqual(@as(i32, 16), paceFrame(&slow, start, refreshPeriodNs(10)));
    // No usable period means no pacing at all.
    var unused: u64 = 0;
    try testing.expectEqual(@as(i32, 0), paceFrame(&unused, start, 0));
    try testing.expectEqual(@as(u64, 0), unused);
}

test "input wakes cannot push animation pacing beyond the next refresh" {
    const period = refreshPeriodNs(120);
    const start: u64 = 1_000_000_000;
    var target: u64 = 0;
    _ = paceFrame(&target, start, period);
    for (1..1001) |ms| {
        const now = start + ms * std.time.ns_per_ms;
        _ = paceFrame(&target, now, period);
        try testing.expect(target <= now + period);
    }
    const next = target;
    _ = paceFrame(&target, next, period);
    try testing.expectEqual(next + period, target);
}
