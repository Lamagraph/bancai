const std = @import("std");

const AST = @import("ast");
const BuildConfig = @import("config");
const Compilation = @import("compilation");
const Profiler = @import("profiler");
const WorkerMetrics = Profiler.StatementMetrics.Worker;
const Instruction = Compilation.Instruction;
const Diagnostic = Compilation.Diagnostic;
const Printing = Profiler.Printing;
const Runtime = @import("shared_runtime");
const Metrics = Runtime.Metrics;
const Memory = Runtime.Memory;
const Types = Runtime.Types;
const Agent = Types.Agent;
const Value = Types.Value;
const Name = Types.Name;
const Special = Types.Special;
const EquationUnnormalized = Types.EquationUnnormalized;

pub const Core = @import("core.zig");
const CoreId = @import("core_types.zig").CoreId;
const CoreRc = @import("core_types.zig").CoreRc;
const CoreRole = @import("core_types.zig").CoreRole;
const VmError = @import("core_types.zig").Error;

pub const Config = @import("config.zig").Config;

pub const MainCtrl = @import("mt/main_ctrl.zig");
pub const WorkerCtrl = @import("mt/worker_ctrl.zig");
pub const WorkerState = @import("mt/worker_ctrl.zig").State;

pub const GlobalCtx = @import("global_ctx.zig").GlobalCtx;
const Multi = @import("mt/multi.zig").Multi;
const Slot = @import("mt/slot.zig");

pub const Builtin = @import("builtin.zig");
pub const Importer = @import("importer.zig");
pub const Interaction = @import("interactions.zig");
const Link = @import("link.zig");

const VM = @This();
const Self = VM;

const log = std.log.scoped(.vm);

cfg: Config,
profiler: *Profiler,

global_ctx: GlobalCtx,
runtime: *Runtime,

main_core: Core,
vmode: VMode,

const VMode = union(enum) {
    const Single = void;

    s: Single,
    m: Multi,

    fn initS() VMode {
        return .{ .s = {} };
    }

    fn initM(
        cfg: Config,
        runtime: *Runtime,
        gpa: std.mem.Allocator,
        global_ctx: GlobalCtx,
    ) !VMode {
        return .{ .m = try Multi.init(
            cfg.cores_num,
            gpa,
            runtime,
            global_ctx,
            runtime.io,
        ) };
    }

    fn deinit(
        self: *VMode,
        gpa: std.mem.Allocator,
        global_ctx: GlobalCtx,
    ) void {
        switch (self.*) {
            .s => {},
            .m => |*m| {
                m.deinit(global_ctx, gpa);
            },
        }
    }
};

pub fn deinit(self: *Self) void {
    switch (self.vmode) {
        .s => {},
        .m => |*m| {
            std.debug.assert(!m.hasCoreThreads());

            m.deinit(self.global_ctx, self.runtime.gpa);
        },
    }

    self.global_ctx.deinit(self.runtime.gpa);
}

pub fn init(runtime: *Runtime, cfg: Config, profiler: *Profiler) !Self {
    try cfg.isValid();

    const mode = cfg.getMode();

    if (mode == .multiThread) {
        if (Metrics.enabled and cfg.warmup) {
            log.err(
                "statement profiling does not support multithreaded warmup",
                .{},
            );
            return VmError.NotSupported;
        }

        if (Profiler.any_analysis) {
            log.err(
                "-Dbenchmark and -Dprint-memory-usage require a single thread",
                .{},
            );
            return VmError.NotSupported;
        }
    }

    var main_core: Core = undefined;
    var vmode: VMode = undefined;

    var global_ctx = try GlobalCtx.init(runtime, cfg);
    errdefer global_ctx.deinit(runtime.gpa);

    try profiler.prepareStatementMetrics(cfg.cores_num);

    switch (mode) {
        .singleThread => {
            vmode = VMode.initS();
            main_core = Core.init(
                CoreId{ .main = {} },
                mode,
                runtime,
                null,
                try global_ctx.createVmLocalCtx(),
                profiler,
            );
        },
        .multiThread => {
            vmode = try VMode.initM(cfg, runtime, runtime.gpa, global_ctx);
            errdefer vmode.deinit(runtime.gpa, global_ctx);

            main_core = Core.init(
                CoreId{ .main = {} },
                mode,
                runtime,
                Core.CoreCtrl{ .main = vmode.m.main_ctrl },
                try global_ctx.createVmLocalCtx(),
                null,
            );
        },
    }

    return .{
        .main_core = main_core,
        .vmode = vmode,
        .global_ctx = global_ctx,
        .runtime = runtime,
        .cfg = cfg,
        .profiler = profiler,
    };
}

