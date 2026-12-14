//! Interface for fetching equations to the worker.
const std = @import("std");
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

/// One shared set of queues. Initialize in place because the lock borrows storage.
pub const LockedThreeDeque = struct {
    storage: ThreeDeque,
    locked: Locked,

    pub fn init(self: *LockedThreeDeque, gpa: std.mem.Allocator, _: usize) !void {
        self.initLocal(gpa);
    }

    fn initLocal(self: *LockedThreeDeque, gpa: std.mem.Allocator) void {
        self.storage = .init(gpa);
        self.locked = .init(self.storage.equationFetcher());
    }

    pub fn deinit(self: *LockedThreeDeque, _: std.mem.Allocator) void {
        self.storage.deinit();
    }

    pub fn getUser(self: *LockedThreeDeque, _: usize) EquationFetcher {
        return self.locked.equationFetcher();
    }

    pub fn getVmUser(self: *LockedThreeDeque) EquationFetcher {
        return self.locked.equationFetcher();
    }
};

/// One locked queue set per worker. Concurrent growth needs a thread-safe allocator.
pub const WorkStealingThreeDeque = struct {
    locals: []LockedThreeDeque,
    fetchers: []EquationFetcher,
    work_stealing: WorkStealing,

    pub fn init(self: *WorkStealingThreeDeque, gpa: std.mem.Allocator, count: usize) !void {
        const locals = try gpa.alloc(LockedThreeDeque, count);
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

    pub fn getVmUser(self: *WorkStealingThreeDeque) EquationFetcher {
        return self.work_stealing.getVmUser();
    }
};

const Agent = Types.Agent;
const PtrOrNum = Types.PtrOrNum;

fn testStorageAllocation(gpa: std.mem.Allocator) !void {
    var storage: WorkStealingThreeDeque = undefined;
    try storage.init(gpa, 4);
    defer storage.deinit(gpa);

    var agents: [2]Agent = undefined;
    const eq = Types.Equation{
        .lhs = PtrOrNum.fromPtr(&agents[0]),
        .rhs = PtrOrNum.fromPtr(&agents[1]),
    };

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
            const eq = Types.Equation{
                .lhs = PtrOrNum.fromPtr(&self.agent),
                .rhs = PtrOrNum.fromPtr(&self.agent),
            };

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
            try std.testing.expectEqual(agent, eq.lhs.asPtr());
        }

        try std.testing.expect(queue.fetch() == null);
    }
}
