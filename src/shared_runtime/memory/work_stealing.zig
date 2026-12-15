const std = @import("std");
const testing = std.testing;

const Memory = @import("../memory.zig");
const Selection = @import("../selection.zig");

pub const Options = struct {
    block_size: usize = 8,
    private_capacity: usize = 2,
    stealable_capacity: usize = 16,
    steal_attempts: ?usize = null,

    fn stealLimit(self: Options, user_count: usize) usize {
        std.debug.assert(user_count > 0);
        const attempts = self.steal_attempts orelse (user_count / 2);

        return @min(attempts, user_count - 1);
    }
};

pub fn WorkStealingHeap(comptime T: type, comptime options: Options) type {
    const block_size = options.block_size;
    const private_capacity = options.private_capacity;

    const Heap = Memory.Heap(T);
    const Entry = @import("entry.zig").Entry(T);
    const Block = @import("block.zig").Block(T);

    const Private = @import("private.zig").Private(T, block_size, private_capacity);
    const GlobalPool = @import("global_pool.zig").GlobalPool(T, block_size);

    const Stealable = @import("locked_stealable.zig").LockedStealable(
        T,
        block_size,
        options.stealable_capacity,
    );

    const Stealer = Stealable.Stealer;
    const Selector = Selection.Selector(Stealer);

    return struct {
        const Self = @This();

        pub const private_entries_limit = Private.entries_limit;

        global_pool: GlobalPool,
        users: []User,
        storages: []Stealable,
        stealers: []Stealer,

        const User = struct {
            index: usize align(std.atomic.cache_line),
            stats: Memory.Stats = .{},

            private: Private = .init(),
            owner: Stealable.Owner,

            selector: Selector,
            stealers: []const Stealer,
            steal_limit: usize,

            global_pool: *GlobalPool,

            const StealMode = enum { limited, exhaustive };

            const vtable: Heap.VTable = .{
                .allocOne = allocOne,
                .freeOne = freeOne,
                .getUsage = null,
                .getAgentStructure = null,
            };

            /// Called before workers start, while the global pool is exclusive.
            fn prefill(self: *User) !void {
                var remaining: usize = Private.entries_limit;

                while (remaining > 0) {
                    const requested = @min(remaining, block_size);
                    const block = try self.global_pool.allocBlockUnlocked(requested);

                    self.private.pushBlock(block);
                    remaining -= block.count;
                }
            }

            fn heap(self: *User) Heap {
                return .{ .ptr = self, .vtable = &vtable };
            }

            fn allocOne(ctx: *anyopaque) Heap.Error!*T {
                const self: *User = @ptrCast(@alignCast(ctx));

                const entry = self.private.allocOne() orelse try self.refill();
                self.stats.allocations.increment();
                return entry.toValue();
            }

            fn refill(self: *User) !*Entry {
                const block = try self.acquireBlock();
                self.private.pushBlock(block);

                return self.private.allocOne().?;
            }

            fn freeOne(ctx: *anyopaque, elem: *T) void {
                const self: *User = @ptrCast(@alignCast(ctx));
                self.stats.frees.increment();
                const entry = Entry.fromValue(elem);

                if (self.private.freeOne(entry)) |block| {
                    self.owner.push(block);
                }
            }

            fn acquireBlock(self: *User) !Block {
                if (self.owner.pop()) |block| return block;
                if (self.steal(.limited)) |block| return block;

                return self.global_pool.allocBlock() catch |err| switch (err) {
                    error.OutOfMemory => self.steal(.exhaustive) orelse return err,
                };
            }

            fn steal(self: *User, comptime mode: StealMode) ?Block {
                if (!Stealable.stealing_enabled) return null;

                const attempts = switch (mode) {
                    .limited => self.steal_limit,
                    .exhaustive => self.stealers.len - 1,
                };

                if (attempts == 0) return null;

                var candidates = self.selector.candidatesExcept(
                    self.stealers,
                    self.index,
                );

                for (0..attempts) |_| {
                    const peer = candidates.next().?;
                    const block = switch (mode) {
                        .limited => peer.trySteal(),
                        .exhaustive => peer.steal(),
                    };

                    if (block) |found| return found;
                }

                return null;
            }
        };

        /// Users borrow the embedded global pool. Keep self at a stable address.
        pub fn init(
            self: *Self,
            gpa: std.mem.Allocator,
            user_count: usize,
            config: Memory.Config,
        ) !void {
            if (Stealable.stealing_enabled) {
                try Selection.validateSlotCount(user_count);
            } else if (user_count == 0) {
                return error.InvalidSlotCount;
            }

            if (Private.entries_limit > config.initial_heap_size / user_count)
                return error.InvalidHeapSize;

            self.global_pool = try GlobalPool.init(gpa, config);
            errdefer self.global_pool.deinit();

            self.users = try gpa.alloc(User, user_count);
            errdefer gpa.free(self.users);

            self.storages = try gpa.alloc(Stealable, user_count);
            errdefer gpa.free(self.storages);

            self.stealers = try gpa.alloc(Stealer, user_count);
            errdefer gpa.free(self.stealers);

            const steal_limit = options.stealLimit(user_count);

            for (self.users, self.storages, 0..) |*user, *storage, index| {
                storage.* = .{};
                self.stealers[index] = storage.stealer();

                user.* = .{
                    .index = index,
                    .owner = storage.owner(),
                    .selector = .init(Selection.config(index)),
                    .stealers = self.stealers,
                    .steal_limit = steal_limit,
                    .global_pool = &self.global_pool,
                };

                try user.prefill();
            }
        }

        /// Stop all users, including the VM, before releasing the heap.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.free(self.stealers);
            gpa.free(self.storages);
            gpa.free(self.users);
            self.global_pool.deinit();
        }

        /// Copies share one user. Only one thread may use each index at a time.
        pub fn getUser(self: *Self, index: usize) Heap {
            return self.users[index].heap();
        }

        pub fn getUserStats(self: *Self, index: usize) Memory.Stats {
            return self.users[index].stats;
        }

        pub fn getVmUser(self: *Self) Heap {
            return self.getUser(0);
        }
    };
}