fn objToValueNumber(agent_heap: Memory.Heap(Agent), num: AST.Object) !Value {
    const numtype = try Special.parse(num.name);
    const agent_id = Builtin.BuiltinNameMap.get(Builtin.number_builtin_ident).?;
    const agent = try agent_heap.allocOne();

    agent.* = .{ .id = agent_id };
    agent.ports[0] = Value{ .special = numtype };

    return .{ .agent = agent };
}

fn objToValueAgent(self: *Self, obj: AST.Object) anyerror!Value {
    const portlist = obj.portlist.?;
    const agent_id = try self.runtime.agent_id_map.get(obj.name);
    const arity = try self.runtime.agent_arities.get(agent_id, portlist.len);
    const agent = try self.global_ctx.agent_heap.allocOne();

    agent.* = .{ .id = agent_id };
    {
        var idx: u8 = 0;
        while (idx < arity) : (idx += 1) {
            // Temporary names are needed
            agent.ports[idx] = try self.objToValue(portlist[idx].val);
        }
    }

    return Value{ .agent = agent };
}

fn objToValueName(self: *Self, obj: AST.Object) !Value {
    const name = try self.global_ctx.name_heap.allocOne();

    name.* = .empty;
    try self.runtime.associated_names.put(obj.name, name);

    return .{ .name = name };
}

fn objToValue(
    self: *Self,
    obj: AST.Object,
) anyerror!Value {
    if (obj.isNumber()) {
        const num = obj.portlist.?[0].val;
        return objToValueNumber(self.global_ctx.agent_heap, num);
    }

    if (obj.portlist != null) {
        return self.objToValueAgent(obj);
    }

    if (self.runtime.associated_names.getPtr(obj.name)) |maybe_name| {
        if (maybe_name.*) |name| {
            maybe_name.* = null;
            return (Value{ .name = name }).resolve(self.global_ctx.name_heap);
        } else {
            // Implicitly reusing
        }
    }

    return self.objToValueName(obj);
}

inline fn printStmt(self: *Self, name_to_print: AST.Name) !void {
    if (self.runtime.associated_names.get(name_to_print.val)) |maybe_name| {
        if (maybe_name) |name| {
            if (name.load()) |port| {
                try Printing.tryPrint(self.runtime, self.runtime.gpa, port);
            } else {
                std.debug.print("<MOVED>\n", .{});
            }
        } else {
            std.debug.print("<EMPTY>\n", .{});
        }
    } else {
        std.debug.print("<UNDEFINED>\n", .{});
    }
}

inline fn freeStmt(self: *Self, names: []const AST.Name) !void {
    for (names) |wrapped_name| {
        const name = wrapped_name.val;
        if (self.runtime.associated_names.get(name)) |maybe_wire| {
            defer _ = self.runtime.associated_names.remove(name);
            if (maybe_wire) |wire| {
                try Builtin.Eraser.eraseValue(&self.main_core, .{ .name = wire });
            }
        } else {
            std.debug.print("Trying to free non-existent name {s}\n", .{name});
        }
    }
}

inline fn useStmt(self: *Self, import_path: []const u8) !void {
    const final_import_path = if (std.fs.path.isAbsolute(import_path)) try self.runtime.gpa.dupe(u8, import_path) else blk: {
        const dirname = std.fs.path.dirname(self.runtime.main_file.path).?;
        break :blk try std.fs.path.resolve(self.runtime.gpa, &.{ dirname, import_path });
    };
    defer self.runtime.gpa.free(final_import_path);

    try self.runtime.importer.import(final_import_path, self.runtime);
}

