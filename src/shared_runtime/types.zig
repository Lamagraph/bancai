//! Module that contains basic types for interaction nets logic.
const std = @import("std");

const Config = @import("config");

const memory = @import("memory.zig");

pub const max_ports = Config.max_ports;

/// The ID determines arity. Port capacity stays fixed even if the ID changes.
pub const Agent = struct {
    id: Id align(@alignOf(Value)),
    port_capacity: if (fixed_capacity) void else u8,

    pub const Id = u32;
    pub const Arity = u8;
    pub const number_id: Id = 0;

    const fixed_capacity = Config.agent_classes == 1;

    pub fn WithPortCapacity(comptime capacity: usize) type {
        if (fixed_capacity and capacity != max_ports) {
            @compileError("Fixed port capacity must equal max_ports");
        }

        return struct {
            agent: Agent,
            ports: [capacity]Value,

            comptime {
                const header_end = @offsetOf(@This(), "agent") + @sizeOf(Agent);
                std.debug.assert(@offsetOf(@This(), "ports") == header_end);
            }

            pub fn initAgent(self: *@This(), id: Agent.Id) *Agent {
                self.agent = .{
                    .id = id,
                    .port_capacity = if (fixed_capacity) {} else capacity,
                };
                return &self.agent;
            }
        };
    }

    pub fn asAgentRef(self: *Agent) AgentRef {
        return AgentRef.fromPtr(self);
    }

    pub inline fn portCapacity(self: *const Agent) usize {
        return if (fixed_capacity) max_ports else self.port_capacity;
    }

    inline fn portStorage(self: *Agent) []Value {
        // WithPortCapacity places the ports directly after the header.
        const header: [*]Agent = @ptrCast(self);
        const first: [*]Value = @ptrCast(header + 1);
        return first[0..self.portCapacity()];
    }

    /// Use the registered arity when traversing an agent's auxiliary ports.
    pub inline fn ports(self: *Agent, arity: Arity) []Value {
        return self.portStorage()[0..arity];
    }

    /// The caller knows the index from the compiled rule or builtin.
    pub inline fn port(self: *Agent, index: usize) *Value {
        return &self.portStorage()[index];
    }
};

/// A structure for storing integer, float or pointer to Agent.
/// Pointers are at least 4-byte aligned, so the lowest 2 bits are free to hold the tag:
/// - `0b00` - `*Agent`
/// - `(payload << 2) | 0b10` - `integer`
/// - `(payload << 2) | 0b11` - `float`
pub const AgentRef = struct {
    raw: usize,

    comptime {
        if (@bitSizeOf(usize) != 64) {
            @compileError("A 64-bit architecture is required.");
        }
        if (@alignOf(Agent) < 4) {
            @compileError("Agent alignment must be at least 4 bytes.");
        }
    }

    const int_tag_bits: usize = 0b10;
    const float_tag_bits: usize = 0b11;
    const tag_mask: usize = 0b11;

    pub fn isNum(self: AgentRef) bool {
        return (self.raw & 0b10 != 0);
    }

    pub fn getId(self: AgentRef) Agent.Id {
        return if (self.isNum()) Agent.number_id else self.asPtr().id;
    }

    pub fn fromPtr(ptr: *Agent) AgentRef {
        return .{
            .raw = @intFromPtr(ptr),
        };
    }
    pub fn fromSpec(special: Special) AgentRef {
        return switch (special) {
            .integer => |num| fromInt(num),
            .float => |num| fromFloat(num),
        };
    }

    pub fn asPtr(self: AgentRef) *Agent {
        std.debug.assert(!self.isNum());
        return @ptrFromInt(self.raw);
    }
    pub fn asSpec(self: AgentRef) Special {
        std.debug.assert(self.isNum());
        return switch (self.raw & tag_mask) {
            int_tag_bits => .{ .integer = asInt(self) },
            float_tag_bits => .{ .float = asFloat(self) },
            else => unreachable,
        };
    }

    fn fromInt(num: i32) AgentRef {
        const bits: u32 = @bitCast(num);
        return .{ .raw = ((@as(usize, bits) << 2) | int_tag_bits) };
    }
    fn fromFloat(num: f32) AgentRef {
        const bits: u32 = @bitCast(num);
        return .{ .raw = ((@as(usize, bits) << 2) | float_tag_bits) };
    }

    fn asInt(self: AgentRef) i32 {
        return @bitCast(@as(u32, @truncate(self.raw >> 2)));
    }
    fn asFloat(self: AgentRef) f32 {
        return @bitCast(@as(u32, @truncate(self.raw >> 2)));
    }
};

