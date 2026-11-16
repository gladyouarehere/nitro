//! Cooperative fibers for the mode host (Linux ucontext).
//!
//! One OS thread, several live stacks: a mode runs until it parks at the end
//! of its frame, then the host resumes another mode. The state of a parked
//! mode is its stack, so switching never rebuilds an editor or an RE session.

const std = @import("std");
const c = @import("c_ucontext");

pub const Entry = *const fn (arg: ?*anyopaque) callconv(.c) void;

/// The host stack's saved context. Filled in by the first swap.
pub const Root = struct {
    ctx: c.ucontext_t = undefined,
};

pub const Fiber = struct {
    ctx: c.ucontext_t = undefined,
    root: *c.ucontext_t,
    entry: Entry,
    arg: ?*anyopaque,
    stack: []u8,
    done: bool = false,
};

var entering: ?*Fiber = null;

fn trampoline() callconv(.c) void {
    const f = entering.?;
    f.entry(f.arg);
    f.done = true;
    _ = c.swapcontext(&f.ctx, f.root);
}

pub fn create(allocator: std.mem.Allocator, root: *Root, entry: Entry, arg: ?*anyopaque) !*Fiber {
    const stack_bytes = 8 << 20;
    const stack = try std.heap.page_allocator.alloc(u8, stack_bytes);
    errdefer std.heap.page_allocator.free(stack);
    const f = try allocator.create(Fiber);
    errdefer allocator.destroy(f);
    f.* = .{ .root = &root.ctx, .entry = entry, .arg = arg, .stack = stack };
    if (c.getcontext(&f.ctx) != 0) return error.FiberContext;
    f.ctx.uc_stack.ss_sp = stack.ptr;
    f.ctx.uc_stack.ss_size = stack.len;
    f.ctx.uc_link = null;
    c.makecontext(&f.ctx, trampoline, 0);
    return f;
}

pub fn destroy(allocator: std.mem.Allocator, f: *Fiber) void {
    std.heap.page_allocator.free(f.stack);
    allocator.destroy(f);
}

/// Host -> fiber. Returns when the fiber parks or finishes.
pub fn switchTo(root: *Root, f: *Fiber) void {
    entering = f;
    _ = c.swapcontext(&root.ctx, &f.ctx);
}

/// Fiber -> host, from the fiber's own frame.
pub fn park() void {
    const f = entering orelse return;
    _ = c.swapcontext(&f.ctx, f.root);
}

const testing = std.testing;

var counter: usize = 0;
var trace: [8]u8 = undefined;
var trace_len: usize = 0;

fn record(byte: u8) void {
    trace[trace_len] = byte;
    trace_len += 1;
}

fn first(_: ?*anyopaque) callconv(.c) void {
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        counter += 1;
        record('a');
        park();
    }
}

fn second(_: ?*anyopaque) callconv(.c) void {
    var i: usize = 0;
    while (i < 2) : (i += 1) {
        counter += 10;
        record('b');
        park();
    }
}

test "fibers alternate and report completion" {
    var root: Root = .{};
    const a = try create(testing.allocator, &root, first, null);
    defer destroy(testing.allocator, a);
    const b = try create(testing.allocator, &root, second, null);
    defer destroy(testing.allocator, b);
    counter = 0;
    trace_len = 0;
    while (!a.done or !b.done) {
        if (!a.done) switchTo(&root, a);
        if (!b.done) switchTo(&root, b);
    }
    try testing.expectEqual(@as(usize, 23), counter);
    try testing.expectEqualStrings("ababa", trace[0..trace_len]);
}
