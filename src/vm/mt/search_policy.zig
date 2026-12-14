//! Only the VM thread owns this policy. Bits identify slots, not core IDs.
const std = @import("std");
const Config = @import("../config.zig").Config;

const Self = @This();

pub const SlotSet = std.StaticBitSet(Config.max_core_cnt);

pub const Snapshot = struct {
    busy: SlotSet = .empty,
    searching: SlotSet = .empty,
    applicants: SlotSet = .empty,
};

pub const Decision = union(enum) {
    wait,
    finish,
    search: SlotSet,
};

assigned: SlotSet = .empty,

pub fn start(self: *Self, applicants: SlotSet) SlotSet {
    std.debug.assert(applicants.count() != 0);
    self.assigned = takeFirst(applicants, 1);
    return self.assigned;
}

pub fn decide(self: *Self, snapshot: Snapshot) Decision {
    if (snapshot.searching.count() != 0) return .wait;

    if (snapshot.busy.count() == 0) {
        self.assigned = .empty;
        return .finish;
    }

    if (snapshot.applicants.count() == 0) {
        self.assigned = .empty;
        return .wait;
    }

    const count = if (self.assigned.subsetOf(snapshot.busy))
        self.assigned.count() + 1
    else
        1;
    self.assigned = takeFirst(snapshot.applicants, count);
    return .{ .search = self.assigned };
}

fn takeFirst(applicants: SlotSet, count: usize) SlotSet {
    var selected = SlotSet.empty;
    var it = applicants.iterator(.{});

    for (0..count) |_| {
        selected.set(it.next() orelse break);
    }

    return selected;
}

fn slots(indices: []const usize) SlotSet {
    var result = SlotSet.empty;

    for (indices) |index| result.set(index);

    return result;
}

test "a new round starts with the first available worker" {
    var policy: Self = .{};
    const first = policy.start(slots(&.{ 1, 2, 3 }));

    try std.testing.expectEqual(slots(&.{1}), first);
    try std.testing.expectEqual(first, policy.assigned);
}

test "each successful group grows the next search by one" {
    var policy: Self = .{};
    _ = policy.start(slots(&.{ 0, 1, 2, 3, 4, 5, 6 }));

    const second = policy.decide(.{
        .busy = slots(&.{0}),
        .applicants = slots(&.{ 1, 2, 3, 4, 5, 6 }),
    });
    try std.testing.expectEqual(slots(&.{ 1, 2 }), second.search);

    const third = policy.decide(.{
        .busy = slots(&.{ 0, 1, 2 }),
        .applicants = slots(&.{ 3, 4, 5, 6 }),
    });
    try std.testing.expectEqual(slots(&.{ 3, 4, 5 }), third.search);
    try std.testing.expectEqual(third.search, policy.assigned);
}

test "growth is capped by the number of available workers" {
    var policy: Self = .{ .assigned = slots(&.{ 0, 1, 2 }) };
    const decision = policy.decide(.{
        .busy = slots(&.{ 0, 1, 2 }),
        .applicants = slots(&.{ 3, 4 }),
    });

    try std.testing.expectEqual(slots(&.{ 3, 4 }), decision.search);
    try std.testing.expectEqual(decision.search, policy.assigned);
}

test "unrelated busy workers cannot compensate for a failed search" {
    var policy: Self = .{ .assigned = slots(&.{ 2, 4 }) };
    const decision = policy.decide(.{
        .busy = slots(&.{ 0, 1, 2 }),
        .applicants = slots(&.{ 3, 4, 5 }),
    });

    try std.testing.expectEqual(slots(&.{3}), decision.search);
}

test "unrelated wakeups preserve the group until every search has ended" {
    const group = slots(&.{ 2, 3 });
    var policy: Self = .{ .assigned = group };
    const decision = policy.decide(.{
        .busy = slots(&.{ 1, 2 }),
        .searching = slots(&.{3}),
        .applicants = slots(&.{0}),
    });

    try std.testing.expect(decision == .wait);
    try std.testing.expectEqual(group, policy.assigned);
}

test "a pending search prevents completion even with no busy workers" {
    var policy: Self = .{ .assigned = slots(&.{0}) };
    const decision = policy.decide(.{ .searching = slots(&.{0}) });

    try std.testing.expect(decision == .wait);
}

test "saturation resets the next search to one worker" {
    var policy: Self = .{ .assigned = slots(&.{ 0, 1 }) };
    const saturated = policy.decide(.{ .busy = slots(&.{ 0, 1, 2, 3 }) });
    try std.testing.expect(saturated == .wait);
    try std.testing.expectEqual(SlotSet.empty, policy.assigned);

    const next = policy.decide(.{
        .busy = slots(&.{ 0, 1 }),
        .applicants = slots(&.{ 2, 3 }),
    });
    try std.testing.expectEqual(slots(&.{2}), next.search);
}

test "a round ends when no workers are busy or searching" {
    var policy: Self = .{ .assigned = slots(&.{ 1, 2 }) };
    const decision = policy.decide(.{ .applicants = slots(&.{ 0, 1, 2 }) });

    try std.testing.expect(decision == .finish);
    try std.testing.expectEqual(SlotSet.empty, policy.assigned);
}
