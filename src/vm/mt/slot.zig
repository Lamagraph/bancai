//! A worker core together with its thread and control channels.
const std = @import("std");

const Runtime = @import("shared_runtime");

const Core = @import("../core.zig");
const CoreId = @import("../core_types.zig").CoreId;
const VmError = @import("../core_types.zig").Error;
const GlobalCtx = @import("../global_ctx.zig").GlobalCtx;

const WorkerCtrl = @import("worker_ctrl.zig");
const DoorBell = @import("door_bell.zig").DoorBell;
const SigChannel = @import("signals.zig").SigChannel;
const Snapshot = @import("search_policy.zig").Snapshot;

const Self = @This();

ctrl: *WorkerCtrl,
sig_ch: *SigChannel,

core: Core,
thread: ?std.Thread = null,

pub fn deinit(
    self: *Self,
    global_ctx: GlobalCtx,
    gpa: std.mem.Allocator,
) void {
    std.debug.assert(self.thread == null);

    gpa.destroy(self.sig_ch);
    gpa.destroy(self.ctrl);
    global_ctx.destroyLocalCtx(self.core.local_ctx, gpa);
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
    const ctx = global_ctx.createLocalCtx(index);
    errdefer global_ctx.destroyLocalCtx(ctx, gpa);

    const ctrl = try gpa.create(WorkerCtrl);
    errdefer gpa.destroy(ctrl);

    const sig_ch = try gpa.create(SigChannel);
    errdefer gpa.destroy(sig_ch);

    sig_ch.* = SigChannel.init();
    ctrl.* = WorkerCtrl.init(sig_ch, bell);

    self.* = .{
        .ctrl = ctrl,
        .sig_ch = sig_ch,
        .core = Core.init(
            CoreId{ .worker = raw_id },
            .multiThread,
            runtime,
            Core.CoreCtrl{ .worker = ctrl },
            ctx,
            null,
        ),
    };
}

pub fn rawId(self: *const Self) u32 {
    return self.core.id.worker;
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

test "an unacknowledged search counts as searching even before the worker changes state" {
    var bell = DoorBell.init(std.testing.io);
    var channel = SigChannel.init();
    var worker = WorkerCtrl.init(&channel, &bell);
    var slot: Self = .{ .ctrl = &worker, .sig_ch = &channel, .core = undefined };
    worker.putState(.applicant);
    try std.testing.expect(channel.putSignal(.search_sig));
    try std.testing.expect(worker.receiveSig() == .search_sig);

    var snapshot: Snapshot = .{};
    try slot.observe(0, &snapshot);

    try std.testing.expect(snapshot.searching.isSet(0));
    try std.testing.expect(!snapshot.applicants.isSet(0));
}

test "a slot without a thread rejects assignments" {
    var slot: Self = .{ .ctrl = undefined, .sig_ch = undefined, .core = undefined };
    try std.testing.expectError(error.CoreFailed, slot.assign());
}
