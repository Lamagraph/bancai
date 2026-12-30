const std = @import("std");
const testing = std.testing;

const Memory = @import("../../memory.zig");
const Config = Memory.Config;
const MemorySource = Memory.MemorySource;

pub fn GlobalPool(comptime T: type, comptime block_size: usize) type {
    if (block_size == 0) {
        @compileError("block_size must be positive");
    }

    return struct {
        const Self = @This();
        const Entry = @import("../entry.zig").Entry(T);
        const Block = @import("block.zig").Block(T);

        const Region = struct {
            entries: []Entry,
            offset: usize = 0,

            fn deinit(self: Region, source: *MemorySource) void {
                source.free(self.entries);
            }

            fn reserveEntries(self: *Region, max_entries: usize) ?[]Entry {
                const remaining = self.entries[self.offset..];

                if (remaining.len == 0) return null;

                const count = @min(max_entries, remaining.len);
                self.offset += count;
                return remaining[0..count];
            }
        };

        gpa: std.mem.Allocator,
        source: *MemorySource,
        regions: std.ArrayList(Region) = .empty,
        entries_per_region: usize,
        mutex: std.atomic.Mutex = .unlocked,

        pub fn init(
            gpa: std.mem.Allocator,
            source: *MemorySource,
            config: Config,
        ) !Self {
            const initial_entries = config.initial_heap_entries;
            var entries_per_region = initial_entries;

            if (config.blocks_per_region) |blocks| {
                const max_blocks = std.math.maxInt(usize) / block_size;

                if (blocks > max_blocks) {
                    return error.InvalidRegionSize;
                }

                entries_per_region = blocks * block_size;
            }

            if (entries_per_region == 0) {
                return error.InvalidRegionSize;
            }

            var pool = Self{
                .gpa = gpa,
                .source = source,
                .entries_per_region = entries_per_region,
            };
            errdefer pool.deinit();

            if (initial_entries > 0) {
                const region = try pool.regions.addOne(gpa);
                errdefer _ = pool.regions.pop();

                const entries = try source.alloc(Entry, initial_entries);
                region.* = .{ .entries = entries };
            }

            return pool;
        }

        pub fn deinit(self: *Self) void {
            for (self.regions.items) |region| {
                region.deinit(self.source);
            }

            self.regions.deinit(self.gpa);
        }

        fn grow(self: *Self) !*Region {
            const region = try self.regions.addOne(self.gpa);
            errdefer _ = self.regions.pop();

            const entries = try self.source.allocAtMost(
                Entry,
                self.entries_per_region,
            );

            region.* = .{ .entries = entries };
            return region;
        }

        /// The initial region must fit every private cache before workers start.
        pub fn reserveInitialBlock(self: *Self, count: usize) Block {
            std.debug.assert(count > 0 and count <= block_size);
            std.debug.assert(self.regions.items.len == 1);

            const region = &self.regions.items[0];
            const entries = region.reserveEntries(count).?;
            std.debug.assert(entries.len == count);

            return Block.init(entries);
        }

        pub fn allocBlock(self: *Self) !Block {
            return Block.init(try self.reserveBlockEntries());
        }

        fn reserveBlockEntries(self: *Self) ![]Entry {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
            defer self.mutex.unlock();

            if (self.regions.lastPtr()) |region| {
                if (region.reserveEntries(block_size)) |entries| {
                    return entries;
                }
            }

            // A successful allocAtMost always supplies at least one entry.
            const region = try self.grow();
            return region.reserveEntries(block_size).?;
        }
    };
}

test "GlobalPool: default growth preserves the initial entry count" {
    const gpa = testing.allocator;
    var source = MemorySource.init(gpa, null);
    defer source.deinit();

    var pool = try GlobalPool(u32, 4).init(gpa, &source, .{
        .initial_heap_entries = 7,
    });
    defer pool.deinit();

    const first = pool.reserveInitialBlock(2);
    try testing.expectEqual(2, first.count);

    for ([_]usize{ 4, 1, 4, 3 }) |count| {
        const block = try pool.allocBlock();
        try testing.expectEqual(count, block.count);
        var entry = block.head;

        for (1..count) |_| entry = entry.next.?;

        try testing.expectEqual(block.tail, entry);
        try testing.expectEqual(null, entry.next);
    }

    try testing.expectEqual(2, pool.regions.items.len);
}

test "GlobalPool: reject zero or overflowing growth steps" {
    const block_size = 4;
    const max_blocks = std.math.maxInt(usize) / block_size;
    const Pool = GlobalPool(u8, block_size);
    const gpa = testing.allocator;
    var source = MemorySource.init(gpa, null);
    defer source.deinit();

    for ([_]Config{
        .{ .initial_heap_entries = 0 },
        .{ .initial_heap_entries = 1, .blocks_per_region = 0 },
        .{ .initial_heap_entries = 1, .blocks_per_region = max_blocks + 1 },
    }) |config| {
        try testing.expectError(
            error.InvalidRegionSize,
            Pool.init(gpa, &source, config),
        );
    }
}

