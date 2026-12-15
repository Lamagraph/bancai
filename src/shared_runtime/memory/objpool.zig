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
        stats: Memory.Stats = .{},

        peak: if (BuildConfig.debug_printing.print_memory_usage) usize else void,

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
            self.stats.allocations.increment();

            if (BuildConfig.debug_printing.print_memory_usage) {
                const used = self.capacity - self.free_count;
                self.peak = @max(self.peak, used);
            }

            return entry.toValue();
        }

        fn freeOne(ctx: *anyopaque, elem: *T) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const entry = Entry.fromValue(elem);

            entry.* = .{ .next = self.free_list };
            self.free_list = entry;
            self.free_count += 1;
            self.stats.frees.increment();
        }

        fn getUsage(ctx: *anyopaque) Usage {
            if (BuildConfig.debug_printing.print_memory_usage) {
                const self: *Self = @ptrCast(@alignCast(ctx));
                defer self.peak = 0;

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

test "ObjPool: basic allocation and free" {
    const gpa = std.testing.allocator;

    const Meow = struct {
        meow: i32,
        sh: u64,
    };

    var pool = try ObjPool(Meow).init(gpa, 4);
    defer pool.deinit(gpa);

    const my_heap = pool.heap();
    const item_ptr = try my_heap.allocOne();

    item_ptr.meow = 1;
    item_ptr.sh = 2;

    try std.testing.expectEqual(@as(Meow, .{ .meow = 1, .sh = 2 }), item_ptr.*);

    my_heap.freeOne(item_ptr);
}

test "ObjPool: basic allocation and free, type smaller than usize" {
    const gpa = std.testing.allocator;

    var pool = try ObjPool(i32).init(gpa, 4);
    defer pool.deinit(gpa);

    const my_heap = pool.heap();
    const item_ptr = try my_heap.allocOne();

    item_ptr.* = 56;
    try std.testing.expectEqual(@as(i32, 56), item_ptr.*);

    my_heap.freeOne(item_ptr);
}

test "ObjPool: allocate a value with lower alignment than usize" {
    const gpa = std.testing.allocator;

    const Cat = struct {
        ears: u8,
        eyes: u8,
        vibrases: u32,
        legs: u16,
    };

    var pool = try ObjPool(Cat).init(gpa, 4);
    defer pool.deinit(gpa);

    const my_heap = pool.heap();
    const item_ptr = try my_heap.allocOne();

    item_ptr.ears = 0;
    item_ptr.legs = 0;
    item_ptr.vibrases = 7;
    item_ptr.eyes = 89;

    try std.testing.expectEqual(@as(Cat, .{
        .ears = 0,
        .legs = 0,
        .vibrases = 7,
        .eyes = 89,
    }), item_ptr.*);

    my_heap.freeOne(item_ptr);
}

test "ObjPool: out of memory" {
    const gpa = std.testing.allocator;

    var pool = try ObjPool(u64).init(gpa, 1);
    defer pool.deinit(gpa);

    const my_heap = pool.heap();
    const item_ptr = try my_heap.allocOne();
    const item_ptr2 = my_heap.allocOne();

    item_ptr.* = 79;

    try std.testing.expectEqual(@as(u64, 79), item_ptr.*);
    try std.testing.expectError(error.OutOfMemory, item_ptr2);

    my_heap.freeOne(item_ptr);
}

test "ObjPool: alloc after free" {
    const gpa = std.testing.allocator;

    const Meow = struct {
        meow: i32,
        sh: u64,
    };

    var pool = try ObjPool(Meow).init(gpa, 3);
    defer pool.deinit(gpa);

    const my_heap = pool.heap();
    const item_ptr = try my_heap.allocOne();
    _ = try my_heap.allocOne();
    _ = try my_heap.allocOne();

    item_ptr.meow = 1;
    item_ptr.sh = 2;
    my_heap.freeOne(item_ptr);

    const item_ptr2 = try my_heap.allocOne();
    item_ptr2.meow = 1;
    item_ptr2.sh = 2;

    try std.testing.expectEqual(@as(Meow, .{ .meow = 1, .sh = 2 }), item_ptr2.*);

    my_heap.freeOne(item_ptr2);
}

test "ObjPool: consecutive allocations return distinct pointers" {
    const gpa = std.testing.allocator;

    var pool = try ObjPool(i64).init(gpa, 10000);
    defer pool.deinit(gpa);

    const my_heap = pool.heap();
    const p1 = try my_heap.allocOne();
    const p2 = try my_heap.allocOne();
    const p3 = try my_heap.allocOne();

    try std.testing.expect(p1 != p2);
    try std.testing.expect(p1 != p3);
    try std.testing.expect(p2 != p3);
}

test "ObjPool: LIFO allocation order after free" {
    const gpa = std.testing.allocator;

    const Toy = struct {
        id: u32,
        weight: f32,
    };

    var pool = try ObjPool(Toy).init(gpa, 4);
    defer pool.deinit(gpa);

    const my_heap = pool.heap();

    const a = try my_heap.allocOne();
    const b = try my_heap.allocOne();
    const c = try my_heap.allocOne();

    a.id = 10;
    a.weight = 1.5;

    b.id = 20;
    b.weight = 2.5;

    c.id = 30;
    c.weight = 3.5;

    my_heap.freeOne(b);
    my_heap.freeOne(a);

    const first_reallocated = try my_heap.allocOne();
    const second_reallocated = try my_heap.allocOne();

    try std.testing.expectEqual(a, first_reallocated);
    try std.testing.expectEqual(b, second_reallocated);

    first_reallocated.id = 100;
    second_reallocated.id = 200;

    try std.testing.expectEqual(@as(u32, 100), a.id);
    try std.testing.expectEqual(@as(u32, 200), b.id);

    my_heap.freeOne(c);
    my_heap.freeOne(first_reallocated);
    my_heap.freeOne(second_reallocated);
}

test "ObjPool: support values whose size is not a multiple of pointer alignment" {
    const gpa = std.testing.allocator;
    const Meow = struct {
        ears: u8,
        eyes: u8,
        legs: u16,
        whiskers: u32,
        tail: u32,
    };

    const ptr_align = @alignOf(*Meow);

    if (@sizeOf(Meow) % ptr_align == 0) return error.SkipZigTest;

    var pool = try ObjPool(Meow).init(gpa, 2);
    defer pool.deinit(gpa);
}

test "ObjPool: empty pool is exhausted" {
    const gpa = std.testing.allocator;
    var pool = try ObjPool(u8).init(gpa, 0);
    defer pool.deinit(gpa);

    try std.testing.expectError(error.OutOfMemory, pool.heap().allocOne());
}
