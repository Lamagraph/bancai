const std = @import("std");
const Memory = @import("src/shared_runtime/memory.zig");

const BaseHeapKind = enum { basic, growing, objpool };
const MultiHeapKind = enum { shared, work_stealing };

const FetcherKind = enum { shared, work_stealing };
const Selection = enum { round_robin, random_start, random_permutation };

pub const DebugPrintConfig = struct {
    print_compiled_instructions: bool = false,
    print_interactions: bool = false,
    print_memory_usage: bool = false,
    print_frees: bool = false,
    print_core_stats: bool = false,
    benchmark: bool = false,
};

/// It doesn't return what you think it returns.
pub fn setupGoldenTesting(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) struct {
    *std.Build.Step.Run,
    *std.Build.Step.Run,
} {
    const golden_testing = b.addExecutable(.{
        .name = "golden_test_runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/golden_testing.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{},
        }),
    });
    b.installArtifact(golden_testing);
    const golden_testing_run_step = b.step("golden-test", "Run golden testing");
    const golden_testing_run_cmd = b.addRunArtifact(golden_testing);

    golden_testing_run_step.dependOn(&golden_testing_run_cmd.step);
    golden_testing_run_cmd.step.dependOn(b.getInstallStep());

    // tests for the tester

    const golden_testing_tests = b.addTest(.{
        .root_module = golden_testing.root_module,
    });
    return .{ golden_testing_run_cmd, b.addRunArtifact(golden_testing_tests) };
}

fn addMultithreadingOptions(
    b: *std.Build,
    options: *std.Build.Step.Options,
    optimize: std.builtin.OptimizeMode,
) void {
    const fetcher = b.option(
        FetcherKind,
        "fetcher",
        "Multithreaded equation fetcher (default: work_stealing)",
    ) orelse .work_stealing;
    options.addOption(FetcherKind, "fetcher", fetcher);

    const selection = b.option(
        Selection,
        "selection",
        "Peer selection for work stealing (default: random_start)",
    ) orelse .random_start;
    options.addOption(Selection, "selection", selection);

    const max_empty_scans = b.option(
        usize,
        "max-empty-scans",
        "Consecutive empty scans before a worker goes idle (default: 3)",
    ) orelse 3;

    if (max_empty_scans == 0) {
        std.log.err("-Dmax-empty-scans must be greater than zero", .{});
        b.invalid_user_input = true;
    }

    options.addOption(usize, "max_empty_scans", max_empty_scans);

    const check_name_arrivals = b.option(
        bool,
        "check-name-arrivals",
        "Assert that every name is visited at most twice",
    ) orelse (optimize == .debug);
    options.addOption(bool, "check_name_arrivals", check_name_arrivals);
}

fn addAgentOptions(
    b: *std.Build,
    options: *std.Build.Step.Options,
    print_memory_usage: bool,
) void {
    const max_ports = b.option(
        usize,
        "max_ports",
        "Maximum auxiliary ports per agent (10 to 255, default: 10)",
    ) orelse 10;

    if (max_ports < 10 or max_ports > std.math.maxInt(u8)) {
        std.log.err("-Dmax_ports must fit Tuple10 and a u8 arity (10 to 255)", .{});
        b.invalid_user_input = true;
    }

    const max_classes = @min(15, max_ports);
    const agent_classes = b.option(
        usize,
        "agent_classes",
        "Evenly spaced agent capacities (1 to min(15, max_ports), default: 5)",
    ) orelse 5;

    if (agent_classes == 0 or agent_classes > max_classes) {
        std.log.err(
            "-Dagent_classes must be between 1 and {d} for -Dmax_ports={d}",
            .{ max_classes, max_ports },
        );
        b.invalid_user_input = true;
    }

    if (print_memory_usage and agent_classes != 1) {
        std.log.err("-Dprint-memory-usage requires -Dagent_classes=1", .{});
        b.invalid_user_input = true;
    }

    const initial_classes = b.option(
        usize,
        "initial_agent_classes",
        "Smallest classes to reserve in growing heaps (default: up to 3)",
    ) orelse @min(3, agent_classes);

    if (initial_classes == 0 or initial_classes > agent_classes) {
        std.log.err("-Dinitial_agent_classes must be between 1 and -Dagent_classes", .{});
        b.invalid_user_input = true;
    }

    options.addOption(usize, "initial_agent_classes", initial_classes);
    options.addOption(usize, "agent_classes", agent_classes);
    options.addOption(usize, "max_ports", max_ports);
}

