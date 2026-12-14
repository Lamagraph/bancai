//! Heaps and equation fetcher shared by every core of the VM.
const std = @import("std");

const BuildConfig = @import("config");
const Runtime = @import("shared_runtime");
const Memory = Runtime.Memory;
const EquationFetcher = Runtime.EquationFetcher;
const Types = Runtime.Types;
const Agent = Types.Agent;
const AgentRef = Types.AgentRef;
const Name = Types.Name;
const EquationUnnormalized = Types.EquationUnnormalized;

const Core = @import("core.zig");
const Config = @import("config.zig").Config;
const Link = @import("link.zig");

const SingleFetcher = EquationFetcher.ThreeDeque;
const MultiFetcher = switch (BuildConfig.fetcher) {
    .shared => EquationFetcher.SharedThreeDeque,
    .work_stealing => EquationFetcher.WorkStealingThreeDeque,
};

const FetcherStorage = union(enum) {
    const Self = @This();

    single: *SingleFetcher,
    multi: *MultiFetcher,

    fn init(gpa: std.mem.Allocator, config: Config) !Self {
        if (config.getMode() == .singleThread) {
            const single = try gpa.create(SingleFetcher);
            single.* = .init(gpa);
            return .{ .single = single };
        }

        const multi = try gpa.create(MultiFetcher);
        errdefer gpa.destroy(multi);

        try multi.init(gpa, config.cores_num);
        return .{ .multi = multi };
    }

    fn deinit(self: Self, gpa: std.mem.Allocator) void {
        switch (self) {
            .single => |single| {
                single.deinit();
                gpa.destroy(single);
            },
            .multi => |multi| {
                multi.deinit(gpa);
                gpa.destroy(multi);
            },
        }
    }

    fn getVmUser(self: Self) EquationFetcher {
        return switch (self) {
            .single => |single| single.equationFetcher(),
            .multi => |multi| multi.getVmUser(),
        };
    }
};

