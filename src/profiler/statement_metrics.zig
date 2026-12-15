//! Store cumulative values when an active pair statement starts, then its
//! deltas when it finishes.
const std = @import("std");
const Config = @import("config");
const Runtime = @import("shared_runtime");
const FetcherStats = Runtime.EquationFetcher.Stats;
const HeapStats = Runtime.Memory.Stats;

const StatementMetrics = @This();

vm: struct {
    elapsed_ns: u64 = 0,
    assignments: u64 = 0,
} = .{},
workers: []Worker = &.{},

fn fetcherDelta(current: FetcherStats, previous: FetcherStats) FetcherStats {
    var result = current;
    result.pushes.value -= previous.pushes.value;
    result.empty_pops.value -= previous.empty_pops.value;
    result.successful_pops.value -= previous.successful_pops.value;
    return result;
}

fn heapDelta(current: HeapStats, previous: HeapStats) HeapStats {
    var result = current;
    result.allocations.value -= previous.allocations.value;
    result.frees.value -= previous.frees.value;
    return result;
}

pub const Worker = struct {
    core: struct {
        interactions: u64 = 0,
        busy_ns: u64 = 0,
        searching_ns: u64 = 0,
        applicant_ns: u64 = 0,
    } = .{},
    fetcher: FetcherStats = .{},
    agent_heap: HeapStats = .{},
    name_heap: HeapStats = .{},

    /// Only timed parallel statements have worker state durations.
    pub fn delta(current: Worker, previous: Worker, elapsed_ns: ?u64) Worker {
        var result = current;

        if (Config.stats.counters) {
            result.core.interactions -= previous.core.interactions;
            result.fetcher = fetcherDelta(current.fetcher, previous.fetcher);
            result.agent_heap = heapDelta(current.agent_heap, previous.agent_heap);
            result.name_heap = heapDelta(current.name_heap, previous.name_heap);
        }

        if (elapsed_ns) |elapsed| {
            const core = &result.core;
            core.busy_ns -= previous.core.busy_ns;
            core.searching_ns -= previous.core.searching_ns;
            core.applicant_ns = elapsed - core.busy_ns - core.searching_ns;
        }

        return result;
    }
};

pub const Totals = struct {
    statements: u32 = 0,
    elapsed_ns: u64 = 0,
    interactions: u64 = 0,
    empty_pops: u64 = 0,
    successful_pops: u64 = 0,
    busy_ns: u64 = 0,

    pub fn add(self: *Totals, other: Totals) void {
        self.statements += other.statements;
        self.elapsed_ns += other.elapsed_ns;
        self.interactions += other.interactions;
        self.empty_pops += other.empty_pops;
        self.successful_pops += other.successful_pops;
        self.busy_ns += other.busy_ns;
    }
};

pub fn totals(self: StatementMetrics) Totals {
    var result: Totals = .{ .statements = 1, .elapsed_ns = self.vm.elapsed_ns };

    for (self.workers) |worker| {
        if (Config.stats.counters) {
            result.interactions += worker.core.interactions;
            result.empty_pops += worker.fetcher.empty_pops.value;
            result.successful_pops += worker.fetcher.successful_pops.value;
        }

        if (Config.stats.timers) {
            result.busy_ns += worker.core.busy_ns;
        }
    }

    return result;
}

test "a worker without assignments spends the entire statement in applicant" {
    if (!Config.stats.timers) {
        return;
    }

    const idle: Worker = .{ .core = .{ .busy_ns = 17, .searching_ns = 3 } };
    const worker = idle.delta(idle, 50);
    try std.testing.expectEqual(0, worker.core.busy_ns);
    try std.testing.expectEqual(0, worker.core.searching_ns);
    try std.testing.expectEqual(50, worker.core.applicant_ns);
}
