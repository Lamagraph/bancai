//! A struct that has the information, that we possess at each point of compilation.
const std = @import("std");

const AST = @import("ast");
const TokenSlice = AST.TokenSlice;

const Diagnostic = @import("compilation.zig").Diagnostic;

const Scope = @This();

// A rule can construct a pair of agents with all their auxiliary ports.
const max_ports = @import("config").max_ports;
pub const register_count = @max(256, 2 * (max_ports + 1));
pub const RegisterId = if (register_count <= 256) u8 else u16;

pub const NameInfo = struct {
    location: RegisterId,
    num_name: bool = false,
    used: bool = false,
    token_slice: TokenSlice,
};

map: std.StringHashMap(NameInfo),
free_idx: usize,

pub fn getFree(self: *Scope) !RegisterId {
    if (self.free_idx == register_count) return error.TooManyRegisters;

    defer self.free_idx += 1;
    return @intCast(self.free_idx);
}

pub fn associate(self: *Scope, name: []const u8, tslice: TokenSlice, is_num_name: bool) !*NameInfo {
    if (self.map.get(name)) |_| {
        return error.ValueExists;
    } else {
        const val = try self.getFree();
        const info = NameInfo{ .location = val, .token_slice = tslice, .num_name = is_num_name };
        const result = try self.map.getOrPutValue(name, info);
        return result.value_ptr;
    }
}

pub fn init(gpa: std.mem.Allocator) Scope {
    return .{
        .free_idx = 0,
        .map = std.StringHashMap(NameInfo).init(gpa),
    };
}

const HandledError = Diagnostic.HandledError;

pub fn checkNameUsage(self: *Scope, diag: *Diagnostic) HandledError!void {
    var iter = self.map.valueIterator();
    while (iter.next()) |val| {
        if (!val.used and !val.num_name) {
            diag.* = .{ .tag = .{ .name_used_once = val.token_slice } };
            return HandledError.NameUsedOnce;
        }
    }
}

pub fn deinit(self: *Scope) void {
    self.map.deinit();
}
