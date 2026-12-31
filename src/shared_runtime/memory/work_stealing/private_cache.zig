const std = @import("std");
const assert = std.debug.assert;

/// Only the owner accesses this ring. The cursor points to the newest
/// block, the only one that can be partial. Older blocks precede it.
pub fn PrivateCache(
    comptime T: type,
    comptime block_size: usize,
    comptime capacity: usize,
) type {
    if (block_size == 0) {
        @compileError("block_size must be positive");
    }

    const size: comptime_int = block_size;
    const full_blocks: comptime_int = capacity;
    const limit = full_blocks * size + (size - 1);

    if (limit > std.math.maxInt(usize)) {
        @compileError("private cache entry count exceeds usize");
    }

    return struct {
        const Self = @This();
        const Entry = @import("../entry.zig").Entry(T);
        const Block = @import("block.zig").Block(T);

        const slots = capacity + 1;
        pub const entries_limit = limit;

        blocks: [slots]?Block,
        cursor: usize,

        pub fn init() Self {
            return .{ .blocks = @splat(null), .cursor = 0 };
        }

        fn activeBlock(self: *Self) ?*Block {
            if (self.blocks[self.cursor]) |*block| {
                return block;
            }

            return null;
        }

        pub fn allocOne(self: *Self) ?*Entry {
            const block = self.activeBlock() orelse return null;
            const entry = block.head;

            if (block.count == 1) {
                self.blocks[self.cursor] = null;
                self.cursor = (self.cursor + capacity) % slots;
            } else {
                block.head = entry.next.?;
                block.count -= 1;
            }

            return entry;
        }

        /// Returns the oldest full block when the last slot fills up.
        pub fn freeOne(self: *Self, entry: *Entry) ?Block {
            const count = self.pushEntry(entry);

            if (count < block_size) return null;

            const oldest = (self.cursor + 1) % slots;
            const evicted = self.blocks[oldest];

            self.blocks[oldest] = null;

            return evicted;
        }

        fn pushEntry(self: *Self, entry: *Entry) usize {
            if (self.activeBlock()) |block| {
                if (block.count < block_size) {
                    entry.* = .{ .next = block.head };
                    block.head = entry;
                    block.count += 1;

                    return block.count;
                }
            }

            self.pushBlock(Block.init(entry[0..1]));

            return 1;
        }

        /// Used during initial fill and after an allocation miss. With zero
        /// capacity a full incoming block must be followed by allocOne.
        pub fn pushBlock(self: *Self, block: Block) void {
            assert(block.count > 0 and block.count <= block_size);

            if (self.blocks[self.cursor]) |active| {
                assert(active.count == block_size);
                self.cursor = (self.cursor + 1) % slots;
            }

            assert(self.blocks[self.cursor] == null);
            self.blocks[self.cursor] = block;
        }
    };
}

const TestEntry = @import("../entry.zig").Entry(u8);
const TestBlock = @import("block.zig").Block(u8);

fn expectPair(block: TestBlock, head: *TestEntry, tail: *TestEntry) !void {
    try std.testing.expectEqual(2, block.count);
    try std.testing.expectEqual(head, block.head);
    try std.testing.expectEqual(tail, head.next);
    try std.testing.expectEqual(tail, block.tail);
    try std.testing.expectEqual(null, tail.next);
}

test "PrivateCache: evict the oldest block across wraparound" {
    var entries: [8]TestEntry = undefined;
    var cache = PrivateCache(u8, 2, 2).init();

    try std.testing.expectEqual(null, cache.allocOne());
    cache.pushBlock(TestBlock.init(entries[0..2]));

    for (entries[2..5]) |*entry| {
        try std.testing.expectEqual(null, cache.freeOne(entry));
    }

    try expectPair(cache.freeOne(&entries[5]).?, &entries[0], &entries[1]);

    // Reuse the slot vacated by the first eviction.
    try std.testing.expectEqual(null, cache.freeOne(&entries[6]));
    try expectPair(cache.freeOne(&entries[7]).?, &entries[3], &entries[2]);

    for ([_]usize{ 7, 6, 5, 4 }) |index| {
        try std.testing.expectEqual(&entries[index], cache.allocOne());
    }

    try std.testing.expectEqual(null, cache.allocOne());
}

test "PrivateCache: zero capacity keeps only the partial block" {
    var entries: [2]TestEntry = undefined;
    var cache = PrivateCache(u8, 2, 0).init();

    try std.testing.expectEqual(null, cache.freeOne(&entries[0]));
    try std.testing.expectEqual(&entries[0], cache.allocOne());

    try std.testing.expectEqual(null, cache.freeOne(&entries[0]));
    try expectPair(cache.freeOne(&entries[1]).?, &entries[1], &entries[0]);
    try std.testing.expectEqual(null, cache.allocOne());
}

test "PrivateCache: refill an empty cache with zero capacity" {
    var entries: [4]TestEntry = undefined;
    var cache = PrivateCache(u8, 4, 0).init();

    for (1..entries.len + 1) |count| {
        cache.pushBlock(TestBlock.init(entries[0..count]));

        for (entries[0..count]) |*entry| {
            try std.testing.expectEqual(entry, cache.allocOne());
        }

        try std.testing.expectEqual(null, cache.allocOne());
    }
}