inline fn ruleStmt(self: *Self, rule: AST.Rule) !void {
    var diag: Diagnostic = .{};
    const compiled_rule = Instruction.compileRule(self.runtime, rule, &diag) catch |err| {
        if (Diagnostic.isHandledError(err)) {
            const message =
                try diag.getPrettyMessage(
                    self.runtime.main_file.contents,
                    self.runtime.main_file.tokens,
                    self.runtime.gpa,
                );
            defer self.runtime.gpa.free(message);
            std.debug.print("{s}", .{message});
            return error.CompilationError;
        } else {
            return err;
        }
    };
    if (BuildConfig.debug_printing.print_compiled_instructions) {
        try Instruction.debugPrintInstruction(self.runtime, compiled_rule[1]);
        const guard_size = 40;
        const guard: [guard_size]u8 = comptime @splat('=');
        std.debug.print("{s}\n", .{&guard});
    }
    if (compiled_rule[0] == .agents) {
        try self.runtime.rule_table.map.put(compiled_rule[0].agents, compiled_rule[1]);
    } else {
        try self.runtime.wildcard_table.put(compiled_rule[0].wildcard, compiled_rule[1]);
    }
}

inline fn prepareActivePair(self: *Self, ap: AST.ActivePair) !?Profiler.Interaction {
    const lhs = try self.objToValue(ap.lhs.val);
    const rhs = try self.objToValue(ap.rhs.val);
    const eq = EquationUnnormalized{ .lhs = lhs, .rhs = rhs };

    const normalized = Link.link(self.global_ctx.name_heap, eq.lhs, eq.rhs) orelse return null;

    try self.global_ctx.pushNormalizedEquation(normalized);

    return .{
        .lhs = normalized.lhs.id,
        .rhs = normalized.rhs.id,
    };
}

inline fn activePairStmt(self: *Self, ap: AST.ActivePair) !void {
    const interaction = try self.prepareActivePair(ap) orelse return;
    self.startStatement(interaction);

    switch (self.vmode) {
        .s => try self.main_core.eval(),
        .m => |*multi| {
            // TODO:(kogora) implement warmup
            std.debug.assert(!self.cfg.warmup);

            if (self.cfg.warmup) {
                try self.main_core.eval();
                self.global_ctx.balanceEquations();
            } else {
                try multi.eval();
            }
        },
    }

    self.endStatement();
}

fn startCores(self: *Self) !void {
    if (self.cfg.getMode() != .multiThread) {
        return;
    }

    const m: *Multi = &self.vmode.m;
    log.info("starting {} core(s)", .{m.slots.len});

    try m.start();

    log.info("{} core(s) started", .{m.slots.len});
}

fn stopCores(self: *Self) void {
    if (self.cfg.getMode() != .multiThread) {
        return;
    }

    const m: *Multi = &self.vmode.m;
    log.info("stopping {} core(s)", .{m.slots.len});

    m.exit();

    log.info("{} core(s) stopped", .{m.slots.len});
}

fn printCoreStats(self: *Self) void {
    if (!BuildConfig.debug_printing.print_core_stats) {
        return;
    }

    var total = self.main_core.interactions;
    const slots: []Slot = switch (self.vmode) {
        .s => &.{},
        .m => |m| m.slots,
    };

    for (slots) |*slot| total += slot.core.interactions;

    printCoreStat("main", self.main_core.interactions, total);

    for (slots) |*slot| {
        var buf: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "{}", .{slot.rawId()}) catch unreachable;
        printCoreStat(name, slot.core.interactions, total);
    }

    std.debug.print("total: {} interactions\n", .{total});
}

fn printCoreStat(name: []const u8, interactions: u64, total: u64) void {
    const share = if (total == 0)
        0
    else
        @as(f64, @floatFromInt(interactions)) * 100 /
            @as(f64, @floatFromInt(total));

    std.debug.print("core-{s}: {} interactions ({d:.1}%)\n", .{
        name,
        interactions,
        share,
    });
}

fn workerMetrics(self: *const Self, index: usize) WorkerMetrics {
    const core = switch (self.vmode) {
        .s => &self.main_core,
        .m => |*multi| &multi.slots[index].core,
    };
    var worker: WorkerMetrics = .{};

    if (BuildConfig.stats.counters) {
        const ctx = &self.global_ctx;
        worker.core.interactions = core.interactions;
        worker.fetcher = ctx.fetcher_storage.getUserStats(index);
        worker.agent_heap = ctx.agent_storage.getUserStats(index);
        worker.name_heap = ctx.name_storage.getUserStats(index);
    }

    if (BuildConfig.stats.timers and self.vmode == .m) {
        worker.core.busy_ns = core.state_timer.busy_ns;
        worker.core.searching_ns = core.state_timer.searching_ns;
    }

    return worker;
}

