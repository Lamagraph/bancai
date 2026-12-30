//! Profiles reductions, counts interactions and samples live agents.
const Self = @This();

const std = @import("std");

pub const Printing = @import("printing.zig");
const Exporter = @import("exporter.zig");

const Config = @import("config");

const Runtime = @import("shared_runtime");
const Memory = Runtime.Memory;
const Types = Runtime.Types;

const Agent = Types.Agent;
const BasicAgentHeap = Memory.BasicHeap(Agent.WithPortCapacity(Types.max_ports));

pub const ProfiledHeap = *const BasicAgentHeap;

// TODO:(kogora) Support per-ID snapshots across multiple agent classes.
pub const profile_agent_counts = Config.agent_classes == 1 and
    Config.heap == .basic and
    Config.debug_printing.benchmark and
    Config.debug_printing.print_memory_usage;

pub const any_analysis = Config.debug_printing.benchmark or Config.debug_printing.print_memory_usage;

interaction_count: u64,
profiling_window: ?u64,
stmt_cnt: u32,

current_statement: Statement,
timer: Timer,

exporter: ?Exporter,

runtime: *const Runtime,

pub const RootPair = struct {
    lhs: Agent.Id,
    rhs: Agent.Id,
};

const Timer = struct {
    st: std.Io.Timestamp,
    io: std.Io,

    fn start(self: *Timer) void {
        self.st = std.Io.Clock.awake.now(self.io);
    }

    fn stop(self: *Timer) std.Io.Duration {
        const end = std.Io.Clock.awake.now(self.io);
        return self.st.durationTo(end);
    }

    fn init(io: std.Io) Timer {
        return .{
            .io = io,
            .st = undefined,
        };
    }
};

pub const RunResult = struct {
    elapsed_time: f64,
    interaction_count: u64,

    fn debugPrint(self: RunResult) void {
        std.debug.print("{} interaction{s} in {}s\n", .{
            self.interaction_count,
            if (self.interaction_count != 1) "s" else "",
            self.elapsed_time,
        });
    }

    // csv

    pub fn getResultLine(self: RunResult, gpa: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(gpa, "{},{}\n", .{ self.interaction_count, self.elapsed_time });
    }

    pub fn getHeader() []const u8 {
        return "Interactions,Time(s)\n";
    }
};

const agent_id_limit = 1024;
const AgentCount = struct {
    id: Agent.Id,
    count: usize,
};

pub const AgentSnapshot = struct {
    interaction_count: u64,
    total_agents: u64,
    agent_counts: []AgentCount,

    fn capture(
        gpa: std.mem.Allocator,
        interaction_count: u64,
        heap: ProfiledHeap,
    ) !AgentSnapshot {
        var counts: [agent_id_limit]usize = @splat(0);
        var distinct: usize = 0;
        var total: u64 = 0;
        var items = heap.occupied();

        while (items.next()) |storage| {
            const id = storage.agent.id;

            if (id >= counts.len) return error.AgentIdTooLarge;

            if (counts[id] == 0) distinct += 1;

            counts[id] += 1;
            total += 1;
        }

        const agent_counts = try gpa.alloc(AgentCount, distinct);
        var index: usize = 0;

        for (counts, 0..) |count, id| {
            if (count == 0) continue;

            agent_counts[index] = .{ .id = @intCast(id), .count = count };
            index += 1;
        }

        return .{
            .interaction_count = interaction_count,
            .total_agents = total,
            .agent_counts = agent_counts,
        };
    }

    fn debugPrint(self: AgentSnapshot, runtime: *const Runtime) void {
        std.debug.print("Profiling data after {} interaction{s}\n", .{ self.interaction_count, if (self.interaction_count != 1) "s" else "" });

        for (0..self.agent_counts.len) |agent_idx| {
            const agent_id = self.agent_counts[agent_idx].id;
            const agent_count = self.agent_counts[agent_idx].count;
            const name = runtime.getAgentName(agent_id).?;

            std.debug.print("#{:0>4} - {s: >40} {: >9}\n", .{
                agent_id,
                name,
                agent_count,
            });
        }

        std.debug.print("\n", .{});
    }
};

