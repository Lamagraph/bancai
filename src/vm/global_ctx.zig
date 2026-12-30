//! Heaps and equation fetcher shared by every core of the VM.
const std = @import("std");

const BuildConfig = @import("config");
const Runtime = @import("shared_runtime");
const Memory = Runtime.Memory;
const EquationFetcher = Runtime.EquationFetcher;
const Types = Runtime.Types;
const Agent = Types.Agent;
const AgentRef = Types.AgentRef;
const Name = Types.Name;
const EquationUnnormalized = Types.EquationUnnormalized;

const Core = @import("core.zig");
const Config = @import("config.zig").Config;
const Link = @import("link.zig");

const HeapMode = enum { single, shared, work_stealing };

/// GlobalCtx copies borrow the same two heaps and their memory source.
fn Heaps(comptime mode: HeapMode) type {
    const BaseHeap = switch (BuildConfig.heap) {
        .basic => Memory.BasicHeap,
        .objpool => Memory.ObjPool,
    };

    const work_stealing_options: Memory.WorkStealingOptions = .{
        .block_size = BuildConfig.block_size,
        .private_capacity = BuildConfig.private_capacity,
        .stealable_capacity = BuildConfig.stealable_capacity,
        .steal_attempts = BuildConfig.steal_attempts,
    };

    return struct {
        const Self = @This();

        source: Memory.MemorySource,
        agent_heap: Heap(Agent),
        name_heap: Heap(Name),

        fn Heap(comptime T: type) type {
            return switch (mode) {
                .single => BaseHeap(T),
                .shared => Memory.SharedHeap(T, BaseHeap(T)),
                .work_stealing => Memory.WorkStealingHeap(
                    T,
                    work_stealing_options,
                ),
            };
        }

        fn create(gpa: std.mem.Allocator, config: Config) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);

            self.source = .init(gpa, config.memory.max_heap_size);
            errdefer self.source.deinit();

            const capacity = config.memory.initial_heap_entries;

            switch (mode) {
                .single => try self.initSingleHeaps(capacity),
                .shared => try self.initSharedHeaps(capacity),
                .work_stealing => try self.initWorkStealingHeaps(gpa, config),
            }

            return self;
        }

        fn destroy(self: *Self, gpa: std.mem.Allocator) void {
            const allocator = switch (mode) {
                .single => self.source.allocator(),
                .shared => self.source.threadSafeAllocator(),
                .work_stealing => gpa,
            };

            self.name_heap.deinit(allocator);
            self.agent_heap.deinit(allocator);
            self.source.deinit();
            gpa.destroy(self);
        }

        fn initSingleHeaps(self: *Self, capacity: usize) !void {
            const allocator = self.source.allocator();

            self.agent_heap = try .init(allocator, capacity);
            errdefer self.agent_heap.deinit(allocator);

            self.name_heap = try .init(allocator, capacity);
        }

        fn initSharedHeaps(self: *Self, capacity: usize) !void {
            const allocator = self.source.threadSafeAllocator();

            try self.agent_heap.init(allocator, capacity);
            errdefer self.agent_heap.deinit(allocator);

            try self.name_heap.init(allocator, capacity);
        }

        fn initWorkStealingHeaps(
            self: *Self,
            gpa: std.mem.Allocator,
            config: Config,
        ) !void {
            const source = &self.source;
            const cores_num = config.cores_num;
            const memory = config.memory;
            const reserve = memory.initial_heap_entries;

            try self.agent_heap.init(gpa, source, cores_num, memory, reserve);
            errdefer self.agent_heap.deinit(gpa);

            try self.name_heap.init(gpa, source, cores_num, memory, reserve);
        }
    };
}

const HeapStorage = union(enum) {
    const Self = @This();
    const Single = Heaps(.single);
    const Multi = switch (BuildConfig.multi_heap) {
        .shared => Heaps(.shared),
        .work_stealing => Heaps(.work_stealing),
    };

    single: *Single,
    multi: *Multi,

    fn init(gpa: std.mem.Allocator, config: Config) !Self {
        return switch (config.getMode()) {
            .singleThread => .{ .single = try Single.create(gpa, config) },
            .multiThread => .{ .multi = try Multi.create(gpa, config) },
        };
    }

    fn deinit(self: Self, gpa: std.mem.Allocator) void {
        switch (self) {
            inline else => |heaps| heaps.destroy(gpa),
        }
    }

    fn getAgentHeap(self: Self) Memory.Heap(Agent) {
        return switch (self) {
            .single => |heaps| heaps.agent_heap.heap(),
            .multi => |heaps| heaps.agent_heap.getVmUser(),
        };
    }

    fn getNameHeap(self: Self) Memory.Heap(Name) {
        return switch (self) {
            .single => |heaps| heaps.name_heap.heap(),
            .multi => |heaps| heaps.name_heap.getVmUser(),
        };
    }
};

const SingleFetcher = EquationFetcher.ThreeDeque;
const MultiFetcher = switch (BuildConfig.fetcher) {
    .shared => EquationFetcher.SharedThreeDeque,
    .work_stealing => EquationFetcher.WorkStealingThreeDeque,
};