test "GlobalPool: lazy growth is bounded by the source budget" {
    const block_size = 4;
    const Pool = GlobalPool(u8, block_size);
    var backing = testing.FailingAllocator.init(testing.allocator, .{});
    const gpa = backing.allocator();
    var source = MemorySource.init(gpa, @sizeOf(Pool.Entry));
    defer source.deinit();

    var pool = try Pool.init(gpa, &source, .{
        .initial_heap_entries = 0,
        .blocks_per_region = std.math.maxInt(usize) / block_size,
    });
    defer pool.deinit();

    try testing.expectEqual(0, backing.alloc_index);
    const first = try pool.allocBlock();
    try testing.expectEqual(1, first.count);
    try testing.expectError(error.OutOfMemory, pool.allocBlock());
}

test "GlobalPool: preserve earlier regions if the region list cannot grow" {
    var metadata = testing.FailingAllocator.init(testing.allocator, .{
        .resize_fail_index = 0,
    });
    const gpa = metadata.allocator();
    var source = MemorySource.init(testing.allocator, std.math.maxInt(usize));
    defer source.deinit();

    var pool = try GlobalPool(u8, 1).init(gpa, &source, .{
        .initial_heap_entries = 1,
    });
    defer pool.deinit();

    const first = (try pool.allocBlock()).head.claimValue();
    first.* = 42;

    while (pool.regions.items.len < pool.regions.capacity) {
        _ = try pool.allocBlock();
    }

    const remaining = source.budget.?.remaining;
    metadata.fail_index = metadata.alloc_index;
    try testing.expectError(error.OutOfMemory, pool.allocBlock());
    try testing.expectEqual(remaining, source.budget.?.remaining);

    metadata.fail_index = std.math.maxInt(usize);
    _ = try pool.allocBlock();
    try testing.expectEqual(42, first.*);
}

test "GlobalPool: retry growth after the source allocator fails" {
    const Pool = GlobalPool(u8, 1);
    const gpa = testing.allocator;
    var data = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var source = MemorySource.init(data.allocator(), @sizeOf(Pool.Entry));
    defer source.deinit();

    var pool = try Pool.init(gpa, &source, .{
        .initial_heap_entries = 0,
        .blocks_per_region = 1,
    });
    defer pool.deinit();

    try testing.expectError(error.OutOfMemory, pool.allocBlock());
    try testing.expectEqual(0, pool.regions.items.len);
    try testing.expect(pool.mutex.tryLock());
    pool.mutex.unlock();
    try testing.expect(source.mutex.tryLock());
    source.mutex.unlock();

    // The failed request must leave the byte budget intact for this retry.
    data.fail_index = std.math.maxInt(usize);
    _ = try pool.allocBlock();
}

test "GlobalPool: request several blocks and consume the last partial one" {
    const Pool = GlobalPool(u8, 3);
    const entry_size = @sizeOf(Pool.Entry);
    const gpa = testing.allocator;
    var source = MemorySource.init(gpa, 11 * entry_size);
    defer source.deinit();

    var pool = try Pool.init(gpa, &source, .{
        .initial_heap_entries = 0,
        .blocks_per_region = 3,
    });
    defer pool.deinit();

    for (0..3) |_| {
        try testing.expectEqual(3, (try pool.allocBlock()).count);
    }

    try testing.expectEqual(1, pool.regions.items.len);
    try testing.expectEqual(2 * entry_size, source.budget.?.remaining);
    try testing.expectEqual(2, (try pool.allocBlock()).count);
    try testing.expectError(error.OutOfMemory, pool.allocBlock());
}

test "GlobalPool: only one of two pools can spend the final bytes" {
    const SmallPool = GlobalPool(u8, 1);
    const LargePool = GlobalPool([8]usize, 1);
    const Worker = struct {
        start: std.Io.Event = .unset,
        allocated: bool = false,

        fn run(self: *@This(), pool: *SmallPool) void {
            self.start.waitUncancelable(testing.io);
            _ = pool.allocBlock() catch return;
            self.allocated = true;
        }
    };

    const gpa = testing.allocator;
    var source = MemorySource.init(gpa, @sizeOf(LargePool.Entry));
    defer source.deinit();

    const config = Config{ .initial_heap_entries = 0, .blocks_per_region = 1 };
    var small = try SmallPool.init(gpa, &source, config);
    defer small.deinit();
    var large = try LargePool.init(gpa, &source, config);
    defer large.deinit();

    var worker = Worker{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, &small });
    worker.start.set(testing.io);
    const large_block = large.allocBlock() catch null;
    thread.join();

    const large_allocated = large_block != null;
    try testing.expect(worker.allocated != large_allocated);
}
