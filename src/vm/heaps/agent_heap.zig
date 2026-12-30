//! Pool owns one heap per port capacity. Each core borrows an AgentHeap.
//! Allocation starts with the smallest fitting class. With `.any_fit`, it
//! can continue in larger classes. Free each entry in its original class.
const std = @import("std");
const BuildConfig = @import("config");
const Runtime = @import("shared_runtime");
const Profiler = @import("profiler");
const Memory = Runtime.Memory;
const Types = Runtime.Types;
const Agent = Types.Agent;
const Adapters = @import("heap_adapter.zig");

pub const AllocationPolicy = enum { best_fit_only, any_fit };
pub const ReservePolicy = enum { even, weighted };

pub const PoolConfig = struct {
    allocation_policy: AllocationPolicy,
    reserve_policy: ReservePolicy,
};

const class_count = BuildConfig.agent_classes;

// Default classes with -m 7
//
// Class index                             0  1  2  3   4
// capacities (ports per entry)            2  4  6  8  10
// Reserves (initial entries), .even       1  1  1  2   2
// Reserves (initial entries), .weighted   5  1  1  0   0
const Reserves = [class_count]usize;

/// Evenly spaced port capacities, rounded up at compile time.
pub const capacities = blk: {
    var result: [class_count]usize = undefined;

    for (&result, 1..) |*capacity, i| {
        capacity.* = (i * Types.max_ports + class_count - 1) / class_count;
    }

    break :blk result;
};

fn evenReserves(total: usize) Reserves {
    var reserves: Reserves = @splat(total / class_count);
    const extra = total % class_count;

    // Larger classes can serve smaller agents too.
    for (reserves[class_count - extra ..]) |*reserve| {
        reserve.* += 1;
    }

    return reserves;
}

fn inverseCapacityWeights() struct { [BuildConfig.initial_agent_classes]usize, usize } {
    const count = BuildConfig.initial_agent_classes;

    // Scale reciprocals so their sum fits in usize even for one-port classes.
    const scale = std.math.maxInt(usize) / count;
    var weights: [count]usize = undefined;
    var sum: usize = 0;

    for (&weights, capacities[0..count]) |*weight, capacity| {
        weight.* = scale / capacity;
        sum += weight.*;
    }

    return .{ weights, sum };
}

fn weightedReserves(total: usize) Reserves {
    const weights, const weight_sum = comptime inverseCapacityWeights();
    var reserves: Reserves = @splat(0);
    reserves[0] = total;

    // The smallest class keeps all rounding leftovers.
    for (weights[1..], 1..) |weight, class| {
        const numerator = std.math.mulWide(usize, total, weight);
        reserves[class] = @intCast(numerator / weight_sum);
        reserves[0] -= reserves[class];
    }

    return reserves;
}

// Each capacity has a distinct type for both owners and borrowed handles.
fn ClassHeaps(comptime Heap: fn (comptime type) type) type {
    var types: [class_count]type = undefined;

    for (capacities, 0..) |capacity, i| {
        types[i] = Heap(Agent.WithPortCapacity(capacity));
    }

    return @Tuple(&types);
}

pub const AgentHeap = struct {
    by_class: ClassHeaps(Memory.Heap),
    allocation_policy: AllocationPolicy,
    profiled_heap: if (Profiler.profile_agent_counts) ?Profiler.ProfiledHeap else void,

    pub fn allocOne(
        self: *const AgentHeap,
        id: Agent.Id,
        arities: *const Runtime.ArityMap,
    ) std.mem.Allocator.Error!*Agent {
        const min_capacity = if (class_count == 1) 0 else arities.arityOf(id);

        inline for (self.by_class, capacities) |heap, capacity| next_class: {
            if (min_capacity <= capacity) {
                const item = heap.allocOne() catch switch (self.allocation_policy) {
                    .best_fit_only => return error.OutOfMemory,
                    .any_fit => break :next_class,
                };
                return item.initAgent(id);
            }
        }

        return error.OutOfMemory;
    }

    pub fn freeOne(self: *const AgentHeap, agent: *Agent) void {
        const owner_capacity = agent.portCapacity();

        inline for (self.by_class, capacities) |heap, capacity| {
            if (capacity == owner_capacity) {
                heap.freeOne(@fieldParentPtr("agent", agent));
                break;
            }
        } else unreachable;
    }

    pub fn profiledHeap(self: *const AgentHeap) ?Profiler.ProfiledHeap {
        return if (Profiler.profile_agent_counts) self.profiled_heap else null;
    }

    pub fn getUsage(self: *const AgentHeap) Memory.Usage {
        // The build only enables memory usage reporting with one agent class.
        return self.by_class[0].getUsage();
    }
};

pub fn Pool(comptime Adapter: type, comptime config: PoolConfig) type {
    return struct {
        const Self = @This();

        class_heaps: ClassHeaps(Adapter.ConcreteHeap),
        worker_heaps: []AgentHeap,
        main_heap: AgentHeap,

        pub fn init(self: *Self, args: Adapters.Init) !void {
            const total = args.memory.initial_heap_entries;
            const reserves = switch (config.reserve_policy) {
                .even => evenReserves(total),
                .weighted => weightedReserves(total),
            };

            const alloc = Adapter.allocator(args.gpa, args.source);

            inline for (capacities, reserves, 0..) |capacity, reserve, class| {
                const T = Agent.WithPortCapacity(capacity);
                const class_heap = &self.class_heaps[class];
                errdefer self.deinitPrefix(alloc, class);
                try Adapter.initHeap(T, class_heap, args, reserve);
            }

            errdefer self.deinitPrefix(alloc, class_count);
            try self.initCoreHeaps(args);
        }

        fn initCoreHeaps(self: *Self, args: Adapters.Init) !void {
            self.worker_heaps = try args.gpa.alloc(AgentHeap, args.worker_count);
            self.initCoreHeap(&self.main_heap);

            for (self.worker_heaps) |*worker| self.initCoreHeap(worker);

            inline for (&self.class_heaps, capacities, 0..) |*heap, capacity, class| {
                const T = Agent.WithPortCapacity(capacity);
                self.main_heap.by_class[class] = Adapter.mainHeap(T, heap);

                for (self.worker_heaps, 0..) |*worker, index| {
                    worker.by_class[class] = Adapter.workerHeap(T, heap, index);
                }
            }
        }

        fn initCoreHeap(self: *const Self, agent_heap: *AgentHeap) void {
            agent_heap.allocation_policy = config.allocation_policy;

            if (Profiler.profile_agent_counts) {
                const heap = &self.class_heaps[0];
                agent_heap.profiled_heap = if (@TypeOf(heap) == Profiler.ProfiledHeap)
                    heap
                else
                    null;
            }
        }

        pub fn deinit(
            self: *Self,
            gpa: std.mem.Allocator,
            source: *Memory.MemorySource,
        ) void {
            gpa.free(self.worker_heaps);
            self.deinitPrefix(Adapter.allocator(gpa, source), class_count);
        }

        fn deinitPrefix(self: *Self, allocator: std.mem.Allocator, count: usize) void {
            inline for (&self.class_heaps, 0..) |*class_heap, class| {
                if (class >= count) break;

                class_heap.deinit(allocator);
            }
        }

        pub fn mainHeap(self: *const Self) *const AgentHeap {
            return &self.main_heap;
        }

        pub fn workerHeap(self: *const Self, index: usize) *const AgentHeap {
            return &self.worker_heaps[index];
        }
    };
}
