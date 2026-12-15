//! Heaps and equation fetcher shared by every core of the VM.
const std = @import("std");

const BuildConfig = @import("config");
const Runtime = @import("shared_runtime");
const Memory = Runtime.Memory;
const EquationFetcher = Runtime.EquationFetcher;
const Types = Runtime.Types;
const Agent = Types.Agent;
const Name = Types.Name;
const EquationUnnormalized = Types.EquationUnnormalized;

const Core = @import("core.zig");
const Config = @import("config.zig").Config;
const Link = @import("link.zig");

fn BaseHeap(comptime T: type) type {
    return switch (BuildConfig.heap) {
        .basic => Memory.BasicHeap(T),
        .objpool => Memory.ObjPool(T),
    };
}

const work_stealing_options: Memory.WorkStealingOptions = .{
    .block_size = BuildConfig.block_size,
    .private_capacity = BuildConfig.private_capacity,
    .stealable_capacity = BuildConfig.stealable_capacity,
    .steal_attempts = BuildConfig.steal_attempts,
};

fn MultiHeap(comptime T: type) type {
    return switch (BuildConfig.multi_heap) {
        .shared => Memory.SharedHeap(T, BaseHeap(T)),
        .work_stealing => Memory.WorkStealingHeap(T, work_stealing_options),
    };
}

/// Keep the owners at stable addresses while GlobalCtx copies borrow their views.
fn HeapStorage(comptime T: type) type {
    return union(enum) {
        const Self = @This();

        single: *BaseHeap(T),
        multi: *MultiHeap(T),

        fn init(gpa: std.mem.Allocator, config: Config) !Self {
            if (config.getMode() == .singleThread) {
                const single = try gpa.create(BaseHeap(T));
                errdefer gpa.destroy(single);

                single.* = try .init(gpa, config.memory.initial_heap_size);
                return .{ .single = single };
            }

            const multi = try gpa.create(MultiHeap(T));
            errdefer gpa.destroy(multi);

            try multi.init(gpa, config.cores_num, config.memory);
            return .{ .multi = multi };
        }

        fn deinit(self: Self, gpa: std.mem.Allocator) void {
            switch (self) {
                inline else => |storage| {
                    storage.deinit(gpa);
                    gpa.destroy(storage);
                },
            }
        }

        pub fn getUserStats(self: Self, index: usize) Memory.Stats {
            return switch (self) {
                .single => |single| single.stats,
                .multi => |multi| multi.getUserStats(index),
            };
        }

        fn getVmUser(self: Self) Memory.Heap(T) {
            return switch (self) {
                .single => |single| single.heap(),
                .multi => |multi| multi.getVmUser(),
            };
        }
    };
}

const SingleFetcher = EquationFetcher.SingleThreeDeque;
const MultiFetcher = switch (BuildConfig.fetcher) {
    .shared => EquationFetcher.SharedThreeDeque,
    .work_stealing => EquationFetcher.WorkStealingThreeDeque,
};

const FetcherStorage = union(enum) {
    const Self = @This();

    single: *SingleFetcher,
    multi: *MultiFetcher,

    fn init(gpa: std.mem.Allocator, config: Config) !Self {
        if (config.getMode() == .singleThread) {
            const single = try gpa.create(SingleFetcher);
            single.init(gpa);
            return .{ .single = single };
        }

        const multi = try gpa.create(MultiFetcher);
        errdefer gpa.destroy(multi);

        try multi.init(gpa, config.cores_num);
        return .{ .multi = multi };
    }

    fn deinit(self: Self, gpa: std.mem.Allocator) void {
        switch (self) {
            .single => |single| {
                single.deinit();
                gpa.destroy(single);
            },
            .multi => |multi| {
                multi.deinit(gpa);
                gpa.destroy(multi);
            },
        }
    }

    pub fn getUserStats(self: Self, index: usize) EquationFetcher.Stats {
        return switch (self) {
            inline else => |storage| storage.getUserStats(index),
        };
    }

    fn getVmUser(self: Self) EquationFetcher {
        return switch (self) {
            inline else => |storage| storage.getVmUser(),
        };
    }
};