fn startStatement(self: *Self, interaction: Profiler.Interaction) void {
    if (Metrics.enabled) {
        const metrics = &self.profiler.statement_metrics;

        if (BuildConfig.stats.counters and self.vmode == .m) {
            metrics.vm.assignments = self.vmode.m.assignments.value;
        }

        // Worker zero borrows the VM heaps. Exclude root preparation.
        for (metrics.workers, 0..) |*worker, index| {
            worker.* = self.workerMetrics(index);
        }
    }

    self.profiler.startStatement(interaction);
}

fn endStatement(self: *Self) void {
    self.profiler.stopStatementTimer();

    if (Metrics.enabled) {
        self.computeStatementDeltas();
    }

    self.profiler.endStatement(.{
        .agent_heap = self.global_ctx.agent_heap,
        .name_heap = self.global_ctx.name_heap,
    });
}

fn computeStatementDeltas(self: *Self) void {
    const metrics = &self.profiler.statement_metrics;

    if (BuildConfig.stats.counters and self.vmode == .m) {
        const previous = metrics.vm.assignments;
        metrics.vm.assignments = self.vmode.m.assignments.value - previous;
    }

    const elapsed_ns = if (BuildConfig.stats.timers and self.vmode == .m)
        metrics.vm.elapsed_ns
    else
        null;

    for (metrics.workers, 0..) |*worker, index| {
        const current = self.workerMetrics(index);
        worker.* = current.delta(worker.*, elapsed_ns);
    }
}

pub fn runProgram(self: *Self, program: AST.Program) !void {
    self.profiler.startProgram();
    defer self.profiler.endProgram();

    defer self.printCoreStats();
    try self.startCores();
    defer self.stopCores();

    for (program.statements) |statement| {
        switch (statement.val) {
            .print_stmt => |name_to_print| try self.printStmt(name_to_print),
            .free_stmt => |names| try self.freeStmt(names),
            .use_stmt => |import_path| try self.useStmt(import_path),
            .rule => |rule| try self.ruleStmt(rule),
            .active_pair => |ap| try self.activePairStmt(ap),
            else => unreachable,
        }
    }
}

test {
    _ = @import("mt/signals.zig");
    _ = @import("mt/multi.zig");
    _ = @import("mt/search_policy.zig");
}

test "statement metrics exclude preparation and previous active pairs" {
    if (!Metrics.enabled) return;

    const gpa = std.testing.allocator;
    const source = "Eraser() ~ 1; Eraser() ~ 2;";
    const tokens = try AST.Lexer.tokenize(gpa, source);
    defer gpa.free(tokens);

    var parser = try AST.Parser.init(tokens, gpa, gpa);
    defer parser.deinit(gpa);
    const program = try parser.parseProgram();

    for ([_]usize{ 1, 2 }) |cores| {
        var runtime = try Runtime.init(gpa, gpa, .{
            .path = "test.in",
            .contents = source,
            .tokens = tokens,
        });
        defer runtime.deinit();

        var profiler = Profiler.init(&runtime, null, null);
        defer profiler.deinit();
        profiler.quiet = true;

        var config = GlobalCtx.testConfig();
        config.cores_num = cores;
        var vm = try VM.init(&runtime, config, &profiler);
        defer vm.deinit();

        try vm.runProgram(program);

        const last = profiler.statement_metrics;
        try std.testing.expectEqual(2, profiler.totals.statements);
        try std.testing.expectEqual(cores, last.workers.len);

        if (BuildConfig.stats.counters) {
            const totals = last.totals();
            try std.testing.expectEqual(2, profiler.totals.interactions);
            try std.testing.expectEqual(1, totals.interactions);
            try std.testing.expectEqual(1, totals.successful_pops);

            var frees: u64 = 0;

            for (last.workers) |worker| {
                try std.testing.expectEqual(0, worker.fetcher.pushes.value);
                try std.testing.expectEqual(0, worker.agent_heap.allocations.value);
                frees += worker.agent_heap.frees.value;
            }

            try std.testing.expectEqual(2, frees);
        }

        if (BuildConfig.stats.timers and cores > 1) {
            for (last.workers) |worker| {
                const core = worker.core;
                const sum = core.busy_ns + core.searching_ns + core.applicant_ns;
                try std.testing.expectEqual(last.vm.elapsed_ns, sum);
            }
        }
    }
}

