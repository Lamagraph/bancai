//! Call initHeap in place because a ConcreteHeap(T) can borrow its own fields.
//! mainHeap and workerHeap return Memory.Heap(T) handles that borrow that heap.
//! Use the adapter's allocator for deinit, including on partial failure.
const Allocator = @import("std").mem.Allocator;
const BuildConfig = @import("config");
const Memory = @import("shared_runtime").Memory;
const MemorySource = Memory.MemorySource;

pub const Init = struct {
    gpa: Allocator,
    source: *MemorySource,
    memory: Memory.Config,
    worker_count: usize,
};

pub fn Single(comptime Base: type) type {
    return struct {
        pub const ConcreteHeap = Base.SingleHeap;
        pub const allocator = Base.allocator;
        pub const initHeap = Base.initHeap;

        pub fn mainHeap(comptime T: type, heap: *ConcreteHeap(T)) Memory.Heap(T) {
            return heap.heap();
        }

        pub fn workerHeap(
            comptime T: type,
            _: *ConcreteHeap(T),
            _: usize,
        ) Memory.Heap(T) {
            @panic("Single-threaded heaps have no workers");
        }
    };
}

pub fn Shared(comptime Base: type) type {
    return struct {
        pub const allocator = Base.sharedAllocator;
        pub const initHeap = Base.initShared;

        pub fn ConcreteHeap(comptime T: type) type {
            return Memory.SharedHeap(T, Base.ConcreteHeap(T));
        }

        pub fn mainHeap(comptime T: type, heap: *ConcreteHeap(T)) Memory.Heap(T) {
            return heap.getVmUser();
        }

        pub fn workerHeap(
            comptime T: type,
            heap: *ConcreteHeap(T),
            index: usize,
        ) Memory.Heap(T) {
            return heap.getUser(index);
        }
    };
}

pub const WorkStealing = struct {
    pub fn ConcreteHeap(comptime T: type) type {
        return Memory.WorkStealingHeap(T, .{
            .block_size = BuildConfig.block_size,
            .private_capacity = BuildConfig.private_capacity,
            .stealable_capacity = BuildConfig.stealable_capacity,
            .steal_attempts = BuildConfig.steal_attempts,
        });
    }

    pub fn allocator(gpa: Allocator, _: *MemorySource) Allocator {
        return gpa;
    }

    pub fn initHeap(
        comptime T: type,
        heap: *ConcreteHeap(T),
        args: Init,
        reserve: usize,
    ) !void {
        try heap.init(
            args.gpa,
            args.source,
            args.worker_count,
            args.memory,
            reserve,
        );
    }

    pub fn mainHeap(comptime T: type, heap: *ConcreteHeap(T)) Memory.Heap(T) {
        return heap.getVmUser();
    }

    pub fn workerHeap(
        comptime T: type,
        heap: *ConcreteHeap(T),
        index: usize,
    ) Memory.Heap(T) {
        return heap.getUser(index);
    }
};

pub const Basic = struct {
    const ConcreteHeap = Memory.BasicHeap;
    const SingleHeap = ConcreteHeap;

    fn allocator(_: Allocator, source: *MemorySource) Allocator {
        return source.allocator();
    }

    fn sharedAllocator(_: Allocator, source: *MemorySource) Allocator {
        return source.threadSafeAllocator();
    }

    fn initHeap(
        comptime T: type,
        heap: *ConcreteHeap(T),
        args: Init,
        reserve: usize,
    ) !void {
        heap.* = try .init(allocator(args.gpa, args.source), reserve);
    }

    fn initShared(
        comptime T: type,
        heap: *Memory.SharedHeap(T, ConcreteHeap(T)),
        args: Init,
        reserve: usize,
    ) !void {
        try heap.init(sharedAllocator(args.gpa, args.source), reserve);
    }
};

pub const ObjPool = struct {
    const ConcreteHeap = Memory.ObjPool;
    const SingleHeap = ConcreteHeap;

    fn allocator(_: Allocator, source: *MemorySource) Allocator {
        return source.allocator();
    }

    fn sharedAllocator(_: Allocator, source: *MemorySource) Allocator {
        return source.threadSafeAllocator();
    }

    fn initHeap(
        comptime T: type,
        heap: *ConcreteHeap(T),
        args: Init,
        reserve: usize,
    ) !void {
        heap.* = try .init(allocator(args.gpa, args.source), reserve);
    }

    fn initShared(
        comptime T: type,
        heap: *Memory.SharedHeap(T, ConcreteHeap(T)),
        args: Init,
        reserve: usize,
    ) !void {
        try heap.init(sharedAllocator(args.gpa, args.source), reserve);
    }
};

pub const Growing = struct {
    const ConcreteHeap = Memory.GrowingHeap;
    const SingleHeap = Memory.SingleThreadedGrowingHeap;
    const sharedAllocator = allocator;

    // Regions are charged directly to the source.
    fn allocator(gpa: Allocator, _: *MemorySource) Allocator {
        return gpa;
    }

    fn initHeap(
        comptime T: type,
        heap: *SingleHeap(T),
        args: Init,
        reserve: usize,
    ) !void {
        try heap.initWithReserve(args.gpa, args.source, args.memory, reserve);
    }

    fn initShared(
        comptime T: type,
        heap: *Memory.SharedHeap(T, ConcreteHeap(T)),
        args: Init,
        reserve: usize,
    ) !void {
        try heap.initWithReserve(args.gpa, args.source, args.memory, reserve);
    }
};
