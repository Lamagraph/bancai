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

test "a worker cannot steal from itself" {
    var pool: Pool = undefined;
    try pool.init(testing.allocator, 1);
    defer pool.deinit(testing.allocator);

    var agents: [2]Types.Agent = undefined;
    const worker = pool.getUser(0);
    try worker.push(.{
        .lhs = agents[0].asAgentRef(),
        .rhs = agents[1].asAgentRef(),
    });

    try testing.expect(pool.work_stealing.users[0].steal() == null);
    try testing.expectEqual(&agents[0], worker.fetch().?.lhs.asPtr());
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

test "pool teardown preserves borrowed queues" {
    var queue = EquationFetcher.ThreeDeque.init(testing.allocator);
    defer queue.deinit();

    var agents: [2]Types.Agent = undefined;
    const fetchers = [_]View{.{
        .owner = queue.equationFetcher(.lifo),
        .peer = queue.equationFetcher(.fifo),
    }};
    {
        var pool = try init(testing.allocator, &fetchers);
        defer pool.deinit(testing.allocator);

        try testing.expect(pool.users[0].fetchers.ptr == fetchers[0..].ptr);
        try pool.getUser(0).push(.{
            .lhs = agents[0].asAgentRef(),
            .rhs = agents[1].asAgentRef(),
        });
    }

    try testing.expectEqual(&agents[0], fetchers[0].peer.fetch().?.lhs.asPtr());
}

test "the VM only fetches from slot zero" {
    var pool: Pool = undefined;
    try pool.init(testing.allocator, 2);
    defer pool.deinit(testing.allocator);

    var agents: [2]Types.Agent = undefined;
    const vm = pool.getVmUser();
    try pool.getUser(1).push(.{
        .lhs = agents[1].asAgentRef(),
        .rhs = agents[0].asAgentRef(),
    });
    try testing.expect(vm.fetch() == null);

    try pool.getUser(0).push(.{
        .lhs = agents[0].asAgentRef(),
        .rhs = agents[1].asAgentRef(),
    });
    try testing.expectEqual(&agents[0], vm.fetch().?.lhs.asPtr());
    try testing.expect(vm.fetch() == null);
}

test "a worker prefers local lazy work to urgent work at a peer" {
    var pool: Pool = undefined;
    try pool.init(testing.allocator, 2);
    defer pool.deinit(testing.allocator);

    var agents: [3]Types.Agent = undefined;
    const worker = pool.getUser(1);
    try worker.pushLazy(.{
        .lhs = agents[0].asAgentRef(),
        .rhs = agents[2].asAgentRef(),
    });
    try pool.getVmUser().pushUrgent(.{
        .lhs = agents[1].asAgentRef(),
        .rhs = agents[2].asAgentRef(),
    });

    try testing.expectEqual(&agents[0], worker.fetch().?.lhs.asPtr());
    try testing.expectEqual(&agents[1], worker.fetch().?.lhs.asPtr());
    try testing.expect(worker.fetch() == null);
}

test "a worker drains every peer" {
    var pool: Pool = undefined;
    try pool.init(testing.allocator, 4);
    defer pool.deinit(testing.allocator);

    var agents: [4]Types.Agent = undefined;
    for ([_]usize{ 0, 2, 3 }) |index| {
        agents[index] = .{ .id = @intCast(index) };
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

test "failed insertion leaves existing work available to peers" {
    var allocator = testing.FailingAllocator.init(testing.allocator, .{});
    var pool: Pool = undefined;
    try pool.init(allocator.allocator(), 2);
    defer pool.deinit(allocator.allocator());

    var agents: [3]Types.Agent = undefined;
    const user = pool.getUser(0);
    try user.push(.{
        .lhs = agents[0].asAgentRef(),
        .rhs = agents[2].asAgentRef(),
    });
    allocator.fail_index = allocator.alloc_index;
    try testing.expectError(error.OutOfMemory, user.pushUrgent(.{
        .lhs = agents[1].asAgentRef(),
        .rhs = agents[2].asAgentRef(),
    }));

    try testing.expect(pool.getUser(1).fetch().?.lhs.asPtr() == &agents[0]);
    try testing.expect(user.fetch() == null);
}

test "only one worker gets the last equation" {
    const Worker = struct {
        result: ?Equation = null,

        fn run(self: *@This(), user: EquationFetcher, ready: *std.Io.Event, start: *std.Io.Event) void {
            ready.set(testing.io);
            start.waitUncancelable(testing.io);
            self.result = user.fetch();
        }
    };

    var pool: Pool = undefined;
    try pool.init(testing.allocator, 2);
    defer pool.deinit(testing.allocator);

    var agents: [2]Types.Agent = undefined;
    const owner = pool.getUser(0);
    try owner.push(.{
        .lhs = agents[0].asAgentRef(),
        .rhs = agents[1].asAgentRef(),
    });

    var peer: Worker = .{};
    var ready: std.Io.Event = .unset;
    var start: std.Io.Event = .unset;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &peer, pool.getUser(1), &ready, &start });
    ready.waitUncancelable(testing.io);
    start.set(testing.io);
    const local = owner.fetch();
    thread.join();

    if (local) |eq| {
        try testing.expect(peer.result == null);
        try testing.expectEqual(&agents[0], eq.lhs.asPtr());
    } else {
        const stolen = peer.result orelse return error.MissingEquation;
        try testing.expectEqual(&agents[0], stolen.lhs.asPtr());
    }
    try testing.expect(owner.fetch() == null);
}

test "concurrent publication and stealing deliver every equation exactly once" {
    const count = 1024;
    const Start = struct {
        ready: std.atomic.Value(usize) = .init(0),
        go: std.Io.Event = .unset,
    };
    const Worker = struct {
        counts: [count]usize = @splat(0),

        fn run(self: *@This(), user: EquationFetcher, start: *Start) void {
            _ = start.ready.fetchAdd(1, .release);
            start.go.waitUncancelable(testing.io);
            self.drain(user);
        }

        fn drain(self: *@This(), user: EquationFetcher) void {
            while (user.fetch()) |eq| {
                self.counts[eq.lhs.asPtr().id] += 1;
            }
        }
    };

    var workers: [4]Worker = @splat(.{});
    var pool: Pool = undefined;
    try pool.init(testing.allocator, workers.len);
    defer pool.deinit(testing.allocator);

    var agents: [count]Types.Agent = undefined;

    for (&agents, 0..) |*agent, index| {
        agent.* = .{ .id = @intCast(index) };
    }

    const owner = pool.getUser(0);
    const initial = count / 2;

    for (agents[0..initial]) |*agent| {
        try owner.push(.{
            .lhs = agent.asAgentRef(),
            .rhs = agents[0].asAgentRef(),
        });
    }

    var start: Start = .{};
    var threads: [workers.len - 1]std.Thread = undefined;
    var spawned: usize = 0;

    {
        defer {
            // Release any waiting threads even if a later spawn failed.
            start.go.set(testing.io);

            for (threads[0..spawned]) |thread| thread.join();
        }

        for (&threads, 1..) |*thread, index| {
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{
                &workers[index], pool.getUser(index), &start,
            });
            spawned += 1;
        }

        while (start.ready.load(.acquire) != spawned) std.atomic.spinLoopHint();

        start.go.set(testing.io);

        // Publish the remaining pairs while peers drain the first batch.
        for (agents[initial..]) |*agent| {
            try owner.push(.{
                .lhs = agent.asAgentRef(),
                .rhs = agents[0].asAgentRef(),
            });
        }

        workers[0].drain(owner);
    }

    for (0..count) |index| {
        var total: usize = 0;

        for (&workers) |*worker| total += worker.counts[index];

        try testing.expectEqual(1, total);
    }

    try testing.expect(owner.fetch() == null);
}
