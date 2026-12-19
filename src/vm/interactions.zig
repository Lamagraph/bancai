const std = @import("std");

const AST = @import("ast");
const Lexer = AST.Lexer;

const Runtime = @import("shared_runtime");
const Types = Runtime.Types;

const Compilation = @import("compilation");
const Instruction = Compilation.Instruction;
const Condition = Compilation.Condition;

const Builtin = @import("builtin.zig");
const Core = @import("core.zig");
const Debug = @import("debug");

pub const Config = @import("config");

const Agent = Types.Agent;
const AgentRef = Types.AgentRef;
const Value = Types.Value;
const Name = Types.Name;
const Equation = Types.Equation;
const Special = Types.Special;

const SimpleValue = union(enum) {
    bool: bool,
    special: Special,
};

const EvaluationError = error{
    /// The needed net hasn't been evaluated yet. We can wait until there is an agent on that port.
    EmptyName,
    WrongType,
};

fn evalCondition(c: *Core, lagent: AgentRef, ragent: AgentRef, instructions: []Condition.Instruction) !bool {
    const registers = &c.condition_registers;
    for (instructions) |instr| {
        switch (instr.tag) {
            .put_port => |port| {
                const _owner = if (port.owner == .lhs) lagent else ragent;
                registers[instr.result] = val: {
                    if (_owner.isNum()) {
                        const spec = _owner.asSpec();
                        break :val .{ .special = spec };
                    }

                    const owner = _owner.asPtr();
                    const idx = port.idx orelse break :val .{ .agent = owner };
                    owner.ports[idx] = owner.ports[idx].resolve(c.local_ctx.name_heap);
                    switch (owner.ports[idx]) {
                        .agent => |agent_ref| {
                            if (agent_ref.isNum()) {
                                break :val .{ .special = agent_ref.asSpec() };
                            } else {
                                break :val .{ .agent = agent_ref.asPtr() };
                            }
                        },
                        .name => return EvaluationError.EmptyName,
                    }
                };
            },
            .assert_id => |asserted_id| {
                if (registers[instr.lhs] == .agent) {
                    const agent = registers[instr.lhs].agent;
                    if (agent.id != asserted_id) {
                        return false;
                    }
                }
            },
            .get_special => {
                registers[instr.result] = if (registers[instr.lhs] == .special)
                    Condition.Register.CondValue{ .special = registers[instr.lhs].special }
                else
                    return error.WrongType;
            },
            .put_constant => |special| {
                registers[instr.result] = Condition.Register.CondValue{ .special = special };
            },
            .apply_bin => |op| {
                const lhs = registers[instr.lhs];
                const rhs = registers[instr.rhs];
                if (lhs == .special and rhs == .special) {
                    registers[instr.result] = .{ .bool = switch (op) {
                        .eq => lhs.special.eq(rhs.special),
                        .geq => lhs.special.geq(rhs.special),
                        .leq => lhs.special.leq(rhs.special),
                        .less => lhs.special.less(rhs.special),
                        .greater => lhs.special.greater(rhs.special),
                        else => return error.WrongType,
                    } };
                } else if (lhs == .bool and rhs == .bool) {
                    registers[instr.result] = .{ .bool = switch (op) {
                        .logic_and => lhs.bool and rhs.bool,
                        .logic_or => lhs.bool and rhs.bool,
                        else => return error.WrongType,
                    } };
                } else {
                    return error.WrongType;
                }
            },
            .apply_un => unreachable,
            .get_result => {
                if (registers[instr.result] == .bool) {
                    return registers[instr.result].bool;
                }
                return false;
            },
        }
    }
    unreachable;
}

