const std = @import("std");

/// Iterators and returned pointers borrow the slice. Keep its items at
/// stable addresses while either is in use.
pub fn Selector(comptime T: type, comptime Strategy: type) type {
    return struct {
        const Self = @This();

        strategy: Strategy,

        pub fn init(config: Strategy.Config) Self {
            return .{ .strategy = Strategy.init(config) };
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

const RoundRobin = @import("round_robin.zig");
const expect = std.testing.expect;

test "round robin cycles through peers after early exits" {
    const items = [_]u8{ 0, 1, 2, 3 };
    var selector = Selector(u8, RoundRobin).init(.{ .start = 1 });

    for ([_]usize{ 2, 3, 0, 2, 3, 0 }) |index| {
        var it = selector.candidatesExcept(&items, 1);
        try expect(it.next() == &items[index]);
    }
}
