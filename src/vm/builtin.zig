//! Builtin agents logic.
const std = @import("std");
const Core = @import("core.zig");
const Link = @import("link.zig");
const Types = @import("shared_runtime").Types;
const AST = @import("ast");

const Agent = Types.Agent;
const Value = Types.Value;
const Name = Types.Name;
const Special = Types.Special;
const AgentRef = Types.AgentRef;
const EquationUnnormalized = Types.EquationUnnormalized;

const Config = @import("config");

pub const BuiltinAgentError = error{
    Exiter,
    ArityMismatch,
    NoRuleSpecified,
    BadSecondaryArgument,
    DivisionByZero,
    Overflow,
} || std.mem.Allocator.Error;

const BuiltinSignature = *const fn (*Core, AgentRef, AgentRef) BuiltinAgentError!void;

const BuiltinAgent = struct {
    name: []const u8,
    arity: Agent.Arity,
    impl: BuiltinSignature,
};

pub const number_id = Agent.number_id;

pub const BuiltinNameMap = comptime_init: {
    var kvs: [builtin_agents.len + 1]struct { []const u8, Agent.Id } = undefined;

    kvs[0] = .{ number_builtin_ident, number_id };

    for (builtin_agents, 1..) |builtin_ag, idx| {
        std.debug.assert(builtin_ag.arity <= Types.max_ports);
        kvs[idx] = .{ builtin_ag.name, @as(Agent.Id, @intCast(idx)) };
    }
    break :comptime_init std.StaticStringMap(Agent.Id).initComptime(&kvs);
};

pub const user_agent_id_start = builtin_agents.len + 1;

pub fn handler(id: Agent.Id) ?BuiltinSignature {
    if (id == number_id) return number;
    if (id >= user_agent_id_start) return null;
    return builtin_agents[id - 1].impl;
}

pub const number_builtin_ident = AST.number_special_ident;

// Making this empty makes there be no
// builtin agents. TODO: use compile flag for that
//
// Maybe make the "Abc0" , ... , "Abc10" agents be placed here at compile time
pub const builtin_agents = [_]BuiltinAgent{
    .{ .name = "Exiter", .arity = 0, .impl = exiter },

    .{ .name = "Eraser", .arity = 0, .impl = eraser },

    // Dups
    .{ .name = "Dup", .arity = 2, .impl = dupCopy },
    .{ .name = "Dup2", .arity = 2, .impl = dupCopy },
    .{ .name = "Dup3", .arity = 3, .impl = dupCopy },
    .{ .name = "Dup4", .arity = 4, .impl = dupCopy },

    // Tuples
    .{ .name = "Tuple0", .arity = 0, .impl = tuple },
    .{ .name = "Tuple1", .arity = 1, .impl = tuple },
    .{ .name = "Tuple2", .arity = 2, .impl = tuple },
    .{ .name = "Tuple3", .arity = 3, .impl = tuple },
    .{ .name = "Tuple4", .arity = 4, .impl = tuple },
    .{ .name = "Tuple5", .arity = 5, .impl = tuple },
    .{ .name = "Tuple6", .arity = 6, .impl = tuple },
    .{ .name = "Tuple7", .arity = 7, .impl = tuple },
    .{ .name = "Tuple8", .arity = 8, .impl = tuple },
    .{ .name = "Tuple9", .arity = 9, .impl = tuple },
    .{ .name = "Tuple10", .arity = 10, .impl = tuple },

    // numbers
    .{ .name = "Add", .arity = 2, .impl = unbuiltin },
    .{ .name = "Sub", .arity = 2, .impl = unbuiltin },
    .{ .name = "Mul", .arity = 2, .impl = unbuiltin },
    .{ .name = "Div", .arity = 2, .impl = unbuiltin },
    // Order matters.
    .{ .name = "AddRev", .arity = 2, .impl = unbuiltin },
    .{ .name = "SubRev", .arity = 2, .impl = unbuiltin },
    .{ .name = "MulRev", .arity = 2, .impl = unbuiltin },
    .{ .name = "DivRev", .arity = 2, .impl = unbuiltin },

    // lists
    .{ .name = "Cons", .arity = 2, .impl = unbuiltin },
    .{ .name = "Nil", .arity = 0, .impl = unbuiltin },
    .{ .name = "MakeRandomList", .arity = 1, .impl = make_random_list },
};