pub const GlobalCtx = struct {
    agent_storage: HeapStorage(Agent),
    name_storage: HeapStorage(Name),
    fetcher_storage: FetcherStorage,

    agent_heap: Memory.Heap(Agent),
    name_heap: Memory.Heap(Name),
    equation_fetcher: EquationFetcher,

    /// The VM lends both heap views to worker zero during reduction.
    vm_local_taken: bool = false,

    pub fn init(runtime: *Runtime, config: Config) !GlobalCtx {
        const gpa = runtime.gpa;
        const agent_storage = try HeapStorage(Agent).init(gpa, config);
        errdefer agent_storage.deinit(gpa);

        const name_storage = try HeapStorage(Name).init(gpa, config);
        errdefer name_storage.deinit(gpa);

        const fetcher_storage = try FetcherStorage.init(gpa, config);

        return .{
            .agent_storage = agent_storage,
            .name_storage = name_storage,
            .fetcher_storage = fetcher_storage,

            .agent_heap = agent_storage.getVmUser(),
            .name_heap = name_storage.getVmUser(),
            .equation_fetcher = fetcher_storage.getVmUser(),
        };
    }

    pub fn deinit(self: *GlobalCtx, gpa: std.mem.Allocator) void {
        self.fetcher_storage.deinit(gpa);
        self.name_storage.deinit(gpa);
        self.agent_storage.deinit(gpa);
    }

    pub fn createLocalCtx(self: GlobalCtx, index: usize) Core.LocalCtx {
        return .{
            .agent_heap = self.agent_storage.multi.getUser(index),
            .name_heap = self.name_storage.multi.getUser(index),
            .equation_fetcher = self.fetcher_storage.multi.getUser(index),
        };
    }

    pub fn createVmLocalCtx(self: *GlobalCtx) !Core.LocalCtx {
        if (self.vm_local_taken) {
            return error.AccessDenied;
        }

        self.vm_local_taken = true;
        return .{
            .agent_heap = self.agent_heap,
            .name_heap = self.name_heap,
            .equation_fetcher = self.equation_fetcher,
        };
    }

    pub fn destroyLocalCtx(
        self: GlobalCtx,
        local_ctx: Core.LocalCtx,
        gpa: std.mem.Allocator,
    ) void {
        _ = self;
        _ = local_ctx;
        _ = gpa;
    }

    pub fn balanceEquations(self: *GlobalCtx) void {
        _ = self;
        // TODO:(kogora) equation balancer should be implemented as a part (and responsibility)
        // of the concrete fetcher, but it should provide an endpoint for vm-using. The function
        // is a wrapper above that endpoint.
    }

    pub fn pushEquation(self: GlobalCtx, eq: EquationUnnormalized) !void {
        try Link.pushEquation(self.name_heap, self.equation_fetcher, eq);
    }

    pub fn pushNormalizedEquation(self: GlobalCtx, eq: Types.Equation) !void {
        try self.equation_fetcher.push(eq);
    }

    pub fn pushUrgentEquation(self: GlobalCtx, eq: EquationUnnormalized) !void {
        try Link.pushUrgentEquation(self.name_heap, self.equation_fetcher, eq);
    }

    /// Allow the test VM to create root equations without growing the heap.
    pub fn testConfig() Config {
        const size = if (BuildConfig.multi_heap == .work_stealing)
            @max(64, 2 * MultiHeap(Agent).private_entries_limit + 8)
        else
            64;

        return .{
            .cores_num = 2,
            .memory = .{ .initial_heap_size = size, .region_size = size },
        };
    }
};

test "multithreaded fetch order follows the selected build option" {
    const gpa = std.testing.allocator;
    var runtime = try Runtime.init(gpa, gpa, .{
        .path = "test.in",
        .contents = "",
        .tokens = &.{},
    });
    defer runtime.deinit();

    var ctx = try GlobalCtx.init(&runtime, GlobalCtx.testConfig());
    defer ctx.deinit(gpa);

    const worker = ctx.createLocalCtx(1).equation_fetcher;
    var root: Agent = .{ .id = 0 };
    var local: Agent = .{ .id = 1 };
    try ctx.pushNormalizedEquation(.{ .lhs = &root, .rhs = &local });
    try worker.push(.{ .lhs = &local, .rhs = &root });

    switch (BuildConfig.fetcher) {
        .shared => {
            try std.testing.expectEqual(&root, worker.fetch().?.lhs);
            try std.testing.expectEqual(&local, worker.fetch().?.lhs);
        },
        .work_stealing => {
            try std.testing.expectEqual(&local, worker.fetch().?.lhs);
            try std.testing.expectEqual(&root, worker.fetch().?.lhs);
        },
    }
    try std.testing.expect(worker.fetch() == null);
}

test "fixed heaps use only the initial capacity" {
    const gpa = std.testing.allocator;

    for (1..3) |count| {
        if (count > 1 and BuildConfig.multi_heap == .work_stealing) continue;

        const storage = try HeapStorage(Agent).init(gpa, .{
            .cores_num = count,
            .memory = .{
                .initial_heap_size = 1,
                .max_heap_size = 0,
                .region_size = 0,
            },
        });
        defer storage.deinit(gpa);

        const heap = storage.getVmUser();
        const agent = try heap.allocOne();
        try std.testing.expectError(error.OutOfMemory, heap.allocOne());
        heap.freeOne(agent);

        if (BuildConfig.stats.counters) {
            const stats = storage.getUserStats(0);
            try std.testing.expectEqual(1, stats.allocations.value);
            try std.testing.expectEqual(1, stats.frees.value);
        }
    }
}

fn testStorageAllocation(gpa: std.mem.Allocator, config: Config) !void {
    const name_storage = try HeapStorage(Name).init(gpa, config);
    defer name_storage.deinit(gpa);

    const fetcher_storage = try FetcherStorage.init(gpa, config);
    defer fetcher_storage.deinit(gpa);

    var agents: [2]Agent = undefined;
    const fetcher = fetcher_storage.getVmUser();
    try fetcher.push(.{ .lhs = &agents[0], .rhs = &agents[1] });

    if (BuildConfig.stats.counters and config.getMode() == .singleThread) {
        try std.testing.expect(fetcher.fetch() != null);
        const stats = fetcher_storage.getUserStats(0);
        try std.testing.expectEqual(1, stats.pushes.value);
        try std.testing.expectEqual(1, stats.successful_pops.value);
    }
}

test "heap and fetcher storage release partial allocations in both execution modes" {
    var config = GlobalCtx.testConfig();

    for (1..3) |count| {
        config.cores_num = count;
        try std.testing.checkAllAllocationFailures(
            std.testing.allocator,
            testStorageAllocation,
            .{config},
        );
    }
}
