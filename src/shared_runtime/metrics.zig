//! Each metric has one writer. Read worker values only between statements.
const std = @import("std");
const Config = @import("config");

const counters = Config.stats.counters;
pub const enabled = counters or Config.stats.timers;

pub const Counter = struct {
    value: if (counters) u64 else void = if (counters) 0 else {},

    pub inline fn increment(self: *Counter) void {
        if (counters) {
            self.value += 1;
        }
    }
};

pub const Timer = struct {
    st: std.Io.Timestamp,
    io: std.Io,

    pub fn init(io: std.Io) Timer {
        return .{ .io = io, .st = undefined };
    }

    pub fn start(self: *Timer) void {
        self.st = std.Io.Clock.awake.now(self.io);
    }

    pub fn stop(self: *Timer) std.Io.Duration {
        return self.st.durationTo(std.Io.Clock.awake.now(self.io));
    }

    pub inline fn now(io: std.Io) u64 {
        return @intCast(std.Io.Clock.awake.now(io).toNanoseconds());
    }
};
