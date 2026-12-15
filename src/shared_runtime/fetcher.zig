//! Interface for fetching equations to the worker.
const std = @import("std");
const counters = @import("config").stats.counters;
const Counter = @import("metrics.zig").Counter;
const Types = @import("types.zig");
const Equation = Types.Equation;

const Error = std.mem.Allocator.Error;

pub const EquationFetcher = @This();

ptr: *anyopaque,
vtable: *const VTable,

pub const VTable = struct {
    fetch: *const fn (*anyopaque) ?Equation,
    push: *const fn (*anyopaque, Equation) Error!void,
    pushUrgent: *const fn (*anyopaque, Equation) Error!void,
    pushLazy: *const fn (*anyopaque, Equation) Error!void,
};

/// A user counts each fetch once, including any attempts to steal from peers.
pub const Stats = struct {
    pushes: Counter = .{},
    empty_pops: Counter = .{},
    successful_pops: Counter = .{},

    pub inline fn recordFetch(self: *Stats, result: ?Equation) void {
        if (!counters) return;

        if (result != null) {
            self.successful_pops.increment();
        } else {
            self.empty_pops.increment();
        }
    }
};

pub inline fn fetch(self: EquationFetcher) ?Equation {
    return self.vtable.fetch(self.ptr);
}

pub inline fn push(self: EquationFetcher, eq: Equation) Error!void {
    return self.vtable.push(self.ptr, eq);
}

pub inline fn pushUrgent(self: EquationFetcher, eq: Equation) Error!void {
    return self.vtable.pushUrgent(self.ptr, eq);
}

pub inline fn pushLazy(self: EquationFetcher, eq: Equation) Error!void {
    return self.vtable.pushLazy(self.ptr, eq);
}

pub const ThreeDeque = @import("fetcher/three_deque.zig");
pub const Locked = @import("fetcher/locked.zig");
pub const WorkStealing = @import("fetcher/work_stealing.zig");

const StatsUser = struct {
    const Self = @This();

    const vtable: VTable = .{
        .fetch = Self.fetch,
        .push = Self.push,
        .pushUrgent = Self.pushUrgent,
        .pushLazy = Self.pushLazy,
    };

    inner: EquationFetcher,
    stats: Stats align(std.atomic.cache_line) = .{},

    fn equationFetcher(self: *Self) EquationFetcher {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn fetch(ctx: *anyopaque) ?Equation {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const result = self.inner.fetch();
        self.stats.recordFetch(result);
        return result;
    }

    fn publish(
        ctx: *anyopaque,
        eq: Equation,
        comptime enqueue: anytype,
    ) Error!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        try enqueue(self.inner, eq);
        self.stats.pushes.increment();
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
};

/// Initialize in place because the user borrows storage.
pub const SingleThreeDeque = struct {
    storage: ThreeDeque,
    user: if (counters) StatsUser else void,

    pub fn init(self: *SingleThreeDeque, gpa: std.mem.Allocator) void {
        self.storage = .init(gpa);

        if (counters) {
            self.user = .{ .inner = self.storage.equationFetcher() };
        }
    }

    pub fn deinit(self: *SingleThreeDeque) void {
        self.storage.deinit();
    }

    pub fn getUserStats(self: *SingleThreeDeque, index: usize) Stats {
        std.debug.assert(index == 0);
        return self.user.stats;
    }

    pub fn getVmUser(self: *SingleThreeDeque) EquationFetcher {
        if (counters) {
            return self.user.equationFetcher();
        }

        return self.storage.equationFetcher();
    }
};

/// One shared set of queues. Initialize in place because the lock borrows storage.
pub const SharedThreeDeque = struct {
    storage: ThreeDeque align(std.atomic.cache_line),
    locked: Locked,
    users: if (counters) []StatsUser else void,

    pub fn init(
        self: *SharedThreeDeque,
        gpa: std.mem.Allocator,
        count: usize,
    ) !void {
        self.initLocal(gpa);
        errdefer self.storage.deinit();

        if (counters) {
            self.users = try gpa.alloc(StatsUser, count);

            @memset(self.users, .{ .inner = self.locked.equationFetcher() });
        }
    }

    fn initLocal(self: *SharedThreeDeque, gpa: std.mem.Allocator) void {
        self.storage = .init(gpa);
        self.locked = .init(self.storage.equationFetcher());

        if (counters) {
            self.users = &.{};
        }
    }

    pub fn deinit(self: *SharedThreeDeque, gpa: std.mem.Allocator) void {
        if (counters) {
            gpa.free(self.users);
        }

        self.storage.deinit();
    }

    pub fn getUser(self: *SharedThreeDeque, index: usize) EquationFetcher {
        if (counters) {
            return self.users[index].equationFetcher();
        }

        return self.locked.equationFetcher();
    }

    pub fn getUserStats(self: *SharedThreeDeque, index: usize) Stats {
        return self.users[index].stats;
    }

    pub fn getVmUser(self: *SharedThreeDeque) EquationFetcher {
        return self.locked.equationFetcher();
    }
};

/// One locked queue set per worker. Concurrent growth needs a thread-safe allocator.
pub const WorkStealingThreeDeque = struct {
    locals: []SharedThreeDeque,
    fetchers: []EquationFetcher,
    work_stealing: WorkStealing,

    pub fn init(self: *WorkStealingThreeDeque, gpa: std.mem.Allocator, count: usize) !void {
        const locals = try gpa.alloc(SharedThreeDeque, count);
        errdefer gpa.free(locals);

        const fetchers = try gpa.alloc(EquationFetcher, count);
        errdefer gpa.free(fetchers);

        for (locals, fetchers) |*local, *fetcher| {
            local.initLocal(gpa);
            fetcher.* = local.locked.equationFetcher();
        }
        errdefer for (locals) |*local| local.deinit(gpa);

        self.* = .{
            .locals = locals,
            .fetchers = fetchers,
            .work_stealing = try .init(gpa, fetchers),
        };
    }

    pub fn deinit(self: *WorkStealingThreeDeque, gpa: std.mem.Allocator) void {
        self.work_stealing.deinit(gpa);
        gpa.free(self.fetchers);

        for (self.locals) |*local| local.deinit(gpa);

        gpa.free(self.locals);
    }

    pub fn getUser(self: *WorkStealingThreeDeque, index: usize) EquationFetcher {
        return self.work_stealing.getUser(index);
    }

    pub fn getUserStats(self: *WorkStealingThreeDeque, index: usize) Stats {
        return self.work_stealing.getUserStats(index);
    }

    pub fn getVmUser(self: *WorkStealingThreeDeque) EquationFetcher {
        return self.work_stealing.getVmUser();
    }
};

const Agent = Types.Agent;

fn testStorageAllocation(gpa: std.mem.Allocator) !void {
    var storage: WorkStealingThreeDeque = undefined;
    try storage.init(gpa, 4);
    defer storage.deinit(gpa);

    var agents: [2]Agent = undefined;
    const eq = Types.Equation{ .lhs = &agents[0], .rhs = &agents[1] };

    for (0..4) |index| {
        const user = storage.getUser(index);
        try user.push(eq);
        try user.pushUrgent(eq);
        try user.pushLazy(eq);
    }
}

test "work stealing releases partial allocations and populated queues" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        testStorageAllocation,
        .{},
    );
}