test "failed root publication returns OutOfMemory and joins all workers" {
    const gpa = std.testing.allocator;
    const source = "Add(Eraser(), 2) ~ 1;";
    const tokens = try AST.Lexer.tokenize(gpa, source);
    defer gpa.free(tokens);

    var parser = try AST.Parser.init(tokens, gpa, gpa);
    defer parser.deinit(gpa);
    const program = try parser.parseProgram();

    var failing = std.testing.FailingAllocator.init(gpa, .{});
    var runtime = try Runtime.init(failing.allocator(), gpa, .{
        .path = "test.in",
        .contents = source,
        .tokens = tokens,
    });
    defer runtime.deinit();

    var profiler = Profiler.init(&runtime, null, null);
    defer profiler.deinit();

    var vm = try VM.init(&runtime, GlobalCtx.testConfig(), &profiler);
    defer vm.deinit();

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, vm.runProgram(program));

    try std.testing.expect(failing.has_induced_failure);
    try expectWorkersJoined(&vm);
    try expectQueuesEmpty(&vm);
}

test "failed urgent publication aborts reduction and joins all workers" {
    const Failure = struct {
        fn pushUrgent(_: *anyopaque, _: Types.Equation) std.mem.Allocator.Error!void {
            return error.OutOfMemory;
        }
    };

    const gpa = std.testing.allocator;
    const source = "Add(Eraser(), 2) ~ 1;";
    const tokens = try AST.Lexer.tokenize(gpa, source);
    defer gpa.free(tokens);

    var parser = try AST.Parser.init(tokens, gpa, gpa);
    defer parser.deinit(gpa);
    const program = try parser.parseProgram();

    var runtime = try Runtime.init(gpa, gpa, .{
        .path = "test.in",
        .contents = source,
        .tokens = tokens,
    });
    defer runtime.deinit();

    var profiler = Profiler.init(&runtime, null, null);
    defer profiler.deinit();

    var vm = try VM.init(&runtime, GlobalCtx.testConfig(), &profiler);
    defer vm.deinit();

    // The first worker takes the root. Fail only the urgent result of Add.
    const fetcher = &vm.vmode.m.slots[0].core.local_ctx.equation_fetcher;
    var vtable = fetcher.vtable.*;
    vtable.pushUrgent = Failure.pushUrgent;
    fetcher.vtable = &vtable;

    try std.testing.expectError(error.CoreFailed, vm.runProgram(program));
    try expectWorkersJoined(&vm);
    try std.testing.expectEqual(0, profiler.stmt_cnt);

    if (Metrics.enabled) {
        try std.testing.expectEqual(0, profiler.totals.statements);
    }

    try expectQueuesEmpty(&vm);
}

