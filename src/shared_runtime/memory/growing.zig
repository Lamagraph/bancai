const std = @import("std");
const Memory = @import("../memory.zig");

/// One owner can grow the heap without publishing blocks to other workers.
pub fn GrowingHeap(comptime T: type) type {
    return GrowingHeapWithSource(T, true);
}

/// All heaps using this source must belong to the same thread.
pub fn SingleThreadedGrowingHeap(comptime T: type) type {
    return GrowingHeapWithSource(T, false);
}

fn GrowingHeapWithSource(comptime T: type, comptime shared_source: bool) type {
    const Pool = Memory.WorkStealingHeap(T, .{
        .sharing = if (shared_source) .source else .none,
        .block_size = 64,
        .stealable_capacity = 0,
    });

    return struct {
        const Self = @This();
        pub const entry_size = Pool.entry_size;

        pool: Pool,

        pub fn initWithReserve(
            self: *Self,
            gpa: std.mem.Allocator,
            source: *Memory.MemorySource,
            config: Memory.Config,
            reserve: usize,
        ) !void {
            try self.pool.init(gpa, source, 1, config, reserve);
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.pool.deinit(gpa);
        }

        pub fn heap(self: *Self) Memory.Heap(T) {
            return self.pool.getUser(0);
        }
    };
}
