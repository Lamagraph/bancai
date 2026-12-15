//! Print program output to stdout and profiling reports to stderr.
const std = @import("std");

const Runtime = @import("shared_runtime");
const Types = Runtime.Types;
const Debug = @import("debug");

const Agent = Types.Agent;
const Value = Types.Value;
const Name = Types.Name;
const Equation = Types.Equation;

const Config = @import("config");
const Profiler = @import("profiler.zig");
const StatementMetrics = Profiler.StatementMetrics;
const Metric = StatementMetrics.Metric;
const Totals = StatementMetrics.Totals;
const Writer = std.Io.Writer;

pub const BufferedStringStream = struct {
    buffer: []u8,
    offset: usize,
    print_buf: []u8,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator, size: usize) !BufferedStringStream {
        const buffer = try gpa.alloc(u8, size);
        @memset(buffer, 0);
        return .{
            .buffer = buffer,
            .offset = 0,
            .print_buf = buffer,
            .gpa = gpa,
        };
    }
    pub fn write(self: *BufferedStringStream, comptime fmt: []const u8, args: anytype) !void {
        errdefer self.gpa.free(self.buffer);
        const written = try std.fmt.bufPrint(self.print_buf, fmt, args);
        self.offset += written.len;
        self.print_buf = self.buffer[self.offset..];
    }
};

/// Handles construction of a list of lines.
/// Useful for printing errors.
/// The last line is between the last '\n' (if present) and eof.
pub const Lines = struct {
    lines: [][]const u8,
    gpa: std.mem.Allocator,

    pub const padding = "    | ";
    pub const enumeration_padding = padding.len;

    pub fn init(gpa: std.mem.Allocator, contents: [:0]const u8) !Lines {
        var list = std.ArrayList([]const u8).empty;
        errdefer list.deinit(gpa);

        var it = std.mem.splitScalar(u8, contents, '\n');
        while (it.next()) |line| {
            try list.append(gpa, line);
        }

        return .{
            .gpa = gpa,
            .lines = try list.toOwnedSlice(gpa),
        };
    }

    /// Caller owns the string.
    pub fn getEnumerated(self: *const Lines, arena: std.mem.Allocator, idx: usize) ![]const u8 {
        // self.enumeration_padding = 4 + "| ".len
        const padding_n = 4;
        const padding_s = std.fmt.comptimePrint("{}", .{padding_n});
        return std.fmt.allocPrint(arena, "{: >" ++ padding_s ++ "}| {s}", .{ idx + 1, self.lines[idx] });
    }

    pub fn deinit(self: *Lines) void {
        self.gpa.free(self.lines);
    }

    test "single line" {
        const gpa = std.testing.allocator;
        const file = "hello world";

        var lines = try Lines.init(gpa, file);
        defer lines.deinit();

        try std.testing.expectEqualStrings("hello world", lines.lines[0]);
    }

    test "multiple lines" {
        const gpa = std.testing.allocator;
        const file = "hello\nworld\n";

        var lines = try Lines.init(gpa, file);
        defer lines.deinit();

        try std.testing.expectEqualStrings("hello", lines.lines[0]);
        try std.testing.expectEqualStrings("world", lines.lines[1]);
        try std.testing.expectEqualStrings("", lines.lines[2]);
    }
};

const max_cycle_length = 1000;

fn getAgentSymbolNested(runtime: *const Runtime, ag: *const Agent, stream: *BufferedStringStream) !void {
    const name = runtime.agent_id_map.findKey(ag.id);
    if (!runtime.agent_id_map.isNumber(ag.id) or Config.debug_printing.print_interactions)
        try stream.write("{s}(", .{name.?});

    const arity = runtime.agent_arities.arityOf(ag.id);

    for (0..arity) |idx| {
        const port = ag.ports[idx];
        if (idx != 0) {
            try stream.write(", ", .{});
        }
        port_switch: switch (port) {
            .name => |_wire| {
                var wire = _wire;
                var cnt: u32 = 0;

                while (wire.load()) |wired_to| {
                    Debug.log(.print_interactions, "(n)", .{});

                    if (wired_to == .agent) {
                        continue :port_switch wired_to;
                    } else {
                        wire = wired_to.name;
                    }
                    cnt = cnt + 1;
                    if (cnt > max_cycle_length) {
                        break;
                    }
                }
                try stream.write("<NAME{}>", .{cnt});
            },
            .agent => |new_ag| {
                try getAgentSymbolNested(runtime, new_ag, stream);
            },
            .special => |special| {
                switch (special) {
                    .float => |float| {
                        try stream.write("{}", .{float});
                    },
                    .integer => |integer| {
                        try stream.write("{}", .{integer});
                    },
                }
            },
        }
    }
    if (!runtime.agent_id_map.isNumber(ag.id) or Config.debug_printing.print_interactions)
        try stream.write(")", .{});
}

pub fn getAgentSymbol(runtime: *const Runtime, gpa: std.mem.Allocator, ag: *const Agent) ![]const u8 {
    const max_agent_name_size = 1024 * 1024;
    var stream = try BufferedStringStream.init(gpa, max_agent_name_size);
    try getAgentSymbolNested(runtime, ag, &stream);
    return stream.buffer;
}

