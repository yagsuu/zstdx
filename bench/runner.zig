const std = @import("std");

const stdx = @import("stdx");
const bench = @import("bench");

const clock_module = @import("clock.zig");
const config = @import("config.zig");
const pmc = @import("pmc.zig");
const registry = @import("registry.zig");

const Allocator = std.mem.Allocator;
const CaseId = registry.CaseId;
const Clock = clock_module.Clock;
const Duration = bench.Duration;
const Options = bench.Options;
const Placement = bench.Placement;
const Result = bench.Result;
const RunConfig = config.RunConfig;
const Sample = bench.Sample;
const SampleList = stdx.collections.List.Bounded(Sample);
const Writer = std.Io.Writer;

pub const Results = struct {
    cases: []CaseResult,

    pub fn deinit(self: *Results, allocator: Allocator) void {
        for (self.cases) |*case| {
            case.deinit(allocator);
        }
        allocator.free(self.cases);
        self.* = undefined;
    }
};

pub const CaseResult = struct {
    id: CaseId,
    results: []Result,

    pub fn deinit(self: *CaseResult, allocator: Allocator) void {
        for (self.results) |*result| {
            result.deinit(allocator);
        }

        allocator.free(self.results);
        self.* = undefined;
    }
};

pub const Runner = struct {
    allocator: Allocator,
    clock: Clock,
    config: *const RunConfig,
    errors: *Writer,

    pub fn init(allocator: Allocator, clock: Clock, run_config: *const RunConfig, errors: *Writer) Runner {
        return .{ .allocator = allocator, .clock = clock, .config = run_config, .errors = errors };
    }

    pub fn run(self: *Runner) !Results {
        const allocator = self.allocator;
        var cases: std.ArrayList(CaseResult) = .empty;
        errdefer {
            for (cases.items) |*case| {
                case.deinit(allocator);
            }
            cases.deinit(allocator);
        }

        for (self.config.selections) |selection| {
            try cases.ensureUnusedCapacity(allocator, 1);

            var results: std.ArrayList(Result) = .empty;
            errdefer {
                for (results.items) |*owned| {
                    owned.deinit(allocator);
                }
                results.deinit(allocator);
            }

            switch (selection.case) {
                inline else => |id| {
                    const CaseType = registry.cases[@backingInt(id)].Type;
                    var requirements: bench.CaseOptions = .{};
                    if (@hasDecl(CaseType, "options")) {
                        requirements = CaseType.options();
                    }

                    for (selection.sizes) |size| {
                        errdefer self.errors.print("bench: case '{s}', size {d}: ", .{ @tagName(id), size }) catch {};

                        const options: Options = .{
                            .size = size,
                            .seed = self.config.seed,
                            .samples = self.config.samples,
                            .sample_time = self.config.sample_time,
                            .warmup_time = self.config.warmup_time,
                            .cpu = self.config.cpu orelse requirements.cpu,
                            .pmcs = if (self.config.pmcs.len != 0) self.config.pmcs else requirements.pmcs,
                        };

                        var owned = try self.runCase(CaseType, options);
                        errdefer owned.deinit(allocator);

                        try results.ensureUnusedCapacity(allocator, 1);
                        results.appendAssumeCapacity(owned);
                    }
                },
            }

            const owned = try results.toOwnedSlice(allocator);
            cases.appendAssumeCapacity(.{ .id = selection.case, .results = owned });
        }

        return .{ .cases = try cases.toOwnedSlice(allocator) };
    }

    fn runCase(self: *Runner, comptime CaseType: type, options: Options) !Result {
        for (options.pmcs) |event| {
            if (event == .raw and options.cpu == null) {
                return error.RawEventRequiresPinnedCpu;
            }
        }

        var affinity: ?pmc.Affinity = null;
        if (options.cpu) |cpu| {
            affinity = try pmc.Affinity.pin(cpu);
        }

        const outcome: anyerror!Result = execution: {
            var placement: ?Placement = null;
            if (options.cpu != null or options.pmcs.len != 0) {
                const mask = pmc.Affinity.current() catch |err| break :execution err;
                const cpu = pmc.CpuIdentity.collect() catch |err| break :execution err;
                placement = .{ .affinity = mask, .cpu = cpu };
            }

            var state = Execution(CaseType).init(self.allocator, options) catch |err| break :execution err;
            defer state.deinit(self.allocator);

            state.run(self.allocator, self.clock, options) catch |err| break :execution err;
            break :execution state.takeResult(self.allocator, options, placement);
        };

        var result = outcome catch |err| {
            if (affinity) |*pinned| {
                try pinned.restore();
            }
            return err;
        };
        errdefer result.deinit(self.allocator);

        if (affinity) |*pinned| {
            try pinned.restore();
        }

        return result;
    }
};

