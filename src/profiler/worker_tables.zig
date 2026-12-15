//! Space-aligned worker tables for the statement report.
const std = @import("std");
const Config = @import("config");
const Worker = @import("statement_metrics.zig").Worker;
const Writer = std.Io.Writer;

const Column = struct {
    label: []const u8,
    field: enum {
        interactions,
        busy_ns,
        searching_ns,
        applicant_ns,
        pushes,
        successful_pops,
        empty_pops,
        balance,
        agent_allocations,
        agent_frees,
        name_allocations,
        name_frees,
    },

    fn value(comptime self: Column, worker: *const Worker) i128 {
        const fetcher = worker.fetcher;

        return switch (self.field) {
            .interactions => worker.core.interactions,
            .busy_ns => worker.core.busy_ns,
            .searching_ns => worker.core.searching_ns,
            .applicant_ns => worker.core.applicant_ns,
            .pushes => fetcher.pushes.value,
            .successful_pops => fetcher.successful_pops.value,
            .empty_pops => fetcher.empty_pops.value,
            .balance => @as(i128, fetcher.pushes.value) -
                fetcher.successful_pops.value,
            .agent_allocations => worker.agent_heap.allocations.value,
            .agent_frees => worker.agent_heap.frees.value,
            .name_allocations => worker.name_heap.allocations.value,
            .name_frees => worker.name_heap.frees.value,
        };
    }

    fn width(comptime self: Column, workers: []const Worker) usize {
        var result = self.label.len;

        for (workers) |*worker| {
            const number = self.value(worker);
            const digits = std.math.log10_int(@max(1, @abs(number))) + 1;
            const size = if (number < 0) digits + 1 else digits;
            result = @max(result, size);
        }

        return result;
    }
};

pub fn print(
    writer: *Writer,
    workers: []const Worker,
    total_interactions: u64,
) !void {
    const counts = if (Config.stats.counters)
        [_]Column{.{ .label = "Interactions", .field = .interactions }}
    else
        [_]Column{};

    const times = [_]Column{
        .{ .label = "Busy ns", .field = .busy_ns },
        .{ .label = "Searching ns", .field = .searching_ns },
        .{ .label = "Applicant ns", .field = .applicant_ns },
    };

    const work_total = if (total_interactions > 0) total_interactions else null;

    if (Config.stats.timers and workers.len > 1) {
        const columns = counts ++ times;
        try printTable(writer, "Workers", &columns, workers, work_total);
    } else if (Config.stats.counters) {
        try printTable(writer, "Workers", &counts, workers, work_total);
    }

    if (!Config.stats.counters) return;

    try printTable(writer, "Fetcher", &.{
        .{ .label = "Pushes", .field = .pushes },
        .{ .label = "Successful pops", .field = .successful_pops },
        .{ .label = "Empty pops", .field = .empty_pops },
        .{ .label = "Balance", .field = .balance },
    }, workers, null);

    try printTable(writer, "Heap", &.{
        .{ .label = "Agent alloc", .field = .agent_allocations },
        .{ .label = "Agent free", .field = .agent_frees },
        .{ .label = "Name alloc", .field = .name_allocations },
        .{ .label = "Name free", .field = .name_frees },
    }, workers, null);
}

fn printTable(
    writer: *Writer,
    title: []const u8,
    comptime columns: []const Column,
    workers: []const Worker,
    work_total: ?u64,
) !void {
    var widths: [columns.len]usize = undefined;

    try writer.print("\n  {s}\n  Slot", .{title});

    inline for (columns, 0..) |column, i| {
        widths[i] = column.width(workers);
        try writer.print("   {s:>[1]}", .{ column.label, widths[i] });
    }

    if (work_total != null) try writer.writeAll("      Work");

    try writer.writeAll("\n  ----");

    for (widths) |width| {
        try writer.writeAll("   ");
        try writer.splatByteAll('-', width);
    }

    if (work_total != null) try writer.writeAll("   -------");

    for (workers, 0..) |*worker, slot| {
        try writer.print("\n  {d:>4}", .{slot});

        inline for (columns, widths) |column, width| {
            try printValue(writer, column.value(worker), width);
        }

        if (work_total) |interactions| {
            const count: f64 = @floatFromInt(worker.core.interactions);
            const total: f64 = @floatFromInt(interactions);
            try writer.print("   {d:>6.2}%", .{count / total * 100});
        }
    }

    try writer.writeByte('\n');
}

fn printValue(writer: *Writer, number: i128, width: usize) !void {
    // Zig adds a plus sign when padding nonnegative signed integers.
    if (number < 0) {
        try writer.print("   {d:>[1]}", .{ number, width });
    } else {
        try writer.print("   {d:>[1]}", .{ @abs(number), width });
    }
}

test "fetcher aligns large values and keeps the root pop in the balance" {
    if (!Config.stats.counters) return;

    var workers = [_]Worker{ .{}, .{} };
    workers[0].fetcher.pushes.value = 12345678;
    workers[1].fetcher.successful_pops.value = 12345679;

    var buffer: [1024]u8 = undefined;
    var writer = Writer.fixed(&buffer);

    try print(&writer, &workers, 0);

    const output = writer.buffered();
    const expected =
        \\  Fetcher
        \\  Slot     Pushes   Successful pops   Empty pops     Balance
        \\  ----   --------   ---------------   ----------   ---------
        \\     0   12345678                 0            0    12345678
        \\     1          0          12345679            0   -12345679
    ;
    try std.testing.expect(std.mem.find(u8, output, expected) != null);
    try std.testing.expect(std.mem.findScalar(u8, output, '\t') == null);
    try std.testing.expect(std.mem.findScalar(u8, output, '%') == null);
}

test "worker report shows only the enabled columns and tables" {
    const workers = [_]Worker{
        .{ .core = .{ .interactions = 3 } },
        .{ .core = .{ .interactions = 1 } },
    };
    const total: u64 = if (Config.stats.counters) 4 else 0;
    var buffer: [1024]u8 = undefined;
    var writer = Writer.fixed(&buffer);

    try print(&writer, &workers, total);

    const output = writer.buffered();
    const has_interactions = std.mem.find(u8, output, "Interactions") != null;
    const has_busy_time = std.mem.find(u8, output, "Busy ns") != null;
    const has_fetcher = std.mem.find(u8, output, "Fetcher") != null;
    const has_heap = std.mem.find(u8, output, "Heap") != null;
    const has_work = std.mem.find(u8, output, "Work\n") != null;

    try std.testing.expectEqual(Config.stats.counters, has_interactions);
    try std.testing.expectEqual(Config.stats.timers, has_busy_time);
    try std.testing.expectEqual(Config.stats.counters, has_fetcher);
    try std.testing.expectEqual(Config.stats.counters, has_heap);
    try std.testing.expectEqual(Config.stats.counters, has_work);

    if (Config.stats.counters) {
        try std.testing.expect(std.mem.find(u8, output, "75.00%\n") != null);
        try std.testing.expect(std.mem.find(u8, output, "25.00%\n") != null);
    }
}

test "a single worker has no state durations" {
    var buffer: [1024]u8 = undefined;
    var writer = Writer.fixed(&buffer);

    try print(&writer, &.{.{}}, 0);

    const output = writer.buffered();
    const has_workers = std.mem.find(u8, output, "Workers") != null;
    const has_busy_time = std.mem.find(u8, output, "Busy ns") != null;

    try std.testing.expectEqual(Config.stats.counters, has_workers);
    try std.testing.expect(!has_busy_time);
}
