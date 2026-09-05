//! spsc — bounded single-producer/single-consumer ring (Core Decision #12).
//!
//! Handoff primitive for cross-thread message passing: exactly one producer
//! thread pushes, exactly one consumer thread pops, no locks anywhere
//! (atomics only). Slots hold `T` by value; when `T` contains slices,
//! ownership transfers from producer to consumer — the producer allocates
//! with the shared thread-safe allocator, the consumer frees after use.
//! Neither side may touch a value the other side still owns; `push`/`pop`
//! are the only ways in.
//!
//! Neither side ever blocks: `push` returns `error.Full` when the ring is
//! full (the caller drops, retries or degrades — never spins), and `pop`
//! returns null when empty.
//!
//! Shared by LSP, persistence, and AI sidecar handoffs. It lives in core so
//! each subsystem uses the same ordering and full-ring semantics.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub fn Spsc(comptime T: type, comptime capacity: usize) type {
    comptime {
        if (capacity == 0 or (capacity & (capacity - 1)) != 0)
            @compileError("Spsc capacity must be a power of two");
    }
    return struct {
        const Self = @This();

        /// Consumer cursor: next slot to pop.
        head: std.atomic.Value(usize) = .init(0),
        /// Producer cursor: next slot to fill.
        tail: std.atomic.Value(usize) = .init(0),
        slots: [capacity]T = undefined,

        /// Number of values currently in flight (producer + consumer side).
        pub fn count(self: *const Self) usize {
            const tail = self.tail.load(.acquire);
            const head = self.head.load(.acquire);
            return tail -% head;
        }

        pub fn push(self: *Self, value: T) error{Full}!void {
            const tail = self.tail.load(.monotonic);
            if (tail -% self.head.load(.acquire) >= capacity) return error.Full;
            // Safe: the previous occupant of this slot was popped before the
            // producer observed head < tail + capacity (classic SPSC proof —
            // the consumer publishes head only after reading the slot).
            self.slots[tail & mask] = value;
            self.tail.store(tail +% 1, .release);
        }

        pub fn pop(self: *Self) ?T {
            const head = self.head.load(.monotonic);
            if (head == self.tail.load(.acquire)) return null;
            const value = self.slots[head & mask];
            self.head.store(head +% 1, .release);
            return value;
        }

        const mask: usize = capacity - 1;
    };
}

test "fifo order single thread" {
    var ring: Spsc(usize, 4) = .{};
    try ring.push(1);
    try ring.push(2);
    try testing.expectEqual(@as(usize, 2), ring.count());
    try testing.expectEqual(@as(?usize, 1), ring.pop());
    try ring.push(3);
    try testing.expectEqual(@as(?usize, 2), ring.pop());
    try testing.expectEqual(@as(?usize, 3), ring.pop());
    try testing.expectEqual(@as(?usize, null), ring.pop());
    try testing.expectEqual(@as(usize, 0), ring.count());
}

test "push fails with Full when capacity is exhausted" {
    var ring: Spsc(u32, 2) = .{};
    try ring.push(10);
    try ring.push(20);
    try testing.expectError(error.Full, ring.push(30));
    // One pop frees exactly one slot.
    try testing.expectEqual(@as(?u32, 10), ring.pop());
    try ring.push(30);
    try testing.expectError(error.Full, ring.push(40));
}

test "cursor wraparound keeps order" {
    var ring: Spsc(usize, 2) = .{};
    var next: usize = 0;
    for (0..32) |_| {
        try ring.push(next);
        try testing.expectEqual(next, ring.pop().?);
        next += 1;
    }
    // Fill, drain one, refill — cursors are far past `capacity` by now.
    try ring.push(100);
    try ring.push(101);
    try testing.expectEqual(@as(?usize, 100), ring.pop());
    try ring.push(102);
    try testing.expectEqual(@as(?usize, 101), ring.pop());
    try testing.expectEqual(@as(?usize, 102), ring.pop());
    try testing.expectEqual(@as(?usize, null), ring.pop());
}

test "two threads: producer order is exactly the consumer order" {
    const items = 2_000;
    const Producer = struct {
        fn run(ring: *Spsc(usize, 8)) void {
            var i: usize = 0;
            while (i < items) : (i += 1) {
                while (true) {
                    ring.push(1_000_000 + i) catch {
                        std.Thread.yield() catch {};
                        continue;
                    };
                    break;
                }
            }
        }
    };
    const Consumer = struct {
        fn run(ring: *Spsc(usize, 8), out: *std.ArrayList(usize), gpa: Allocator) void {
            var got: usize = 0;
            while (got < items) {
                if (ring.pop()) |v| {
                    out.append(gpa, v) catch @panic("oom in spsc test consumer");
                    got += 1;
                } else {
                    std.Thread.yield() catch {};
                }
            }
        }
    };

    var ring: Spsc(usize, 8) = .{};
    var received: std.ArrayList(usize) = .empty;
    defer received.deinit(testing.allocator);

    const prod = try std.Thread.spawn(.{}, Producer.run, .{&ring});
    const cons = try std.Thread.spawn(.{}, Consumer.run, .{ &ring, &received, testing.allocator });
    prod.join();
    cons.join();

    try testing.expectEqual(items, received.items.len);
    for (received.items, 0..) |v, i| try testing.expectEqual(1_000_000 + i, v);
}