test "success on the last scan resets the budget without another assignment" {
    const DelayedFetcher = struct {
        inner: Runtime.EquationFetcher,
        scans: usize = 0,
        taken: usize = 0,

        fn fetch(ctx: *anyopaque) ?Types.Equation {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.scans += 1;
            if (self.scans % BuildConfig.max_empty_scans != 0) return null;
            const eq = self.inner.fetch() orelse return null;
            self.taken += 1;
            return eq;
        }

        fn rejectPush(_: *anyopaque, _: Types.Equation) std.mem.Allocator.Error!void {
            unreachable; // Erasing a number produces no further equations.
        }
    };

    const gpa = std.testing.allocator;
    var runtime = try Runtime.init(gpa, gpa, .{
        .path = "test.in",
        .contents = "",
        .tokens = &.{},
    });
    defer runtime.deinit();

    var profiler = Profiler.init(&runtime, null, null);
    defer profiler.deinit();
    var vm = try VM.init(&runtime, GlobalCtx.testConfig(), &profiler);
    defer vm.deinit();

    const multi = &vm.vmode.m;
    const slot = &multi.slots[1];
    var probe = DelayedFetcher{ .inner = slot.core.local_ctx.equation_fetcher };
    slot.core.local_ctx.equation_fetcher = .{
        .ptr = &probe,
        .vtable = &.{
            .fetch = DelayedFetcher.fetch,
            .push = DelayedFetcher.rejectPush,
            .pushUrgent = DelayedFetcher.rejectPush,
            .pushLazy = DelayedFetcher.rejectPush,
        },
    };

    try multi.start();
    defer multi.exit();

    const eraser_id = Builtin.BuiltinNameMap.get("Eraser").?;

    for (0..2) |_| {
        const eraser = try vm.main_core.createAgent(eraser_id);
        const number = try vm.main_core.createNumberAgent(.{ .integer = 1 });
        try vm.global_ctx.pushNormalizedEquation(.{ .lhs = eraser, .rhs = number });
    }

    // One assignment covers two successful budgets and one empty budget.
    try slot.assign();
    try waitForIdle(multi, slot);
    try std.testing.expectEqual(2, probe.taken);
    try std.testing.expectEqual(3 * BuildConfig.max_empty_scans, probe.scans);
    try expectQueuesEmpty(&vm);

    // With no new work, the next assignment consumes exactly one more budget.
    try slot.assign();
    try waitForIdle(multi, slot);
    try std.testing.expectEqual(2, probe.taken);
    try std.testing.expectEqual(4 * BuildConfig.max_empty_scans, probe.scans);
    try expectQueuesEmpty(&vm);
}

fn waitForIdle(multi: *Multi, slot: *Slot) !void {
    while (true) {
        const heard = multi.bell.listen();
        if (try slot.stopped()) return;
        multi.bell.sleep(heard);
    }
}

fn expectWorkersJoined(vm: *VM) !void {
    try std.testing.expect(!vm.vmode.m.hasCoreThreads());
    for (vm.vmode.m.slots) |slot| {
        try std.testing.expectEqual(.corpse, slot.ctrl.getState());
    }
}

fn expectQueuesEmpty(vm: *const VM) !void {
    for (0..vm.vmode.m.slots.len) |index| {
        const fetcher = vm.global_ctx.createLocalCtx(index).equation_fetcher;
        try std.testing.expect(fetcher.fetch() == null);
    }
}

test "the VM and worker zero take turns using the same heaps across reductions" {
    const gpa = std.testing.allocator;
    var runtime = try Runtime.init(gpa, gpa, .{
        .path = "test.in",
        .contents = "",
        .tokens = &.{},
    });
    defer runtime.deinit();

    var profiler = Profiler.init(&runtime, null, null);
    defer profiler.deinit();

    var vm = try VM.init(&runtime, GlobalCtx.testConfig(), &profiler);
    defer vm.deinit();

    const multi = &vm.vmode.m;
    const main = vm.main_core.local_ctx;
    const zero = multi.slots[0].core.local_ctx;
    const peer = multi.slots[1].core.local_ctx;
    const shared = BuildConfig.multi_heap == .shared;
    const same_user = shared and !BuildConfig.stats.counters;

    try std.testing.expectEqual(vm.global_ctx.agent_heap.ptr, main.agent_heap.ptr);
    try std.testing.expectEqual(vm.global_ctx.name_heap.ptr, main.name_heap.ptr);
    try std.testing.expectEqual(main.agent_heap.ptr, zero.agent_heap.ptr);
    try std.testing.expectEqual(main.name_heap.ptr, zero.name_heap.ptr);
    try std.testing.expectEqual(
        same_user,
        zero.agent_heap.ptr == peer.agent_heap.ptr,
    );
    try std.testing.expectEqual(
        same_user,
        zero.name_heap.ptr == peer.name_heap.ptr,
    );
    try std.testing.expectEqual(shared, main.agent_heap.vtable.getUsage != null);

    try multi.start();
    defer multi.exit();

    const eraser_id = Builtin.BuiltinNameMap.get("Eraser").?;

    for (0..3) |_| {
        const lhs = try vm.main_core.createAgent(eraser_id);
        const rhs = try vm.main_core.createNumberAgent(.{ .integer = 1 });
        try vm.global_ctx.pushNormalizedEquation(.{ .lhs = lhs, .rhs = rhs });
        try multi.eval();
        try expectQueuesEmpty(&vm);

        const name = try vm.global_ctx.name_heap.allocOne();
        main.name_heap.freeOne(name);
    }
}
