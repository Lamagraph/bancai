//! Worker core state and signal channel, shared with the VM.
const std = @import("std");

const Runtime = @import("shared_runtime");
const DoorBell = @import("door_bell.zig").DoorBell;
const Sig = @import("signals.zig").Sig;
const SigChannel = @import("signals.zig").SigChannel;

const Self = @This();

const AtomicState = std.atomic.Value(State);

// Avoid false sharing between controllers when profiling short statements.
const alignment = if (Runtime.Metrics.enabled)
    std.atomic.cache_line
else
    @alignOf(AtomicState);

raw_state: AtomicState align(alignment),
sig_ch: *SigChannel,
bell: *DoorBell,
pending: ?SigChannel.Pending = null,

pub fn init(sig_ch: *SigChannel, bell: *DoorBell) Self {
    return .{
        .sig_ch = sig_ch,
        .bell = bell,
        .raw_state = AtomicState.init(State.newborn),
    };
}

pub inline fn receiveSig(self: *Self) ?Sig {
    std.debug.assert(self.pending == null);

    const pending = self.sig_ch.peekSignals() orelse return null;
    self.pending = pending;

    return pending.signal().?;
}

pub inline fn ackSig(self: *Self) void {
    self.sig_ch.ackSignals(self.pending.?);
    self.pending = null;
    self.bell.ring();
}

pub inline fn putState(self: *Self, state: State) void {
    self.raw_state.store(state, .release);
    self.bell.ring();
}

pub inline fn getState(self: *Self) State {
    return self.raw_state.load(.acquire);
}

pub inline fn getStatePriv(self: *Self) State {
    return self.raw_state.load(.monotonic);
}

pub const State = enum(u8) {
    newborn,
    applicant,
    searching,
    busy,
    goner,
    corpse,

    pub inline fn applicantState(self: State) State {
        std.debug.assert(self != .goner and self != .corpse);
        return .applicant;
    }

    pub inline fn busyState(self: State) State {
        std.debug.assert(self == .searching);
        return .busy;
    }

    pub inline fn gonerState(self: State) State {
        std.debug.assert(self == .applicant or self == .searching or self == .busy);
        return .goner;
    }

    pub inline fn corpseState(self: State) State {
        std.debug.assert(self == .goner);
        return .corpse;
    }

    pub fn sigNextState(
        self: State,
        sig: Sig,
    ) ?State {
        return switch (sig) {
            .kill_sig => switch (self) {
                .applicant, .searching, .busy => .goner,
                else => null,
            },
            .search_sig => switch (self) {
                .applicant => .searching,
                else => null,
            },
            .stop_sig => switch (self) {
                .searching, .busy => .applicant,
                else => null,
            },
        };
    }
};

test "only an applicant accepts a search" {
    try std.testing.expect(State.applicant.sigNextState(.search_sig) == .searching);
    for ([_]State{ .newborn, .searching, .busy, .goner, .corpse }) |state| {
        try std.testing.expect(state.sigNextState(.search_sig) == null);
    }
}

test "stop returns active workers to the applicant state" {
    try std.testing.expect(State.searching.sigNextState(.stop_sig) == .applicant);
    try std.testing.expect(State.busy.sigNextState(.stop_sig) == .applicant);
}

test "kill terminates both idle and active workers" {
    for ([_]State{ .applicant, .searching, .busy }) |state| {
        try std.testing.expect(state.sigNextState(.kill_sig) == .goner);
    }
}
