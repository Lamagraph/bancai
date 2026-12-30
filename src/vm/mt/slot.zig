//! A worker core together with its thread and control channels.
const std = @import("std");

const max_empty_scans = @import("config").max_empty_scans;
const Runtime = @import("shared_runtime");

const Core = @import("../core.zig");
const VmError = @import("../core_types.zig").Error;
const GlobalCtx = @import("../global_ctx.zig").GlobalCtx;

const WorkerCtrl = @import("worker_ctrl.zig");
const DoorBell = @import("door_bell.zig").DoorBell;
const SigChannel = @import("signals.zig").SigChannel;
const Snapshot = @import("search_policy.zig").Snapshot;

const Self = @This();
const log = std.log.scoped(.core);

ctrl: *WorkerCtrl,
sig_ch: *SigChannel,

raw_id: u32,
core: Core,
thread: ?std.Thread = null,

pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
    std.debug.assert(self.thread == null);

    gpa.destroy(self.sig_ch);
    gpa.destroy(self.ctrl);
}

pub fn init(
    self: *Self,
    raw_id: u32,
    index: usize,
    runtime: *Runtime,
    bell: *DoorBell,
    gpa: std.mem.Allocator,
    global_ctx: GlobalCtx,
) !void {
    const ctrl = try gpa.create(WorkerCtrl);
    errdefer gpa.destroy(ctrl);

    const sig_ch = try gpa.create(SigChannel);
    errdefer gpa.destroy(sig_ch);

    sig_ch.* = SigChannel.init();
    ctrl.* = WorkerCtrl.init(sig_ch, bell);

    self.* = .{
        .ctrl = ctrl,
        .sig_ch = sig_ch,
        .raw_id = raw_id,
        .core = Core.init(runtime, global_ctx.workerCtx(index), null),
    };
}

pub fn rawId(self: *const Self) u32 {
    return self.raw_id;
}

/// Keep the slot at a stable address until join. Do not touch self.thread
/// here. Multi may store the handle after the worker starts.
pub fn run(self: *Self) void {
    const c = &self.core;
    const ctrl = self.ctrl;

    { // Init work (newborn -> applicant)
        const new_state = ctrl.getStatePriv().applicantState();
        ctrl.putState(new_state);
    }
    defer { // Deinit work (goner -> corpse)
        const new_state = ctrl.getStatePriv().corpseState();
        ctrl.putState(new_state);
    }

    var empty_scans: usize = 0;

    live: while (true) {
        var cur_state = ctrl.getStatePriv();

        if (cur_state != .goner) {
            if (ctrl.receiveSig()) |sig| {
                cur_state = cur_state.sigNextState(sig) orelse cur_state;

                if (cur_state == .searching) empty_scans = 0;

                // Must precede ackSig: the VM relies on it.
                ctrl.putState(cur_state);
                ctrl.ackSig();
            }
        }

        switch (cur_state) {
            .searching, .busy => {
                const eq = c.local_ctx.fetchEquation() orelse {
                    empty_scans += 1;

                    if (empty_scans >= max_empty_scans) {
                        ctrl.putState(cur_state.applicantState());
                    }

                    continue :live;
                };
                empty_scans = 0;

                if (cur_state == .searching) {
                    cur_state = cur_state.busyState();
                    ctrl.putState(cur_state);
                }

                Core.Interaction.evalEquation(c, eq) catch |err| {
                    log.err("core-{}: {s}", .{ self.raw_id, @errorName(err) });
                    ctrl.putState(cur_state.gonerState());
                };
            },
            .applicant => {
                std.atomic.spinLoopHint();
            },
            .goner => {
                log.debug("core-{} is a goner", .{self.raw_id});
                break :live;
            },
            .corpse, .newborn => unreachable,
        }
    }
}

pub fn scatterStop(self: *Self) VmError!void {
    if (self.thread == null) {
        return VmError.CoreFailed;
    }

    _ = self.sig_ch.putSignal(.stop_sig);
}

pub fn assign(self: *Self) VmError!void {
    if (self.thread == null) return VmError.CoreFailed;
    if (!self.sig_ch.putSignal(.search_sig)) return VmError.CoreFailed;
}

pub fn scatterExit(self: *Self) void {
    if (self.thread != null) {
        _ = self.sig_ch.putSignal(.kill_sig);
    }
}

pub fn stopped(self: *Self) VmError!bool {
    const pending = self.sig_ch.isPending();

    return switch (self.ctrl.getState()) {
        .goner, .corpse => VmError.CoreFailed,
        .newborn, .searching, .busy => false,
        .applicant => !pending,
    };
}

pub fn exited(self: *Self) bool {
    return self.thread == null or self.ctrl.getState() == .corpse;
}

pub fn observe(self: *Self, index: usize, snapshot: *Snapshot) VmError!void {
    // Read the acknowledgement first. An old applicant state cannot
    // finish a search that the worker has not acknowledged yet.
    const pending = self.sig_ch.isPending();
    const state = self.ctrl.getState();

    if (state == .goner or state == .corpse) return VmError.CoreFailed;
    if (pending) return snapshot.searching.set(index);

    switch (state) {
        .applicant => snapshot.applicants.set(index),
        .searching => snapshot.searching.set(index),
        .busy => snapshot.busy.set(index),
        else => unreachable,
    }
}
