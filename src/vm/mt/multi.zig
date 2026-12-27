//! Multithread part of the VM: the core threads and their control.
const std = @import("std");

const Runtime = @import("shared_runtime");

const Core = @import("../core.zig");
const VmError = @import("../core_types.zig").Error;
const SearchPolicy = @import("search_policy.zig");
const Config = @import("../config.zig").Config;
const GlobalCtx = @import("../global_ctx.zig").GlobalCtx;

const MainCtrl = @import("main_ctrl.zig");
const DoorBell = @import("door_bell.zig").DoorBell;
const Slot = @import("slot.zig");

const log = std.log.scoped(.vm);

pub const VmState = enum {
    init,
    eval,
    stop,
    exit,
};

var available_core_id: u32 = 0;

pub const Multi = struct {
    main_ctrl: *MainCtrl,
    bell: *DoorBell,

    state: VmState,
    policy: SearchPolicy = .{},

    slots: []Slot,

    fn deinitSlots(
        slots: []Slot,
        global_ctx: GlobalCtx,
        gpa: std.mem.Allocator,
    ) void {
        for (slots) |*slot| {
            slot.deinit(global_ctx, gpa);
        }

        gpa.free(slots);
    }

    fn initSlots(
        runtime: *Runtime,
        global_ctx: GlobalCtx,
        slots_cnt: usize,
        bell: *DoorBell,
        gpa: std.mem.Allocator,
    ) ![]Slot {
        const slots: []Slot = try gpa.alloc(Slot, slots_cnt);
        errdefer gpa.free(slots);

        // Only the first `inited_cnt` slots own resources.
        var inited_cnt: usize = 0;
        errdefer for (slots[0..inited_cnt]) |*slot| {
            slot.deinit(global_ctx, gpa);
        };

        for (slots, 0..) |*slot, index| {
            try slot.init(available_core_id, index, runtime, bell, gpa, global_ctx);
            inited_cnt += 1;

            available_core_id += 1;
        }

        return slots;
    }

    fn deinitMainCtrl(main_ctrl: *MainCtrl, gpa: std.mem.Allocator) void {
        main_ctrl.deinit();
        gpa.destroy(main_ctrl);
    }

    fn initMainCtrl(gpa: std.mem.Allocator) !*MainCtrl {
        const main_ctrl = try gpa.create(MainCtrl);
        errdefer gpa.destroy(main_ctrl);

        main_ctrl.* = MainCtrl.init();
        return main_ctrl;
    }

    fn deinitBell(bell: *DoorBell, gpa: std.mem.Allocator) void {
        gpa.destroy(bell);
    }

    fn initBell(gpa: std.mem.Allocator, io: std.Io) !*DoorBell {
        const bell = try gpa.create(DoorBell);
        bell.* = DoorBell.init(io);
        return bell;
    }

    pub fn deinit(
        self: *Multi,
        global_ctx: GlobalCtx,
        gpa: std.mem.Allocator,
    ) void {
        deinitMainCtrl(self.main_ctrl, gpa);
        deinitSlots(self.slots, global_ctx, gpa);
        deinitBell(self.bell, gpa);
    }

    pub fn init(
        slot_cnt: usize,
        gpa: std.mem.Allocator,
        runtime: *Runtime,
        global_ctx: GlobalCtx,
        io: std.Io,
    ) !Multi {
        if (slot_cnt > Config.max_core_cnt) {
            return VmError.NotSupported;
        }

        const bell = try initBell(gpa, io);
        errdefer deinitBell(bell, gpa);

        const slots = try initSlots(runtime, global_ctx, slot_cnt, bell, gpa);
        errdefer deinitSlots(slots, global_ctx, gpa);

        const main_ctrl = try initMainCtrl(gpa);
        errdefer deinitMainCtrl(main_ctrl, gpa);

        return .{
            .state = .init,
            .slots = slots,
            .main_ctrl = main_ctrl,
            .bell = bell,
        };
    }

    pub fn hasCoreThreads(self: *Multi) bool {
        for (self.slots) |*slot| {
            if (slot.thread != null) {
                return true;
            }
        }

        return false;
    }

    fn spawnCoreThreads(self: *Multi) !void {
        for (self.slots) |*slot| {
            slot.thread = try std.Thread.spawn(.{}, Core.eval, .{&slot.core});
        }
    }

    fn killCoreThreadsUnsafe(self: *Multi) void {
        for (self.slots) |*slot| {
            if (slot.thread) |thread| {
                thread.join();
                slot.thread = null;
            }
        }
    }

    fn setVmState(self: *Multi, state: VmState) void {
        if (self.state != state) {
            log.debug("vm: {s} -> {s}", .{ @tagName(self.state), @tagName(state) });
        }

        self.state = state;
    }

    fn transit(self: *Multi, comptime state: VmState) VmError!void {
        for (self.slots) |*slot| {
            switch (state) {
                .stop => try slot.scatterStop(),
                .exit => slot.scatterExit(),
                else => unreachable,
            }
        }

        self.setVmState(state);

        while (true) {
            const heard = self.bell.listen();
            var all_done = true;

            for (self.slots) |*slot| {
                const done = switch (state) {
                    .stop => try slot.stopped(),
                    .exit => slot.exited(),
                    else => unreachable,
                };

                if (!done) all_done = false;
            }

            if (all_done) return;

            self.bell.sleep(heard);
        }
    }

    pub fn start(self: *Multi) !void {
        std.debug.assert(!self.hasCoreThreads());

        // A previous run joined its workers. Only the VM owns their
        // channels and controls until the replacement threads start.
        if (self.state == .exit) {
            for (self.slots) |*slot| {
                slot.sig_ch.* = .init();
                slot.ctrl.* = .init(slot.sig_ch, self.bell);
            }
        }

        errdefer self.exit();
        try self.spawnCoreThreads();
        try self.transit(.stop);
    }

    fn assign(self: *Multi, selected: SearchPolicy.SlotSet) VmError!void {
        var it = selected.iterator(.{});

        while (it.next()) |index| {
            try self.slots[index].assign();
        }
    }

    fn observe(self: *Multi) VmError!SearchPolicy.Snapshot {
        var snapshot: SearchPolicy.Snapshot = .{};

        for (self.slots, 0..) |*slot, index| {
            try slot.observe(index, &snapshot);
        }

        return snapshot;
    }

    pub fn eval(self: *Multi) VmError!void {
        self.setVmState(.eval);
        var applicants = SearchPolicy.SlotSet.empty;
        applicants.setRangeValue(.{ .start = 0, .end = self.slots.len }, true);
        try self.assign(self.policy.start(applicants));

        while (true) {
            const heard = self.bell.listen();
            const snapshot = try self.observe();

            switch (self.policy.decide(snapshot)) {
                .wait => self.bell.sleep(heard),
                .search => |selected| try self.assign(selected),
                .finish => break,
            }
        }

        self.setVmState(.stop);
    }

    pub fn exit(self: *Multi) void {
        self.transit(.exit) catch unreachable;
        self.killCoreThreadsUnsafe();
    }
};

test "a pending search cannot mask a worker failure" {
    const WorkerCtrl = @import("worker_ctrl.zig");
    const SigChannel = @import("signals.zig").SigChannel;
    var bell = DoorBell.init(std.testing.io);
    var channel = SigChannel.init();
    var worker = WorkerCtrl.init(&channel, &bell);
    var slots = [_]Slot{.{ .ctrl = &worker, .sig_ch = &channel, .core = undefined }};
    var multi: Multi = .{
        .main_ctrl = undefined,
        .bell = &bell,
        .slots = &slots,
        .state = .eval,
    };

    try std.testing.expect(channel.putSignal(.search_sig));
    worker.putState(.goner);
    try std.testing.expectError(error.CoreFailed, multi.observe());

    worker.putState(.corpse);
    try std.testing.expectError(error.CoreFailed, multi.observe());
}
