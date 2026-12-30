//! Heaps and equation fetcher shared by every core of the VM.
const std = @import("std");

const Core = @import("core.zig");
const Config = @import("config.zig").Config;
const HeapStorage = @import("heap_storage.zig").HeapStorage;
const FetcherStorage = @import("fetcher_storage.zig").FetcherStorage;

pub const GlobalCtx = struct {
    heap_storage: HeapStorage,
    fetcher_storage: FetcherStorage,

    /// The main core borrows its heaps and fetcher until GlobalCtx is destroyed.
    /// Use the main core's heaps only while workers are idle.
    pub fn init(
        gpa: std.mem.Allocator,
        config: Config,
    ) !struct { GlobalCtx, Core.LocalCtx } {
        const heaps = try HeapStorage.init(gpa, config);
        errdefer heaps.deinit(gpa);

        const fetchers = try FetcherStorage.init(gpa, config);

        return .{
            .{ .heap_storage = heaps, .fetcher_storage = fetchers },
            .init(heaps.mainHeapCtx(), fetchers.mainFetcher()),
        };
    }

    pub fn deinit(self: *GlobalCtx, gpa: std.mem.Allocator) void {
        self.fetcher_storage.deinit(gpa);
        self.heap_storage.deinit(gpa);
    }

    pub fn workerCtx(self: GlobalCtx, index: usize) Core.LocalCtx {
        return .init(
            self.heap_storage.workerHeapCtx(index),
            self.fetcher_storage.workerFetcher(index),
        );
    }

    pub fn balanceEquations(self: *GlobalCtx) void {
        _ = self;
        // TODO:(kogora) equation balancer should be implemented as a part (and responsibility)
        // of the concrete fetcher, but it should provide an endpoint for vm-using. The function
        // is a wrapper above that endpoint.
    }
};

fn testStorageAllocation(gpa: std.mem.Allocator, cores: usize) !void {
    var ctx, _ = try GlobalCtx.init(gpa, .{
        .cores_num = cores,
        .memory = .{ .initial_heap_entries = 64 },
    });
    ctx.deinit(gpa);
}

test "heap and fetcher storage release partial allocations in both execution modes" {
    for (1..3) |cores| {
        try std.testing.checkAllAllocationFailures(
            std.testing.allocator,
            testStorageAllocation,
            .{cores},
        );
    }
}
