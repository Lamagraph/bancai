const std = @import("std");
const testing = std.testing;

const Memory = @import("../../memory.zig");
const Config = Memory.Config;
const MemorySource = Memory.MemorySource;

/// Sharing the pool also requires synchronizing its memory source.
pub const Sharing = enum { none, source, pool };

pub fn GlobalPool(
    comptime T: type,
    comptime block_size: usize,
    comptime sharing: Sharing,
) type {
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

        /// Only the first region uses reserve. Later regions use the growth step.
        pub fn init(
            gpa: std.mem.Allocator,
            source: *MemorySource,
            config: Config,
            reserve: usize,
        ) !Self {
            var entries_per_region = config.initial_heap_entries;

            if (config.blocks_per_region) |blocks| {
                const max_blocks = std.math.maxInt(usize) / block_size;

                if (blocks > max_blocks) {
                    return error.InvalidRegionSize;
                }

                entries_per_region = blocks * block_size;
            }

            if (entries_per_region == 0) return error.InvalidRegionSize;

            var pool = Self{
                .gpa = gpa,
                .source = source,
                .entries_per_region = entries_per_region,
            };

            if (reserve == 0) return pool;

            const entries = try source.alloc(Entry, reserve);
            errdefer source.free(entries);
            try pool.regions.append(gpa, .{ .entries = entries });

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

            const count = self.entries_per_region;
            const entries = if (sharing == .none)
                try self.source.allocAtMostUnlocked(Entry, count)
            else
                try self.source.allocAtMost(Entry, count);

            region.* = .{ .entries = entries };
            return region;
        }

        /// Called before workers start, only when all private caches fit.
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
            if (sharing == .pool) {
                while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
            }

            defer if (sharing == .pool) self.mutex.unlock();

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

    var pool = try GlobalPool(u32, 4, .source).init(gpa, &source, .{
        .initial_heap_entries = 7,
    }, 7);
    defer pool.deinit();

    const first = pool.reserveInitialBlock(2);
    try testing.expectEqual(2, first.count);

    for ([_]usize{ 4, 1, 4, 3 }) |count| {
        try testing.expectEqual(count, (try pool.allocBlock()).count);
    }
}

test "GlobalPool: reject zero or overflowing growth steps" {
    const block_size = 4;
    const max_blocks = std.math.maxInt(usize) / block_size;
    const Pool = GlobalPool(u8, block_size, .pool);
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
            Pool.init(gpa, &source, config, config.initial_heap_entries),
        );
    }
}

test "GlobalPool: request several blocks and consume the last partial one" {
    const Pool = GlobalPool(u8, 3, .none);
    const gpa = testing.allocator;
    var source = MemorySource.init(gpa, 11 * @sizeOf(Pool.Entry));
    defer source.deinit();

    var pool = try Pool.init(gpa, &source, .{
        .initial_heap_entries = 1,
        .blocks_per_region = 3,
    }, 0);
    defer pool.deinit();

    for ([_]usize{ 3, 3, 3, 2 }) |count| {
        try testing.expectEqual(count, (try pool.allocBlock()).count);
    }

    try testing.expectError(error.OutOfMemory, pool.allocBlock());
}
