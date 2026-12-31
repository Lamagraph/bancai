const std = @import("std");
const builtin = @import("builtin");
const AST = @import("ast");
const Runtime = @import("shared_runtime");
const Types = Runtime.Types;

const Compilation = @import("compilation.zig");
const Diagnostic = Compilation.Diagnostic;
const HandledError = Diagnostic.HandledError;

pub const Condition = @import("condition.zig");

const Config = @import("config");

const Scope = @import("scope.zig");
const RegisterId = Scope.RegisterId;
pub const register_count = Scope.register_count;
const NameInfo = Scope.NameInfo;

const Agent = Types.Agent;
const AgentRef = Types.AgentRef;
const Special = Types.Special;
const Name = Types.Name;
const Value = Types.Value;
const Equation = Types.Equation;

pub const Port = Condition.Port;

pub const AgentsKey = struct { lhs: Agent.Id, rhs: Agent.Id };

pub const CompiledLhs = union(enum) {
    agents: AgentsKey,
    wildcard: Agent.Id,
};

const Instruction = @This();

const Location = struct {
    reg: RegisterId,
    port: ?usize,
};

tag: Tag,
// Better than optional?
operand1: RegisterId = undefined,
operand2: RegisterId = undefined,
const Tag = union(enum) {
    mk_agent: Agent.Id,
    mk_name,
    mk_agent_ref: AgentRef,
    put_into_port: Port.Idx,
    push,
    load_arguments,
    assert_num,
};

pub fn mk_agent(id: Agent.Id, loc: RegisterId) Instruction {
    return .{
        .tag = .{ .mk_agent = id },
        .operand1 = loc,
    };
}

pub fn mk_name(loc: RegisterId) Instruction {
    return .{
        .tag = .mk_name,
        .operand1 = loc,
    };
}

pub fn mk_agent_ref(agent_ref: AgentRef, loc: RegisterId) Instruction {
    return .{
        .tag = .{ .mk_agent_ref = agent_ref },
        .operand1 = loc,
    };
}

pub fn put_into_port(port_idx: Port.Idx, src: RegisterId, dest: RegisterId) Instruction {
    return .{
        .tag = .{ .put_into_port = port_idx },
        .operand1 = src,
        .operand2 = dest,
    };
}

pub fn push(lhs: RegisterId, rhs: RegisterId) Instruction {
    return .{
        .tag = .push,
        .operand1 = lhs,
        .operand2 = rhs,
    };
}

pub fn load_arguments() Instruction {
    return .{
        .tag = .load_arguments,
    };
}

pub fn assert_num(loc: RegisterId) Instruction {
    return .{
        .tag = .assert_num,
        .operand1 = loc,
    };
}

pub fn debugPrintInstruction(runtime: *const Runtime, conditioned_rules: []ConditionedRule) !void {
    for (conditioned_rules, 0..) |conditioned_rule, idx| {
        if (conditioned_rules.len > 1) {
            std.debug.print("Condition {}\n\n", .{idx});
        }
        const instrs = conditioned_rule.instructions;
        for (instrs) |instr| {
            defer std.debug.print("\n\n", .{});
            if (instr.tag != .load_arguments) {
                std.debug.print("REG{}", .{instr.operand1});
            }
            if (instr.tag == .push or instr.tag == .put_into_port) {
                std.debug.print(" TO REG{}", .{instr.operand2});
            }
            std.debug.print(": ", .{});
            switch (instr.tag) {
                .mk_agent => |id| {
                    const name = runtime.agent_id_map.findKey(id).?;
                    std.debug.print("MKAGENT {s}", .{name});
                },
                .push => {
                    std.debug.print("PUSH", .{});
                },
                .mk_name => {
                    std.debug.print("MKNAME", .{});
                },
                .load_arguments => {
                    std.debug.print("LOAD ARGUMENTS", .{});
                },
                .put_into_port => |port| {
                    std.debug.print("PUT INTO {} PORT", .{port});
                },
                .mk_agent_ref => |agent_ref| {
                    std.debug.print("MKAGENT_REF {any}", .{agent_ref});
                },
                .assert_num => {
                    std.debug.print("ASSERT_NUM", .{});
                },
            }
        }
    }
}

const toArenaOwnedSlice = Compilation.toArenaOwnedSlice;

pub const CompiledRule = struct {
    CompiledLhs,
    []ConditionedRule,
};

