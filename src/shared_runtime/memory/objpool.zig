const std = @import("std");

const Memory = @import("../memory.zig");
const Heap = Memory.Heap;
const Usage = Memory.Usage;
const BuildConfig = @import("config");

pub fn ObjPool(comptime T: type) type {
    return struct {
        const Self = @This();
        const Entry = @import("entry.zig").Entry(T);

        entries: []Entry,
        capacity: usize,
        free_list: ?*Entry,
        free_count: usize,

        peak: if (BuildConfig.debug_printing.print_memory_usage) usize else void,

        /// Pass the same allocator to deinit.
        pub fn init(gpa: std.mem.Allocator, capacity: usize) !Self {
            const entries = try gpa.alloc(Entry, capacity);
            Entry.initList(entries);

            return .{
                .entries = entries,
                .capacity = capacity,
                .free_list = if (entries.len == 0) null else &entries[0],
                .free_count = capacity,
                .peak = if (BuildConfig.debug_printing.print_memory_usage) 0 else {},
            };
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.free(self.entries);
        }

        const vtable: Heap(T).VTable = .{
            .allocOne = allocOne,
            .freeOne = freeOne,
            .getUsage = getUsage,
            .getAgentStructure = null,
        };

        pub fn heap(self: *Self) Heap(T) {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn allocOne(ctx: *anyopaque) !*T {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const entry = self.free_list orelse return error.OutOfMemory;
            self.free_list = entry.next;
            self.free_count -= 1;

            if (BuildConfig.debug_printing.print_memory_usage) {
                const used = self.capacity - self.free_count;
                self.peak = @max(self.peak, used);
            }

            return entry.claimValue();
        }

        fn freeOne(ctx: *anyopaque, elem: *T) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const entry = Entry.fromValue(elem);

            entry.* = .{ .next = self.free_list };
            self.free_list = entry;
            self.free_count += 1;
        }

        fn getUsage(ctx: *anyopaque) Usage {
            if (BuildConfig.debug_printing.print_memory_usage) {
                const self: *Self = @ptrCast(@alignCast(ctx));
                defer self.peak = self.capacity - self.free_count;

                return .{
                    .free = self.free_count,
                    .used = self.capacity - self.free_count,
                    .peak = self.peak,
                };
            } else {
                unreachable;
            }
        }
    };
}

test "ObjPool: reuse a freed entry without disturbing a live one" {
    const gpa = std.testing.allocator;
    var pool = try ObjPool(u64).init(gpa, 2);
    defer pool.deinit(gpa);
    const heap = pool.heap();

    const first = try heap.allocOne();
    defer heap.freeOne(first);
    first.* = 42;

    const second = try heap.allocOne();
    try std.testing.expect(first != second);
    try std.testing.expectError(error.OutOfMemory, heap.allocOne());
    heap.freeOne(second);

    const reused = try heap.allocOne();
    defer heap.freeOne(reused);
    reused.* = 7;
    try std.testing.expectEqual(42, first.*);
}
