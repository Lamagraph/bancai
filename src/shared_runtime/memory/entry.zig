const std = @import("std");

/// A free entry stores the link in the space reserved for the value.
pub fn Entry(comptime T: type) type {
    return union {
        const Self = @This();

        value: T,
        next: ?*Self,

        pub fn initList(entries: []Self) void {
            for (entries, 0..) |*entry, i| {
                entry.* = .{
                    .next = if (i + 1 < entries.len) &entries[i + 1] else null,
                };
            }
        }

        /// Replace the free-list link with an uninitialized value.
        pub fn claimValue(self: *Self) *T {
            self.* = .{ .value = undefined };
            return &self.value;
        }

        /// The pointer must come from claimValue on an entry of this type.
        pub fn fromValue(value: *T) *Self {
            return @alignCast(@fieldParentPtr("value", value));
        }
    };
}

test "Entry: list order and pointer round trip" {
    const Aligned = struct { field: u8 align(32) };

    inline for (.{ u8, usize, [12]u8, Aligned }) |T| {
        var entries: [3]Entry(T) = undefined;
        Entry(T).initList(&entries);
        var head: ?*Entry(T) = &entries[0];

        for (&entries) |*entry| {
            try std.testing.expectEqual(entry, head);
            head = entry.next;
            const value = entry.claimValue();
            try std.testing.expectEqual(&entry.value, value);
            try std.testing.expectEqual(entry, Entry(T).fromValue(value));
        }

        try std.testing.expectEqual(null, head);
    }
}