pub const ConditionedRule = struct {
    condition: ?[]Condition.Instruction,
    instructions: CompiledPairs,
};

const CompiledPairs = []Instruction;

const CompiledTerm = struct {
    reg: RegisterId,
};

const CompiledName = struct {
    name_info: *NameInfo,
};

const TermContext = struct {
    runtime: *Runtime,
    list: *std.ArrayList(Instruction),
    scope: *Scope,
    diag: *Diagnostic,

    inline fn appendInstruction(ctx: *const TermContext, instr: Instruction) !void {
        try ctx.list.append(ctx.runtime.gpa, instr);
    }
};

pub fn compileNumber(
    ctx: *const TermContext,
    obj: AST.Object,
) !CompiledTerm {
    const special_reg = try ctx.scope.getFree();
    const special = try Compilation.getNumberType(obj.portlist.?[0].val.name);
    try ctx.appendInstruction(mk_agent_ref(AgentRef.fromSpec(special), special_reg));

    return .{ .reg = special_reg };
}

pub fn compileName(
    ctx: *const TermContext,
    na: AST.Node(AST.Object),
) !CompiledName {
    const name = na.val.name;
    const is_num_name = na.val.is_num_name_obj;
    var name_info: *NameInfo = undefined;
    if (ctx.scope.map.getPtr(name)) |existing| {
        if (!existing.used) {
            name_info = existing;
            // If it is num_name (!existing.num_name = false) can use this Name more than twice,
            // else (!existing.num_name = true) - mark as used.
            existing.used = !existing.num_name;
        } else {
            ctx.diag.tag = .{
                .name_used_twice = .{
                    .first = existing.token_slice,
                    .second = na.tslice,
                },
            };
            return HandledError.NameUsedTwice;
        }
    } else {
        name_info = try ctx.scope.associate(name, na.tslice, is_num_name);
        try ctx.appendInstruction(Instruction.mk_name(name_info.location));
    }

    return .{ .name_info = name_info };
}

pub fn compileAgent(
    ctx: *const TermContext,
    ag: AST.Object,
) !CompiledTerm {
    const id = try ctx.runtime.agent_id_map.get(ag.name);
    const arity = try ctx.runtime.agent_arities.get(id, ag.portlist.?.len);
    const reg = try ctx.scope.getFree();
    try ctx.appendInstruction(Instruction.mk_agent(id, reg));

    for (0..arity) |idx| {
        const port = ag.portlist.?[idx];
        if (port.val.portlist) |_| {
            if (port.val.isNumber()) {
                // number
                const compiledNumber = try compileNumber(ctx, port.val);
                try ctx.appendInstruction(Instruction.put_into_port(idx, compiledNumber.reg, reg));
            } else {
                const compiledAgent = try compileAgent(ctx, port.val);
                try ctx.appendInstruction(Instruction.put_into_port(idx, compiledAgent.reg, reg));
            }
        } else {
            const compiledName = try compileName(ctx, port);
            try ctx.appendInstruction(Instruction.put_into_port(idx, compiledName.name_info.location, reg));
        }
    }

    return .{ .reg = reg };
}

pub fn compileTerm(ctx: *const TermContext, obj: AST.Node(AST.Object)) !CompiledTerm {
    if (obj.val.portlist) |_| {
        if (obj.val.isNumber()) {
            return try compileNumber(ctx, obj.val);
        } else {
            return try compileAgent(ctx, obj.val);
        }
    } else {
        const compiledName = try compileName(ctx, obj);
        return .{ .reg = compiledName.name_info.location };
    }
}

