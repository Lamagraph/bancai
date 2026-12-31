const std = @import("std");

const Memory = @import("../memory.zig");
const Heap = Memory.Heap;
const Usage = Memory.Usage;
const BuildConfig = @import("config");

pub fn BasicHeap(comptime T: type) type {
    return struct {
        const Self = @This();

        // WARNING:(kogora) In Debug, Zig 0.17 may copy the entire union just to
        // check its tag. TSan can report a race when findFree scans an occupied
        // entry while a worker modifies its item.
        // https://codeberg.org/ziglang/zig/issues/36982
        const Entry = union(enum) {
            free: void,
            item: T,
        };

        entries: []Entry,
        free_idx: usize,
        capacity: usize,
        free_count: usize,
        peak: if (BuildConfig.debug_printing.print_memory_usage) usize else void,

        /// Pass the same allocator to deinit.
        pub fn init(gpa: std.mem.Allocator, capacity: usize) !Self {
            const entries = try gpa.alloc(Entry, capacity);
            @memset(entries, .free);

            return .{
                .entries = entries,
                .capacity = capacity,
                .free_idx = 0,
                .free_count = capacity,
                .peak = if (BuildConfig.debug_printing.print_memory_usage) 0 else {},
            };
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.free(self.entries);
        }

        const vtable: Heap(T).VTable = .{
            .allocOne = allocOne,
            .freeOne = freeOne,
            .getUsage = getUsage,
        };

        pub fn heap(self: *Self) Heap(T) {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn allocOne(ctx: *anyopaque) !*T {
            const self: *Self = @ptrCast(@alignCast(ctx));

            if (self.findFree()) |idx| {
                self.free_idx = idx;
                self.entries[idx] = .{ .item = undefined };
                self.free_count -= 1;

                if (BuildConfig.debug_printing.print_memory_usage) {
                    const used = self.capacity - self.free_count;
                    self.peak = @max(self.peak, used);
                }

                return &self.entries[idx].item;
            }

            return error.OutOfMemory;
        }

        fn findFree(self: *Self) ?usize {
            if (self.free_count == 0) return null;

            for (self.free_idx..self.capacity) |idx|
                if (self.entries[idx] == .free) return idx;

            for (0..self.free_idx) |idx|
                if (self.entries[idx] == .free) return idx;

            return null;
        }

        fn freeOne(ctx: *anyopaque, elem: *T) void {
            const self: *Self = @ptrCast(@alignCast(ctx));

            const entry: *Entry = @fieldParentPtr("item", elem);

            if (BuildConfig.debug_printing.print_frees and entry.* == .free) {
                std.debug.print("Double-free\n", .{});
                return;
            }

            entry.* = .free;
            self.free_count += 1;
        }

        fn getUsage(ctx: *anyopaque) Usage {
            if (BuildConfig.debug_printing.print_memory_usage) {
                const self: *Self = @ptrCast(@alignCast(ctx));
                const used = self.entries.len - self.free_count;
                defer self.peak = used;

                return .{
                    .used = used,
                    .free = self.free_count,
                    .peak = self.peak,
                };
            } else {
                unreachable;
            }
        }

        /// The iterator and its results borrow the heap. Keep it unchanged
        /// until the traversal finishes.
        pub fn occupied(self: *const Self) Iterator {
            return .{ .remaining = self.entries };
        }

        pub const Iterator = struct {
            remaining: []const Entry,

            pub fn next(self: *Iterator) ?*const T {
                while (self.remaining.len > 0) {
                    const entry = &self.remaining[0];
                    self.remaining = self.remaining[1..];

                    if (entry.* == .item) return &entry.item;
                }

                return null;
            }
        };
    };
}
