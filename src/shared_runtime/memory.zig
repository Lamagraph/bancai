const std = @import("std");

const Types = @import("types.zig");

pub const MemorySource = @import("memory/memory_source.zig");
pub const BasicHeap = @import("memory/basic.zig").BasicHeap;
pub const LockedHeap = @import("memory/locked.zig").LockedHeap;
pub const ObjPool = @import("memory/objpool.zig").ObjPool;
const WorkStealing = @import("memory/work_stealing.zig");
pub const WorkStealingHeap = WorkStealing.WorkStealingHeap;
pub const WorkStealingOptions = WorkStealing.Options;

pub const HeapKind = enum { basic, objpool };

pub const Config = struct {
    /// Initial entries in each heap. Fixed heaps keep this capacity.
    initial_heap_entries: usize,
    /// Combined byte limit for the entry arrays of both heaps.
    max_heap_size: ?usize = null,
    /// Work-stealing growth step. Defaults to the initial entry count.
    blocks_per_region: ?usize = null,
};

pub const max_agent_structure_ids = 1024;

pub const AgentCount = struct {
    id: Types.Agent.Id,
    cnt: usize,

    pub fn lessThan(_: void, a: AgentCount, b: AgentCount) bool {
        return a.cnt < b.cnt;
    }
};

pub const Usage = struct {
    used: usize,
    free: usize,
    peak: usize,

    pub fn debugPrint(self: Usage, typename: []const u8) void {
        std.debug.print("Heap({s}): used = {}, free = {}, peak = {}\n", .{
            typename,
            self.used,
            self.free,
            self.peak,
        });
    }
};

pub fn Heap(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Error = std.mem.Allocator.Error;

        ptr: *anyopaque,
        vtable: *const VTable,

        pub const VTable = struct {
            allocOne: *const fn (*anyopaque) Error!*T,
            freeOne: *const fn (*anyopaque, elem: *T) void,
            getUsage: ?*const fn (*anyopaque) Usage,
            getAgentStructure: ?*const fn (*anyopaque, []AgentCount) u32,
        };

        pub inline fn allocOne(self: Self) Error!*T {
            return self.vtable.allocOne(self.ptr);
        }

        pub inline fn freeOne(self: Self, elem: *T) void {
            self.vtable.freeOne(self.ptr, elem);
        }

        pub inline fn getUsage(self: Self) Usage {
            const usage = self.vtable.getUsage orelse
                @panic("Memory usage is unavailable for this heap");
            return usage(self.ptr);
        }

        /// Returns the number of different agents.
        pub inline fn getAgentStructure(self: Self, structure_data: []AgentCount) u32 {
            return self.vtable.getAgentStructure.?(self.ptr, structure_data);
        }
    };
}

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

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.inner_heap.deinit(gpa);
        }

        pub fn getUser(self: *Self, _: usize) Heap(T) {
            return self.locked.heap();
        }

        pub fn getVmUser(self: *Self) Heap(T) {
            return self.locked.heap();
        }
    };
}

test "SharedHeap: the VM and all workers use the same heap" {
    const gpa = std.testing.allocator;

    inline for (.{ BasicHeap(u32), ObjPool(u32) }) |InnerHeap| {
        var pool: SharedHeap(u32, InnerHeap) = undefined;
        try pool.init(gpa, 1);
        defer pool.deinit(gpa);

        const vm = pool.getVmUser();
        const worker = pool.getUser(1);
        try std.testing.expectEqual(vm.ptr, worker.ptr);

        const item = try vm.allocOne();
        try std.testing.expectError(error.OutOfMemory, worker.allocOne());
        worker.freeOne(item);

        const reused = try pool.getUser(0).allocOne();
        try std.testing.expectEqual(item, reused);
        vm.freeOne(reused);
    }
}

test {
    _ = .{ MemorySource, BasicHeap, LockedHeap, ObjPool, WorkStealingHeap };
    _ = @import("memory/private_cache.zig");
    _ = @import("memory/global_pool.zig");
    _ = @import("memory/stealable_cache.zig");
}
