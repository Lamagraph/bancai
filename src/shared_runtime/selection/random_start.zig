//! Start each cyclic traversal at a uniformly chosen candidate.
const std = @import("std");
const Self = @This();

prng: std.Random.DefaultPrng,

pub const Config = struct { seed: u64 };
pub const Iterator = @import("round_robin.zig").Iterator;

pub fn init(config: Config) Self {
    return .{ .prng = .init(config.seed) };
}

pub fn indices(self: *Self, len: usize) Iterator {
    const start = if (len < 2) 0 else self.prng.random().uintLessThan(usize, len);
    return .{ .index = start, .remaining = len, .len = len };
}
