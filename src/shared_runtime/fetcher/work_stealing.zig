//! Each worker has its own search cursor over a borrowed slice of fetchers.
const std = @import("std");
const Types = @import("../types.zig");
const Equation = Types.Equation;
const EquationFetcher = @import("../fetcher.zig");
const Selection = @import("../selection.zig");
const Error = std.mem.Allocator.Error;

const Self = @This();

/// Two views of one queue, sharing the same synchronization.
pub const View = struct {
    owner: EquationFetcher,
    peer: EquationFetcher,
};

fetchers: []const View,
users: []User,

const User = struct {
    index: usize align(std.atomic.cache_line),
    fetchers: []const View,
    selector: Selection.Selector(View),

    const vtable: EquationFetcher.VTable = .{
        .fetch = fetch,
        .push = push,
        .pushUrgent = pushUrgent,
        .pushLazy = pushLazy,
    };

    fn fetch(ctx: *anyopaque) ?Equation {
        const self: *User = @ptrCast(@alignCast(ctx));
        return local(ctx).fetch() orelse self.steal();
    }

    fn steal(self: *User) ?Equation {
        var candidates = self.selector.candidatesExcept(self.fetchers, self.index);

        while (candidates.next()) |candidate| {
            if (candidate.peer.fetch()) |eq| return eq;
        }

        return null;
    }

    fn local(ctx: *anyopaque) EquationFetcher {
        const self: *User = @ptrCast(@alignCast(ctx));
        return self.fetchers[self.index].owner;
    }

    fn push(ctx: *anyopaque, eq: Equation) Error!void {
        try local(ctx).push(eq);
    }

    fn pushUrgent(ctx: *anyopaque, eq: Equation) Error!void {
        try local(ctx).pushUrgent(eq);
    }

    fn pushLazy(ctx: *anyopaque, eq: Equation) Error!void {
        try local(ctx).pushLazy(eq);
    }
};

/// Keep the slice and its backing fetchers valid until deinit. The caller
/// must provide thread-safe fetchers when workers run concurrently.
pub fn init(gpa: std.mem.Allocator, fetchers: []const View) !Self {
    try Selection.validateSlotCount(fetchers.len);

    const users = try gpa.alloc(User, fetchers.len);

    for (users, 0..) |*user, index| {
        user.* = .{
            .index = index,
            .fetchers = fetchers,
            .selector = .init(Selection.config(index)),
        };
    }

    return .{ .fetchers = fetchers, .users = users };
}

/// Stop all workers first. The caller retains ownership of the fetchers.
pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
    gpa.free(self.users);
}

/// Copies borrow the same cursor. Use one worker thread per index.
pub fn getUser(self: *Self, index: usize) EquationFetcher {
    return .{ .ptr = &self.users[index], .vtable = &User.vtable };
}

/// Borrows slot zero without accessing its worker's cursor.
pub fn getVmUser(self: *Self) EquationFetcher {
    return self.fetchers[0].peer;
}

const testing = std.testing;

const Pool = EquationFetcher.WorkStealingThreeDeque;

test "a pool needs at least one slot" {
    try testing.expectError(error.InvalidSlotCount, init(testing.allocator, &.{}));
}

test "owners take newest normal work and peers steal oldest first" {
    var pool: Pool = undefined;
    try pool.init(testing.allocator, 2);
    defer pool.deinit(testing.allocator);

    const owner = pool.getUser(0);
    const peer = pool.getUser(1);
    var agents: [3]Types.Agent = undefined;
    for (&agents) |*agent| {
        try owner.push(.{ .lhs = agent.asAgentRef(), .rhs = agent.asAgentRef() });
    }

    try testing.expectEqual(&agents[2], owner.fetch().?.lhs.asPtr());
    try testing.expectEqual(&agents[0], peer.fetch().?.lhs.asPtr());
    try testing.expectEqual(&agents[1], owner.fetch().?.lhs.asPtr());
    try testing.expect(peer.fetch() == null);
}

test "a worker drains every peer" {
    var pool: Pool = undefined;
    try pool.init(testing.allocator, 4);
    defer pool.deinit(testing.allocator);

    var agents: [4]Types.Agent = undefined;
    for ([_]usize{ 0, 2, 3 }) |index| {
        agents[index].id = @intCast(index);
        const eq = Equation{
            .lhs = agents[index].asAgentRef(),
            .rhs = agents[1].asAgentRef(),
        };
        for (0..3) |_| try pool.getUser(index).push(eq);
    }

    const worker = pool.getUser(1);
    var counts = [_]usize{ 0, 0, 0, 0 };
    while (worker.fetch()) |eq| counts[eq.lhs.asPtr().id] += 1;

    try testing.expectEqualSlices(usize, &.{ 3, 0, 3, 3 }, &counts);
}