const Batch = struct {
    repetitions: u64,
    count: u64,

    const Error = error{ EmptyCase, Overflow };

    fn init(count_per_repetition: u64) Error!Batch {
        if (count_per_repetition == 0) {
            return error.EmptyCase;
        }

        return .{ .repetitions = 1, .count = count_per_repetition };
    }

    fn doubled(self: Batch) error{Overflow}!Batch {
        return .{
            .repetitions = try std.math.mul(u64, self.repetitions, 2),
            .count = try std.math.mul(u64, self.count, 2),
        };
    }
};

fn Execution(comptime CaseType: type) type {
    return struct {
        state: CaseType,
        samples: SampleList,

        events: []const pmc.Event,
        counts: []u64,
        group: pmc.Group,

        const operations: bench.Case(CaseType) = CaseType.case();

        const Self = @This();

        fn init(allocator: Allocator, options: Options) !Self {
            std.debug.assert(options.samples != 0);

            var state = try CaseType.init(allocator, options.size, options.seed);
            errdefer state.deinit(allocator);

            const samples = try allocator.alloc(Sample, options.samples);
            errdefer allocator.free(samples);

            const events = try Result.cloneEvents(allocator, options.pmcs);
            errdefer Result.freeEvents(allocator, events);

            const count_length = try std.math.mul(usize, options.samples, events.len);
            const counts = try allocator.alloc(u64, count_length);
            errdefer allocator.free(counts);

            const group = try pmc.Group.open(allocator, events);

            return .{
                .state = state,
                .samples = SampleList.wrap(samples),
                .events = events,
                .counts = counts,
                .group = group,
            };
        }

        fn deinit(self: *Self, allocator: Allocator) void {
            self.group.deinit(allocator);
            allocator.free(self.counts);
            Result.freeEvents(allocator, self.events);

            allocator.free(self.samples.buffer);
            self.state.deinit(allocator);

            self.* = undefined;
        }

        fn run(self: *Self, allocator: Allocator, clock: anytype, options: Options) !void {
            const initial = try Batch.init(self.state.count());
            _ = try self.measure(allocator, clock, initial, self.counts[0..self.events.len]);

            try operations.validate(&self.state);

            const batch = try self.calibrate(allocator, clock, initial, options.sample_time);
            try self.warmup(allocator, clock, batch, options.warmup_time);

            while (!self.samples.isFull()) {
                try self.sample(allocator, clock, batch);
            }
        }

        fn prepare(self: *Self, allocator: Allocator, batch: Batch) !void {
            if (operations.prepare) |prepare_run| {
                try prepare_run(&self.state, allocator, batch.repetitions);
            }
        }

        fn measure(self: *Self, allocator: Allocator, clock: anytype, batch: Batch, counts: []u64) !Sample {
            try self.prepare(allocator, batch);

            try self.group.start();
            const start = clock.now();
            operations.run(&self.state, batch.repetitions);
            const finish = clock.now();

            const counters = try self.group.stop(counts);
            const elapsed = try finish.durationSince(start);

            return .{
                .elapsed = elapsed,
                .repetitions = batch.repetitions,
                .count = batch.count,
                .pmcs = counters,
            };
        }

        fn calibrate(self: *Self, allocator: Allocator, clock: anytype, initial: Batch, target: Duration) !Batch {
            var batch = initial;

            while (true) {
                const measured = try self.measure(allocator, clock, batch, self.counts[0..self.events.len]);
                try operations.validate(&self.state);

                if (measured.elapsed.ns >= target.ns) {
                    return batch;
                }

                batch = try batch.doubled();
            }
        }

        fn warmup(self: *Self, allocator: Allocator, clock: anytype, batch: Batch, target: Duration) !void {
            var elapsed_ns: u64 = 0;

            while (elapsed_ns < target.ns) {
                const measured = try self.measure(allocator, clock, batch, self.counts[0..self.events.len]);
                try operations.validate(&self.state);

                elapsed_ns +|= measured.elapsed.ns;
            }
        }

        fn sample(self: *Self, allocator: Allocator, clock: anytype, batch: Batch) !void {
            std.debug.assert(!self.samples.isFull());

            const offset = self.samples.len() * self.events.len;
            const counts = self.counts[offset..][0..self.events.len];
            const measured = try self.measure(allocator, clock, batch, counts);
            try operations.validate(&self.state);

            try self.samples.append(measured);
        }

        fn takeResult(self: *Self, allocator: Allocator, options: Options, placement: ?Placement) !Result {
            std.debug.assert(self.samples.isFull());

            const metrics = try self.state.metrics.snapshot(allocator);
            var owned_options = options;
            owned_options.pmcs = self.events;

            const owned: Result = .{
                .options = owned_options,
                .placement = placement,
                .samples = self.samples.slice(),
                .metrics = metrics,
                .pmc_counts = self.counts,
            };

            self.samples = SampleList.wrap(&.{});
            self.events = &.{};
            self.counts = &.{};

            return owned;
        }
    };
}

