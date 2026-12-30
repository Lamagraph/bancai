//! Agent and name heaps share a memory source at a stable address.
const std = @import("std");

const BuildConfig = @import("config");
const Runtime = @import("shared_runtime");
const Memory = Runtime.Memory;
const Name = Runtime.Types.Name;
const Config = @import("config.zig").Config;

const Adapters = @import("heaps/heap_adapter.zig");
const AgentHeaps = @import("heaps/agent_heap.zig");
pub const AgentHeap = AgentHeaps.AgentHeap;

/// Both heaps are borrowed from the same storage for one core.
pub const HeapCtx = struct {
    agent_heap: *const AgentHeap,
    name_heap: Memory.Heap(Name),
};

const even_any_fit: AgentHeaps.PoolConfig = .{
    .allocation_policy = .any_fit,
    .reserve_policy = .even,
};

const weighted_best_fit_only: AgentHeaps.PoolConfig = .{
    .allocation_policy = .best_fit_only,
    .reserve_policy = .weighted,
};

fn BaseHeaps(comptime Adapt: fn (comptime type) type) type {
    return switch (BuildConfig.heap) {
        .basic => Heaps(Adapt(Adapters.Basic), even_any_fit),
        .objpool => Heaps(Adapt(Adapters.ObjPool), even_any_fit),
        .growing => Heaps(Adapt(Adapters.Growing), weighted_best_fit_only),
    };
}

const WorkStealingHeaps = Heaps(Adapters.WorkStealing, weighted_best_fit_only);

pub const HeapStorage = union(enum) {
    const Self = @This();
    const Single = BaseHeaps(Adapters.Single);
    const Multi = switch (BuildConfig.multi_heap) {
        .shared => BaseHeaps(Adapters.Shared),
        .work_stealing => WorkStealingHeaps,
    };

    single: *Single,
    multi: *Multi,

    pub fn init(gpa: std.mem.Allocator, config: Config) !Self {
        return switch (config.getMode()) {
            .singleThread => .{ .single = try Single.create(gpa, 0, config.memory) },
            .multiThread => .{
                .multi = try Multi.create(gpa, config.cores_num, config.memory),
            },
        };
    }

    pub fn deinit(self: Self, gpa: std.mem.Allocator) void {
        switch (self) {
            inline else => |heaps| heaps.destroy(gpa),
        }
    }

    pub fn mainHeapCtx(self: Self) HeapCtx {
        return switch (self) {
            inline else => |heaps| heaps.mainHeapCtx(),
        };
    }

    pub fn workerHeapCtx(self: Self, index: usize) HeapCtx {
        return switch (self) {
            inline else => |heaps| heaps.workerHeapCtx(index),
        };
    }
};

/// GlobalCtx copies borrow the same heaps and their memory source.
fn Heaps(comptime Adapter: type, comptime agent_config: AgentHeaps.PoolConfig) type {
    return struct {
        const Self = @This();

        source: Memory.MemorySource,
        agent_pool: AgentHeaps.Pool(Adapter, agent_config),
        name_heap: Adapter.ConcreteHeap(Name),

        fn mainHeapCtx(self: *Self) HeapCtx {
            return .{
                .agent_heap = self.agent_pool.mainHeap(),
                .name_heap = Adapter.mainHeap(Name, &self.name_heap),
            };
        }

        fn workerHeapCtx(self: *Self, index: usize) HeapCtx {
            const names = Adapter.workerHeap(Name, &self.name_heap, index);

            return .{
                .agent_heap = self.agent_pool.workerHeap(index),
                .name_heap = names,
            };
        }

        fn create(
            gpa: std.mem.Allocator,
            worker_count: usize,
            memory: Memory.Config,
        ) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);

            self.source = .init(gpa, memory.max_heap_size);
            errdefer self.source.deinit();

            const args: Adapters.Init = .{
                .gpa = gpa,
                .source = &self.source,
                .memory = memory,
                .worker_count = worker_count,
            };

            const name_reserve = memory.initial_heap_entries;
            try Adapter.initHeap(Name, &self.name_heap, args, name_reserve);
            errdefer self.name_heap.deinit(Adapter.allocator(gpa, &self.source));

            try self.agent_pool.init(args);

            return self;
        }

        fn destroy(self: *Self, gpa: std.mem.Allocator) void {
            self.agent_pool.deinit(gpa, &self.source);
            self.name_heap.deinit(Adapter.allocator(gpa, &self.source));
            self.source.deinit();
            gpa.destroy(self);
        }
    };
}

