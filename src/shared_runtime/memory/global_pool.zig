const std = @import("std");
const Config = @import("../memory.zig").Config;
const testing = std.testing;

fn MemorySource(comptime T: type) type {
    return struct {
        const Self = @This();
        const Entry = @import("entry.zig").Entry(T);

        arena: std.heap.ArenaAllocator,
        remaining: usize,

        pub fn init(gpa: std.mem.Allocator, max_heap_size: ?usize) Self {
            return .{
                .arena = .init(gpa),
                .remaining = max_heap_size orelse std.math.maxInt(usize),
            };
        }

        pub fn deinit(self: *Self) void {
            self.arena.deinit();
        }

        /// The budget counts entries handed out, excluding spare arena capacity.
        /// Regions remain valid until deinit.
        pub fn allocRegion(self: *Self, count: usize) ![]Entry {
            std.debug.assert(count > 0);
            const size = @min(count, self.remaining);

            if (size == 0) return error.OutOfMemory;

            const region = try self.arena.allocator().alloc(Entry, size);
            self.remaining -= size;
            return region;
        }
    };
}

pub fn GlobalPool(comptime T: type, comptime block_size: usize) type {
    if (block_size == 0) @compileError("block_size must be positive");

    return struct {
        const Self = @This();
        const Entry = @import("entry.zig").Entry(T);
        const Block = @import("block.zig").Block(T);

        source: MemorySource(T),
        available: []Entry = &.{},
        region_size: usize,
        mutex: std.atomic.Mutex = .unlocked,

        pub fn init(gpa: std.mem.Allocator, config: Config) !Self {
            if (config.region_size == 0) return error.InvalidRegionSize;

            if (config.max_heap_size) |max| {
                if (config.initial_heap_size > max) return error.InvalidHeapSize;
            }

            var pool = Self{
                .source = .init(gpa, config.max_heap_size),
                .region_size = config.region_size,
            };
            errdefer pool.deinit();

            if (config.initial_heap_size > 0) {
                pool.available = try pool.source.allocRegion(config.initial_heap_size);
            }

            return pool;
        }

        pub fn deinit(self: *Self) void {
            self.source.deinit();
        }

        pub fn allocBlock(self: *Self) !Block {
            const entries = reserved: {
                while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
                defer self.mutex.unlock();

                break :reserved try self.reserve(block_size);
            };

            return Block.init(entries);
        }

        /// Only for single-threaded initialization before workers start.
        pub fn allocBlockUnlocked(self: *Self, count: usize) !Block {
            return Block.init(try self.reserve(count));
        }

        fn reserve(self: *Self, requested: usize) ![]Entry {
            std.debug.assert(requested > 0 and requested <= block_size);

            if (self.available.len == 0) {
                self.available = try self.source.allocRegion(self.region_size);
            }

            const count = @min(requested, self.available.len);
            const entries = self.available[0..count];

            self.available = self.available[count..];

            return entries;
        }
    };
}

test "GlobalPool: consume each remainder before growing up to the exact limit" {
    var pool = try GlobalPool(u32, 4).init(testing.allocator, .{
        .initial_heap_size = 7,
        .region_size = 5,
        .max_heap_size = 14,
    });
    defer pool.deinit();

    const first = try pool.allocBlockUnlocked(2);
    try testing.expectEqual(2, first.count);
    const value = first.head.claimValue();
    value.* = 42;

    for ([_]usize{ 4, 1, 4, 1, 2 }) |count| {
        const block = try pool.allocBlock();
        try testing.expectEqual(count, block.count);
        var entry = block.head;

        for (1..count) |_| entry = entry.next.?;

        try testing.expectEqual(block.tail, entry);
        try testing.expectEqual(null, entry.next);
    }

    try testing.expectError(error.OutOfMemory, pool.allocBlock());
    try testing.expectEqual(42, value.*);
}

test "GlobalPool: reject invalid region size or initial size above limit" {
    const Pool = GlobalPool(u8, 1);
    try testing.expectError(error.InvalidRegionSize, Pool.init(testing.allocator, .{
        .initial_heap_size = 1,
        .region_size = 0,
    }));
    try testing.expectError(error.InvalidHeapSize, Pool.init(testing.allocator, .{
        .initial_heap_size = 2,
        .max_heap_size = 1,
        .region_size = 1,
    }));
}

test "GlobalPool: lazy initialization can grow only within the budget" {
    for (0..2) |limit| {
        var backing = testing.FailingAllocator.init(testing.allocator, .{});
        var pool = try GlobalPool(u8, 4).init(backing.allocator(), .{
            .initial_heap_size = 0,
            .region_size = std.math.maxInt(usize),
            .max_heap_size = limit,
        });
        defer pool.deinit();

        try testing.expectEqual(0, backing.alloc_index);

        if (limit != 0) try testing.expectEqual(limit, (try pool.allocBlock()).count);

        try testing.expectError(error.OutOfMemory, pool.allocBlock());
    }
}

fn testRegionAllocation(gpa: std.mem.Allocator) !void {
    var pool = try GlobalPool(u8, 1).init(gpa, .{
        .initial_heap_size = 1,
        .region_size = 1,
    });
    defer pool.deinit();

    for (0..16) |_| _ = try pool.allocBlock();
}

test "GlobalPool: release arena storage on allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, testRegionAllocation, .{});
}

test "GlobalPool: growth failure preserves the budget and releases the mutex" {
    // Force the arena to request another allocation instead of resizing in place.
    var failing = testing.FailingAllocator.init(testing.allocator, .{
        .resize_fail_index = 0,
    });
    const size = 1024;
    var pool = try GlobalPool(u8, size).init(failing.allocator(), .{
        .initial_heap_size = 1,
        .region_size = size,
        .max_heap_size = size + 1,
    });
    defer pool.deinit();

    const first = try pool.allocBlock();
    const value = first.head.claimValue();
    value.* = 42;
    failing.fail_index = failing.alloc_index;

    try testing.expectError(error.OutOfMemory, pool.allocBlock());
    try testing.expect(pool.mutex.tryLock());
    pool.mutex.unlock();

    failing.fail_index = std.math.maxInt(usize);
    try testing.expectEqual(size, (try pool.allocBlock()).count);
    try testing.expectEqual(42, value.*);
    try testing.expectError(error.OutOfMemory, pool.allocBlock());
}
