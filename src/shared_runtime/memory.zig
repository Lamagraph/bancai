const std = @import("std");

pub const MemorySource = @import("memory/memory_source.zig");
pub const BasicHeap = @import("memory/basic.zig").BasicHeap;
pub const ObjPool = @import("memory/objpool.zig").ObjPool;

const Growing = @import("memory/growing.zig");
pub const GrowingHeap = Growing.GrowingHeap;
pub const SingleThreadedGrowingHeap = Growing.SingleThreadedGrowingHeap;

pub const SharedHeap = @import("memory/shared.zig").SharedHeap;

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
    };
}

test {
    _ = .{ MemorySource, BasicHeap, ObjPool, GrowingHeap, SharedHeap, WorkStealingHeap };
}
