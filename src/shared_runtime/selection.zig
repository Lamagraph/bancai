//! Shared peer selection policy for work-stealing queues and heaps.
const std = @import("std");

const RoundRobin = @import("selection/round_robin.zig");
const RandomStart = @import("selection/random_start.zig");
const RandomPermutation = @import("selection/random_permutation.zig");

const selection = @import("config").selection;
const SelectedStrategy = switch (selection) {
    .round_robin => RoundRobin,
    .random_start => RandomStart,
    .random_permutation => RandomPermutation,
};

/// Iterators and returned pointers borrow the slice. Keep its items at
/// stable addresses while either is in use.
pub fn Selector(comptime T: type) type {
    return SelectorWithStrategy(T, SelectedStrategy);
}

pub fn validateSlotCount(count: usize) !void {
    if (count == 0) return error.InvalidSlotCount;

    if (selection == .random_permutation and count - 1 > RandomPermutation.capacity)
        return error.InvalidSlotCount;
}

/// Round robin starts at the next worker, wrapping past the last one.
/// Distinct, reproducible seeds keep random streams worker-local.
pub fn config(index: usize) SelectedStrategy.Config {
    return switch (selection) {
        .round_robin => .{ .start = index },
        .random_start, .random_permutation => .{ .seed = index },
    };
}

fn SelectorWithStrategy(comptime T: type, comptime Strategy: type) type {
    return struct {
        const Self = @This();

        strategy: Strategy,

        pub fn init(strategy_config: Strategy.Config) Self {
            return .{ .strategy = Strategy.init(strategy_config) };
        }

        /// Let the strategy operate on dense peer indices, so the excluded
        /// item never consumes a turn or receives a random draw.
        pub fn candidatesExcept(self: *Self, items: []const T, index: usize) Iterator {
            std.debug.assert(index < items.len);

            return .{
                .items = items,
                .indices = self.strategy.indices(items.len - 1),
                .excluded = index,
            };
        }

        pub const Iterator = struct {
            items: []const T,
            indices: Strategy.Iterator,
            excluded: usize,

            pub fn next(self: *Iterator) ?*const T {
                const index = self.indices.next() orelse return null;
                const slot = if (index < self.excluded) index else index + 1;
                return &self.items[slot];
            }
        };
    };
}

const expect = std.testing.expect;

test "round robin cycles through peers after early exits" {
    const items = [_]u8{ 0, 1, 2, 3 };
    var selector = SelectorWithStrategy(u8, RoundRobin).init(.{ .start = 1 });

    for ([_]usize{ 2, 3, 0, 2, 3, 0 }) |index| {
        var it = selector.candidatesExcept(&items, 1);
        try expect(it.next() == &items[index]);
    }
}

test "each strategy visits every peer once and excludes the owner" {
    // Excluding one owner from 65 slots also exercises the full 64-bit bitmap.
    var items: [RandomPermutation.capacity + 1]u8 = undefined;

    for (&items, 0..) |*item, i| item.* = @intCast(i);

    inline for (.{ RoundRobin, RandomStart, RandomPermutation }) |Strategy| {
        var selector = SelectorWithStrategy(u8, Strategy).init(if (Strategy == RoundRobin)
            .{}
        else
            .{ .seed = 42 });

        for ([_]usize{ 1, 2, 7, 64, items.len }) |len| {
            for (0..len) |owner| {
                var seen = std.StaticBitSet(items.len).empty;
                var it = selector.candidatesExcept(items[0..len], owner);

                while (it.next()) |item| {
                    try expect(item.* != owner);
                    try expect(!seen.isSet(item.*));
                    seen.set(item.*);
                }

                try expect(seen.count() == len - 1);
                try expect(it.next() == null);
            }
        }
    }
}

test "both randomized strategies vary the first peer" {
    const items = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8 };
    const owner = items.len - 1;

    inline for (.{ RandomStart, RandomPermutation }) |Strategy| {
        var selector = SelectorWithStrategy(u8, Strategy).init(.{ .seed = 1 });
        var starts = std.StaticBitSet(items.len).empty;

        for (0..8) |_| {
            var it = selector.candidatesExcept(&items, owner);
            starts.set(it.next().?.*);
        }
        try expect(starts.count() > 1);
    }
}

test "random start preserves cyclic order" {
    const items = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8 };
    const peer_count = items.len - 1;
    var selector = SelectorWithStrategy(u8, RandomStart).init(.{ .seed = 1 });

    for (0..8) |_| {
        var it = selector.candidatesExcept(&items, peer_count);
        const first: usize = it.next().?.*;

        for (1..peer_count) |offset| {
            try expect(it.next() == &items[(first + offset) % peer_count]);
        }
    }
}

test "random permutation can visit peers in non-cyclic order" {
    const items = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8 };
    const peer_count = items.len - 1;
    var selector = SelectorWithStrategy(u8, RandomPermutation).init(.{ .seed = 1 });

    for (0..8) |_| {
        var it = selector.candidatesExcept(&items, peer_count);
        const first: usize = it.next().?.*;

        for (1..peer_count) |offset| {
            if (it.next() != &items[(first + offset) % peer_count]) return;
        }
    }
    return error.ExpectedNonCyclicOrder;
}