pub const ProfilingResult = struct {
    samples: []AgentSnapshot,

    fn debugPrint(self: ProfilingResult, runtime: *const Runtime) void {
        for (self.samples) |snapshot| {
            snapshot.debugPrint(runtime);
        }
    }

    // csv

    pub const CountMap = std.AutoHashMap(Agent.Id, std.ArrayList(u64));

    pub fn getHeader(self: ProfilingResult, runtime: *const Runtime) !struct { []u8, CountMap } {
        var map: CountMap = .init(runtime.gpa);
        for (self.samples) |snapshot| {
            for (snapshot.agent_counts) |agent_count| {
                if (!map.contains(agent_count.id)) {
                    try map.put(agent_count.id, .empty);
                }
            }
        }
        var string_builder: std.ArrayList(u8) = .empty;
        defer string_builder.deinit(runtime.gpa);

        var iter = map.keyIterator();
        while (iter.next()) |agent_id| {
            if (string_builder.items.len != 0) {
                try string_builder.appendSlice(runtime.gpa, ",");
            }
            try string_builder.appendSlice(runtime.gpa, runtime.getAgentName(agent_id.*).?);
        }
        return .{ try runtime.gpa.print("Interactions,Total,{s}\n", .{string_builder.items}), map };
    }

    pub fn fillCountMap(self: ProfilingResult, runtime: *const Runtime, map: *CountMap) !void {
        for (self.samples, 0..) |snapshot, sample_index| {
            for (snapshot.agent_counts) |agent_count| {
                const lst = map.getPtr(agent_count.id).?;
                try lst.append(runtime.gpa, agent_count.count);
            }
            var iter = map.valueIterator();
            while (iter.next()) |lst| {
                if (lst.items.len < sample_index + 1) {
                    try lst.append(runtime.gpa, 0);
                }
            }
        }
    }

    pub fn getResultData(self: ProfilingResult, runtime: *const Runtime, map: *CountMap) ![]u8 {
        var string_builder: std.ArrayList(u8) = .empty;
        for (self.samples, 0..) |snapshot, sample_index| {
            try string_builder.print(runtime.gpa, "{},{}", .{
                snapshot.interaction_count,
                snapshot.total_agents,
            });
            var iter = map.valueIterator();
            while (iter.next()) |count_lst| {
                try string_builder.print(runtime.gpa, ",{}", .{
                    count_lst.items[sample_index],
                });
            }
            try string_builder.appendSlice(runtime.gpa, "\n");
        }
        return string_builder.toOwnedSlice(runtime.gpa);
    }

    pub fn deinitCountMap(map: *CountMap, runtime: *const Runtime) void {
        var iter = map.valueIterator();

        while (iter.next()) |count_lst| {
            count_lst.deinit(runtime.gpa);
        }
        map.deinit();
    }
};

pub const Statement = struct {
    root_pair: RootPair,
    id: u32,

    duration: ?std.Io.Duration,
    samples: std.ArrayList(AgentSnapshot) = .empty,

    fn debugPrint(self: Statement, runtime: *const Runtime) void {
        std.debug.print("analyzed data for ({s} ~ {s}) begin\n", .{
            runtime.getAgentName(self.root_pair.lhs).?,
            runtime.getAgentName(self.root_pair.rhs).?,
        });
    }

    fn debugEndStatementPrint() void {
        std.debug.print("end.\n", .{});
    }

    fn reset(self: *Statement, gpa: std.mem.Allocator) void {
        for (self.samples.items) |snapshot| {
            gpa.free(snapshot.agent_counts);
        }

        self.samples.clearAndFree(gpa);
    }
};

pub inline fn recordInteraction(self: *Self, agent_heap: ?ProfiledHeap) void {
    self.interaction_count += 1;

    const heap = agent_heap orelse return;
    const window = self.profiling_window orelse return;

    if (self.interaction_count % window == 0) self.sample(heap);
}

pub fn resetStatement(self: *Self) void {
    self.current_statement.reset(self.runtime.gpa);
    self.interaction_count = 0;
}

fn sample(self: *Self, agent_heap: ProfiledHeap) void {
    self.collectAgentCounts(agent_heap) catch |err| {
        std.log.err("Couldn't record agent counts: {s}", .{@errorName(err)});
    };
}

fn collectAgentCounts(self: *Self, agent_heap: ProfiledHeap) !void {
    const gpa = self.runtime.gpa;
    const snapshot = try AgentSnapshot.capture(gpa, self.interaction_count, agent_heap);
    errdefer gpa.free(snapshot.agent_counts);

    try self.current_statement.samples.append(gpa, snapshot);
}

pub fn startReduction(self: *Self, root_pair: RootPair) void {
    self.current_statement = .{
        .root_pair = root_pair,
        .id = self.stmt_cnt,
        .duration = null,
    };

    if (Config.debug_printing.benchmark) {
        self.timer.start();
    }
}