const Types = Runtime.Types;
const Agent = Types.Agent;
const capacities = AgentHeaps.capacities;
const Builtin = @import("builtin.zig");
const testing = std.testing;

const smallest_id = Builtin.BuiltinNameMap.get("Tuple1").?;
const largest_id = Builtin.user_agent_id_start;

test "each arity uses the smallest capacity that fits" {
    const gpa = testing.allocator;
    var arities = try Runtime.ArityMap.init(gpa);
    defer arities.deinit();

    const heaps = try WorkStealingHeaps.create(gpa, 1, .{
        .initial_heap_entries = 1,
    });
    defer heaps.destroy(gpa);
    const agents = heaps.mainHeapCtx().agent_heap;

    var first: usize = 0;

    for (capacities) |capacity| {
        for (first..capacity + 1) |arity| {
            const id: Agent.Id = @intCast(Builtin.user_agent_id_start + arity);
            _ = try arities.get(id, arity);
            const agent = try agents.allocOne(id, &arities);
            defer agents.freeOne(agent);

            try testing.expectEqual(capacity, agent.portCapacity());
        }

        first = capacity + 1;
    }

    try testing.expectEqual(Types.max_ports + 1, first);
}

test "one reserved agent and name must fit the shared byte budget" {
    const gpa = testing.allocator;
    const Heap = Adapters.WorkStealing.ConcreteHeap;
    const Small = Agent.WithPortCapacity(capacities[0]);
    const required = Heap(Small).entry_size + Heap(Name).entry_size;
    var config = Memory.Config{
        .initial_heap_entries = 1,
        .max_heap_size = required - 1,
    };

    try testing.expectError(
        error.OutOfMemory,
        WorkStealingHeaps.create(gpa, 2, config),
    );

    config.max_heap_size = required;
    const heaps = try WorkStealingHeaps.create(gpa, 2, config);
    defer heaps.destroy(gpa);

    const names = heaps.workerHeapCtx(1).name_heap;
    const name = try names.allocOne();
    defer names.freeOne(name);
    try testing.expectError(error.OutOfMemory, names.allocOne());
}

test "a fixed heap returns a borrowed entry to its larger class" {
    if (BuildConfig.heap == .growing or capacities.len == 1) return error.SkipZigTest;

    const gpa = testing.allocator;
    var arities = try Runtime.ArityMap.init(gpa);
    defer arities.deinit();
    _ = try arities.get(largest_id, Types.max_ports);

    const storage = try HeapStorage.init(gpa, .{
        .cores_num = 1,
        .memory = .{ .initial_heap_entries = 1 },
    });
    defer storage.deinit(gpa);
    const agents = storage.mainHeapCtx().agent_heap;

    const small = try agents.allocOne(smallest_id, &arities);
    try testing.expectError(error.OutOfMemory, agents.allocOne(smallest_id, &arities));
    agents.freeOne(small);

    const large = try agents.allocOne(largest_id, &arities);
    defer agents.freeOne(large);
}

test "a freed agent stays in its own class and shares the budget with names" {
    if (capacities.len == 1) return error.SkipZigTest;

    const gpa = testing.allocator;
    var arities = try Runtime.ArityMap.init(gpa);
    defer arities.deinit();
    _ = try arities.get(largest_id, Types.max_ports);

    const Heap = Adapters.WorkStealing.ConcreteHeap;
    const Large = Agent.WithPortCapacity(Types.max_ports);
    const heaps = try WorkStealingHeaps.create(gpa, 2, .{
        .initial_heap_entries = 0,
        .blocks_per_region = 1,
        .max_heap_size = Heap(Large).entry_size + Heap(Name).entry_size,
    });
    defer heaps.destroy(gpa);
    const owner = heaps.workerHeapCtx(0);
    const peer = heaps.workerHeapCtx(1);
    const large = try owner.agent_heap.allocOne(largest_id, &arities);
    peer.agent_heap.freeOne(large);

    const name = try peer.name_heap.allocOne();
    defer peer.name_heap.freeOne(name);
    try testing.expectError(error.OutOfMemory, peer.name_heap.allocOne());
    try testing.expectError(
        error.OutOfMemory,
        peer.agent_heap.allocOne(smallest_id, &arities),
    );

    const reused = try peer.agent_heap.allocOne(largest_id, &arities);
    defer peer.agent_heap.freeOne(reused);
}