fn addHeapOptions(
    b: *std.Build,
    options: *std.Build.Step.Options,
    print_memory_usage: bool,
) void {
    const heap = b.option(
        BaseHeapKind,
        "heap",
        "Single-threaded and shared heap (default: objpool)",
    ) orelse .objpool;
    options.addOption(BaseHeapKind, "heap", heap);

    // TODO:(kogora) Support getUsage for growing heaps.
    if (print_memory_usage and heap == .growing) {
        std.log.err("-Dprint-memory-usage requires -Dheap=basic or objpool", .{});
        b.invalid_user_input = true;
    }

    const multi_heap = b.option(
        MultiHeapKind,
        "multi_heap",
        "Multithreaded heap (default: work_stealing)",
    ) orelse .work_stealing;
    options.addOption(MultiHeapKind, "multi_heap", multi_heap);

    const defaults = Memory.WorkStealingOptions{};
    const block_size = b.option(
        usize,
        "block_size",
        "Entries per work-stealing block",
    ) orelse defaults.block_size;

    if (block_size == 0) {
        std.log.err("-Dblock_size must be greater than zero", .{});
        b.invalid_user_input = true;
    }

    options.addOption(usize, "block_size", block_size);

    const private_capacity = b.option(
        usize,
        "private_capacity",
        "Full private blocks per worker",
    ) orelse defaults.private_capacity;
    options.addOption(usize, "private_capacity", private_capacity);

    const stealable_capacity = b.option(
        usize,
        "stealable_capacity",
        "Published block slots per worker (zero disables stealing)",
    ) orelse defaults.stealable_capacity;
    options.addOption(usize, "stealable_capacity", stealable_capacity);

    const steal_attempts = b.option(
        usize,
        "steal_attempts",
        "Peer probes before heap growth (default: half the workers)",
    );
    options.addOption(?usize, "steal_attempts", steal_attempts);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod_ast = b.addModule("ast", .{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/ast/ast.zig"),
    });

    const mod_debug = b.addModule("debug", .{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/debug.zig"),
    });

    const mod_profiler = b.addModule("profiler", .{
        .root_source_file = b.path("src/profiler/profiler.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "debug", .module = mod_debug },
        },
    });

    const mod_shared_runtime = b.addModule("shared_runtime", .{
        .root_source_file = b.path("src/shared_runtime/runtime.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "debug", .module = mod_debug },
            .{ .name = "ast", .module = mod_ast },
        },
    });

    const mod_compilation = b.addModule("compilation", .{
        .root_source_file = b.path("src/compilation/compilation.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ast", .module = mod_ast },
            .{ .name = "profiler", .module = mod_profiler },
            .{ .name = "shared_runtime", .module = mod_shared_runtime },
        },
    });

    const mod_vm = b.addModule("vm", .{
        .root_source_file = b.path("src/vm/vm.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "compilation", .module = mod_compilation },
            .{ .name = "ast", .module = mod_ast },
            .{ .name = "profiler", .module = mod_profiler },
            .{ .name = "shared_runtime", .module = mod_shared_runtime },
            .{ .name = "debug", .module = mod_debug },
        },
    });

    mod_shared_runtime.addImport("vm", mod_vm);
    mod_shared_runtime.addImport("compilation", mod_compilation);
    mod_profiler.addImport("shared_runtime", mod_shared_runtime);
    mod_ast.addImport("profiler", mod_profiler);

    const submodules: []const std.Build.Module.Import = &.{
        .{ .name = "ast", .module = mod_ast },
        .{ .name = "profiler", .module = mod_profiler },
        .{ .name = "compilation", .module = mod_compilation },
        .{ .name = "shared_runtime", .module = mod_shared_runtime },
        .{ .name = "vm", .module = mod_vm },
        .{ .name = "debug", .module = mod_debug },
    };

    const exe = b.addExecutable(.{
        .name = "bancai",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = submodules,
        }),
        // To use llvm debugger:
        // .use_llvm = true,
    });

    // for perf
    exe.root_module.omit_frame_pointer = b.option(bool, "no-omit-frame-pointer", "Do not omit frame pointer");

    // for catching data races in multithread mode
    if (b.option(bool, "tsan", "Build with ThreadSanitizer") orelse false) {
        exe.use_llvm = true;
        exe.root_module.sanitize_thread = true;
        for (submodules) |submodule| submodule.module.sanitize_thread = true;
    }

    const clap = b.dependency("clap", .{});
    exe.root_module.addImport("clap", clap.module("clap"));

    const debug_printing = DebugPrintConfig{
        .print_compiled_instructions = b.option(bool, "print-compiled-instructions", "Print compiled instructions") orelse false,
        .print_interactions = b.option(bool, "print-interactions", "Print interaction points when they happen") orelse false,
        .print_memory_usage = b.option(bool, "print-memory-usage", "Print memory usage after top-level interactions") orelse false,
        .print_frees = b.option(bool, "print-frees", "Print message when a agent/name free happens") orelse false,
        .print_core_stats = b.option(bool, "print-core-stats", "Print how many interactions each core evaluated") orelse false,
        .benchmark = b.option(bool, "benchmark", "Print time spent in interactions") orelse false,
    };

    const options = b.addOptions();
    options.addOption(DebugPrintConfig, "debug_printing", debug_printing);

    addAgentOptions(b, options, debug_printing.print_memory_usage);
    addHeapOptions(b, options, debug_printing.print_memory_usage);
    addMultithreadingOptions(b, options, optimize);

    const mod_options = options.createModule();

    mod_profiler.addImport("config", mod_options);
    mod_shared_runtime.addImport("config", mod_options);
    mod_debug.addImport("config", mod_options);
    mod_compilation.addImport("config", mod_options);
    mod_vm.addImport("config", mod_options);
    exe.root_module.addImport("config", mod_options);

    b.installArtifact(exe);

    const run_step = b.step("run", "Run bancai");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    run_cmd.addPassthruArgs();

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);

    const golden_testing_run_cmd, const run_golden_tests_tests = setupGoldenTesting(b, target, optimize);

    const generate_goldens = b.option(bool, "generate", "Generate golden tests") orelse false;
    const mode_str = if (generate_goldens) "generate" else "compare";

    golden_testing_run_cmd.addArtifactArg(exe);
    golden_testing_run_cmd.addArg(mode_str);

    const test_step = b.step("test", "Run tests (unit tests only with profiling)");
    test_step.dependOn(&run_exe_tests.step);

    for (submodules) |submodule| {
        const submodule_tests = b.addTest(.{ .root_module = submodule.module, .name = submodule.name });
        const run_submodule_tests = b.addRunArtifact(submodule_tests);
        test_step.dependOn(&run_submodule_tests.step);
    }

    test_step.dependOn(&run_golden_tests_tests.step);

    // Golden comparisons require empty stderr and runs on multiple cores.
    if (!debug_printing.benchmark and !debug_printing.print_memory_usage) {
        test_step.dependOn(&golden_testing_run_cmd.step);
    }
}
