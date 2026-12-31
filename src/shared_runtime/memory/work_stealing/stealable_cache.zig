const std = @import("std");
const testing = std.testing;

pub fn StealableCache(
    comptime T: type,
    comptime block_size: usize,
    comptime capacity: usize,
) type {
    if (block_size == 0) {
        @compileError("block_size must be positive");
    }

    return struct {
        const Self = @This();
        const Entry = @import("../entry.zig").Entry(T);
        const Block = @import("block.zig").Block(T);
        const LockMode = enum { wait, try_once };

        pub const stealing_enabled = capacity > 0;

        mutex: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,
        count: usize = 0,
        heads: [capacity]*Entry = undefined,
        overflow: ?*Entry = null,

        pub const Owner = struct {
            cache: *Self,

            pub fn pushBlock(self: Owner, block: Block) void {
                std.debug.assert(block.count == block_size);
                std.debug.assert(block.tail.next == null);

                const cache = self.cache;

                if (!stealing_enabled) {
                    return cache.pushOverflow(block);
                }

                cache.lock();
                defer cache.mutex.unlock();

                if (cache.count == capacity) {
                    return cache.pushOverflow(block);
                }

                cache.heads[cache.count] = block.head;
                cache.count += 1;
            }

            pub fn popBlock(self: Owner) ?Block {
                if (!stealing_enabled) {
                    return self.cache.popOverflow();
                }

                return self.cache.popBlock(.wait);
            }
        };

        pub const Stealer = struct {
            cache: *Self,

            pub fn tryStealBlock(self: Stealer) ?Block {
                if (!stealing_enabled) return null;
                return self.cache.popBlock(.try_once);
            }

            pub fn stealBlock(self: Stealer) ?Block {
                if (!stealing_enabled) return null;
                return self.cache.popBlock(.wait);
            }
        };

        /// Both views borrow the cache at its current address.
        pub fn owner(self: *Self) Owner {
            return .{ .cache = self };
        }

        pub fn stealer(self: *Self) Stealer {
            return .{ .cache = self };
        }

        fn lock(self: *Self) void {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        }

        fn popBlock(self: *Self, comptime mode: LockMode) ?Block {
            const head = locked: {
                switch (mode) {
                    .wait => self.lock(),
                    .try_once => if (!self.mutex.tryLock()) return null,
                }
                defer self.mutex.unlock();

                break :locked self.popHead() orelse return null;
            };

            // This block is now exclusively ours. Walk it outside the lock.
            return Block.fromHead(head, block_size);
        }

        fn popHead(self: *Self) ?*Entry {
            if (self.count == 0) return null;

            const index = self.count - 1;
            const head = self.heads[index];

            if (self.popOverflow()) |block| {
                self.heads[index] = block.head;
            } else {
                self.count -= 1;
            }

            return head;
        }

        fn pushOverflow(self: *Self, block: Block) void {
            block.tail.next = self.overflow;
            self.overflow = block.head;
        }

        fn popOverflow(self: *Self) ?Block {
            const head = self.overflow orelse return null;
            const block = Block.fromHead(head, block_size);

            self.overflow = block.tail.next;
            block.tail.next = null;

            return block;
        }
    };
}

const TestEntry = @import("../entry.zig").Entry(u8);
const TestBlock = @import("block.zig").Block(u8);

fn expectBlock(entries: []const TestEntry, block: TestBlock) !void {
    try testing.expectEqual(entries.len, block.count);
    try testing.expectEqual(&entries[entries.len - 1], block.tail);
    var head: ?*const TestEntry = block.head;

    for (entries) |*entry| {
        try testing.expectEqual(entry, head);
        head = entry.next;
    }

    try testing.expectEqual(null, head);
}

test "StealableCache: each popBlock refills the top from overflow" {
    inline for (.{ 1, 4 }) |size| {
        const Cache = StealableCache(u8, size, 2);
        try testing.expectEqual(std.atomic.cache_line, @alignOf(Cache));
        try testing.expectEqual(0, @sizeOf(Cache) % std.atomic.cache_line);

        var cache: Cache = .{};
        const owner = cache.owner();
        const stealer = cache.stealer();
        var entries: [4][size]TestEntry = undefined;

        for (0..2) |_| {
            for (&entries) |*items| owner.pushBlock(TestBlock.init(items));

            // Blocks 0 and 1 are published. Blocks 2 and 3 overflow.
            try expectBlock(&entries[1], stealer.tryStealBlock().?);
            try expectBlock(&entries[3], owner.popBlock().?);
            try expectBlock(&entries[2], stealer.stealBlock().?);
            try expectBlock(&entries[0], owner.popBlock().?);
            try testing.expectEqual(null, owner.popBlock());
            try testing.expectEqual(null, stealer.tryStealBlock());
            try testing.expectEqual(null, stealer.stealBlock());
        }
    }
}

test "StealableCache: only the owner can pop blocks with zero capacity" {
    var cache: StealableCache(u8, 2, 0) = .{};
    const owner = cache.owner();
    const stealer = cache.stealer();
    var entries: [2][2]TestEntry = undefined;

    for (&entries) |*items| owner.pushBlock(TestBlock.init(items));

    try testing.expectEqual(null, stealer.tryStealBlock());
    try testing.expectEqual(null, stealer.stealBlock());
    try expectBlock(&entries[1], owner.popBlock().?);
    try expectBlock(&entries[0], owner.popBlock().?);
    try testing.expectEqual(null, owner.popBlock());
}

test "StealableCache: tryStealBlock skips a busy mutex and stealBlock waits" {
    const Cache = StealableCache(u8, 1, 1);
    const Worker = struct {
        tried: std.Io.Event = .unset,
        immediate: ?TestBlock = null,
        waited: ?TestBlock = null,

        fn run(self: *@This(), stealer: Cache.Stealer) void {
            self.immediate = stealer.tryStealBlock();
            self.tried.set(testing.io);
            self.waited = stealer.stealBlock();
        }
    };

    var cache: Cache = .{};
    var entries: [1]TestEntry = undefined;
    cache.owner().pushBlock(TestBlock.init(&entries));
    cache.lock();

    var worker: Worker = .{};
    const thread = try std.Thread.spawn(
        .{},
        Worker.run,
        .{ &worker, cache.stealer() },
    );
    worker.tried.waitUncancelable(testing.io);
    cache.mutex.unlock();
    thread.join();

    try testing.expectEqual(null, worker.immediate);
    try testing.expectEqual(&entries[0], worker.waited.?.head);
    try testing.expectEqual(null, cache.owner().popBlock());
}
