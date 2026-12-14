//! Owns three FIFO queues. Concurrent users must share a locked wrapper.
const std = @import("std");
const Types = @import("../types.zig");
const Equation = Types.Equation;
const EquationFetcher = @import("../equation_fetcher.zig");
const Error = std.mem.Allocator.Error;

const Self = @This();

normal: std.Deque(Equation),
urgent: std.Deque(Equation),
lazy: std.Deque(Equation),
gpa: std.mem.Allocator,

const vtable: EquationFetcher.VTable = .{
    .fetch = Self.fetch,
    .push = Self.push,
    .pushUrgent = Self.pushUrgent,
    .pushLazy = Self.pushLazy,
};

pub fn equationFetcher(self: *Self) EquationFetcher {
    return .{ .ptr = self, .vtable = &vtable };
}

fn fetch(ctx: *anyopaque) ?Equation {
    const self: *Self = @ptrCast(@alignCast(ctx));

    return self.urgent.popFront() orelse
        self.normal.popFront() orelse
        self.lazy.popFront();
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

    const fetcher = storage.equationFetcher();
    try std.testing.expect(fetcher.fetch() == null);

    var agents: [7]Types.Agent = undefined;

    const rhs = Types.PtrOrNum.fromPtr(&agents[6]);
    try fetcher.pushLazy(.{ .lhs = Types.PtrOrNum.fromPtr(&agents[4]), .rhs = rhs });
    try fetcher.push(.{ .lhs = Types.PtrOrNum.fromPtr(&agents[2]), .rhs = rhs });
    try fetcher.pushUrgent(.{ .lhs = Types.PtrOrNum.fromPtr(&agents[0]), .rhs = rhs });
    try fetcher.pushLazy(.{ .lhs = Types.PtrOrNum.fromPtr(&agents[5]), .rhs = rhs });
    try fetcher.push(.{ .lhs = Types.PtrOrNum.fromPtr(&agents[3]), .rhs = rhs });
    try fetcher.pushUrgent(.{ .lhs = Types.PtrOrNum.fromPtr(&agents[1]), .rhs = rhs });

    for (agents[0..6]) |*agent| {
        const result = fetcher.fetch() orelse return error.MissingEquation;
        try std.testing.expectEqual(agent, result.lhs.asPtr());
        try std.testing.expectEqual(rhs, result.rhs);
    }

    try std.testing.expect(fetcher.fetch() == null);
}