pub fn tryPrint(runtime: *const Runtime, gpa: std.mem.Allocator, val: Value) !void {
    var cur = val;
    var idx: u32 = 0;
    while (cur == .name) : ({
        cur = cur.name.load().?;
        idx += 1;
    }) {
        Debug.log(.print_interactions, "(n)", .{});

        if (idx > max_cycle_length) {
            std.debug.print("{any} is cyclic\n", .{val.name.*});
            return;
        }
    }

    const bytes = getAgentSymbol(runtime, gpa, cur.agent) catch |err| {
        if (err == error.NoSpaceLeft) {
            std.debug.print("Agent symbol is too long to print\n", .{});
            return;
        }
        return err;
    };

    defer gpa.free(bytes);
    const string = std.mem.sliceTo(bytes, 0);
    var stdout = std.Io.File.stdout();
    var writer = stdout.writerStreaming(runtime.io, &.{});
    try writer.interface.print("{s}\n", .{string});
}

pub fn printProgram(profiler: *const Profiler, program_ns: ?u64) !void {
    const io = profiler.runtime.io;
    const totals = profiler.totals;
    const multi = profiler.statement_metrics.workers.len > 1;
    var buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &buffer);
    const writer = &stderr.interface;
    try writer.print("program statements={}", .{totals.statements});

    if (program_ns) |ns| {
        try writer.print(" program_ns={}", .{ns});
    }

    try writer.print(" elapsed_ns={}", .{totals.elapsed_ns});
    try printTotals(writer, totals, multi);
    try writer.flush();
}

pub fn printStatement(profiler: *const Profiler, totals: Totals) !void {
    const runtime = profiler.runtime;
    const metrics = profiler.statement_metrics;
    const pair = profiler.current_statement.interaction;
    const multi = metrics.workers.len > 1;
    var buffer: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(runtime.io, &buffer);
    const writer = &stderr.interface;
    try writer.print("statement {} ({s} ~ {s})", .{
        profiler.totals.statements,
        runtime.getAgentName(pair.lhs).?,
        runtime.getAgentName(pair.rhs).?,
    });

    for (metrics.vmMetrics()) |entry| {
        const metric = entry orelse continue;
        try writer.print(" {s}={}", .{ metric.name, metric.value });
    }

    try printTotals(writer, totals, multi);

    if (Config.stats.counters or multi) {
        try printWorkers(writer, metrics.workers, totals.interactions);
    }

    try writer.flush();
}

fn ratio(numerator: u64, denominator: u64) f64 {
    return @as(f64, @floatFromInt(numerator)) /
        @as(f64, @floatFromInt(denominator));
}

fn printTotals(writer: *Writer, totals: Totals, multi: bool) !void {
    if (Config.stats.counters) {
        try writer.print(" interactions={}", .{totals.interactions});

        if (totals.elapsed_ns > 0) {
            const rate = ratio(totals.interactions, totals.elapsed_ns) * 1e9;
            try writer.print(" interactions/s={d:.1}", .{rate});
        }

        const pops = totals.empty_pops + totals.successful_pops;

        if (pops > 0) {
            const empty = ratio(totals.empty_pops, pops) * 100;
            try writer.print(" empty_pops_pct={d:.2}", .{empty});
        }
    }

    if (Config.stats.timers and multi and totals.elapsed_ns > 0) {
        const busy = ratio(totals.busy_ns, totals.elapsed_ns);
        try writer.print(" average_busy={d:.2}", .{busy});
    }

    try writer.writeByte('\n');
}

fn printWorkers(
    writer: *Writer,
    workers: []const StatementMetrics.Worker,
    interactions: u64,
) !void {
    const multi = workers.len > 1;
    try writer.writeAll("slot");
    try printGroups(writer, workers[0], multi, .header);

    if (Config.stats.counters) {
        try writer.writeAll("\tbalance");
    }

    if (interactions > 0) {
        try writer.writeAll("\twork_pct");
    }

    try writer.writeByte('\n');

    for (workers, 0..) |worker, index| {
        try writer.print("{}", .{index});
        try printGroups(writer, worker, multi, .values);

        if (Config.stats.counters) {
            const pushes = worker.fetcher.pushes.value;
            const pops = worker.fetcher.successful_pops.value;
            try writer.print("\t{d}", .{@as(i128, pushes) - pops});

            if (interactions > 0) {
                const share = ratio(worker.core.interactions, interactions) * 100;
                try writer.print("\t{d:.2}", .{share});
            }
        }

        try writer.writeByte('\n');
    }
}

const WorkerRow = enum {
    header,
    values,

    fn print(self: WorkerRow, writer: *Writer, group: []const Metric) !void {
        for (group) |metric| {
            switch (self) {
                .header => try writer.print("\t{s}", .{metric.name}),
                .values => try writer.print("\t{}", .{metric.value}),
            }
        }
    }
};

fn printGroups(
    writer: *Writer,
    worker: StatementMetrics.Worker,
    multi: bool,
    row: WorkerRow,
) !void {
    if (Config.stats.counters) {
        try row.print(writer, &worker.coreCounters());
    }

    if (Config.stats.timers and multi) {
        try row.print(writer, &worker.stateTimes());
    }

    if (Config.stats.counters) {
        try row.print(writer, &worker.fetcherMetrics());
        const agents = StatementMetrics.heapMetrics(worker.agent_heap, "agent_");
        const names = StatementMetrics.heapMetrics(worker.name_heap, "name_");
        try row.print(writer, &agents);
        try row.print(writer, &names);
    }
}

test {
    _ = .{
        Lines,
    };
}
