//! Only normal work changes order. Concurrent views must share one lock.
const std = @import("std");
const Types = @import("../types.zig");
const Equation = Types.Equation;
const EquationFetcher = @import("../fetcher.zig");
const Error = std.mem.Allocator.Error;

const Self = @This();

normal: std.Deque(Equation),
urgent: std.Deque(Equation),
lazy: std.Deque(Equation),
gpa: std.mem.Allocator,

const Order = enum { fifo, lifo };

pub fn equationFetcher(self: *Self, comptime order: Order) EquationFetcher {
    const vtable = comptime &EquationFetcher.VTable{
        .fetch = if (order == .lifo) fetchBack else fetchFront,
        .push = Self.push,
        .pushUrgent = Self.pushUrgent,
        .pushLazy = Self.pushLazy,
    };
    return .{ .ptr = self, .vtable = vtable };
}

fn fetchFront(ctx: *anyopaque) ?Equation {
    return fetch(ctx, .fifo);
}

fn fetchBack(ctx: *anyopaque) ?Equation {
    return fetch(ctx, .lifo);
}

fn fetch(ctx: *anyopaque, comptime order: Order) ?Equation {
    const self: *Self = @ptrCast(@alignCast(ctx));

    if (self.urgent.popFront()) |eq| return eq;

    const normal = if (order == .lifo) self.normal.popBack() else self.normal.popFront();
    if (normal) |eq| return eq;

    return self.lazy.popFront();
}

fn push(ctx: *anyopaque, eq: Equation) Error!void {
    const self: *Self = @ptrCast(@alignCast(ctx));

    try self.normal.pushBack(self.gpa, eq);
}

fn pushUrgent(ctx: *anyopaque, eq: Equation) Error!void {
    const self: *Self = @ptrCast(@alignCast(ctx));

    try self.urgent.pushBack(self.gpa, eq);
}

fn pushLazy(ctx: *anyopaque, eq: Equation) Error!void {
    const self: *Self = @ptrCast(@alignCast(ctx));

    try self.lazy.pushBack(self.gpa, eq);
}

pub fn init(gpa: std.mem.Allocator) Self {
    return .{
        .normal = .empty,
        .urgent = .empty,
        .lazy = .empty,
        .gpa = gpa,
    };
}

pub fn deinit(self: *Self) void {
    self.normal.deinit(self.gpa);
    self.urgent.deinit(self.gpa);
    self.lazy.deinit(self.gpa);
}

test "ThreeDeque preserves priority and FIFO within each queue" {
    var storage = Self.init(std.testing.allocator);
    defer storage.deinit();

    const fetcher = storage.equationFetcher(.fifo);
    try std.testing.expect(fetcher.fetch() == null);

    var agents: [7]Types.Agent = undefined;

    const rhs = agents[6].asAgentRef();
    try fetcher.pushLazy(.{ .lhs = agents[4].asAgentRef(), .rhs = rhs });
    try fetcher.push(.{ .lhs = agents[2].asAgentRef(), .rhs = rhs });
    try fetcher.pushUrgent(.{ .lhs = agents[0].asAgentRef(), .rhs = rhs });
    try fetcher.pushLazy(.{ .lhs = agents[5].asAgentRef(), .rhs = rhs });
    try fetcher.push(.{ .lhs = agents[3].asAgentRef(), .rhs = rhs });
    try fetcher.pushUrgent(.{ .lhs = agents[1].asAgentRef(), .rhs = rhs });

    for (agents[0..6]) |*agent| {
        const result = fetcher.fetch() orelse return error.MissingEquation;
        try std.testing.expectEqual(agent, result.lhs.asPtr());
        try std.testing.expectEqual(rhs, result.rhs);
    }

    try std.testing.expect(fetcher.fetch() == null);
}
