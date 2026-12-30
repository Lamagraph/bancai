const std = @import("std");
const testing = std.testing;

const Memory = @import("../memory.zig");
const MemorySource = Memory.MemorySource;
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
    const Block = @import("work_stealing/block.zig").Block(T);

    const PrivateCache = @import("work_stealing/private_cache.zig").PrivateCache(
        T,
        block_size,
        private_capacity,
    );

    const GlobalPool = @import("work_stealing/global_pool.zig").GlobalPool(T, block_size);

    const StealableCache = @import("work_stealing/stealable_cache.zig").StealableCache(
        T,
        block_size,
        options.stealable_capacity,
    );

    const Stealer = StealableCache.Stealer;
    const Selector = Selection.Selector(Stealer);

    return struct {
        const Self = @This();

        pub const private_entries_limit = PrivateCache.entries_limit;

        global_pool: GlobalPool,
        users: []User,
        stealable_caches: []StealableCache,
        stealers: []Stealer,

        const User = struct {
            index: usize align(std.atomic.cache_line),

            private_cache: PrivateCache = .init(),
            cache_owner: StealableCache.Owner,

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
            fn prefillPrivateCache(self: *User) void {
                var remaining: usize = PrivateCache.entries_limit;

                while (remaining > 0) {
                    const count = @min(remaining, block_size);
                    const block = self.global_pool.reserveInitialBlock(count);

                    self.private_cache.pushBlock(block);
                    remaining -= count;
                }
            }

            fn heap(self: *User) Heap {
                return .{ .ptr = self, .vtable = &vtable };
            }

            fn allocOne(ctx: *anyopaque) Heap.Error!*T {
                const self: *User = @ptrCast(@alignCast(ctx));

                if (self.private_cache.allocOne()) |entry| {
                    return entry.claimValue();
                }

                const block = try self.acquireBlock();
                self.private_cache.pushBlock(block);

                return self.private_cache.allocOne().?.claimValue();
            }

            fn freeOne(ctx: *anyopaque, elem: *T) void {
                const self: *User = @ptrCast(@alignCast(ctx));
                const entry = Entry.fromValue(elem);

                if (self.private_cache.freeOne(entry)) |block| {
                    self.cache_owner.pushBlock(block);
                }
            }

            fn acquireBlock(self: *User) !Block {
                if (self.cache_owner.popBlock()) |block| {
                    return block;
                }

                if (self.stealBlock(.limited)) |block| {
                    return block;
                }

                return self.global_pool.allocBlock() catch |err| switch (err) {
                    error.OutOfMemory => self.stealBlock(.exhaustive) orelse return err,
                };
            }

            fn stealBlock(self: *User, comptime mode: StealMode) ?Block {
                if (!StealableCache.stealing_enabled) {
                    return null;
                }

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
                        .limited => peer.tryStealBlock(),
                        .exhaustive => peer.stealBlock(),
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
            source: *MemorySource,
            user_count: usize,
            config: Memory.Config,
        ) !void {
            if (StealableCache.stealing_enabled) {
                try Selection.validateSlotCount(user_count);
            } else if (user_count == 0) {
                return error.InvalidSlotCount;
            }

            const entries_per_user = config.initial_heap_entries / user_count;

            if (entries_per_user < PrivateCache.entries_limit) {
                return error.InvalidHeapSize;
            }

            self.global_pool = try GlobalPool.init(gpa, source, config);
            errdefer self.global_pool.deinit();

            self.users = try gpa.alloc(User, user_count);
            errdefer gpa.free(self.users);

            self.stealable_caches = try gpa.alloc(StealableCache, user_count);
            errdefer gpa.free(self.stealable_caches);

            self.stealers = try gpa.alloc(Stealer, user_count);

            const steal_limit = options.stealLimit(user_count);

            for (self.users, self.stealable_caches, 0..) |*user, *cache, index| {
                cache.* = .{};
                self.stealers[index] = cache.stealer();

                user.* = .{
                    .index = index,
                    .cache_owner = cache.owner(),
                    .selector = .init(Selection.config(index)),
                    .stealers = self.stealers,
                    .steal_limit = steal_limit,
                    .global_pool = &self.global_pool,
                };

                user.prefillPrivateCache();
            }
        }

        /// Stop all users, including the VM, before releasing the heap.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.free(self.stealers);
            gpa.free(self.stealable_caches);
            gpa.free(self.users);
            self.global_pool.deinit();
        }

        /// Copies share one user. Only one thread may use each index at a time.
        pub fn getUser(self: *Self, index: usize) Heap {
            return self.users[index].heap();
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

fn fixedConfig(entries: usize) Memory.Config {
    const Entry = @import("entry.zig").Entry(u8);
    return .{
        .initial_heap_entries = entries,
        .max_heap_size = entries * @sizeOf(Entry),
    };
}

test "WorkStealingHeap: prefill private caches and keep them exclusive" {
    const gpa = testing.allocator;
    const user_count = 2;
    const required = user_count * TestHeap.private_entries_limit;
    const config = fixedConfig(required);
    var source = MemorySource.init(gpa, config.max_heap_size);
    defer source.deinit();

    var pool: TestHeap = undefined;

    var too_small = config;
    too_small.initial_heap_entries -= 1;
    try testing.expectError(
        error.InvalidHeapSize,
        pool.init(gpa, &source, user_count, too_small),
    );
    try pool.init(gpa, &source, user_count, config);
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

test "WorkStealingHeap: local caches, peer caches, then the global pool" {
    const gpa = testing.allocator;
    const config = fixedConfig(5);
    var source = MemorySource.init(gpa, config.max_heap_size);
    defer source.deinit();

    var pool: WorkStealingHeap(u8, .{
        .block_size = 1,
        .private_capacity = 1,
    }) = undefined;
    try pool.init(gpa, &source, 2, config);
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
    const config = fixedConfig(2);
    var source = MemorySource.init(gpa, config.max_heap_size);
    defer source.deinit();

    var pool: WorkStealingHeap(u8, .{
        .block_size = 1,
        .private_capacity = 0,
        .steal_attempts = 0,
    }) = undefined;
    try pool.init(gpa, &source, 4, config);
    defer pool.deinit(gpa);

    const local = pool.getVmUser();
    const item = try local.allocOne();
    const worker = try std.Thread.spawn(
        .{},
        Memory.Heap(u8).freeOne,
        .{ pool.getUser(3), item },
    );
    worker.join();

    // Zero steal attempts still allow a blocking scan once growth fails.
    try testing.expect(item != try local.allocOne());
    try testing.expectEqual(item, try local.allocOne());
    try testing.expectError(error.OutOfMemory, local.allocOne());
}

test "WorkStealingHeap: disabling stealing keeps overflow with the freeing user" {
    const gpa = testing.allocator;
    const config = fixedConfig(1);
    var source = MemorySource.init(gpa, config.max_heap_size);
    defer source.deinit();

    var pool: WorkStealingHeap(u8, .{
        .block_size = 1,
        .private_capacity = 0,
        .stealable_capacity = 0,
    }) = undefined;
    try pool.init(gpa, &source, 2, config);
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
    const config = Memory.Config{ .initial_heap_entries = 1 };
    var source = MemorySource.init(gpa, null);
    defer source.deinit();

    var pool: TestHeap = undefined;
    try testing.expectError(
        error.InvalidSlotCount,
        pool.init(gpa, &source, 0, config),
    );

    var local: WorkStealingHeap(u8, .{
        .stealable_capacity = 0,
    }) = undefined;
    try testing.expectError(
        error.InvalidHeapSize,
        local.init(gpa, &source, std.math.maxInt(usize), config),
    );
}

fn testInit(gpa: std.mem.Allocator) !void {
    var source = MemorySource.init(gpa, null);
    defer source.deinit();

    var pool: TestHeap = undefined;
    try pool.init(gpa, &source, 1, .{
        .initial_heap_entries = TestHeap.private_entries_limit,
    });
    defer pool.deinit(gpa);
}

test "WorkStealingHeap: release partially initialized storage" {
    try testing.checkAllAllocationFailures(testing.allocator, testInit, .{});
}

test "WorkStealingHeap: a busy peer consumes the only limited attempt" {
    const gpa = testing.allocator;
    var source = MemorySource.init(gpa, null);
    defer source.deinit();

    var pool: WorkStealingHeap(u8, .{
        .block_size = 1,
        .private_capacity = 0,
    }) = undefined;
    try pool.init(gpa, &source, 3, .{ .initial_heap_entries = 3 });
    defer pool.deinit(gpa);

    const local = pool.getUser(0);
    const a = try local.allocOne();
    const b = try local.allocOne();
    pool.getUser(1).freeOne(a);
    pool.getUser(2).freeOne(b);

    // Preview the first candidate without advancing the user's cursor.
    var selector = pool.users[0].selector;
    var candidates = selector.candidatesExcept(pool.stealers, 0);
    const busy = candidates.next().?.cache;
    try testing.expect(busy.mutex.tryLock());
    defer busy.mutex.unlock();

    const fresh = try local.allocOne();
    try testing.expect(fresh != a and fresh != b);
}

test {
    _ = @import("work_stealing/private_cache.zig");
    _ = @import("work_stealing/global_pool.zig");
    _ = @import("work_stealing/stealable_cache.zig");
}
