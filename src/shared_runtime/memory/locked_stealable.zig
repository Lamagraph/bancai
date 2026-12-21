const std = @import("std");
const testing = std.testing;

pub fn LockedStealable(
    comptime T: type,
    comptime block_size: usize,
    comptime capacity: usize,
) type {
    if (block_size == 0) @compileError("block_size must be positive");

    return struct {
        const Self = @This();
        const Entry = @import("entry.zig").Entry(T);
        const Block = @import("block.zig").Block(T);
        const LockMode = enum { wait, try_once };

        pub const stealing_enabled = capacity > 0;

        mutex: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,
        count: usize = 0,
        heads: [capacity]*Entry = undefined,
        overflow: ?*Entry = null,

        pub const Owner = struct {
            storage: *Self,

            pub fn push(self: Owner, block: Block) void {
                std.debug.assert(block.count == block_size);
                std.debug.assert(block.tail.next == null);

                const storage = self.storage;

                if (!stealing_enabled) return storage.pushOverflow(block);

                storage.lock();
                defer storage.mutex.unlock();

                if (storage.count == capacity) return storage.pushOverflow(block);

                storage.heads[storage.count] = block.head;
                storage.count += 1;
            }

            pub fn pop(self: Owner) ?Block {
                if (!stealing_enabled) return self.storage.popOverflow();
                return self.storage.pop(.wait);
            }
        };

        pub const Stealer = struct {
            storage: *Self,

            pub fn trySteal(self: Stealer) ?Block {
                if (!stealing_enabled) return null;
                return self.storage.pop(.try_once);
            }

            pub fn steal(self: Stealer) ?Block {
                if (!stealing_enabled) return null;
                return self.storage.pop(.wait);
            }
        };

        /// Both views borrow the storage at its current address.
        pub fn owner(self: *Self) Owner {
            return .{ .storage = self };
        }

        pub fn stealer(self: *Self) Stealer {
            return .{ .storage = self };
        }

        fn lock(self: *Self) void {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        }

        fn pop(self: *Self, comptime mode: LockMode) ?Block {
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

const TestEntry = @import("entry.zig").Entry(u8);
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

test "LockedStealable: each pop refills the top from overflow" {
    inline for (.{ 1, 4 }) |size| {
        const Storage = LockedStealable(u8, size, 2);
        try testing.expectEqual(std.atomic.cache_line, @alignOf(Storage));
        try testing.expectEqual(0, @sizeOf(Storage) % std.atomic.cache_line);

        var storage: Storage = .{};
        const owner = storage.owner();
        const stealer = storage.stealer();
        var entries: [4][size]TestEntry = undefined;

        for (0..2) |_| {
            for (&entries) |*items| owner.push(TestBlock.init(items));

            // Blocks 0 and 1 are published. Blocks 2 and 3 overflow.
            try expectBlock(&entries[1], stealer.trySteal().?);
            try expectBlock(&entries[3], owner.pop().?);
            try expectBlock(&entries[2], stealer.steal().?);
            try expectBlock(&entries[0], owner.pop().?);
            try testing.expectEqual(null, owner.pop());
            try testing.expectEqual(null, stealer.trySteal());
            try testing.expectEqual(null, stealer.steal());
        }
    }
}

test "LockedStealable: only the owner can pop with zero capacity" {
    var storage: LockedStealable(u8, 2, 0) = .{};
    const owner = storage.owner();
    const stealer = storage.stealer();
    var entries: [2][2]TestEntry = undefined;

    for (&entries) |*items| owner.push(TestBlock.init(items));

    try testing.expectEqual(null, stealer.trySteal());
    try testing.expectEqual(null, stealer.steal());
    try expectBlock(&entries[1], owner.pop().?);
    try expectBlock(&entries[0], owner.pop().?);
    try testing.expectEqual(null, owner.pop());
}

test "LockedStealable: skip a busy mutex on trySteal and wait on steal" {
    const Storage = LockedStealable(u8, 1, 1);
    const Worker = struct {
        tried: std.Io.Event = .unset,
        immediate: ?TestBlock = null,
        waited: ?TestBlock = null,

        fn run(self: *@This(), stealer: Storage.Stealer) void {
            self.immediate = stealer.trySteal();
            self.tried.set(testing.io);
            self.waited = stealer.steal();
        }
    };

    var storage: Storage = .{};
    var entries: [1]TestEntry = undefined;
    storage.owner().push(TestBlock.init(&entries));
    storage.lock();

    var worker: Worker = .{};
    const thread = try std.Thread.spawn(
        .{},
        Worker.run,
        .{ &worker, storage.stealer() },
    );
    worker.tried.waitUncancelable(testing.io);
    storage.mutex.unlock();
    thread.join();

    try testing.expectEqual(null, worker.immediate);
    try testing.expectEqual(&entries[0], worker.waited.?.head);
    try testing.expectEqual(null, storage.owner().pop());
}