pub const Name = struct {
    /// Tagged pointer to the value parked on the name:
    ///   0          - empty, nothing parked yet
    ///   ptr | 0b00  - *Agent
    ///   ptr | 0b01  - *Name
    ///   (payload << 2) | 0b10 - integer
    ///   (payload << 2) | 0b11 - float
    /// Pointers are at least 4-byte aligned, so the lowest 2 bits are free to hold the tag.
    box: std.atomic.Value(usize),
    arrivals: if (count_arrivals) std.atomic.Value(u8) else void,

    pub const empty: Name = .{
        .box = .init(empty_box),
        .arrivals = if (count_arrivals) .init(0) else {},
    };

    const count_arrivals = Config.check_name_arrivals;

    const empty_box: usize = 0;
    const name_tag_bits: usize = 0b01;
    const tag_mask: usize = 0b11;

    comptime {
        std.debug.assert(@alignOf(Agent) > name_tag_bits and @alignOf(Name) > name_tag_bits);
        std.debug.assert(count_arrivals or @sizeOf(Name) == @sizeOf(usize));
    }

    fn encode(val: Value) usize {
        return switch (val) {
            .agent => |agent| agent.raw,
            .name => |name| @intFromPtr(name) | name_tag_bits,
        };
    }

    fn decode(word: usize) ?Value {
        if (word == empty_box) return null;
        if (word & tag_mask == name_tag_bits) return .{ .name = @ptrFromInt(word & ~name_tag_bits) };
        return .{ .agent = .{ .raw = word } };
    }

    pub fn assertArrival(name: *Name) void {
        if (!count_arrivals) return;
        const prev = name.arrivals.fetchAdd(1, .monotonic);
        if (prev >= 2) @panic("name visited more than twice");
    }

    pub fn swap(name: *Name, val: Value) ?Value {
        return decode(name.box.swap(encode(val), .acq_rel));
    }

    pub fn load(name: *const Name) ?Value {
        return decode(name.box.load(.acquire));
    }

    /// This function is used to check if the name chain
    /// contains an agent at the end or not
    /// without changing the chain
    pub fn unwind(name: *const Name) ?AgentRef {
        var node = name;
        while (node.load()) |val| {
            switch (val) {
                .name => |next| node = next,
                .agent => |agent| return agent,
            }
        }
        return null;
    }
};

pub const Special = union(enum) {
    float: f32,
    integer: i32,

    pub fn coerceFloat(self: Special) f32 {
        switch (self) {
            .float => |float| return float,
            .integer => |integer| return @floatFromInt(integer),
        }
    }

    pub fn add(self: Special, other: Special) Special {
        if (self == .integer and other == .integer) {
            return .{ .integer = self.integer + other.integer };
        } else {
            return .{ .float = self.coerceFloat() + other.coerceFloat() };
        }
    }
    pub fn sub(self: Special, other: Special) Special {
        if (self == .integer and other == .integer) {
            return .{ .integer = self.integer - other.integer };
        } else {
            return .{ .float = self.coerceFloat() - other.coerceFloat() };
        }
    }
    pub fn mul(self: Special, other: Special) Special {
        if (self == .integer and other == .integer) {
            return .{ .integer = self.integer * other.integer };
        } else {
            return .{ .float = self.coerceFloat() * other.coerceFloat() };
        }
    }
    pub fn div(self: Special, other: Special) error{ DivisionByZero, Overflow }!Special {
        if (self == .integer and other == .integer) {
            const quotient = try std.math.divFloor(i32, self.integer, other.integer);
            return .{ .integer = quotient };
        } else {
            return .{ .float = self.coerceFloat() / other.coerceFloat() };
        }
    }

    pub fn eq(self: Special, other: Special) bool {
        if (self == .integer and other == .integer) {
            return self.integer == other.integer;
        } else {
            // no guarantees
            return self.coerceFloat() == other.coerceFloat();
        }
    }
    pub fn neq(self: Special, other: Special) bool {
        if (self == .integer and other == .integer) {
            return self.integer != other.integer;
        } else {
            // no guarantees
            return self.coerceFloat() != other.coerceFloat();
        }
    }

    pub fn less(self: Special, other: Special) bool {
        if (self == .integer and other == .integer) {
            return self.integer < other.integer;
        } else {
            return self.coerceFloat() < other.coerceFloat();
        }
    }
    pub fn leq(self: Special, other: Special) bool {
        if (self == .integer and other == .integer) {
            return self.integer <= other.integer;
        } else {
            return self.coerceFloat() <= other.coerceFloat();
        }
    }
    pub fn greater(self: Special, other: Special) bool {
        if (self == .integer and other == .integer) {
            return self.integer > other.integer;
        } else {
            return self.coerceFloat() > other.coerceFloat();
        }
    }
    pub fn geq(self: Special, other: Special) bool {
        if (self == .integer and other == .integer) {
            return self.integer >= other.integer;
        } else {
            return self.coerceFloat() >= other.coerceFloat();
        }
    }

    pub fn parse(str: []const u8) !Special {
        return if (std.mem.findScalar(u8, str, '.')) |_|
            .{ .float = try std.fmt.parseFloat(f32, str) }
        else
            .{ .integer = try std.fmt.parseInt(i32, str, 10) };
    }
};

