const RoundRobin = @This();

start: usize,

pub const Config = struct {
    start: usize = 0,
};

pub fn init(config: Config) RoundRobin {
    return .{ .start = config.start };
}

pub fn indices(self: *RoundRobin, len: usize) Iterator {
    const start = if (len == 0) 0 else self.start % len;

    if (len != 0) self.start = advance(start, len);

    return .{ .index = start, .remaining = len, .len = len };
}

fn advance(index: usize, len: usize) usize {
    return if (index + 1 == len) 0 else index + 1;
}

pub const Iterator = struct {
    index: usize,
    remaining: usize,
    len: usize,

    pub fn next(self: *Iterator) ?usize {
        if (self.remaining == 0) return null;

        const index = self.index;
        self.index = advance(index, self.len);
        self.remaining -= 1;
        return index;
    }
};
