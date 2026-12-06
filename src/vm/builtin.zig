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
const PtrOrNum = Types.PtrOrNum;
const EquationUnnormalized = Types.EquationUnnormalized;

const Config = @import("config");

pub const BuiltinAgentError = error{
    Exiter,
    ArityMismatch,
    NoRuleSpecified,
    BadSecondaryArgument,
} || std.mem.Allocator.Error;

const BuiltinSignature = *const fn (*Core, PtrOrNum, PtrOrNum) BuiltinAgentError!void;

pub var BuiltinTable: std.AutoHashMap(Agent.Id, BuiltinSignature) = undefined;

const BuiltinAgent = struct {
    name: []const u8,
    arity: Agent.Arity,
    impl: BuiltinSignature,
};

pub const number_id: Agent.Id = 0;

pub const BuiltinNameMap = comptime_init: {
    var kvs: [builtin_agents.len + 1]struct { []const u8, Agent.Id } = undefined;

    kvs[0] = .{ number_builtin_ident, number_id };

    for (builtin_agents, 1..) |builtin_ag, idx| {
        kvs[idx] = .{ builtin_ag.name, @as(Agent.Id, @intCast(idx)) };
    }
    break :comptime_init std.StaticStringMap(Agent.Id).initComptime(&kvs);
};

pub const user_agent_id_start = builtin_agents.len + 1;

pub fn isBuiltinAgent(id: Agent.Id) bool {
    return id < user_agent_id_start;
}