test "Options: limit peer attempts to the number of other users" {
    const defaults = Options{};
    try testing.expectEqual(0, defaults.stealLimit(1));
    try testing.expectEqual(3, defaults.stealLimit(7));
    try testing.expectEqual(4, defaults.stealLimit(8));

    const disabled = Options{ .steal_attempts = 0 };
    try testing.expectEqual(0, disabled.stealLimit(8));

    const configured = Options{ .steal_attempts = 5 };
    try testing.expectEqual(5, configured.stealLimit(8));
    try testing.expectEqual(2, configured.stealLimit(3));
}

const TestHeap = WorkStealingHeap(u8, .{});

fn fixed(count: usize) Memory.Config {
    return .{
        .initial_heap_size = count,
        .max_heap_size = count,
        .region_size = 1,
    };
}

test "WorkStealingHeap: prefill users and keep private reserves exclusive" {
    const gpa = testing.allocator;
    const user_count = 2;
    const required = user_count * TestHeap.private_entries_limit;
    var pool: TestHeap = undefined;

    try testing.expectError(
        error.InvalidHeapSize,
        pool.init(gpa, user_count, fixed(required - 1)),
    );
    try pool.init(gpa, user_count, fixed(required));
    defer pool.deinit(gpa);

    const User = @TypeOf(pool.users[0]);
    try testing.expectEqual(std.atomic.cache_line, @alignOf(User));
    try testing.expectEqual(0, @sizeOf(User) % std.atomic.cache_line);
    try testing.expectEqual(pool.getVmUser().ptr, pool.getUser(0).ptr);
    try testing.expectEqual(null, pool.getVmUser().vtable.getUsage);

    for (0..user_count) |index| {
        const heap = pool.getUser(index);

        for (0..TestHeap.private_entries_limit) |_| _ = try heap.allocOne();

        try testing.expectError(error.OutOfMemory, heap.allocOne());
    }
}

