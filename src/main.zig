const std = @import("std");
const Io = std.Io;

const AST = @import("ast");
const SharedRuntime = @import("shared_runtime");
const VM = @import("vm");
const Profiler = @import("profiler");
const BuildConfig = @import("config");

const clap = @import("clap");

const interaction_profiler = if (Profiler.profile_memory)
    "    --profiling-window <usize>      Window between profiling prints.\n"
else
    "";

const export_results = if (Profiler.any_analysis)
    "    --export-csv-dir <str>          Directory for profiling data.\n"
else
    "";

const help =
    \\-h, --help                          Display this help and exit.
    \\-t, --threads <usize>               Threads (default 1, profiling requires 1).
    \\-m, --initial-heap-entries <usize>  Entries per heap (2048 growing, 1024 fixed).
    \\    --max-heap-size <bytes>         Shared limit (K=KiB, M=MiB, default unlimited).
    \\    --blocks-per-region <usize>     Max blocks per new region (default -m entries).
    \\-f, --filepath <str>                File to interpret.
    \\-w, --warmup                        Warmup (currently unsupported).
    \\
++ export_results ++ interaction_profiler ++ "\n";
const params = clap.parseParamsComptime(help);
const parsers = .{
    .str = clap.parsers.default.str,
    .usize = clap.parsers.default.usize,
    .bytes = parseBytes,
};

fn parseBytes(value: []const u8) std.fmt.ParseIntError!usize {
    const parse = clap.parsers.default.usize;

    if (std.mem.cutSuffix(u8, value, "K")) |number| {
        return std.math.mul(usize, try parse(number), 1024);
    }

    if (std.mem.cutSuffix(u8, value, "M")) |number| {
        return std.math.mul(usize, try parse(number), 1024 * 1024);
    }

    return parse(value);
}

pub const std_options: std.Options = .{
    .log_scope_levels = &.{
        .{ .scope = .vm, .level = .warn },
        .{ .scope = .core, .level = .warn },
    },
};

const DEFAULT_CORES_NUM: usize = 1;

// TODO: make it less cramped
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var sthreaded = Io.Threaded.init_single_threaded;
    defer sthreaded.deinit();
    const io = sthreaded.io();

    var diag = clap.Diagnostic{};
    var res = clap.parse(clap.Help, &params, parsers, init.minimal.args, .{
        .diagnostic = &diag,
        .allocator = init.gpa,
    }) catch |err| {
        // Report useful error and exit.
        try diag.reportToFile(init.io, .stderr(), err);
        return err;
    };
    defer res.deinit();

    if (res.args.help != 0) {
        var stdio = std.Io.File.stdout().writer(io, &.{});
        try stdio.interface.print("{s}", .{help});
        return;
    }

    const filepath = res.args.filepath orelse {
        std.log.err("File not specified. \nConsider using \"--help\".\n", .{});
        std.process.exit(1);
    };

    const profiling_window: ?usize = profiling_window: {
        if (Profiler.profile_memory) {
            const maybe_window = res.args.@"profiling-window";
            if (maybe_window != null and maybe_window.? == 0) {
                std.log.err("Profiling window cannot be zero.", .{});
                std.process.exit(1);
            }
            break :profiling_window maybe_window;
        } else break :profiling_window null;
    };

    const export_path: ?[]const u8 = export_path: {
        if (Profiler.any_analysis) {
            if (res.args.@"export-csv-dir") |epath| {
                break :export_path try std.fs.path.resolveAlloc(gpa, &.{epath});
            } else break :export_path null;
        } else {
            break :export_path null;
        }
    };
    defer if (export_path) |str| gpa.free(str);

    const contents = try Io.Dir.readFileAllocOptions(
        Io.Dir.cwd(),
        io,
        filepath,
        gpa,
        .unlimited,
        .of(u8),
        0,
    );
    defer gpa.free(contents);

    const tokens = try AST.Lexer.tokenize(gpa, contents);

    const main_file = SharedRuntime.File{
        .path = filepath,
        .contents = contents,
        .tokens = tokens,
    };

    defer gpa.free(tokens);
    var parser = try AST.Parser.init(tokens, gpa, std.heap.page_allocator);
    defer parser.deinit(gpa);
    const program = parser.parseProgram() catch |err| {
        if (err == error.ErrorDuringParsing) {
            const prettyLines = try parser.err.?.getPrettyLine(&parser, contents);
            const messageLine = try parser.err.?.messageLine(&parser);
            std.debug.print("{s}\n\n{s}\n{s}\n", .{ messageLine, prettyLines[0], prettyLines[1] });
            std.process.exit(1);
        }
        return err;
    };

    var runtime = try SharedRuntime.init(gpa, std.heap.page_allocator, main_file);
    defer runtime.deinit();

    const cores = res.args.threads orelse DEFAULT_CORES_NUM;
    const growing = cores > 1 and BuildConfig.multi_heap == .work_stealing;
    const default_entries: usize = if (growing) 2048 else 1024;
    const initial_entries = res.args.@"initial-heap-entries" orelse
        default_entries;
    const vm_cfg: VM.Config = .{
        .memory = .{
            .initial_heap_entries = initial_entries,
            .max_heap_size = res.args.@"max-heap-size",
            .blocks_per_region = res.args.@"blocks-per-region",
        },
        .cores_num = cores,
        .warmup = res.args.warmup != 0,
    };

    var vm_profiler: Profiler = .init(&runtime, profiling_window, export_path);
    defer vm_profiler.deinit();

    var vm = VM.init(&runtime, vm_cfg, &vm_profiler) catch |err| {
        std.log.err("Couldn't run on {} thread(s): {s}", .{ vm_cfg.cores_num, @errorName(err) });
        std.process.exit(1);
    };
    defer vm.deinit();

    vm.runProgram(program) catch |err| {
        if (err == error.CompilationError or err == error.ErrorDuringParsing or
            err == error.UnknownRule)
        {
            std.process.exit(1);
        }

        return err;
    };
}

test "byte limits accept raw bytes and binary K and M suffixes" {
    const testing = std.testing;
    try testing.expectEqual(512, try parseBytes("512"));
    try testing.expectEqual(2048, try parseBytes("2K"));
    try testing.expectEqual(67_108_864, try parseBytes("64M"));
    try testing.expectError(error.InvalidCharacter, parseBytes("M"));

    const too_large = std.fmt.comptimePrint("{d}K", .{std.math.maxInt(usize)});
    try testing.expectError(error.Overflow, parseBytes(too_large));
}

test "test modules" {
    _ = .{
        AST,
        SharedRuntime,
        @import("compilation"),
        Profiler,
        VM,
    };
}