pub fn init(allocator: std.mem.Allocator) !void {
    BuiltinTable = std.AutoHashMap(Agent.Id, BuiltinSignature).init(allocator);

    try BuiltinTable.put(number_id, number);

    for (builtin_agents) |builtin_ag| {
        try BuiltinTable.put(BuiltinNameMap.get(builtin_ag.name).?, builtin_ag.impl);
    }
}
pub fn deinit() void {
    BuiltinTable.deinit();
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

pub fn exiter(c: *Core, self: PtrOrNum, other: PtrOrNum) BuiltinAgentError!void {
    _ = c;
    _ = self;
    _ = other;
    return BuiltinAgentError.Exiter;
}

pub fn unbuiltin(c: *Core, self: PtrOrNum, other: PtrOrNum) BuiltinAgentError!void {
    _ = c;
    _ = self;
    _ = other;
    return BuiltinAgentError.NoRuleSpecified;
}

/// Module of functions used by the builtin eraser
pub const Eraser = struct {
    fn createEraser(c: *Core) !*Agent {
        return c.createAgent(BuiltinNameMap.get("Eraser").?);
    }

    pub fn erase(c: *Core, agent: *Agent) std.mem.Allocator.Error!void {
        defer c.local_ctx.freeOneAgent(agent);
        // This unwrap may fail in case of (w, F(w)) net on "free w;"
        const ag_arity = c.runtime.agent_arities.arityOf(agent.id);
        for (0..ag_arity) |idx| {
            try eraseValue(c, agent.ports[idx]);
        }
    }

    pub fn eraseValue(c: *Core, val: Value) std.mem.Allocator.Error!void {
        switch (val) {
            .name => |name| {
                const eraser_agent = try createEraser(c);
                const eq = Link.link(c.local_ctx.name_heap, .{ .name = name }, .{ .agent = PtrOrNum.fromPtr(eraser_agent) }) orelse return;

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
            .special => {},
        }
    }
};

pub fn eraser(c: *Core, self: PtrOrNum, other: PtrOrNum) BuiltinAgentError!void {
    if (other.isNum()) return;
    defer c.local_ctx.freeOneAgent(self.asPtr());

    try Eraser.erase(c, other.asPtr());
}

const copying_duplicator = struct {
    const CopyContext = struct {
        c: *Core,
        duplicator_arity: Agent.Arity,
        duplicator_id: Agent.Id,
        names_map: *std.AutoHashMap(*Name, DuplicatingName),
        arena: std.mem.Allocator,
    };

    pub const DuplicatingName = union(enum) {
        /// A name appearing twice inside the same subnet:
        /// (w, F(w))
        inner: struct { next_name: ?*Name },
        /// A name that connects two agents with their auxillary ports.
        outer: struct {
            original_port: *Value,
            dup_agent: *Agent,
        },
    };

    pub fn makeCopy(ctx: *const CopyContext, port_idx: usize, ptr_or_num: PtrOrNum) !PtrOrNum {
        if (ptr_or_num.isNum()) return ptr_or_num;
        const agent = ptr_or_num.asPtr();
        const ag_copy = try ctx.c.createAgent(agent.id);
        const ag_arity = ctx.c.runtime.agent_arities.arityOf(agent.id);
        for (0..ag_arity) |idx| {
            const port = agent.ports[idx];
            switch (port) {
                .name => |connected_name| {
                    const stored_ptr = ctx.names_map.getPtr(connected_name).?;
                    switch (stored_ptr.*) {
                        .inner => |inner| {
                            if (inner.next_name) |next_name| {
                                stored_ptr.inner.next_name = null;
                                ag_copy.ports[idx] = .{ .name = next_name };
                            } else {
                                const next_name = try ctx.c.createEmptyName();
                                stored_ptr.inner.next_name = next_name;
                                ag_copy.ports[idx] = .{ .name = next_name };
                            }
                        },
                        .outer => |outer| {
                            const name = try ctx.c.createEmptyName();
                            ag_copy.ports[idx] = .{ .name = name };
                            outer.dup_agent.ports[port_idx] = .{ .name = name };
                        },
                    }
                },
                .agent => |connected_agent| {
                    ag_copy.ports[idx] = Value{ .agent = try makeCopy(ctx, port_idx, connected_agent) };
                },
                .special => |special| {
                    ag_copy.ports[idx] = Value{ .special = special };
                },
            }
        }
        return PtrOrNum.fromPtr(ag_copy);
    }
    pub fn copyNames(ctx: *const CopyContext, ptr_or_num: PtrOrNum) !PtrOrNum {
        if (ptr_or_num.isNum()) return ptr_or_num;
        const agent = ptr_or_num.asPtr();
        const ag_arity = ctx.c.runtime.agent_arities.arityOf(agent.id);
        for (0..ag_arity) |idx| {
            const port = agent.ports[idx];
            port_switch: switch (port) {
                .name => |connected_name| {
                    // This means that after copyNames, there are no names that do not have null ports.
                    const resolved = (Value{ .name = connected_name }).resolve(ctx.c.local_ctx.name_heap);
                    if (resolved != .name) {
                        agent.ports[idx] = resolved;
                        continue :port_switch resolved;
                    } else {
                        const traversed = resolved.name;
                        agent.ports[idx] = Value{ .name = traversed };
                        if (ctx.names_map.getPtr(traversed)) |duplicating_name| {
                            if (duplicating_name.* == .outer) {
                                ctx.c.local_ctx.freeOneAgent(duplicating_name.outer.dup_agent);
                            }
                            duplicating_name.* = .{
                                .inner = .{
                                    .next_name = null,
                                },
                            };
                        } else {
                            try ctx.names_map.put(traversed, .{
                                .outer = .{
                                    .original_port = &agent.ports[idx],
                                    .dup_agent = try ctx.c.createAgent(ctx.duplicator_id),
                                },
                            });
                        }
                    }
                },
                .agent => |connected_agent| {
                    agent.ports[idx] = Value{ .agent = try copyNames(ctx, connected_agent) };
                },
                .special => {},
            }
        }
        return PtrOrNum.fromPtr(agent);
    }
};

pub fn dupCopy(c: *Core, _self: PtrOrNum, ptr_or_num: PtrOrNum) BuiltinAgentError!void {
    const self = _self.asPtr();
    defer c.local_ctx.freeOneAgent(self);
    // This allocates :(

    var arena = std.heap.ArenaAllocator.init(c.runtime.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();

    const arity = c.runtime.agent_arities.arityOf(self.id);
    var names_map = std.AutoHashMap(*Name, copying_duplicator.DuplicatingName).init(allocator);
    defer names_map.deinit();

    const ctx: copying_duplicator.CopyContext = .{
        .arena = allocator,
        .c = c,
        .duplicator_arity = c.runtime.agent_arities.arityOf(self.id),
        .duplicator_id = self.id,
        .names_map = &names_map,
    };

    _ = try copying_duplicator.copyNames(&ctx, ptr_or_num);

    for (1..arity) |port_idx| {
        const copy = try copying_duplicator.makeCopy(&ctx, port_idx, ptr_or_num);
        try c.local_ctx.pushUrgent(EquationUnnormalized{
            .lhs = self.ports[port_idx],
            .rhs = Value{ .agent = copy },
        });
    }

    var it = names_map.iterator();

    while (it.next()) |entry| {
        const outer = if (entry.value_ptr.* == .outer) entry.value_ptr.outer else continue;
        const self_name = entry.key_ptr.*;
        const new_self_name = try c.createEmptyName();
        outer.original_port.name = new_self_name;
        outer.dup_agent.ports[0] = .{ .name = new_self_name };
        try c.local_ctx.pushUrgent(.{
            .lhs = .{ .name = self_name },
            .rhs = .{ .agent = PtrOrNum.fromPtr(outer.dup_agent) },
        });
    }

    // Publish the original last: once pushed, another core may consume `ag` while
    // it is still being copied or rewired.
    try c.local_ctx.pushUrgent(EquationUnnormalized{
        .lhs = self.ports[0],
        .rhs = Value{ .agent = ptr_or_num },
    });
}

pub fn tuple(c: *Core, _self: PtrOrNum, _other: PtrOrNum) BuiltinAgentError!void {
    const self = _self.asPtr();
    const other = _other.asPtr();
    if (self.id != other.id) {
        return BuiltinAgentError.NoRuleSpecified;
    }
    defer c.local_ctx.freeOneAgent(self);
    defer c.local_ctx.freeOneAgent(other);
    const arity = c.runtime.agent_arities.arityOf(self.id);

    for (0..arity) |port_idx| {
        const eq = EquationUnnormalized{
            .lhs = self.ports[port_idx],
            .rhs = other.ports[port_idx],
        };

        try c.local_ctx.pushEquation(eq);
    }
}

pub fn number(c: *Core, self: PtrOrNum, _other: PtrOrNum) BuiltinAgentError!void {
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

    const other = _other.asPtr();
    if (other.id < first_id or other.id > last_id)
        return BuiltinAgentError.NoRuleSpecified;

    const self_special = self.asSpec();

    const getSecondValue = struct {
        pub fn getSecondValue(port: *Value, _c: *Core) ?Special {
            switch (port.*) {
                .name => {
                    port.* = port.*.resolve(_c.local_ctx.name_heap);
                    if (port.* == .agent) {
                        if (port.*.agent.isNum()) {
                            return port.*.agent.asSpec();
                        }
                    }
                    const agent = if (port.* == .agent) port.*.agent.asPtr() else return null;
                    defer _c.local_ctx.freeOneAgent(agent);
                    return agent.ports[0].special;
                },
                .agent => |ptr_or_num| {
                    if (ptr_or_num.isNum()) return ptr_or_num.asSpec();
                    const agent = ptr_or_num.asPtr();
                    const result = getSecondValue(&agent.ports[0], _c);
                    if (result != null) {
                        _c.local_ctx.freeOneAgent(agent);
                    }
                    return result;
                },
                .special => |special| return special,
            }
        }
    }.getSecondValue;

    const sv = getSecondValue(&other.ports[1], c) orelse {
        // We switch places: self with secondary argument port. But we do need to use a reversed
        // agent, because of div and sub.

        if (other.id < first_id + rev_diff) {
            other.id += rev_diff;
        } else {
            other.id -= rev_diff;
        }

        const port = other.ports[1];
        other.ports[1] = .{ .agent = self };
        const eq = EquationUnnormalized{
            .lhs = .{ .agent = PtrOrNum.fromPtr(other) },
            .rhs = port,
        };
        try c.local_ctx.pushEquation(eq);
        return;
    };
    // defer c.local_ctx.freeOneAgent(self);
    defer c.local_ctx.freeOneAgent(other);

    const ret = switch (other.id) {
        adder_id => Special.add(sv, self_special),
        mult_id => Special.mul(sv, self_special),
        div_id => Special.div(sv, self_special),
        sub_id => Special.sub(sv, self_special),
        adder_rev_id => Special.add(self_special, sv),
        mult_rev_id => Special.mul(self_special, sv),
        div_rev_id => Special.div(self_special, sv),
        sub_rev_id => Special.sub(self_special, sv),
        else => unreachable,
    };

    // const ret_ag = try c.createAgent(self.id);
    // ret_ag.ports[0] = Value{ .special = ret };

    const eq = EquationUnnormalized{
        .lhs = other.ports[0],
        .rhs = .{ .agent = PtrOrNum.fromSpec(ret) },
    };
    try c.local_ctx.pushUrgent(eq);
}

pub fn make_random_list(c: *Core, _self: PtrOrNum, other: PtrOrNum) BuiltinAgentError!void {
    const self = _self.asPtr();
    // const number_id = BuiltinNameMap.get(number_builtin_ident).?;
    if ( !(other.isNum()) ) return BuiltinAgentError.NoRuleSpecified;

    const num_special = other.asSpec();
    const num = switch (num_special) {
        .integer => |i| i,
        .float => return BuiltinAgentError.BadSecondaryArgument,
    };

    defer c.local_ctx.agent_heap.freeOne(self);

    var prng: std.Random.DefaultPrng = .init(blk: {
        var buffer: [8]u8 = undefined;
        c.runtime.io.random(buffer[0..]);
        break :blk std.mem.readInt(u64, buffer[0..], .native);
    });
    const rand = prng.random();

    const lst = blk: {
        if (num > 0) {
            const ag = try c.createAgent(BuiltinNameMap.get("Cons").?);
            ag.ports[0] = Value{ .agent = PtrOrNum.fromSpec( Special{ .integer = rand.intRangeAtMost(i32, -10000, 10000) } ) };
            break :blk ag;
        } else {
            break :blk try c.createAgent(BuiltinNameMap.get("Nil").?);
        }
    };

    var node = lst;
    for (1..@as(usize, @intCast(num))) |_| {
        var new_node = try c.createAgent(BuiltinNameMap.get("Cons").?);
        new_node.ports[0] = Value{ .agent = PtrOrNum.fromSpec( Special{ .integer = rand.intRangeAtMost(i32, -10000, 10000) } ) };
        node.ports[1] = Value{ .agent = PtrOrNum.fromPtr(new_node) };
        node = new_node;
    }

    if (num > 0) {
        node.ports[1] = Value{ .agent = PtrOrNum.fromPtr(try c.createAgent(BuiltinNameMap.get("Nil").?)) };
    }

    const eq = EquationUnnormalized{
        .lhs = self.ports[0],
        .rhs = Value{ .agent = PtrOrNum.fromPtr(lst) },
    };
    try c.local_ctx.pushEquation(eq);
}