pub fn evalEquation(c: *Core, eq: Equation) !void {
    if (Config.debug_printing.print_core_stats) c.interactions += 1;

    var lagent = eq.lhs;
    var ragent = eq.rhs;

    const l_id = if (lagent.isNum()) 0 else lagent.asPtr().id;
    const r_id = if (ragent.isNum()) 0 else ragent.asPtr().id;

    // TODO (KoGora): perf analysis
    if (Config.debug_printing.print_interactions) {
        std.debug.print("{s} ~ {s}\n", .{
            c.runtime.getAgentName(l_id).?,
            c.runtime.getAgentName(r_id).?,
        });
    }

    defer {
        if (Config.debug_printing.benchmark) {
            if (c.profiler) |profiler| {
                profiler.incInteraction();

                if (Config.debug_printing.print_memory_usage) {
                    if (profiler.shouldGetAgentStructure()) {
                        profiler.collectAgentStructure(c.local_ctx.agent_heap) catch |err| {
                            std.log.err("{s} during collectAgentStructure", .{@errorName(err)});
                        };
                    }
                }
            }
        }
    }

    if (Builtin.isBuiltinAgent(l_id)) {
        const handler = Builtin.BuiltinTable.get(l_id).?;
        if (handler(c, lagent, ragent)) {
            return;
        } else |err| {
            if (err != Builtin.BuiltinAgentError.NoRuleSpecified) {
                return err;
            }
        }
    }

    if (Builtin.isBuiltinAgent(r_id)) {
        const handler = Builtin.BuiltinTable.get(r_id).?;
        if (handler(c, ragent, lagent)) {
            return;
        } else |err| {
            if (err != Builtin.BuiltinAgentError.NoRuleSpecified) {
                return err;
            }
        }
    }

    // Not builtin
    const search_result = c.runtime.rule_table.get(.{ .lhs = l_id, .rhs = r_id }) catch |err| rule_blk: {
        if (err == error.UnknownRule) {
            // The rule may still be defined as wildcard
            if (c.runtime.wildcard_table.get(l_id)) |wildcard_rule| {
                break :rule_blk Runtime.RuleSearchResult{ .rules = wildcard_rule, .tag = .wildcard_lhs };
            } else if (c.runtime.wildcard_table.get(r_id)) |wildcard_rule| {
                break :rule_blk Runtime.RuleSearchResult{ .rules = wildcard_rule, .tag = .wildcard_rhs };
            }

            std.debug.print("Unknown rule {s} - {s}\n", .{
                c.runtime.getAgentName(l_id).?,
                c.runtime.getAgentName(r_id).?,
            });
        }

        return err;
    };

    var wildcarded: bool = false;

    evaluation: switch (search_result.tag) {
        .normal => {
            // We don't free the ragent in case it's wildcarded
            // because it functions like a name and will interact
            // later
            const conditioned_rules = search_result.rules;
            for (conditioned_rules) |conditioned| {
                if (conditioned.condition) |condition| {
                    const evaluated = evalCondition(c, lagent, ragent, condition) catch |err| {
                        if (Config.debug_printing.print_interactions)
                            std.debug.print("Caught an error {s}!\n", .{@errorName(err)});

                        switch (err) {
                            EvaluationError.WrongType => return err,
                            EvaluationError.EmptyName => {
                                try c.local_ctx.pushLazy(eq);
                                return;
                            },
                        }
                    };
                    if (evaluated) {
                        try Core.execInstructions(c, conditioned.instructions, lagent, ragent, wildcarded);

                        if (!lagent.isNum()) {
                            c.local_ctx.agent_heap.freeOne(lagent.asPtr());
                        }

                        if (ragent.isNum()) return;
                        if (!wildcarded) c.local_ctx.agent_heap.freeOne(ragent.asPtr());
                        return;
                    }
                } else {
                    try Core.execInstructions(c, conditioned.instructions, lagent, ragent, wildcarded);

                    if (!lagent.isNum()) {
                        c.local_ctx.agent_heap.freeOne(lagent.asPtr());
                    }

                    if (ragent.isNum()) return;
                    if (!wildcarded) c.local_ctx.agent_heap.freeOne(ragent.asPtr());
                    return;
                }
            }
            return error.NoSuchRule;
        },
        .swap => {
            std.mem.swap(AgentRef, &lagent, &ragent);
            continue :evaluation .normal;
        },
        .wildcard_lhs => {
            wildcarded = true;
            continue :evaluation .normal;
        },
        .wildcard_rhs => {
            std.mem.swap(AgentRef, &lagent, &ragent);
            continue :evaluation .wildcard_lhs;
        },
    }
}

test "missing rules report numeric operands" {
    const gpa = std.testing.allocator;
    var runtime = try Runtime.init(gpa, gpa, .{
        .path = "test.in",
        .contents = "",
        .tokens = &.{},
    });
    defer runtime.deinit();

    var agents = try Runtime.Memory.ObjPool(Agent).init(gpa, 1);
    defer agents.deinit(gpa);
    var names = try Runtime.Memory.ObjPool(Name).init(gpa, 1);
    defer names.deinit(gpa);
    var queue = Runtime.EquationFetcher.ThreeDeque.init(gpa);
    defer queue.deinit();
    var core = Core.init(.main, .singleThread, &runtime, null, .{
        .agent_heap = agents.heap(),
        .name_heap = names.heap(),
        .equation_fetcher = queue.equationFetcher(),
    }, null);

    const number = AgentRef.fromSpec(.{ .integer = 42 });
    const foo = try core.createAgent(try runtime.agent_id_map.get("Foo"));
    defer core.local_ctx.freeOneAgent(foo);

    try std.testing.expectError(error.UnknownRule, evalEquation(&core, .{
        .lhs = foo.asAgentRef(),
        .rhs = number,
    }));

    try std.testing.expectError(error.UnknownRule, evalEquation(&core, .{
        .lhs = number,
        .rhs = foo.asAgentRef(),
    }));

    try std.testing.expectError(error.UnknownRule, evalEquation(&core, .{
        .lhs = number,
        .rhs = AgentRef.fromSpec(.{ .float = 0.5 }),
    }));
}
