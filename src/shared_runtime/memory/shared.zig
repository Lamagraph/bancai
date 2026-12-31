const std = @import("std");
const Memory = @import("../memory.zig");
const LockedHeap = @import("locked.zig").LockedHeap;

/// Owns one heap shared by the VM and all workers.
/// Initialize in place because LockedHeap borrows the inner heap.
pub fn SharedHeap(comptime T: type, comptime InnerHeap: type) type {
    return struct {
        const Self = @This();

        inner_heap: InnerHeap,
        locked: LockedHeap(T),

        pub fn init(
            self: *Self,
            gpa: std.mem.Allocator,
            capacity: usize,
        ) !void {
            self.inner_heap = try .init(gpa, capacity);
            self.locked = .init(self.inner_heap.heap());
        }

        pub fn initWithReserve(
            self: *Self,
            gpa: std.mem.Allocator,
            source: *Memory.MemorySource,
            config: Memory.Config,
            reserve: usize,
        ) !void {
            try self.inner_heap.initWithReserve(gpa, source, config, reserve);
            self.locked = .init(self.inner_heap.heap());
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.inner_heap.deinit(gpa);
        }

        pub fn getUser(self: *Self, _: usize) Memory.Heap(T) {
            return self.locked.heap();
        }

        pub fn getVmUser(self: *Self) Memory.Heap(T) {
            return self.locked.heap();
        }
    };
}

test "SharedHeap: the VM and all workers use the same heap" {
    const gpa = std.testing.allocator;

    inline for (.{ Memory.BasicHeap(u32), Memory.ObjPool(u32) }) |InnerHeap| {
        var pool: SharedHeap(u32, InnerHeap) = undefined;
        try pool.init(gpa, 1);
        defer pool.deinit(gpa);

        const vm = pool.getVmUser();
        const worker = pool.getUser(1);

        const item = try vm.allocOne();
        try std.testing.expectError(error.OutOfMemory, worker.allocOne());
        worker.freeOne(item);

        const reused = try pool.getUser(0).allocOne();
        try std.testing.expectEqual(item, reused);
        vm.freeOne(reused);
    }
}
