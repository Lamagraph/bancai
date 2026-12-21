//! Borrows the inner fetcher and the spinlock shared by all views of its storage.
const std = @import("std");
const Types = @import("../types.zig");
const Equation = Types.Equation;
const EquationFetcher = @import("../fetcher.zig");
const Error = std.mem.Allocator.Error;

const Self = @This();

inner: EquationFetcher,
mutex: *std.atomic.Mutex,

const vtable: EquationFetcher.VTable = .{
    .fetch = Self.fetch,
    .push = Self.push,
    .pushUrgent = Self.pushUrgent,
    .pushLazy = Self.pushLazy,
};

pub fn init(inner: EquationFetcher, mutex: *std.atomic.Mutex) Self {
    return .{ .inner = inner, .mutex = mutex };
}

pub fn equationFetcher(self: *Self) EquationFetcher {
    return .{ .ptr = self, .vtable = &vtable };
}

fn lock(self: *Self) void {
    while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
}

fn fetch(ctx: *anyopaque) ?Equation {
    const self: *Self = @ptrCast(@alignCast(ctx));

    self.lock();
    defer self.mutex.unlock();

    return self.inner.fetch();
}

fn publish(ctx: *anyopaque, eq: Equation, comptime enqueue: anytype) Error!void {
    const self: *Self = @ptrCast(@alignCast(ctx));
    self.lock();
    defer self.mutex.unlock();

    try enqueue(self.inner, eq);
}

fn push(ctx: *anyopaque, eq: Equation) Error!void {
    try publish(ctx, eq, EquationFetcher.push);
}

fn pushUrgent(ctx: *anyopaque, eq: Equation) Error!void {
    try publish(ctx, eq, EquationFetcher.pushUrgent);
}

fn pushLazy(ctx: *anyopaque, eq: Equation) Error!void {
    try publish(ctx, eq, EquationFetcher.pushLazy);
}

const ThreeDeque = EquationFetcher.ThreeDeque;

test "a worker can publish again after an allocation failure" {
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var queues = ThreeDeque.init(allocator.allocator());
    defer queues.deinit();

    var mutex: std.atomic.Mutex = .unlocked;
    var locked = Self.init(queues.equationFetcher(.fifo), &mutex);
    const worker = locked.equationFetcher();
    var agents: [2]Types.Agent = undefined;
    const eq = Types.Equation{
        .lhs = agents[0].asAgentRef(),
        .rhs = agents[1].asAgentRef(),
    };

    allocator.fail_index = 0;
    try std.testing.expectError(error.OutOfMemory, worker.push(eq));
    try std.testing.expect(worker.fetch() == null);

    allocator.fail_index = 1;
    try worker.push(eq);
    try std.testing.expectEqual(eq.lhs, worker.fetch().?.lhs);
    try std.testing.expect(worker.fetch() == null);
}

test "failed urgent and lazy pushes leave existing work intact" {
    var allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var queues = ThreeDeque.init(allocator.allocator());
    defer queues.deinit();

    var mutex: std.atomic.Mutex = .unlocked;
    var locked = Self.init(queues.equationFetcher(.fifo), &mutex);
    const worker = locked.equationFetcher();
    var agents: [2]Types.Agent = undefined;
    const eq = Types.Equation{
        .lhs = agents[0].asAgentRef(),
        .rhs = agents[1].asAgentRef(),
    };

    try worker.push(eq);
    allocator.fail_index = allocator.alloc_index;
    try std.testing.expectError(error.OutOfMemory, worker.pushUrgent(eq));
    try std.testing.expectError(error.OutOfMemory, worker.pushLazy(eq));

    try std.testing.expectEqual(eq.lhs, worker.fetch().?.lhs);
    try std.testing.expect(worker.fetch() == null);
}
