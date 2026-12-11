const std = @import("std");

const catalog = @import("catalog.zig");
const execution = @import("execution.zig");
const result = @import("result.zig");

const Allocator = std.mem.Allocator;
const Case = catalog.Case;
const Catalog = catalog.Catalog;
const Context = execution.Context(SystemSampler);
const Cpu = result.Cpu;
const Group = catalog.Group;
const Io = std.Io;
const Options = execution.Options;
const Platform = @import("platform.zig").Platform;
const Result = result.Result;
const SystemSampler = execution.SystemSampler;
const Target = catalog.Target;
const Workload = @import("workload.zig").Workload;

pub const Run = struct {
    cpu: ?Cpu,
    entries: []Entry,

    pub const Entry = struct {
        workload: *const Workload,
        results: []Result,

        fn deinit(self: *Entry, allocator: Allocator) void {
            for (self.results) |*owned| {
                owned.deinit(allocator);
            }

            allocator.free(self.results);
            self.* = undefined;
        }
    };

    pub fn deinit(self: *Run, allocator: Allocator) void {
        for (self.entries) |*entry| {
            entry.deinit(allocator);
        }

        allocator.free(self.entries);
        self.* = undefined;
    }
};

pub const Runner = struct {
    allocator: Allocator,
    catalog: *const Catalog,
    options: Options,
    pin: ?Platform.Pin,
    cpu: ?Cpu,
    sampler: SystemSampler,
    done: std.DynamicBitSetUnmanaged,
    entries: std.ArrayList(Run.Entry) = .empty,
    failure: ?Failure = null,

    const Self = @This();

    pub const Failure = struct {
        workload: *const Workload,
        size: usize,
    };

    pub fn init(allocator: Allocator, io: Io, workloads: *const Catalog, options: Options) !Self {
        var pin = try Platform.Pin.acquire(options.cpu);
        errdefer pin.release() catch {};

        var record: ?Cpu = null;
        if (pin.pinned()) |id| {
            record = .{ .id = id, .identity = .collect(), .frequency = .read(io, id) };
        }

        var sampler = try SystemSampler.init(.{ .io = io }, options.counters.slice());
        errdefer sampler.deinit();

        return .{
            .allocator = allocator,
            .catalog = workloads,
            .options = options,
            .pin = pin,
            .cpu = record,
            .sampler = sampler,
            .done = try .initEmpty(allocator, workloads.len),
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.pin) |pin| {
            pin.release() catch {};
        }

        for (self.entries.items) |*entry| {
            entry.deinit(self.allocator);
        }

        self.entries.deinit(self.allocator);
        self.done.deinit(self.allocator);
        self.sampler.deinit();
        self.* = undefined;
    }

    pub fn execute(self: *Self, target: Target) !void {
        switch (target) {
            .all => {
                for (self.catalog.groups) |*group| {
                    try self.executeGroup(group);
                }
            },
            .group => |group| try self.executeGroup(group),
            .case => |case| try self.executeCase(case),
            .workload => |workload| try self.executeWorkload(workload),
        }
    }

    pub fn finish(self: *Self) !Run {
        if (self.pin) |pin| {
            self.pin = null;
            try pin.release();
        }

        return .{ .cpu = self.cpu, .entries = try self.entries.toOwnedSlice(self.allocator) };
    }

    fn executeGroup(self: *Self, group: *const Group) !void {
        for (group.cases) |*case| {
            try self.executeCase(case);
        }
    }

    fn executeCase(self: *Self, case: *const Case) !void {
        for (case.workloads) |*workload| {
            try self.executeWorkload(workload);
        }
    }

    fn executeWorkload(self: *Self, workload: *const Workload) !void {
        if (self.done.isSet(workload.index)) {
            return;
        }

        const sizes = if (self.options.sizes.len != 0) self.options.sizes else workload.info.sizes;
        try self.entries.ensureUnusedCapacity(self.allocator, 1);

        const results = try self.allocator.alloc(Result, sizes.len);
        var completed: usize = 0;

        errdefer {
            for (results[0..completed]) |*owned| {
                owned.deinit(self.allocator);
            }
            self.allocator.free(results);
        }

        const context: Context = .{ .allocator = self.allocator, .options = &self.options, .sampler = &self.sampler };

        for (sizes, results) |size, *owned| {
            self.failure = .{ .workload = workload, .size = size };
            owned.* = try workload.measure(&context, size);
            self.failure = null;

            completed += 1;
        }

        self.entries.appendAssumeCapacity(.{ .workload = workload, .results = results });
        self.done.set(workload.index);
    }
};

pub const unit = struct {
    const testing = std.testing;

    const Fixture = execution.unit.Fixture;
    const metric = execution.unit.metric;
    const settings = execution.unit.settings;

    fn fixture(comptime prepared: bool) Workload {
        return .init(Fixture(prepared), .{
            .version = 1,
            .sizes = &.{ 3, 5 },
            .description = "runner fixture",
        });
    }

    const index = struct {
        pub const fixtures = struct {
            pub const description = "runner fixtures";

            pub const basic = struct {
                pub const description = "fixture workloads";
                pub const workloads = .{ .unprepared = fixture(false), .prepared = fixture(true) };
            };
        };
    };

    const suite: Catalog = .init(index);
    const basic = &suite.groups[0].cases[0];
    const unprepared_workload = &basic.workloads[0];
    const prepared_workload = &basic.workloads[1];

    fn exerciseRun(allocator: Allocator) !void {
        var runner = try Runner.init(allocator, testing.io, &suite, settings(1, 1, 0));
        defer runner.deinit();

        try runner.execute(.{ .workload = prepared_workload });
        try runner.execute(.{ .case = basic });

        var run = try runner.finish();
        defer run.deinit(allocator);

        try testing.expectEqual(@as(?Runner.Failure, null), runner.failure);
        try testing.expectEqual(@as(usize, 2), run.entries.len);
        try testing.expectEqual(prepared_workload, run.entries[0].workload);
        try testing.expectEqual(unprepared_workload, run.entries[1].workload);

        for (run.entries) |entry| {
            for (entry.results, entry.workload.info.sizes) |owned, size| {
                try testing.expectEqual(size, owned.size);
                try testing.expectEqual(@as(u64, size), metric(&owned, 1));

                for (owned.samples) |sample| {
                    try testing.expectEqual(size * 2 * sample.repetitions, sample.count);
                }
            }
        }
    }

    test "targets run in request order, skip repeated workloads, and release results at every allocation failure" {
        try testing.checkAllAllocationFailures(testing.allocator, exerciseRun, .{});
    }

    test "explicit sizes replace workload defaults" {
        var options = settings(1, 1, 0);
        options.sizes = &.{7};

        var runner = try Runner.init(testing.allocator, testing.io, &suite, options);
        defer runner.deinit();

        try runner.execute(.all);

        var run = try runner.finish();
        defer run.deinit(testing.allocator);

        try testing.expectEqual(@as(usize, 2), run.entries.len);
        for (run.entries) |entry| {
            try testing.expectEqual(@as(usize, 1), entry.results.len);
            try testing.expectEqual(@as(usize, 7), entry.results[0].size);
        }
    }

    test "runs report the failing workload and size" {
        var options = settings(1, 1, 0);
        options.seed = 100;

        var runner = try Runner.init(testing.allocator, testing.io, &suite, options);
        defer runner.deinit();

        try testing.expectError(error.InvalidCase, runner.execute(.{ .workload = unprepared_workload }));

        const failure: Runner.Failure = .{ .workload = unprepared_workload, .size = 3 };
        try testing.expectEqual(@as(?Runner.Failure, failure), runner.failure);
    }
};
