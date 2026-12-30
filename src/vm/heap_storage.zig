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