pub fn endReduction(self: *Self, agent_heap: ?ProfiledHeap) void {
    if (Config.debug_printing.benchmark) {
        self.current_statement.duration = self.timer.stop();
    }

    const heap = agent_heap orelse return;

    // The last interaction may have landed on a profiling window boundary.
    if (self.current_statement.samples.last()) |last| {
        if (last.interaction_count == self.interaction_count) return;
    }

    self.sample(heap);
}

pub fn reportStatement(self: *Self, heap_usage: ?HeapUsage) void {
    self.analyzeStatement(self.current_statement, heap_usage);

    self.resetStatement();

    self.stmt_cnt += 1;
}

fn analyzeStatement(self: *Self, stmt: Statement, heap_usage: ?HeapUsage) void {
    if (any_analysis) {
        stmt.debugPrint(self.runtime);

        if (self.exporter) |*exporter| {
            exporter.exportStatement(stmt) catch |err| {
                std.debug.print("Couldn't export statement: {s}\n", .{@errorName(err)});
            };
        }
    }

    if (Config.debug_printing.benchmark) {
        const run: RunResult = .{
            .interaction_count = self.interaction_count,
            .elapsed_time = @as(f64, @floatFromInt(stmt.duration.?.toMicroseconds())) / 1e6,
        };
        run.debugPrint();

        if (self.exporter) |*exporter| {
            exporter.exportRunResult(run) catch |err| {
                std.debug.print("Couldn't export run result: {s}\n", .{@errorName(err)});
            };
        }

        if (profile_agent_counts) {
            const profiling_result: ProfilingResult = .{
                .samples = stmt.samples.items,
            };

            profiling_result.debugPrint(self.runtime);

            if (self.exporter) |*exporter| {
                if (profiling_result.samples.len > 0) {
                    exporter.exportProfilingResult(profiling_result) catch |err| {
                        std.debug.print("Couldn't export profiling_result: {s}\n", .{@errorName(err)});
                    };
                }
            }
        }
    }

    if (heap_usage) |usage| self.analyzeHeapUsage(usage);

    if (any_analysis) {
        Statement.debugEndStatementPrint();

        if (self.exporter) |*exporter| {
            exporter.stopExport();
        }
    }
}

pub const HeapUsage = struct {
    agents: Memory.Usage,
    names: Memory.Usage,
};

fn analyzeHeapUsage(self: *Self, usage: HeapUsage) void {
    usage.agents.debugPrint("Agent");
    usage.names.debugPrint("Name");

    if (self.exporter) |*exporter| {
        exporter.exportUsage(usage.agents, usage.names) catch {
            std.debug.print("Couldn't export memory usage\n", .{});
        };
    }
}

pub fn init(runtime: *const Runtime, profiling_window: ?u64, export_path: ?[]const u8) Self {
    return .{
        .interaction_count = 0,
        .profiling_window = profiling_window,
        .stmt_cnt = 0,
        .exporter = if (export_path) |epath| Exporter.init(epath, runtime) catch |err| err_blk: {
            std.debug.print("Couldn't initialize exporter: {s}", .{@errorName(err)});
            break :err_blk null;
        } else null,
        .current_statement = undefined,
        .runtime = runtime,
        .timer = .init(runtime.io),
    };
}

pub fn deinit(self: *Self) void {
    _ = self;
}

test {
    _ = .{
        Printing,
    };
}

test "agent counts skip freed entries and group live IDs in ascending order" {
    const gpa = std.testing.allocator;
    var pool = try BasicAgentHeap.init(gpa, 4);
    defer pool.deinit(gpa);
    const heap = pool.heap();

    _ = (try heap.allocOne()).initAgent(agent_id_limit - 1);
    const removed = try heap.allocOne();
    _ = removed.initAgent(1);
    _ = (try heap.allocOne()).initAgent(0);
    _ = (try heap.allocOne()).initAgent(agent_id_limit - 1);
    heap.freeOne(removed);

    const snapshot = try AgentSnapshot.capture(gpa, 1, &pool);
    defer gpa.free(snapshot.agent_counts);

    try std.testing.expectEqual(3, snapshot.total_agents);
    try std.testing.expectEqualSlices(AgentCount, &.{
        .{ .id = 0, .count = 1 },
        .{ .id = agent_id_limit - 1, .count = 2 },
    }, snapshot.agent_counts);
}
