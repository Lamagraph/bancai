//! Owns the queues borrowed by the main and worker fetchers.
const std = @import("std");

const BuildConfig = @import("config");
const Runtime = @import("shared_runtime");
const EquationFetcher = Runtime.EquationFetcher;

const Config = @import("config.zig").Config;

const SingleFetcher = EquationFetcher.ThreeDeque;
const MultiFetcher = switch (BuildConfig.fetcher) {
    .shared => EquationFetcher.SharedThreeDeque,
    .work_stealing => EquationFetcher.WorkStealingThreeDeque,
};

pub const FetcherStorage = union(enum) {
    const Self = @This();

    single: *SingleFetcher,
    multi: *MultiFetcher,

    pub fn init(gpa: std.mem.Allocator, config: Config) !Self {
        switch (config.getMode()) {
            .singleThread => {
                const single = try gpa.create(SingleFetcher);
                single.* = .init(gpa);
                return .{ .single = single };
            },

            .multiThread => {
                const multi = try gpa.create(MultiFetcher);
                errdefer gpa.destroy(multi);

                try multi.init(gpa, config.cores_num);
                return .{ .multi = multi };
            },
        }
    }

    pub fn deinit(self: Self, gpa: std.mem.Allocator) void {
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

    pub fn mainFetcher(self: Self) EquationFetcher {
        return switch (self) {
            .single => |single| single.equationFetcher(.lifo),
            .multi => |multi| multi.getVmUser(),
        };
    }

    pub fn workerFetcher(self: Self, index: usize) EquationFetcher {
        return self.multi.getUser(index);
    }
};