pub const unit = struct {
    const Timestamp = @import("clock.zig").Timestamp;

    const FakeClock = struct {
        tick: i96 = 0,

        const Self = @This();

        pub fn now(self: *Self) Timestamp {
            self.tick += 1;
            return .{ .ns = self.tick };
        }
    };

    const FailureScenario = struct {
        seed: u64,
        warmup_ns: u64 = 0,
        expected_error: anyerror,
    };

    fn Fixture(comptime prepared: bool) type {
        return struct {
            bytes: []u8,
            metrics: MetricState,
            clock: ?*FakeClock = null,
            prepared_repetitions: u64 = 0,
            fail_on_run: usize,
            fail_prepare: bool,
            runs: usize = 0,

            const MetricState = bench.Metrics(.{
                .runs = stdx.metrics.Counter("Runs", u64).init(),
                .storage = stdx.metrics.Gauge("Storage", usize).init(0),
            });

            const Self = @This();

            pub fn case() bench.Case(Self) {
                return .{ .prepare = if (prepared) prepare else null, .run = execute, .validate = validate };
            }

            pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
                const bytes = try allocator.alloc(u8, size);
                errdefer allocator.free(bytes);
                var metrics = MetricState.init();
                metrics.metrics.storage.set(size);
                return .{
                    .bytes = bytes,
                    .metrics = metrics,
                    .fail_on_run = switch (seed) {
                        100 => 1,
                        101 => 2,
                        102 => 3,
                        else => 0,
                    },
                    .fail_prepare = seed == 104,
                };
            }

            pub fn deinit(self: *Self, allocator: Allocator) void {
                allocator.free(self.bytes);
                self.* = undefined;
            }

            pub fn count(self: *const Self) u64 {
                return self.bytes.len * 2;
            }

            fn prepare(self: *Self, _: Allocator, repetitions: u64) !void {
                if (self.fail_prepare) {
                    return error.PreparationFailed;
                }

                self.prepared_repetitions = repetitions;

                if (self.clock) |clock| {
                    clock.tick += 1000;
                }
            }

            fn execute(self: *Self, repetitions: u64) void {
                if (prepared) {
                    std.debug.assert(self.prepared_repetitions == repetitions);
                }

                self.runs += 1;
                self.metrics.metrics.runs.add(1) catch unreachable;

                if (self.clock) |clock| {
                    clock.tick += repetitions * 10 + 5;
                }
            }

            fn validate(self: *const Self) !void {
                if (self.runs == self.fail_on_run) {
                    return error.InvalidCase;
                }
                if (self.clock) |clock| {
                    clock.tick += 2000;
                }
            }
        };
    }

    fn exerciseOwnership(allocator: Allocator) !void {
        var clock: FakeClock = .{};
        var results: std.ArrayList(Result) = .empty;
        defer {
            for (results.items) |*owned| {
                owned.deinit(allocator);
            }
            results.deinit(allocator);
        }

        for ([_]usize{ 3, 5 }) |size| {
            const options: Options = .{
                .size = size,
                .seed = 0,
                .samples = 3,
                .sample_time = .{ .ns = 1 },
                .warmup_time = .{ .ns = 0 },
            };
            var execution = try Execution(Fixture(false)).init(allocator, options);
            defer execution.deinit(allocator);

            try execution.run(allocator, &clock, options);
            try results.ensureUnusedCapacity(allocator, 1);
            results.appendAssumeCapacity(try execution.takeResult(allocator, options, null));
        }

        for (results.items, [_]usize{ 3, 5 }) |owned, size| {
            try std.testing.expectEqual(size, owned.options.size);
            try std.testing.expectEqual(size, owned.metrics.view()[1].observation.gauge.?.unsigned);
            try std.testing.expectEqual(@as(u64, 5), owned.metrics.view()[0].observation.counter);
            for (owned.samples) |sample| {
                try std.testing.expectEqual(@as(u64, 1), sample.elapsed.ns);
                try std.testing.expectEqual(size * 2 * sample.repetitions, sample.count);
            }
        }
    }

    test "case metrics are timed while preparation and validation are excluded" {
        var clock: FakeClock = .{};
        const options: Options = .{
            .size = 3,
            .seed = 0,
            .samples = 1,
            .sample_time = .{ .ns = 75 },
            .warmup_time = .{ .ns = 173 },
        };
        var execution = try Execution(Fixture(true)).init(std.testing.allocator, options);
        defer execution.deinit(std.testing.allocator);
        execution.state.clock = &clock;

        try execution.run(std.testing.allocator, &clock, options);

        var owned = try execution.takeResult(std.testing.allocator, options, null);
        defer owned.deinit(std.testing.allocator);

        try std.testing.expectEqual(@as(u64, 8), owned.samples[0].repetitions);
        try std.testing.expectEqual(@as(u64, 48), owned.samples[0].count);
        try std.testing.expectEqual(@as(u64, 86), owned.samples[0].elapsed.ns);
        try std.testing.expectEqual(@as(u64, 9), owned.metrics.view()[0].observation.counter);
    }

    test "batch growth checks counts and repetitions without changing the source" {
        try std.testing.expectError(error.EmptyCase, Batch.init(0));

        const initial = try Batch.init(7);
        const next = try initial.doubled();

        try std.testing.expectEqual(@as(u64, 1), initial.repetitions);
        try std.testing.expectEqual(@as(u64, 7), initial.count);
        try std.testing.expectEqual(@as(u64, 2), next.repetitions);
        try std.testing.expectEqual(@as(u64, 14), next.count);

        const count_limit = try Batch.init(std.math.maxInt(u64));
        try std.testing.expectError(error.Overflow, count_limit.doubled());
        try std.testing.expectEqual(std.math.maxInt(u64), count_limit.count);

        const repetition_limit: Batch = .{ .repetitions = std.math.maxInt(u64), .count = 1 };
        try std.testing.expectError(error.Overflow, repetition_limit.doubled());
    }

    test "calibration propagates batch overflow" {
        var clock: FakeClock = .{};
        const options: Options = .{
            .size = 1,
            .seed = 0,
            .samples = 1,
            .sample_time = .{ .ns = 1 },
            .warmup_time = .{ .ns = 0 },
        };
        var execution = try Execution(Fixture(false)).init(std.testing.allocator, options);
        defer execution.deinit(std.testing.allocator);

        try std.testing.expectError(error.Overflow, execution.calibrate(
            std.testing.allocator,
            &clock,
            try Batch.init(std.math.maxInt(u64)),
            .{ .ns = 2 },
        ));

        try std.testing.expectError(error.Overflow, execution.calibrate(
            std.testing.allocator,
            &clock,
            try Batch.init(1),
            .{ .ns = 2 },
        ));
    }

    test "callback failures propagate and release case-owned resources" {
        const scenarios = [_]FailureScenario{
            .{ .seed = 100, .expected_error = error.InvalidCase },
            .{ .seed = 101, .expected_error = error.InvalidCase },
            .{ .seed = 102, .warmup_ns = 2, .expected_error = error.InvalidCase },
            .{ .seed = 102, .expected_error = error.InvalidCase },
            .{ .seed = 104, .expected_error = error.PreparationFailed },
        };

        for (scenarios) |scenario| {
            var clock: FakeClock = .{};
            const options: Options = .{
                .size = 3,
                .seed = scenario.seed,
                .samples = 1,
                .sample_time = .{ .ns = 1 },
                .warmup_time = .{ .ns = scenario.warmup_ns },
            };
            var execution = try Execution(Fixture(true)).init(std.testing.allocator, options);
            defer execution.deinit(std.testing.allocator);

            try std.testing.expectError(
                scenario.expected_error,
                execution.run(std.testing.allocator, &clock, options),
            );
        }
    }

    test "results survive case teardown and partial allocations are released" {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseOwnership, .{});
    }

    test "runner retains resolved options and restores affinity after success and callback failure" {
        if (@import("builtin").os.tag != .linux) {
            return error.SkipZigTest;
        }

        const original = try pmc.Affinity.current();
        const cpu = original.first() orelse return error.SkipZigTest;
        const fallback: pmc.Affinity = .{ .previous = original };
        defer fallback.restore() catch @panic("affinity restoration failed");

        const run_config: RunConfig = .{
            .selections = &.{},
            .seed = 0,
            .samples = 1,
            .sample_time = .{ .ns = 1 },
            .warmup_time = .{ .ns = 0 },
            .format = .text,
            .output = .stdout,
            .cpu = null,
            .pmcs = &.{},
            .smoke = false,
            .cases = &.{},
            .sizes = &.{},
        };
        var error_buffer: [128]u8 = undefined;
        var errors = Writer.fixed(&error_buffer);
        var runner = Runner.init(std.testing.allocator, Clock.init(std.testing.io), &run_config, &errors);
        var options: Options = .{
            .size = 3,
            .seed = 0,
            .samples = 1,
            .sample_time = .{ .ns = 1 },
            .warmup_time = .{ .ns = 0 },
            .cpu = cpu,
        };

        var result = try runner.runCase(Fixture(false), options);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(options.size, result.options.size);
        try std.testing.expectEqual(options.seed, result.options.seed);
        try std.testing.expectEqual(options.samples, result.samples.len);

        var pinned: pmc.Affinity.Mask = .{};
        pinned.words[cpu / 64] = @as(u64, 1) << @intCast(cpu % 64);
        try std.testing.expectEqualSlices(u64, &pinned.words, &result.placement.?.affinity.words);
        var restored = try pmc.Affinity.current();
        try std.testing.expectEqualSlices(u64, &original.words, &restored.words);

        options.seed = 104;
        try std.testing.expectError(error.PreparationFailed, runner.runCase(Fixture(true), options));
        restored = try pmc.Affinity.current();
        try std.testing.expectEqualSlices(u64, &original.words, &restored.words);
    }
};
