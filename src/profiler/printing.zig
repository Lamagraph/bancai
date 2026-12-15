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
const StatementMetrics = @import("statement_metrics.zig");
const Totals = StatementMetrics.Totals;
const WorkerTables = @import("worker_tables.zig");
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

pub fn printProgram(
    io: std.Io,
    totals: Totals,
    multi: bool,
    program_ns: ?u64,
) !void {
    var buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &buffer);
    const writer = &stderr.interface;

    try writer.writeAll("Program\n");
    try printMetric(writer, "Statements", "{}", .{totals.statements});

    if (program_ns) |ns| {
        try printDuration(writer, "Program time", ns);
    }

    try printTotals(writer, totals, multi, null);
    try writer.flush();
}

pub const StatementHeader = struct {
    index: u32,
    lhs: []const u8,
    rhs: []const u8,
};

pub fn printStatement(
    io: std.Io,
    header: StatementHeader,
    metrics: StatementMetrics,
    totals: Totals,
) !void {
    const multi = metrics.workers.len > 1;
    var buffer: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &buffer);
    const writer = &stderr.interface;

    try writer.print("Statement {} ({s} ~ {s})\n", .{
        header.index,
        header.lhs,
        header.rhs,
    });

    const assignments = if (multi) metrics.vm.assignments else null;
    try printTotals(writer, totals, multi, assignments);
    try WorkerTables.print(writer, metrics.workers, totals.interactions);
    try writer.writeByte('\n');
    try writer.flush();
}

fn printMetric(
    writer: *Writer,
    comptime label: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    try writer.print("  {s:<15}" ++ fmt ++ "\n", .{label ++ ":"} ++ args);
}

fn printDuration(writer: *Writer, comptime label: []const u8, ns: u64) !void {
    try printMetric(writer, label, "{}.{d:0>3} us", .{
        ns / std.time.ns_per_us,
        ns % std.time.ns_per_us,
    });
}

fn ratio(numerator: u64, denominator: u128) f64 {
    const part: f64 = @floatFromInt(numerator);
    const total: f64 = @floatFromInt(denominator);
    return part / total;
}

fn printTotals(
    writer: *Writer,
    totals: Totals,
    multi: bool,
    assignments: ?u64,
) !void {
    try printDuration(writer, "Elapsed", totals.elapsed_ns);

    if (Config.stats.counters) {
        try printMetric(writer, "Interactions", "{}", .{totals.interactions});

        if (totals.elapsed_ns > 0) {
            const rate = ratio(totals.interactions, totals.elapsed_ns) * 1e9;
            try printMetric(writer, "Throughput", "{d:.1} interactions/s", .{rate});
        }

        if (assignments) |count| {
            try printMetric(writer, "Assignments", "{}", .{count});
        }

        const total_pops = @as(u128, totals.empty_pops) + totals.successful_pops;

        if (total_pops > 0) {
            const empty_pct = ratio(totals.empty_pops, total_pops) * 100;
            try printMetric(writer, "Empty pops", "{d:.2}%", .{empty_pct});
        }
    }

    if (Config.stats.timers and multi and totals.elapsed_ns > 0) {
        const average_busy = ratio(totals.busy_ns, totals.elapsed_ns);
        try printMetric(writer, "Average busy", "{d:.2}", .{average_busy});
    }
}

test "statement summary aligns values and includes units" {
    if (!Config.stats.counters or !Config.stats.timers) return;

    const totals: Totals = .{
        .elapsed_ns = 164707,
        .interactions = 49,
        .empty_pops = 37,
        .successful_pops = 49,
        .busy_ns = 185579,
    };
    var buffer: [256]u8 = undefined;
    var writer = Writer.fixed(&buffer);

    try printTotals(&writer, totals, true, 12);

    const expected =
        \\  Elapsed:       164.707 us
        \\  Interactions:  49
        \\  Throughput:    297498.0 interactions/s
        \\  Assignments:   12
        \\  Empty pops:    43.02%
        \\  Average busy:  1.13
        \\
    ;
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "empty pop percentage handles two full counters" {
    if (!Config.stats.counters) return;

    const totals: Totals = .{
        .empty_pops = std.math.maxInt(u64),
        .successful_pops = std.math.maxInt(u64),
    };
    var buffer: [256]u8 = undefined;
    var writer = Writer.fixed(&buffer);

    try printTotals(&writer, totals, false, null);
    try std.testing.expect(std.mem.endsWith(
        u8,
        writer.buffered(),
        "  Empty pops:    50.00%\n",
    ));
}

test "empty summary omits undefined rates" {
    var buffer: [256]u8 = undefined;
    var writer = Writer.fixed(&buffer);

    try printTotals(&writer, .{}, true, null);

    const counts = if (Config.stats.counters) "  Interactions:  0\n" else "";
    try std.testing.expectEqualStrings(
        "  Elapsed:       0.000 us\n" ++ counts,
        writer.buffered(),
    );
}

test {
    _ = .{
        Lines,
        WorkerTables,
    };
}