pub fn compilePairs(
    runtime: *Runtime,
    lhs: AST.Node(AST.Object),
    rhs: AST.Node(AST.Object),
    pairs: []AST.Node(AST.ActivePair),
    diag: *Diagnostic,
) !CompiledPairs {
    var list = std.ArrayList(Instruction).empty;
    errdefer list.deinit(runtime.gpa);

    var scope = Scope.init(runtime.gpa);
    defer scope.deinit();
    const ctx: TermContext = .{
        .runtime = runtime,
        .list = &list,
        .scope = &scope,
        .diag = diag,
    };

    try ctx.appendInstruction(load_arguments());

    for (lhs.val.portlist.?) |port_node| {
        const port = port_node.val;
        if (port.portlist) |_| {
            diag.tag = .{ .agent_in_argument = port_node.tslice };
            return HandledError.AgentInArgument;
        } else {
            const name_info = scope.associate(port.name, port_node.tslice, port.is_num_name_obj) catch |err| {
                if (err == error.ValueExists) {
                    diag.tag = .{
                        .name_used_twice = .{
                            .first = scope.map.get(port.name).?.token_slice,
                            .second = port_node.tslice,
                        },
                    };
                    return HandledError.NameUsedTwice;
                } else {
                    return err;
                }
            };
            if (comptime builtin.mode == .debug) {
                if (port.is_num_name_obj) {
                    try ctx.appendInstruction(assert_num(name_info.location));
                }
            }
        }
    }

    // RHS may be a wildcard
    if (rhs.val.portlist) |portlist| {
        for (portlist) |port_node| {
            const port = port_node.val;
            if (port.portlist) |_| {
                diag.tag = .{ .agent_in_argument = port_node.tslice };
                return HandledError.AgentInArgument;
            } else {
                const name_info = scope.associate(port.name, port_node.tslice, port.is_num_name_obj) catch |err| {
                    if (err == error.ValueExists) {
                        diag.tag = .{
                            .name_used_twice = .{
                                .first = scope.map.get(port.name).?.token_slice,
                                .second = port_node.tslice,
                            },
                        };
                        return HandledError.NameUsedTwice;
                    } else {
                        return err;
                    }
                };
                if (comptime builtin.mode == .debug) {
                    if (port.is_num_name_obj) {
                        try ctx.appendInstruction(assert_num(name_info.location));
                    }
                }
            }
        }
    } else {
        const name_info = scope.associate(rhs.val.name, rhs.tslice, rhs.val.is_num_name_obj) catch |err| {
            if (err == error.ValueExists) {
                diag.tag = .{
                    .name_used_twice = .{
                        .first = scope.map.get(rhs.val.name).?.token_slice,
                        .second = rhs.tslice,
                    },
                };
                return HandledError.NameUsedTwice;
            } else {
                return err;
            }
        };
        if (comptime builtin.mode == .debug) {
            if (rhs.val.is_num_name_obj) {
                try ctx.appendInstruction(assert_num(name_info.location));
            }
        }
    }

    for (pairs) |node_pair| {
        const pair = node_pair.val;
        const compiledLhs = try compileTerm(&ctx, pair.lhs);
        const compiledRhs = try compileTerm(&ctx, pair.rhs);
        try list.append(runtime.gpa, Instruction.push(compiledLhs.reg, compiledRhs.reg));
    }

    try scope.checkNameUsage(diag);
    return try toArenaOwnedSlice(Instruction, &list, runtime.gpa, runtime.arena);
}

pub fn compileWildcard(
    runtime: *Runtime,
    agent: AST.Node(AST.Object),
    name: AST.Node(AST.Object),
    rule_exprs: []AST.RuleExpression,
    diag: *Diagnostic,
) !CompiledRule {
    const agent_id = try runtime.agent_id_map.get(agent.val.name);

    _ = try runtime.agent_arities.get(agent_id, agent.val.portlist.?.len);

    var lst = try std.ArrayList(ConditionedRule).initCapacity(runtime.gpa, 1);
    defer lst.deinit(runtime.gpa);

    var port_info: std.StringHashMap(Port) = .init(runtime.gpa);
    defer port_info.deinit();

    for (agent.val.portlist.?, 0..) |port, idx| {
        // agent is lhs by default
        try port_info.put(port.val.name, Port{ .idx = idx, .is_num_name_port = port.val.is_num_name_obj, .owner = .lhs });
    }

    try port_info.put(name.val.name, Port{ .idx = null, .owner = .rhs });

    for (rule_exprs) |rule_expr| {
        const instructions = try compilePairs(runtime, agent, name, rule_expr.pairs, diag);
        try lst.append(runtime.gpa, .{
            .condition = if (rule_expr.expr) |condition| try Condition.compile(runtime, &port_info, condition, diag) else null,
            .instructions = instructions,
        });
    }

    return CompiledRule{
        .{ .wildcard = agent_id },
        try toArenaOwnedSlice(ConditionedRule, &lst, runtime.gpa, runtime.arena),
    };
}

