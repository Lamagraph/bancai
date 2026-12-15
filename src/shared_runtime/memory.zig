const std = @import("std");

const counters = @import("config").stats.counters;
const Counter = @import("metrics.zig").Counter;
const Types = @import("types.zig");

pub const BasicHeap = @import("memory/basic.zig").BasicHeap;
pub const LockedHeap = @import("memory/locked.zig").LockedHeap;
pub const ObjPool = @import("memory/objpool.zig").ObjPool;
const WorkStealing = @import("memory/work_stealing.zig");
pub const WorkStealingHeap = WorkStealing.WorkStealingHeap;
pub const WorkStealingOptions = WorkStealing.Options;

pub const HeapKind = enum { basic, objpool };

/// Sizes count entries per heap. Fixed-size heaps use only initial_heap_size.
pub const Config = struct {
    initial_heap_size: usize,
    max_heap_size: ?usize = null,
    region_size: usize,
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

pub const Stats = struct {
    allocations: Counter = .{},
    frees: Counter = .{},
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

/// Owns one base heap shared by the VM and all workers.
/// Initialize in place because LockedHeap borrows the storage.
pub fn SharedHeap(comptime T: type, comptime Storage: type) type {
    return struct {
        const Self = @This();

        storage: Storage,
        users: if (counters) []StatsUser else void,
        locked: LockedHeap(T),

        const StatsUser = struct {
            const vtable: Heap(T).VTable = .{
                .allocOne = allocOne,
                .freeOne = freeOne,
                .getUsage = getUsage,
                .getAgentStructure = null,
            };

            locked: *LockedHeap(T),
            stats: Stats align(std.atomic.cache_line) = .{},

            fn allocOne(ctx: *anyopaque) Heap(T).Error!*T {
                const self: *StatsUser = @ptrCast(@alignCast(ctx));
                const item = try self.locked.heap().allocOne();
                self.stats.allocations.increment();
                return item;
            }

            fn freeOne(ctx: *anyopaque, elem: *T) void {
                const self: *StatsUser = @ptrCast(@alignCast(ctx));
                self.locked.heap().freeOne(elem);
                self.stats.frees.increment();
            }

            fn getUsage(ctx: *anyopaque) Usage {
                const self: *StatsUser = @ptrCast(@alignCast(ctx));
                return self.locked.heap().getUsage();
            }
        };

        pub fn init(
            self: *Self,
            gpa: std.mem.Allocator,
            count: usize,
            config: Config,
        ) !void {
            if (count == 0) return error.InvalidSlotCount;

            self.storage = try .init(gpa, config.initial_heap_size);
            errdefer self.storage.deinit(gpa);
            self.locked = .init(self.storage.heap());

            if (counters) {
                self.users = try gpa.alloc(StatsUser, count);

                @memset(self.users, .{ .locked = &self.locked });
            }
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            if (counters) {
                gpa.free(self.users);
            }

            self.storage.deinit(gpa);
        }

        pub fn getUser(self: *Self, index: usize) Heap(T) {
            if (counters) {
                return .{ .ptr = &self.users[index], .vtable = &StatsUser.vtable };
            }

            return self.locked.heap();
        }

        pub fn getUserStats(self: *Self, index: usize) Stats {
            return self.users[index].stats;
        }

        pub fn getVmUser(self: *Self) Heap(T) {
            return self.getUser(0);
        }
    };
}

test "SharedHeap: the VM and all workers use the same heap" {
    const gpa = std.testing.allocator;

    inline for (.{ BasicHeap(u32), ObjPool(u32) }) |Storage| {
        var pool: SharedHeap(u32, Storage) = undefined;
        try pool.init(gpa, 2, .{ .initial_heap_size = 1, .region_size = 1 });
        defer pool.deinit(gpa);

        const vm = pool.getVmUser();
        const worker = pool.getUser(1);
        try std.testing.expectEqual(!counters, vm.ptr == worker.ptr);

        const item = try vm.allocOne();
        try std.testing.expectError(error.OutOfMemory, worker.allocOne());
        worker.freeOne(item);

        if (counters) {
            const vm_stats = pool.getUserStats(0);
            try std.testing.expectEqual(1, vm_stats.allocations.value);
            try std.testing.expectEqual(0, vm_stats.frees.value);

            const worker_stats = pool.getUserStats(1);
            try std.testing.expectEqual(0, worker_stats.allocations.value);
            try std.testing.expectEqual(1, worker_stats.frees.value);
        }

        const reused = try pool.getUser(0).allocOne();
        try std.testing.expectEqual(item, reused);
        vm.freeOne(reused);
    }
}

test {
    _ = .{ BasicHeap, LockedHeap, ObjPool, WorkStealingHeap };
    _ = @import("memory/private.zig");
    _ = @import("memory/global_pool.zig");
    _ = @import("memory/locked_stealable.zig");
}
