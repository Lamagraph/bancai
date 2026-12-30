const std = @import("std");
const testing = std.testing;

const Memory = @import("../memory.zig");
const MemorySource = Memory.MemorySource;
const Selection = @import("../selection.zig");
const Global = @import("work_stealing/global_pool.zig");

pub const Options = struct {
    block_size: usize = 8,
    private_capacity: usize = 2,
    stealable_capacity: usize = 16,
    steal_attempts: ?usize = null,
    sharing: Global.Sharing = .pool,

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

    const GlobalPool = Global.GlobalPool(T, block_size, options.sharing);

    const StealableCache = @import("work_stealing/stealable_cache.zig").StealableCache(
        T,
        block_size,
        options.stealable_capacity,
    );

    const Stealer = StealableCache.Stealer;
    const Selector = Selection.Selector(Stealer);

    return struct {
        const Self = @This();

        pub const entry_size = @sizeOf(Entry);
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
        /// If the reserve cannot fill all private caches, leave it in the
        /// global pool for any worker.
        pub fn init(
            self: *Self,
            gpa: std.mem.Allocator,
            source: *MemorySource,
            user_count: usize,
            config: Memory.Config,
            reserve: usize,
        ) !void {
            if (options.sharing != .pool and user_count != 1) {
                return error.InvalidSlotCount;
            }

            if (StealableCache.stealing_enabled) {
                try Selection.validateSlotCount(user_count);
            } else if (user_count == 0) {
                return error.InvalidSlotCount;
            }

            self.global_pool = try GlobalPool.init(gpa, source, config, reserve);
            errdefer self.global_pool.deinit();

            const prefill = reserve / user_count >= PrivateCache.entries_limit;
            try self.initUsers(gpa, user_count, prefill);
        }

        fn initUsers(
            self: *Self,
            gpa: std.mem.Allocator,
            user_count: usize,
            prefill: bool,
        ) !void {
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

                if (prefill) user.prefillPrivateCache();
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

        /// The VM and worker zero take turns using the same cache.
        pub fn getVmUser(self: *Self) Heap {
            return self.getUser(0);
        }
    };
}

test "WorkStealingHeap: reuse the only entry after another thread frees it" {
    const Heap = WorkStealingHeap(u8, .{ .block_size = 1, .private_capacity = 0 });
    const gpa = testing.allocator;
    var source = MemorySource.init(gpa, Heap.entry_size);
    defer source.deinit();

    var pool: Heap = undefined;
    try pool.init(gpa, &source, 2, .{ .initial_heap_entries = 1 }, 1);
    defer pool.deinit(gpa);

    const local = pool.getVmUser();
    const item = try local.allocOne();
    try testing.expectError(error.OutOfMemory, local.allocOne());

    const worker = try std.Thread.spawn(
        .{},
        Memory.Heap(u8).freeOne,
        .{ pool.getUser(1), item },
    );
    worker.join();

    const reused = try local.allocOne();
    defer local.freeOne(reused);
    try testing.expectEqual(item, reused);
}

test {
    _ = @import("work_stealing/private_cache.zig");
    _ = @import("work_stealing/global_pool.zig");
    _ = @import("work_stealing/stealable_cache.zig");
}