// Add more builtin agents logic here

pub fn exiter(c: *Core, self: AgentRef, other: AgentRef) BuiltinAgentError!void {
    _ = c;
    _ = self;
    _ = other;
    return BuiltinAgentError.Exiter;
}

pub fn unbuiltin(c: *Core, self: AgentRef, other: AgentRef) BuiltinAgentError!void {
    _ = c;
    _ = self;
    _ = other;
    return BuiltinAgentError.NoRuleSpecified;
}

/// Module of functions used by the builtin eraser
pub const Eraser = struct {
    pub fn erase(c: *Core, agent: *Agent) std.mem.Allocator.Error!void {
        defer c.local_ctx.freeOneAgent(agent);
        // This unwrap may fail in case of (w, F(w)) net on "free w;"
        const ag_arity = c.runtime.agent_arities.arityOf(agent.id);

        for (agent.ports(ag_arity)) |port| {
            try eraseValue(c, port);
        }
    }

    pub fn eraseValue(c: *Core, val: Value) std.mem.Allocator.Error!void {
        switch (val) {
            .name => |name| {
                const eraser_agent = try c.createAgent(BuiltinNameMap.get("Eraser").?);
                const eq = Link.link(c.local_ctx.name_heap, .{ .name = name }, .{ .agent = AgentRef.fromPtr(eraser_agent) }) orelse return;

                c.local_ctx.freeOneAgent(eraser_agent);
                if (eq.lhs.isNum() or eq.rhs.isNum()) return;
                try erase(c, if (eq.lhs.asPtr() == eraser_agent) eq.rhs.asPtr() else eq.lhs.asPtr());
            },
            .agent => |agent| {
                if (agent.isNum()) {
                    return;
                } else {
                    try erase(c, agent.asPtr());
                }
            },
        }
    }
};

pub fn eraser(c: *Core, self: AgentRef, other: AgentRef) BuiltinAgentError!void {
    defer c.local_ctx.freeOneAgent(self.asPtr());
    if (other.isNum()) return;

    try Eraser.erase(c, other.asPtr());
}

const copying_duplicator = struct {
    const CopyContext = struct {
        c: *Core,
        duplicator_id: Agent.Id,
        names_map: *std.AutoHashMap(*Name, DuplicatingName),
    };

    pub const DuplicatingName = union(enum) {
        /// The first endpoint leaves the copied name for the second one.
        inner: ?*Name,
        /// A wire leaving the subnet needs a duplicator on the boundary.
        outer: struct {
            original_port: *Value,
            dup_agent: *Agent,
        },

        fn copyName(self: *DuplicatingName, c: *Core, port_idx: usize) !*Name {
            switch (self.*) {
                .inner => |pending| {
                    if (pending) |name| {
                        self.inner = null;
                        return name;
                    }

                    const name = try c.createEmptyName();
                    self.inner = name;
                    return name;
                },
                .outer => |outer| {
                    const name = try c.createEmptyName();
                    outer.dup_agent.port(port_idx).* = .{ .name = name };
                    return name;
                },
            }
        }
    };

    pub fn makeCopy(
        ctx: *const CopyContext,
        port_idx: usize,
        agent_ref: AgentRef,
    ) !AgentRef {
        if (agent_ref.isNum()) return agent_ref;

        const agent = agent_ref.asPtr();
        const ag_arity = ctx.c.runtime.agent_arities.arityOf(agent.id);
        const ag_copy = try ctx.c.createAgent(agent.id);

        for (agent.ports(ag_arity), ag_copy.ports(ag_arity)) |port, *copy_port| {
            copy_port.* = switch (port) {
                .name => |name| blk: {
                    const wire = ctx.names_map.getPtr(name).?;
                    break :blk .{ .name = try wire.copyName(ctx.c, port_idx) };
                },
                .agent => |ref| .{ .agent = try makeCopy(ctx, port_idx, ref) },
            };
        }

        return AgentRef.fromPtr(ag_copy);
    }

    pub fn prepareNames(ctx: *const CopyContext, agent_ref: AgentRef) !void {
        if (agent_ref.isNum()) return;

        const agent = agent_ref.asPtr();
        const ag_arity = ctx.c.runtime.agent_arities.arityOf(agent.id);

        for (agent.ports(ag_arity)) |*port| {
            port.* = port.*.resolve(ctx.c.local_ctx.name_heap);

            switch (port.*) {
                .agent => |connected_agent| try prepareNames(ctx, connected_agent),
                .name => |name| {
                    if (ctx.names_map.getPtr(name)) |duplicating_name| {
                        if (duplicating_name.* == .outer) {
                            const dup = duplicating_name.outer.dup_agent;
                            ctx.c.local_ctx.freeOneAgent(dup);
                        }

                        duplicating_name.* = .{ .inner = null };
                    } else {
                        try ctx.names_map.put(name, .{
                            .outer = .{
                                .original_port = port,
                                .dup_agent = try ctx.c.createAgent(ctx.duplicator_id),
                            },
                        });
                    }
                },
            }
        }
    }
};