const FetcherStorage = union(enum) {
    const Self = @This();

    single: *SingleFetcher,
    multi: *MultiFetcher,

    fn init(gpa: std.mem.Allocator, config: Config) !Self {
        switch (config.getMode()) {
            .singleThread => {
                const single = try gpa.create(SingleFetcher);
                single.* = .init(gpa);
                return .{ .single = single };
            },

            .multiThread => {
                const multi = try gpa.create(MultiFetcher);
                errdefer gpa.destroy(multi);

                try multi.init(gpa, config.cores_num);
                return .{ .multi = multi };
            },
        }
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

    fn getVmUser(self: Self) EquationFetcher {
        return switch (self) {
            .single => |single| single.equationFetcher(.lifo),
            .multi => |multi| multi.getVmUser(),
        };
    }
};

pub const GlobalCtx = struct {
    heap_storage: HeapStorage,
    fetcher_storage: FetcherStorage,

    agent_heap: Memory.Heap(Agent),
    name_heap: Memory.Heap(Name),
    equation_fetcher: EquationFetcher,

    /// The VM lends both heap views to worker zero during reduction.
    vm_local_taken: bool = false,

    pub fn init(runtime: *Runtime, config: Config) !GlobalCtx {
        return initStorage(runtime.gpa, config);
    }

    fn initStorage(gpa: std.mem.Allocator, config: Config) !GlobalCtx {
        const heap_storage = try HeapStorage.init(gpa, config);
        errdefer heap_storage.deinit(gpa);

        const fetcher_storage = try FetcherStorage.init(gpa, config);

        return .{
            .heap_storage = heap_storage,
            .fetcher_storage = fetcher_storage,

            .agent_heap = heap_storage.getAgentHeap(),
            .name_heap = heap_storage.getNameHeap(),
            .equation_fetcher = fetcher_storage.getVmUser(),
        };
    }

    pub fn deinit(self: *GlobalCtx, gpa: std.mem.Allocator) void {
        self.fetcher_storage.deinit(gpa);
        self.heap_storage.deinit(gpa);
    }

    pub fn createLocalCtx(self: GlobalCtx, index: usize) Core.LocalCtx {
        const heaps = self.heap_storage.multi;
        return .{
            .agent_heap = heaps.agent_heap.getUser(index),
            .name_heap = heaps.name_heap.getUser(index),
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
        const AgentHeap = HeapStorage.Multi.Heap(Agent);
        const initial_entries = if (BuildConfig.multi_heap == .work_stealing)
            @max(64, 2 * AgentHeap.private_entries_limit + 8)
        else
            64;

        return .{
            .cores_num = 2,
            .memory = .{ .initial_heap_entries = initial_entries },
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
    const root_agent_ref = AgentRef.fromPtr(&root);
    var local: Agent = .{ .id = 1 };
    const local_agent_ref = AgentRef.fromPtr(&local);
    try ctx.pushNormalizedEquation(.{ .lhs = root_agent_ref, .rhs = local_agent_ref });
    try worker.push(.{ .lhs = local_agent_ref, .rhs = root_agent_ref });

    switch (BuildConfig.fetcher) {
        .shared => {
            try std.testing.expectEqual(root_agent_ref, worker.fetch().?.lhs);
            try std.testing.expectEqual(local_agent_ref, worker.fetch().?.lhs);
        },
        .work_stealing => {
            try std.testing.expectEqual(local_agent_ref, worker.fetch().?.lhs);
            try std.testing.expectEqual(root_agent_ref, worker.fetch().?.lhs);
        },
    }
    try std.testing.expect(worker.fetch() == null);
}

test "fixed heaps use only the initial capacity" {
    const gpa = std.testing.allocator;

    for (1..3) |count| {
        if (count > 1 and BuildConfig.multi_heap == .work_stealing) {
            continue;
        }

        const config = Config{
            .cores_num = count,
            .memory = .{
                .initial_heap_entries = 1,
                .blocks_per_region = 0,
            },
        };
        const storage = try HeapStorage.init(gpa, config);
        defer storage.deinit(gpa);

        const heap = storage.getAgentHeap();
        const agent = try heap.allocOne();
        try std.testing.expectError(error.OutOfMemory, heap.allocOne());
        heap.freeOne(agent);
    }
}

fn testStorageAllocation(gpa: std.mem.Allocator, config: Config) !void {
    var ctx = try GlobalCtx.initStorage(gpa, config);
    defer ctx.deinit(gpa);

    var agents: [2]Agent = undefined;
    try ctx.pushNormalizedEquation(.{
        .lhs = AgentRef.fromPtr(&agents[0]),
        .rhs = AgentRef.fromPtr(&agents[1]),
    });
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

// Measure the actual entry buffers independently of the source's accounting.
fn totalEntryBytes(agents: anytype, names: anytype) usize {
    return std.mem.sliceAsBytes(agents).len + std.mem.sliceAsBytes(names).len;
}

fn getInitialHeapBytes(gpa: std.mem.Allocator, config: Config) !usize {
    const storage = try HeapStorage.init(gpa, config);
    defer storage.deinit(gpa);

    return switch (storage) {
        .single => |heaps| totalEntryBytes(
            heaps.agent_heap.entries,
            heaps.name_heap.entries,
        ),
        .multi => |heaps| switch (BuildConfig.multi_heap) {
            .shared => totalEntryBytes(
                heaps.agent_heap.inner_heap.entries,
                heaps.name_heap.inner_heap.entries,
            ),
            .work_stealing => totalEntryBytes(
                heaps.agent_heap.global_pool.regions.items[0].entries,
                heaps.name_heap.global_pool.regions.items[0].entries,
            ),
        },
    };
}

test "GlobalCtx: the byte limit must cover both initial heaps together" {
    const gpa = std.testing.allocator;

    for (1..3) |count| {
        var config = GlobalCtx.testConfig();
        config.cores_num = count;

        const required = try getInitialHeapBytes(gpa, config);
        config.memory.max_heap_size = required;

        var ctx = try GlobalCtx.initStorage(gpa, config);
        defer ctx.deinit(gpa);

        // Only the second heap falls short.
        config.memory.max_heap_size = required - 1;
        try std.testing.expectError(
            error.OutOfMemory,
            GlobalCtx.initStorage(gpa, config),
        );
    }
}