pub const GlobalCtx = struct {
    fetcher_storage: FetcherStorage,

    agent_heap: Memory.Heap(Agent),
    name_heap: Memory.Heap(Name),
    equation_fetcher: EquationFetcher,

    /// Multithreaded cores share locked heaps.
    multithreaded: bool,

    /// The VM core gets the heaps and fetcher directly, so only one such ctx may exist.
    vm_local_taken: bool = false,

    fn HeapType(comptime T: type) type {
        switch (BuildConfig.heap) {
            .basic => return Memory.BasicHeap(T),
            .objpool => return Memory.ObjPool(T),
        }
    }

    fn LockedHeapType(comptime T: type) type {
        return Memory.LockedHeap(T);
    }

    fn initHeap(
        comptime T: type,
        heap_size: usize,
        locked: bool,
        gpa: std.mem.Allocator,
    ) !Memory.Heap(T) {
        const basic_heap = try gpa.create(HeapType(T));
        errdefer gpa.destroy(basic_heap);

        basic_heap.* = switch (BuildConfig.heap) {
            .basic => try Memory.BasicHeap(T).init(gpa, heap_size),
            .objpool => try Memory.ObjPool(T).init(gpa, heap_size),
        };
        errdefer basic_heap.deinit(gpa);

        if (!locked) {
            return basic_heap.heap();
        }

        const locked_heap = try gpa.create(LockedHeapType(T));
        locked_heap.* = LockedHeapType(T).init(basic_heap.heap());

        return locked_heap.heap();
    }

    fn deinitHeap(
        comptime T: type,
        heap: Memory.Heap(T),
        locked: bool,
        gpa: std.mem.Allocator,
    ) void {
        var inner = heap;
        if (locked) {
            const locked_heap: *LockedHeapType(T) = @ptrCast(@alignCast(heap.ptr));
            inner = locked_heap.inner;
            gpa.destroy(locked_heap);
        }

        const basic_heap: *HeapType(T) = @ptrCast(@alignCast(inner.ptr));

        basic_heap.deinit(gpa);
        gpa.destroy(basic_heap);
    }

    fn getHeapUser(comptime T: type, heap: Memory.Heap(T), locked: bool) Memory.Heap(T) {
        if (!locked) {
            return heap;
        }

        const locked_heap: *LockedHeapType(T) = @ptrCast(@alignCast(heap.ptr));
        return locked_heap.getUser();
    }

    pub fn init(runtime: *Runtime, config: Config) !GlobalCtx {
        const multithreaded = config.getMode() == .multiThread;

        const agent_heap = try initHeap(
            Agent,
            config.heap_size,
            multithreaded,
            runtime.gpa,
        );
        errdefer deinitHeap(Agent, agent_heap, multithreaded, runtime.gpa);

        const name_heap = try initHeap(
            Name,
            config.heap_size,
            multithreaded,
            runtime.gpa,
        );
        errdefer deinitHeap(Name, name_heap, multithreaded, runtime.gpa);

        const fetcher_storage = try FetcherStorage.init(runtime.gpa, config);

        return .{
            .fetcher_storage = fetcher_storage,
            .agent_heap = agent_heap,
            .name_heap = name_heap,
            .equation_fetcher = fetcher_storage.getVmUser(),
            .multithreaded = multithreaded,
        };
    }

    pub fn deinit(self: *GlobalCtx, gpa: std.mem.Allocator) void {
        self.fetcher_storage.deinit(gpa);
        deinitHeap(Name, self.name_heap, self.multithreaded, gpa);
        deinitHeap(Agent, self.agent_heap, self.multithreaded, gpa);
    }

    pub fn createLocalCtx(self: GlobalCtx, index: usize) Core.LocalCtx {
        return .{
            .agent_heap = getHeapUser(Agent, self.agent_heap, self.multithreaded),
            .name_heap = getHeapUser(Name, self.name_heap, self.multithreaded),
            .equation_fetcher = self.fetcher_storage.multi.getUser(index),
        };
    }

    pub fn createVmLocalCtx(self: *GlobalCtx) !Core.LocalCtx {
        if (self.vm_local_taken) {
            return error.AccessDenied;
        }

        self.vm_local_taken = true;
        return .{
            .agent_heap = self.agent_heap,
            .name_heap = self.name_heap,
            .equation_fetcher = self.equation_fetcher,
        };
    }

    pub fn destroyLocalCtx(
        self: GlobalCtx,
        local_ctx: Core.LocalCtx,
        gpa: std.mem.Allocator,
    ) void {
        _ = self;
        _ = local_ctx;
        _ = gpa;
    }

    pub fn balanceEquations(self: *GlobalCtx) void {
        _ = self;
        // TODO:(kogora) equation balancer should be implemented as a part (and responsibility)
        // of the concrete fetcher, but it should provide an endpoint for vm-using. The function
        // is a wrapper above that endpoint.
    }

    pub fn pushEquation(self: GlobalCtx, eq: EquationUnnormalized) !void {
        try Link.pushEquation(self.name_heap, self.equation_fetcher, eq);
    }

    pub fn pushNormalizedEquation(self: GlobalCtx, eq: Types.Equation) !void {
        try self.equation_fetcher.push(eq);
    }

    pub fn pushUrgentEquation(self: GlobalCtx, eq: EquationUnnormalized) !void {
        try Link.pushUrgentEquation(self.name_heap, self.equation_fetcher, eq);
    }
};

test "multithreaded fetch order follows the selected build option" {
    const gpa = std.testing.allocator;
    var runtime = try Runtime.init(gpa, gpa, .{
        .path = "test.in",
        .contents = "",
        .tokens = &.{},
    });
    defer runtime.deinit();

    var ctx = try GlobalCtx.init(&runtime, .{ .cores_num = 2, .heap_size = 64 });
    defer ctx.deinit(gpa);

    const worker = ctx.createLocalCtx(1).equation_fetcher;
    var root: Agent = .{ .id = 0 };
    const root_agent_ref = AgentRef.fromPtr(&root);
    var local: Agent = .{ .id = 1 };
    const local_agent_ref = AgentRef.fromPtr(&local);
    try ctx.pushNormalizedEquation(.{ .lhs = root_agent_ref, .rhs = local_agent_ref });
    try worker.push(.{ .lhs = local_agent_ref, .rhs = root_agent_ref });

    switch (BuildConfig.fetcher) {
        .shared => {
            try std.testing.expectEqual(root_agent_ref, worker.fetch().?.lhs);
            try std.testing.expectEqual(local_agent_ref, worker.fetch().?.lhs);
        },
        .work_stealing => {
            try std.testing.expectEqual(local_agent_ref, worker.fetch().?.lhs);
            try std.testing.expectEqual(root_agent_ref, worker.fetch().?.lhs);
        },
    }
    try std.testing.expect(worker.fetch() == null);
}