test "workers grow independent local queues concurrently" {
    const Writer = struct {
        user: EquationFetcher,
        agent: Agent = undefined,
        result: std.mem.Allocator.Error!void = {},

        fn run(self: *@This(), start: *std.Io.Event) void {
            start.waitUncancelable(std.testing.io);
            const eq = Types.Equation{ .lhs = &self.agent, .rhs = &self.agent };

            for (0..256) |_| {
                self.user.push(eq) catch |err| {
                    self.result = err;
                    return;
                };
            }
        }
    };

    const gpa = std.testing.allocator;
    var storage: WorkStealingThreeDeque = undefined;
    try storage.init(gpa, 2);
    defer storage.deinit(gpa);

    var first = Writer{ .user = storage.getUser(0) };
    var second = Writer{ .user = storage.getUser(1) };
    var start: std.Io.Event = .unset;
    const thread = try std.Thread.spawn(.{}, Writer.run, .{ &second, &start });
    start.set(std.testing.io);
    first.run(&start);
    thread.join();
    try first.result;
    try second.result;

    const agents = [_]*Agent{ &first.agent, &second.agent };

    for (storage.fetchers, agents) |queue, agent| {
        for (0..256) |_| {
            const eq = queue.fetch() orelse return error.MissingEquation;
            try std.testing.expectEqual(agent, eq.lhs);
        }

        try std.testing.expect(queue.fetch() == null);
    }
}

test "count successful publications and external fetch results per user" {
    if (!counters) {
        return;
    }

    inline for (.{ SharedThreeDeque, WorkStealingThreeDeque }) |Storage| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{},
        );
        const gpa = failing.allocator();
        var storage: Storage = undefined;
        try storage.init(gpa, 2);
        defer storage.deinit(gpa);

        var agents: [2]Agent = undefined;
        const eq = Equation{ .lhs = &agents[0], .rhs = &agents[1] };
        const owner = storage.getUser(0);

        try owner.push(eq);
        try storage.getUser(0).pushLazy(eq);

        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, owner.pushUrgent(eq));

        const peer = storage.getUser(1);
        try std.testing.expect(peer.fetch() != null);
        try std.testing.expect(peer.fetch() != null);
        try std.testing.expect(peer.fetch() == null);

        const owner_stats = storage.getUserStats(0);
        try std.testing.expectEqual(2, owner_stats.pushes.value);
        try std.testing.expectEqual(0, owner_stats.empty_pops.value);

        const peer_stats = storage.getUserStats(1);
        try std.testing.expectEqual(0, peer_stats.pushes.value);
        try std.testing.expectEqual(1, peer_stats.empty_pops.value);
        try std.testing.expectEqual(2, peer_stats.successful_pops.value);
    }
}