pub const Value = union(enum) {
    name: *Name,
    agent: AgentRef,

    pub fn getAgent(val: Value) ?AgentRef {
        return switch (val) {
            .name => |name| name.unwind(),
            .agent => |agent_ref| agent_ref,
        };
    }

    /// Returns what is on the other end of the wire `val`, without arriving at it:
    /// follows full boxes, freeing each Name on the way (its other end already left),
    /// and stops at an agent/special or at the first Name with an EMPTY box.
    ///   [ x ] --> [ y ] --> S        returns S, frees x and y
    ///   [ x ] --> [ y ] --> EMPTY    returns y, frees x
    /// Never writes a box, so the other end can still arrive at the returned Name.
    pub fn resolve(val: Value, heap: memory.Heap(Name)) Value {
        var cur = val;
        while (cur == .name) {
            const parked = cur.name.load() orelse break;
            heap.freeOne(cur.name);
            cur = parked;
        }
        return cur;
    }
};

pub const EquationUnnormalized = struct {
    lhs: Value,
    rhs: Value,
};

pub const Equation = struct {
    lhs: AgentRef,
    rhs: AgentRef,
};

test "resolving a name chain returns the agent and frees both names" {
    const gpa = std.testing.allocator;

    var basic_name_heap: memory.BasicHeap(Name) = try .init(gpa, 2);
    defer basic_name_heap.deinit(gpa);

    const name_heap = basic_name_heap.heap();
    const a = try name_heap.allocOne();
    const b = try name_heap.allocOne();
    var target: Agent = undefined;
    const agent = &target;
    const agent_ref = agent.asAgentRef();
    a.* = .empty;
    b.* = .empty;
    try std.testing.expect(a.swap(.{ .name = b }) == null);
    try std.testing.expect(b.swap(.{ .agent = agent_ref }) == null);
    try std.testing.expectEqual(agent_ref, a.unwind().?);

    const resolved = (Value{ .name = a }).resolve(name_heap);
    try std.testing.expectEqual(agent_ref, resolved.agent);

    // Resolving the chain must release both slots in this two-name heap.
    const c = try name_heap.allocOne();
    const d = try name_heap.allocOne();
    try std.testing.expect(c != d);
}

test "resolving an empty name keeps the original name alive" {
    var storage = try memory.BasicHeap(Name).init(std.testing.allocator, 1);
    defer storage.deinit(std.testing.allocator);
    const heap = storage.heap();
    const name = try heap.allocOne();
    name.* = .empty;

    const resolved = (Value{ .name = name }).resolve(heap);

    try std.testing.expectEqual(name, resolved.name);
    try std.testing.expect(name.unwind() == null);
    try std.testing.expectError(error.OutOfMemory, heap.allocOne());
}

test "Name: second arrival gets the parked value" {
    var a: Agent = undefined;
    var b: Agent = undefined;
    var n: Name = .empty;

    try std.testing.expect(n.load() == null);
    try std.testing.expect(n.swap(.{ .agent = a.asAgentRef() }) == null);
    try std.testing.expectEqual(a.asAgentRef(), n.swap(.{ .agent = b.asAgentRef() }).?.agent);
}

test "integer division reports invalid operations and rounds toward negative infinity" {
    const min: Special = .{ .integer = std.math.minInt(i32) };
    const negative: Special = .{ .integer = -5 };

    try std.testing.expectError(error.DivisionByZero, min.div(.{ .integer = 0 }));
    try std.testing.expectError(error.Overflow, min.div(.{ .integer = -1 }));
    const result = try negative.div(.{ .integer = 2 });
    try std.testing.expectEqual(@as(i32, -3), result.integer);
}

test "an agent reference exposes the live ports after an ID change" {
    var storage: Agent.WithPortCapacity(max_ports) = undefined;
    const agent = storage.initAgent(1);
    const ref = agent.asAgentRef();
    const value: Special = .{ .integer = -7 };
    agent.port(0).* = .{ .agent = AgentRef.fromSpec(value) };

    agent.id = 2;
    const ports = ref.asPtr().ports(1);

    try std.testing.expectEqual(2, ref.getId());
    try std.testing.expectEqual(max_ports, ref.asPtr().portCapacity());
    try std.testing.expectEqual(1, ports.len);
    try std.testing.expectEqual(value, ports[0].agent.asSpec());
}
