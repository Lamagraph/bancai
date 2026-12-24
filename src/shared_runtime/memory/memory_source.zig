//! Both heaps share one byte budget. Callers own their buffers until free.
const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Self = @This();

const Budget = struct {
    limit: usize,
    remaining: usize,
};

gpa: Allocator,
budget: ?Budget,
mutex: std.atomic.Mutex = .unlocked,

pub fn init(gpa: Allocator, max_bytes: ?usize) Self {
    return .{
        .gpa = gpa,
        .budget = if (max_bytes) |limit|
            .{ .limit = limit, .remaining = limit }
        else
            null,
    };
}

pub fn deinit(self: *Self) void {
    if (self.budget) |budget| {
        std.debug.assert(budget.remaining == budget.limit);
    }
}

/// The allocator borrows this source. Its caller must have exclusive access.
pub fn allocator(self: *Self) Allocator {
    return .{
        .ptr = self,
        .vtable = &.{
            .alloc = allocBytes,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = freeBytes,
        },
    };
}

/// Shares the source mutex with allocAtMost.
pub fn threadSafeAllocator(self: *Self) Allocator {
    return .{
        .ptr = self,
        .vtable = &.{
            .alloc = allocBytesLocked,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = freeBytesLocked,
        },
    };
}

/// Allocate the exact count while the source is exclusive.
pub fn alloc(self: *Self, comptime T: type, count: usize) ![]T {
    return self.allocator().alloc(T, count);
}

/// Allocate at least one item. Hold the mutex from the budget check
/// through the allocation so another pool cannot spend the same bytes.
pub fn allocAtMost(
    self: *Self,
    comptime T: type,
    max_count: usize,
) ![]T {
    self.lock();
    defer self.mutex.unlock();

    const count = self.availableCount(T, max_count);

    if (count == 0) return error.OutOfMemory;

    return self.alloc(T, count);
}

fn availableCount(self: *const Self, comptime T: type, max_count: usize) usize {
    const budget = self.budget orelse return max_count;

    if (@sizeOf(T) == 0) return max_count;

    return @min(max_count, budget.remaining / @sizeOf(T));
}

/// Free the entire original slice while the source is exclusive.
pub fn free(self: *Self, items: anytype) void {
    self.allocator().free(items);
}

fn fromContext(ctx: *anyopaque) *Self {
    return @ptrCast(@alignCast(ctx));
}

fn allocBytes(
    ctx: *anyopaque,
    len: usize,
    alignment: std.mem.Alignment,
    ret_addr: usize,
) ?[*]u8 {
    const self = fromContext(ctx);

    if (self.budget) |budget| {
        if (len > budget.remaining) return null;
    }

    const ptr = self.gpa.rawAlloc(len, alignment, ret_addr) orelse return null;

    if (self.budget) |*budget| {
        budget.remaining -= len;
    }

    return ptr;
}

fn freeBytes(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    ret_addr: usize,
) void {
    const self = fromContext(ctx);

    if (self.budget) |*budget| {
        budget.remaining += memory.len;
    }

    self.gpa.rawFree(memory, alignment, ret_addr);
}

fn allocBytesLocked(
    ctx: *anyopaque,
    len: usize,
    alignment: std.mem.Alignment,
    ret_addr: usize,
) ?[*]u8 {
    const self = fromContext(ctx);

    self.lock();
    defer self.mutex.unlock();

    return allocBytes(ctx, len, alignment, ret_addr);
}

fn freeBytesLocked(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    ret_addr: usize,
) void {
    const self = fromContext(ctx);

    self.lock();
    defer self.mutex.unlock();

    freeBytes(ctx, memory, alignment, ret_addr);
}

fn lock(self: *Self) void {
    while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
}

test "MemorySource: preserve entry alignment and check allocation bounds" {
    const Aligned = struct { field: u8 align(64) };
    var source = Self.init(testing.allocator, null);
    defer source.deinit();

    try testing.expect(source.budget == null);

    const entries = try source.alloc(Aligned, 2);
    defer source.free(entries);

    try testing.expectEqual(2, entries.len);
    try testing.expectError(error.OutOfMemory, source.allocAtMost(Aligned, 0));
    try testing.expectError(
        error.OutOfMemory,
        source.alloc(Aligned, std.math.maxInt(usize)),
    );
}

test "MemorySource: both allocators and typed calls share one budget" {
    const Large = [176]u8;
    const Small = [24]u8;
    var source = Self.init(testing.allocator, 400);
    defer source.deinit();

    const large = try source.allocAtMost(Large, 3);
    defer source.free(large);

    try testing.expectEqual(2, large.len);
    try testing.expectError(error.OutOfMemory, source.allocAtMost(Large, 1));

    const shared = source.threadSafeAllocator();
    try testing.expectError(error.OutOfMemory, shared.alloc(Small, 3));

    {
        const small = try shared.alloc(Small, 2);
        defer shared.free(small);

        const local = source.allocator();
        try testing.expectError(error.OutOfMemory, local.alloc(Small, 1));
    }

    const reused = try source.allocAtMost(Small, 3);
    defer source.free(reused);
    try testing.expectEqual(2, reused.len);
}

test "MemorySource: zero budget permits only empty allocations" {
    var source = Self.init(testing.allocator, 0);
    defer source.deinit();

    const empty = try source.alloc(u8, 0);
    defer source.free(empty);

    try testing.expectError(error.OutOfMemory, source.alloc(u8, 1));
}