pub fn compileNumRule(
    runtime: *Runtime,
    agent: AST.Node(AST.Object),
    name: AST.Node(AST.Object),
    rule_exprs: []AST.RuleExpression,
    diag: *Diagnostic,
) !CompiledRule {
    const agent_id = try runtime.agent_id_map.get(agent.val.name);

    _ = try runtime.agent_arities.get(agent_id, agent.val.portlist.?.len);

    var lst = try std.ArrayList(ConditionedRule).initCapacity(runtime.gpa, 1);
    defer lst.deinit(runtime.gpa);

    var port_info: std.StringHashMap(Port) = .init(runtime.gpa);
    defer port_info.deinit();

    for (agent.val.portlist.?, 0..) |port, idx| {
        // agent is lhs by default
        try port_info.put(port.val.name, Port{ .idx = idx, .is_num_name_port = port.val.is_num_name_obj, .owner = .lhs });
    }

    try port_info.put(name.val.name, Port{ .idx = null, .is_num_name_port = true, .owner = .rhs });

    for (rule_exprs) |rule_expr| {
        const instructions = try compilePairs(runtime, agent, name, rule_expr.pairs, diag);
        try lst.append(runtime.gpa, .{
            .condition = if (rule_expr.expr) |condition| try Condition.compile(runtime, &port_info, condition, diag) else null,
            .instructions = instructions,
        });
    }

    return CompiledRule{
        .{ .agents = .{ .lhs = agent_id, .rhs = Agent.number_id } },
        try toArenaOwnedSlice(ConditionedRule, &lst, runtime.gpa, runtime.arena),
    };
}

pub fn compileRule(runtime: *Runtime, rule: AST.Rule, diag: *Diagnostic) !CompiledRule {
    if (Config.debug_printing.print_compiled_instructions) {
        std.debug.print("{s} >< {s}\n\n", .{ rule.lhs.val.name, rule.rhs.val.name });
    }

    if (rule.lhs.val.is_num_name_obj or rule.rhs.val.is_num_name_obj) {
        // Num rule
        if (rule.lhs.val.portlist != null) {
            return try compileNumRule(runtime, rule.lhs, rule.rhs, rule.rule_exprs, diag);
        } else if (rule.rhs.val.portlist != null) {
            return try compileNumRule(runtime, rule.rhs, rule.lhs, rule.rule_exprs, diag);
        } else {
            unreachable;
        }
    }

    if (rule.lhs.val.portlist == null or rule.rhs.val.portlist == null) {
        // Wildcard rule
        if (rule.lhs.val.portlist) |_| {
            return try compileWildcard(runtime, rule.lhs, rule.rhs, rule.rule_exprs, diag);
        } else if (rule.rhs.val.portlist) |_| {
            return try compileWildcard(runtime, rule.rhs, rule.lhs, rule.rule_exprs, diag);
        } else {
            unreachable;
        }
    }

    const lhs_id = try runtime.agent_id_map.get(rule.lhs.val.name);
    const rhs_id = try runtime.agent_id_map.get(rule.rhs.val.name);

    _ = try runtime.agent_arities.get(lhs_id, rule.lhs.val.portlist.?.len);
    _ = try runtime.agent_arities.get(rhs_id, rule.rhs.val.portlist.?.len);

    var lst = try std.ArrayList(ConditionedRule).initCapacity(runtime.gpa, 1);
    defer lst.deinit(runtime.gpa);

    var port_info: std.StringHashMap(Port) = .init(runtime.gpa);
    defer port_info.deinit();

    for (rule.lhs.val.portlist.?, 0..) |port, idx| {
        try port_info.put(port.val.name, Port{ .idx = idx, .is_num_name_port = port.val.is_num_name_obj, .owner = .lhs });
    }

    for (rule.rhs.val.portlist.?, 0..) |port, idx| {
        try port_info.put(port.val.name, Port{ .idx = idx, .is_num_name_port = port.val.is_num_name_obj, .owner = .rhs });
    }

    for (rule.rule_exprs) |rule_expr| {
        const instructions = try compilePairs(runtime, rule.lhs, rule.rhs, rule_expr.pairs, diag);
        try lst.append(runtime.gpa, .{
            .condition = if (rule_expr.expr) |condition| try Condition.compile(runtime, &port_info, condition, diag) else null,
            .instructions = instructions,
        });
    }

    return CompiledRule{
        .{ .agents = .{ .lhs = lhs_id, .rhs = rhs_id } },
        try toArenaOwnedSlice(ConditionedRule, &lst, runtime.gpa, runtime.arena),
    };
}