pub fn dupCopy(c: *Core, _self: AgentRef, agent_ref: AgentRef) BuiltinAgentError!void {
    const self = _self.asPtr();
    defer c.local_ctx.freeOneAgent(self);

    const arity = c.runtime.agent_arities.arityOf(self.id);

    if (agent_ref.isNum()) {
        const value = Value{ .agent = agent_ref };

        for (self.ports(arity)[1..]) |port| {
            try c.local_ctx.pushUrgent(.{ .lhs = port, .rhs = value });
        }

        return c.local_ctx.pushUrgent(.{ .lhs = self.port(0).*, .rhs = value });
    }

    var arena = std.heap.ArenaAllocator.init(c.runtime.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();

    var names_map = std.AutoHashMap(*Name, copying_duplicator.DuplicatingName).init(allocator);
    defer names_map.deinit();

    const ctx: copying_duplicator.CopyContext = .{
        .c = c,
        .duplicator_id = self.id,
        .names_map = &names_map,
    };

    try copying_duplicator.prepareNames(&ctx, agent_ref);

    for (1..arity) |port_idx| {
        const copy = try copying_duplicator.makeCopy(&ctx, port_idx, agent_ref);
        try c.local_ctx.pushUrgent(EquationUnnormalized{
            .lhs = self.port(port_idx).*,
            .rhs = Value{ .agent = copy },
        });
    }

    var it = names_map.iterator();

    while (it.next()) |entry| {
        const outer = if (entry.value_ptr.* == .outer) entry.value_ptr.outer else continue;
        const self_name = entry.key_ptr.*;
        const new_self_name = try c.createEmptyName();
        outer.original_port.name = new_self_name;
        outer.dup_agent.port(0).* = .{ .name = new_self_name };
        try c.local_ctx.pushUrgent(.{
            .lhs = .{ .name = self_name },
            .rhs = .{ .agent = AgentRef.fromPtr(outer.dup_agent) },
        });
    }

    // Publish the original last: another core can consume it immediately.
    try c.local_ctx.pushUrgent(EquationUnnormalized{
        .lhs = self.port(0).*,
        .rhs = Value{ .agent = agent_ref },
    });
}

pub fn tuple(c: *Core, _self: AgentRef, _other: AgentRef) BuiltinAgentError!void {
    const id = _self.getId();

    if (id != _other.getId()) return BuiltinAgentError.NoRuleSpecified;

    const self = _self.asPtr();
    defer c.local_ctx.freeOneAgent(self);
    const other = _other.asPtr();
    defer c.local_ctx.freeOneAgent(other);
    const arity = c.runtime.agent_arities.arityOf(id);

    for (self.ports(arity), other.ports(arity)) |lhs, rhs| {
        try c.local_ctx.pushEquation(.{ .lhs = lhs, .rhs = rhs });
    }
}

pub fn number(c: *Core, self: AgentRef, _other: AgentRef) BuiltinAgentError!void {
    const adder_id = comptime BuiltinNameMap.get("Add").?;
    const mult_id = comptime BuiltinNameMap.get("Mul").?;
    const div_id = comptime BuiltinNameMap.get("Div").?;
    const sub_id = comptime BuiltinNameMap.get("Sub").?;
    const adder_rev_id = comptime BuiltinNameMap.get("AddRev").?;
    const mult_rev_id = comptime BuiltinNameMap.get("MulRev").?;
    const div_rev_id = comptime BuiltinNameMap.get("DivRev").?;
    const sub_rev_id = comptime BuiltinNameMap.get("SubRev").?;
    const rev_diff = adder_rev_id - adder_id;

    const first_id = adder_id;
    const last_id = div_rev_id;
    const other_id = _other.getId();

    if (other_id < first_id or other_id > last_id)
        return BuiltinAgentError.NoRuleSpecified;

    const other = _other.asPtr();
    const self_special = self.asSpec();

    const getSecondValue = struct {
        pub fn getSecondValue(port: *Value, _c: *Core) ?Special {
            port.* = port.*.resolve(_c.local_ctx.name_heap);
            switch (port.*) {
                .name => return null,
                .agent => |agent_ref| {
                    if (agent_ref.isNum()) return agent_ref.asSpec();
                    return null;
                },
            }
        }
    }.getSecondValue;

    const sv = getSecondValue(other.port(1), c) orelse {
        // We switch places: self with secondary argument port. But we do need to use a reversed
        // agent, because of div and sub.

        if (other_id < first_id + rev_diff) {
            other.id += rev_diff;
        } else {
            other.id -= rev_diff;
        }

        const port = other.port(1).*;
        other.port(1).* = .{ .agent = self };
        const eq = EquationUnnormalized{
            .lhs = .{ .agent = AgentRef.fromPtr(other) },
            .rhs = port,
        };
        try c.local_ctx.pushEquation(eq);
        return;
    };
    defer c.local_ctx.freeOneAgent(other);

    const ret = switch (other_id) {
        adder_id => Special.add(sv, self_special),
        mult_id => Special.mul(sv, self_special),
        div_id => try Special.div(sv, self_special),
        sub_id => Special.sub(sv, self_special),
        adder_rev_id => Special.add(self_special, sv),
        mult_rev_id => Special.mul(self_special, sv),
        div_rev_id => try Special.div(self_special, sv),
        sub_rev_id => Special.sub(self_special, sv),
        else => unreachable,
    };

    const eq = EquationUnnormalized{
        .lhs = other.port(0).*,
        .rhs = .{ .agent = AgentRef.fromSpec(ret) },
    };
    try c.local_ctx.pushUrgent(eq);
}

pub fn make_random_list(c: *Core, _self: AgentRef, other: AgentRef) BuiltinAgentError!void {
    const self = _self.asPtr();
    if (!(other.isNum())) return BuiltinAgentError.NoRuleSpecified;

    const num_special = other.asSpec();
    const num = switch (num_special) {
        .integer => |i| i,
        .float => return BuiltinAgentError.BadSecondaryArgument,
    };

    defer c.local_ctx.freeOneAgent(self);

    var prng: std.Random.DefaultPrng = .init(blk: {
        var buffer: [8]u8 = undefined;
        c.runtime.io.random(buffer[0..]);
        break :blk std.mem.readInt(u64, buffer[0..], .native);
    });
    const rand = prng.random();

    const lst = blk: {
        if (num > 0) {
            const ag = try c.createAgent(BuiltinNameMap.get("Cons").?);
            const value = rand.intRangeAtMost(i32, -10000, 10000);
            ag.port(0).* = .{ .agent = AgentRef.fromSpec(.{ .integer = value }) };
            break :blk ag;
        } else {
            break :blk try c.createAgent(BuiltinNameMap.get("Nil").?);
        }
    };

    var node = lst;

    for (1..@as(usize, @intCast(@max(num, 1)))) |_| {
        const new_node = try c.createAgent(BuiltinNameMap.get("Cons").?);
        const value = rand.intRangeAtMost(i32, -10000, 10000);
        new_node.port(0).* = .{ .agent = AgentRef.fromSpec(.{ .integer = value }) };
        node.port(1).* = Value{ .agent = AgentRef.fromPtr(new_node) };
        node = new_node;
    }

    if (num > 0) {
        const nil = try c.createAgent(BuiltinNameMap.get("Nil").?);
        node.port(1).* = .{ .agent = AgentRef.fromPtr(nil) };
    }

    const eq = EquationUnnormalized{
        .lhs = self.port(0).*,
        .rhs = Value{ .agent = AgentRef.fromPtr(lst) },
    };
    try c.local_ctx.pushEquation(eq);
}