test "WorkStealingHeap: private, owner, peer, then global pool" {
    const gpa = testing.allocator;
    var pool: WorkStealingHeap(u8, .{
        .block_size = 1,
        .private_capacity = 1,
    }) = undefined;
    try pool.init(gpa, 2, fixed(5));
    defer pool.deinit(gpa);

    const local = pool.getUser(0);
    const peer = pool.getUser(1);
    const a = try local.allocOne();
    const b = try local.allocOne();
    const c = try peer.allocOne();
    const d = try peer.allocOne();

    local.freeOne(a);
    local.freeOne(b);
    peer.freeOne(c);
    peer.freeOne(d);

    try testing.expectEqual(b, try local.allocOne());
    try testing.expectEqual(a, try local.allocOne());
    try testing.expectEqual(c, try local.allocOne());
    _ = try local.allocOne();
    try testing.expectError(error.OutOfMemory, local.allocOne());
    try testing.expectEqual(d, try peer.allocOne());
}

test "WorkStealingHeap: cross-thread free and exhaustive stealing after OOM" {
    const gpa = testing.allocator;
    var pool: WorkStealingHeap(u8, .{
        .block_size = 1,
        .private_capacity = 0,
        .steal_attempts = 0,
    }) = undefined;
    try pool.init(gpa, 4, fixed(2));
    defer pool.deinit(gpa);

    const local = pool.getVmUser();
    const item = try local.allocOne();
    const worker = try std.Thread.spawn(
        .{},
        Memory.Heap(u8).freeOne,
        .{ pool.getUser(3), item },
    );
    worker.join();

    // A zero budget still allows a blocking scan once growth fails.
    try testing.expect(item != try local.allocOne());
    try testing.expectEqual(item, try local.allocOne());
    try testing.expectError(error.OutOfMemory, local.allocOne());

    if (@import("config").stats.counters) {
        const local_stats = pool.getUserStats(0);
        try testing.expectEqual(3, local_stats.allocations.value);
        try testing.expectEqual(0, local_stats.frees.value);

        const worker_stats = pool.getUserStats(3);
        try testing.expectEqual(0, worker_stats.allocations.value);
        try testing.expectEqual(1, worker_stats.frees.value);
    }
}

test "WorkStealingHeap: disabling stealing keeps overflow with the freeing user" {
    const gpa = testing.allocator;
    var pool: WorkStealingHeap(u8, .{
        .block_size = 1,
        .private_capacity = 0,
        .stealable_capacity = 0,
    }) = undefined;
    try pool.init(gpa, 2, fixed(1));
    defer pool.deinit(gpa);

    const local = pool.getUser(0);
    const peer = pool.getUser(1);
    const item = try local.allocOne();
    peer.freeOne(item);
    try testing.expectError(error.OutOfMemory, local.allocOne());
    try testing.expectEqual(item, try peer.allocOne());
}

test "WorkStealingHeap: reject zero and excessive user counts" {
    const gpa = testing.allocator;
    var pool: TestHeap = undefined;
    try testing.expectError(error.InvalidSlotCount, pool.init(gpa, 0, fixed(0)));

    var local: WorkStealingHeap(u8, .{ .stealable_capacity = 0 }) = undefined;
    try testing.expectError(
        error.InvalidHeapSize,
        local.init(gpa, std.math.maxInt(usize), fixed(1)),
    );
}

fn testInit(gpa: std.mem.Allocator) !void {
    var pool: TestHeap = undefined;
    try pool.init(gpa, 1, fixed(TestHeap.private_entries_limit));
    defer pool.deinit(gpa);
}

test "WorkStealingHeap: release partially initialized storage" {
    try testing.checkAllAllocationFailures(testing.allocator, testInit, .{});
}

test "WorkStealingHeap: a busy peer consumes the only limited attempt" {
    const gpa = testing.allocator;
    var pool: WorkStealingHeap(u8, .{
        .block_size = 1,
        .private_capacity = 0,
    }) = undefined;
    try pool.init(gpa, 3, fixed(3));
    defer pool.deinit(gpa);

    const local = pool.getUser(0);
    const a = try local.allocOne();
    const b = try local.allocOne();
    pool.getUser(1).freeOne(a);
    pool.getUser(2).freeOne(b);

    // Preview the first candidate without advancing the user's cursor.
    var selector = pool.users[0].selector;
    var candidates = selector.candidatesExcept(pool.stealers, 0);
    const busy = candidates.next().?.storage;
    try testing.expect(busy.mutex.tryLock());
    defer busy.mutex.unlock();

    const fresh = try local.allocOne();
    try testing.expect(fresh != a and fresh != b);
}
