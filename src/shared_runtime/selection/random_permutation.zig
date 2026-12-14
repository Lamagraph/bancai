//! Sample without replacement. Only draw a peer when the caller needs it.
const std = @import("std");
const Self = @This();

prng: std.Random.DefaultPrng,

pub const Config = struct { seed: u64 };
pub const capacity = 64;
const Candidates = std.StaticBitSet(capacity);

pub fn init(config: Config) Self {
    return .{ .prng = .init(config.seed) };
}

/// The iterator borrows this generator until the traversal ends.
pub fn indices(self: *Self, len: usize) Iterator {
    std.debug.assert(len <= capacity);

    var remaining = Candidates.empty;
    remaining.setRangeValue(.{ .start = 0, .end = len }, true);

    return .{ .random = self.prng.random(), .remaining = remaining };
}

pub const Iterator = struct {
    random: std.Random,
    remaining: Candidates,

    pub fn next(self: *Iterator) ?usize {
        const count = self.remaining.count();

        if (count == 0) return null;

        const rank = if (count == 1) 0 else self.random.uintLessThan(usize, count);
        const index = self.indexAtRank(rank);

        self.remaining.unset(index);
        return index;
    }

    fn indexAtRank(self: *const Iterator, rank: usize) usize {
        var candidates = self.remaining.iterator(.{});

        for (0..rank) |_| _ = candidates.next();

        return candidates.next().?;
    }
};
