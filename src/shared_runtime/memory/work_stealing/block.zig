const std = @import("std");

/// A nonempty list of free entries. Only newly allocated blocks are contiguous.
pub fn Block(comptime T: type) type {
    return struct {
        const Self = @This();
        const Entry = @import("../entry.zig").Entry(T);

        head: *Entry,
        tail: *Entry,
        count: usize,

        pub fn init(entries: []Entry) Self {
            std.debug.assert(entries.len > 0);
            Entry.initList(entries);

            return .{
                .head = &entries[0],
                .tail = &entries[entries.len - 1],
                .count = entries.len,
            };
        }

        /// Describe the first count entries without detaching the rest of the list.
        pub fn fromHead(head: *Entry, count: usize) Self {
            std.debug.assert(count > 0);

            var tail = head;

            for (1..count) |_| tail = tail.next.?;

            return .{
                .head = head,
                .tail = tail,
                .count = count,
            };
        }
    };
}
