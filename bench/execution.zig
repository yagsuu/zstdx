const std = @import("std");

const stdx = @import("stdx");

const platform = @import("platform.zig");
const pmc = @import("pmc.zig");
const result = @import("result.zig");

const Allocator = std.mem.Allocator;
const Counters = pmc.Counters;
const CpuId = @import("cpu.zig").Id;
const Duration = stdx.time.Duration;
const Metric = result.Metric;
const Result = result.Result;
const Sample = result.Sample;
const SampleList = stdx.collections.List.Bounded(Sample);
const Sampler = @import("sampler.zig").Sampler;
const Summary = result.Summary;
const Warmup = result.Warmup;

pub const SystemSampler = Sampler(platform.SystemClock, platform.Platform);

const settle_window = 5;
const settle_tolerance = 0.01;

pub const warmup_limit = Duration.fromNanos(std.time.ns_per_s);
pub const attempt_factor = 3;

pub const Sampling = struct {
    samples: usize = 30,
    sample_time: Duration = .fromNanos(10 * std.time.ns_per_ms),
    warmup_time: Duration = .fromNanos(100 * std.time.ns_per_ms),
};

pub const Options = struct {
    seed: u64 = 1,
    sampling: Sampling = .{},
    cpu: ?CpuId = null,
    counters: Counters = .{},
    sizes: []const usize = &.{},
};

pub fn Context(comptime SamplerType: type) type {
    return struct {
        allocator: Allocator,
        options: *const Options,
        sampler: *SamplerType,
    };
}

pub fn Execution(comptime T: type, comptime SamplerType: type) type {
    return struct {
        state: T,
        samples: SampleList,
        sampler: *SamplerType,
        warmup: Warmup = .{},

        const Self = @This();

        pub fn measure(context: *const Context(SamplerType), size: usize) anyerror!Result {
            const allocator = context.allocator;

            var execution = try Self.init(allocator, context.options, size, context.sampler);
            defer execution.deinit(allocator);

            try execution.run(allocator, context.options.sampling);
            return execution.takeResult(allocator, size);
        }

        fn init(allocator: Allocator, options: *const Options, size: usize, sampler: *SamplerType) !Self {
            std.debug.assert(options.sampling.samples != 0);

            var state = try T.init(allocator, size, options.seed);
            errdefer state.deinit(allocator);

            const attempts = try std.math.mul(usize, options.sampling.samples, attempt_factor);

            return .{
                .state = state,
                .samples = SampleList.wrap(try allocator.alloc(Sample, attempts)),
                .sampler = sampler,
            };
        }

        fn deinit(self: *Self, allocator: Allocator) void {
            allocator.free(self.samples.buffer);
            self.state.deinit(allocator);

            self.* = undefined;
        }

        fn run(self: *Self, allocator: Allocator, sampling: Sampling) !void {
            var batch = try Batch.init(self.state.count());

            _ = try self.measureBatch(allocator, batch);
            try self.state.validate();

            batch = try self.warm(allocator, batch, sampling);
            batch = try self.calibrate(allocator, batch, sampling.sample_time);

            var accepted: usize = 0;
            while (accepted < sampling.samples and !self.samples.isFull()) {
                const sample = try self.measureBatch(allocator, batch);
                try self.state.validate();

                self.samples.appendAssumeCapacity(sample);
                accepted += @intFromBool(sample.accepted());
            }
        }

        fn measureBatch(self: *Self, allocator: Allocator, batch: Batch) !Sample {
            if (@hasDecl(T, "prepare")) {
                try self.state.prepare(allocator, batch.repetitions);
            }

            const scope = try self.sampler.begin();
            try runBatch(&self.state, batch.repetitions);
            const reading = try scope.end();

            return .{
                .elapsed = reading.elapsed,
                .repetitions = batch.repetitions,
                .count = batch.count,
                .counts = reading.counts,
                .activity = reading.activity,
            };
        }

        noinline fn runBatch(state: *T, repetitions: u64) !void {
            var remaining = repetitions;
            while (remaining != 0) : (remaining -= 1) {
                std.mem.doNotOptimizeAway(state);
                try state.run();
            }
        }

        fn warm(self: *Self, allocator: Allocator, initial: Batch, sampling: Sampling) !Batch {
            const minimum = sampling.warmup_time.nanos();
            if (minimum == 0) {
                return initial;
            }

            const limit = @max(minimum, warmup_limit.nanos());

            var batch = initial;
            var window: Window = .{};
            var elapsed: i64 = 0;

            while (true) {
                const measured = try self.measureBatch(allocator, batch);
                try self.state.validate();

                elapsed +|= measured.elapsed.nanos();

                if (measured.elapsed.nanos() < sampling.sample_time.nanos()) {
                    batch = try batch.doubled();
                    window.clearRetainingCapacity();
                } else if (measured.accepted()) {
                    observe(&window, measured);
                }

                if (elapsed >= minimum and settled(&window)) {
                    self.warmup = .{ .elapsed = .fromNanos(elapsed), .outcome = .settled };
                    return batch;
                }

                if (elapsed >= limit) {
                    self.warmup = .{ .elapsed = .fromNanos(elapsed), .outcome = .unsettled };
                    return batch;
                }
            }
        }

        fn calibrate(self: *Self, allocator: Allocator, initial: Batch, target: Duration) !Batch {
            var batch = initial;

            while (true) {
                const measured = try self.measureBatch(allocator, batch);
                try self.state.validate();

                if (measured.elapsed.nanos() >= target.nanos()) {
                    return batch;
                }

                batch = try batch.doubled();
            }
        }

        fn takeResult(self: *Self, allocator: Allocator, size: usize) !Result {
            const summary = try Summary.init(allocator, self.samples.slice());
            const metrics = Metric.collect(T, &self.state);

            const samples = try allocator.realloc(self.samples.buffer, self.samples.len());
            self.samples = SampleList.wrap(&.{});

            return .{
                .size = size,
                .warmup = self.warmup,
                .samples = samples,
                .summary = summary,
                .metrics = metrics,
            };
        }
    };
}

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

const Window = stdx.collections.List.Static(f64, 2 * settle_window);

fn observe(window: *Window, sample: Sample) void {
    if (window.isFull()) {
        _ = window.orderedRemove(0) catch unreachable;
    }

    const elapsed: f64 = @floatFromInt(sample.elapsed.nanos());
    const count: f64 = @floatFromInt(sample.count);
    window.appendAssumeCapacity(elapsed / count);
}

fn settled(window: *const Window) bool {
    if (!window.isFull()) {
        return false;
    }

    var older: [settle_window]f64 = window.slice()[0..settle_window].*;
    var newer: [settle_window]f64 = window.slice()[settle_window..][0..settle_window].*;

    std.mem.sortUnstable(f64, &older, {}, std.sort.asc(f64));
    std.mem.sortUnstable(f64, &newer, {}, std.sort.asc(f64));

    const previous = older[settle_window / 2];
    return @abs(newer[settle_window / 2] - previous) <= settle_tolerance * previous;
}

pub const unit = struct {
    const testing = std.testing;

    const Counter = pmc.Counter;
    const Counts = pmc.Counts;
    const Instant = stdx.time.Instant;
    const Platform = platform.Platform;

    const FakeClock = struct {
        tick: u64 = 0,

        const Self = @This();

        pub fn now(self: *Self) Instant {
            self.tick += 1;
            return Instant.fromNanos(self.tick);
        }
    };

    const Script = struct {
        var rejections: []const bool = &.{};
        var reads: usize = 0;

        fn reset(rejected: []const bool) void {
            rejections = rejected;
            reads = 0;
        }
    };

    const ScriptedBackend = struct {
        pub const CounterGroup = ScriptedGroup;

        pub const Activity = struct {
            pub fn read() Platform.Activity {
                return .{};
            }
        };
    };

    const ScriptedGroup = struct {
        pub const Error = error{CounterUnavailable};

        pub const Snapshot = struct {
            read: usize,

            pub fn since(_: Snapshot, start: Snapshot) Counts {
                const measurement = start.read / 2;
                const rejected = measurement < Script.rejections.len and Script.rejections[measurement];

                return .{ .complete = !rejected };
            }
        };

        pub fn open(_: []const Counter) Error!ScriptedGroup {
            return .{};
        }

        pub fn read(_: *const ScriptedGroup) Error!Snapshot {
            Script.reads += 1;
            return .{ .read = Script.reads - 1 };
        }

        pub fn close(_: *ScriptedGroup) void {}
    };

    const TestSampler = Sampler(*FakeClock, ScriptedBackend);

    const FailureScenario = struct {
        seed: u64,
        warmup_ns: i64 = 0,
        expected_error: anyerror,
    };

    pub const FixtureMetrics = struct {
        runs: u64,
        storage: u64,
    };

    pub fn Fixture(comptime prepared: bool) type {
        return if (prepared) PreparedFixture else UnpreparedFixture;
    }

    const FixtureState = struct {
        bytes: []u8,
        clock: ?*FakeClock = null,
        fail_on_run: usize,
        runs: usize = 0,
        cold_runs: usize = 0,
        cold_ticks: u64 = 0,
        drift_ticks: u64 = 0,

        fn init(allocator: Allocator, size: usize, seed: u64) !FixtureState {
            return .{
                .bytes = try allocator.alloc(u8, size),
                .fail_on_run = switch (seed) {
                    100 => 1,
                    101 => 2,
                    102 => 3,
                    else => 0,
                },
            };
        }

        fn deinit(self: *FixtureState, allocator: Allocator) void {
            allocator.free(self.bytes);
            self.* = undefined;
        }

        fn count(self: *const FixtureState) u64 {
            return self.bytes.len * 2;
        }

        fn run(self: *FixtureState) void {
            const previous = self.runs;
            self.runs += 1;

            if (self.clock) |clock| {
                clock.tick += 10 + previous * self.drift_ticks;

                if (previous < self.cold_runs) {
                    clock.tick += self.cold_ticks;
                }
            }
        }

        fn validate(self: *const FixtureState) !void {
            if (self.runs == self.fail_on_run) {
                return error.InvalidCase;
            }

            if (self.clock) |clock| {
                clock.tick += 2000;
            }
        }

        fn metrics(self: *const FixtureState) FixtureMetrics {
            return .{ .runs = self.runs, .storage = self.bytes.len };
        }
    };

    const PreparedFixture = struct {
        common: FixtureState,
        prepared: bool = false,
        fail_prepare: bool,

        const Self = @This();

        pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            return .{ .common = try FixtureState.init(allocator, size, seed), .fail_prepare = seed == 104 };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.common.deinit(allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) u64 {
            return self.common.count();
        }

        pub fn prepare(self: *Self, _: Allocator, repetitions: u64) !void {
            if (self.fail_prepare) {
                return error.PreparationFailed;
            }

            std.debug.assert(repetitions != 0);
            self.prepared = true;

            if (self.common.clock) |clock| {
                clock.tick += 1000;
            }
        }

        pub fn run(self: *Self) !void {
            std.debug.assert(self.prepared);
            self.common.run();
        }

        pub fn validate(self: *const Self) !void {
            try self.common.validate();
        }

        pub fn metrics(self: *const Self) FixtureMetrics {
            return self.common.metrics();
        }
    };

    const UnpreparedFixture = struct {
        common: FixtureState,

        const Self = @This();

        pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            return .{ .common = try FixtureState.init(allocator, size, seed) };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.common.deinit(allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) u64 {
            return self.common.count();
        }

        pub fn run(self: *Self) !void {
            self.common.run();
        }

        pub fn validate(self: *const Self) !void {
            try self.common.validate();
        }

        pub fn metrics(self: *const Self) FixtureMetrics {
            return self.common.metrics();
        }
    };

    const Setup = struct {
        cold_runs: usize = 0,
        cold_ticks: u64 = 0,
        drift_ticks: u64 = 0,
    };

    pub fn settings(samples: usize, sample_ns: i64, warmup_ns: i64) Options {
        return .{
            .seed = 0,
            .sampling = .{
                .samples = samples,
                .sample_time = Duration.fromNanos(sample_ns),
                .warmup_time = Duration.fromNanos(warmup_ns),
            },
        };
    }

    pub fn metric(owned: *const Result, position: usize) u64 {
        return owned.metrics.slice()[position].value.unsigned;
    }

    fn measureFixture(comptime prepared: bool, setup: Setup, counted: Options, rejections: []const bool) !Result {
        Script.reset(rejections);

        var clock: FakeClock = .{};
        var options = counted;
        options.counters.appendAssumeCapacity(.cycles);

        var sampler = try TestSampler.init(&clock, options.counters.slice());
        defer sampler.deinit();

        var execution = try Execution(Fixture(prepared), TestSampler).init(testing.allocator, &options, 3, &sampler);
        defer execution.deinit(testing.allocator);

        const common = &execution.state.common;
        common.clock = &clock;
        common.cold_runs = setup.cold_runs;
        common.cold_ticks = setup.cold_ticks;
        common.drift_ticks = setup.drift_ticks;

        try execution.run(testing.allocator, options.sampling);
        return execution.takeResult(testing.allocator, 3);
    }

    test "warmup settles at the calibrated batch while preparation and validation stay untimed" {
        var owned = try measureFixture(true, .{}, settings(1, 75, 173), &.{});
        defer owned.deinit(testing.allocator);

        const warmup_ticks = 11 + 21 + 41 + 81 * 2 * settle_window;
        try testing.expectEqual(Warmup{ .elapsed = .fromNanos(warmup_ticks), .outcome = .settled }, owned.warmup);

        try testing.expectEqual(@as(u64, 8), owned.batch());
        try testing.expectEqual(@as(u64, 48), owned.samples[0].count);
        try testing.expectEqual(@as(i64, 81), owned.samples[0].elapsed.nanos());

        const runs = 1 + (1 + 2 + 4) + 8 * 2 * settle_window + 8 + 8;
        try testing.expectEqual(@as(u64, runs), metric(&owned, 0));
    }

    test "warmup stops at the limit when timings keep drifting" {
        const setup: Setup = .{ .drift_ticks = @intCast(@divExact(warmup_limit.nanos(), 8)) };

        var owned = try measureFixture(false, setup, settings(1, 1, 1), &.{});
        defer owned.deinit(testing.allocator);

        try testing.expectEqual(Warmup.Outcome.unsettled, owned.warmup.outcome);
        try testing.expect(owned.warmup.elapsed.nanos() >= warmup_limit.nanos());
    }

    test "calibration measures the warmed state" {
        const setup: Setup = .{ .cold_runs = 2 * settle_window, .cold_ticks = 1000 };

        var cold = try measureFixture(false, setup, settings(1, 75, 0), &.{});
        defer cold.deinit(testing.allocator);

        var warm = try measureFixture(false, setup, settings(1, 75, 1), &.{});
        defer warm.deinit(testing.allocator);

        try testing.expectEqual(@as(u64, 1), cold.batch());
        try testing.expectEqual(@as(u64, 8), warm.batch());
        try testing.expectEqual(@as(i64, 81), warm.samples[0].elapsed.nanos());
    }

    test "rejected samples are retained and replaced until enough are accepted" {
        var owned = try measureFixture(false, .{}, settings(3, 1, 0), &.{ false, false, true, false, true });
        defer owned.deinit(testing.allocator);

        try testing.expectEqual(@as(usize, 5), owned.samples.len);
        try testing.expectEqual(@as(usize, 3), owned.summary.accepted);
        try testing.expectEqual(@as(usize, 2), owned.rejected());
        try testing.expect(!owned.samples[0].accepted());
    }

    test "sampling stops at the attempt limit with fewer accepted samples" {
        var owned = try measureFixture(false, .{}, settings(2, 1, 0), &.{ false, false, true, true, true, true, true });
        defer owned.deinit(testing.allocator);

        try testing.expectEqual(@as(usize, 2 * attempt_factor), owned.samples.len);
        try testing.expectEqual(@as(usize, 1), owned.summary.accepted);
    }

    test "sampling without any accepted sample summarises every attempt" {
        const rejections = [_]bool{ false, false } ++ @as([attempt_factor]bool, @splat(true));

        var owned = try measureFixture(false, .{}, settings(1, 1, 0), &rejections);
        defer owned.deinit(testing.allocator);

        try testing.expectEqual(@as(usize, attempt_factor), owned.samples.len);
        try testing.expectEqual(@as(usize, 0), owned.summary.accepted);
        try testing.expectEqual(@as(usize, attempt_factor), owned.summary.samples);
        try testing.expectEqual(@as(usize, attempt_factor), owned.rejected());
    }

    test "batch growth checks counts and repetitions without changing the source" {
        try testing.expectError(error.EmptyCase, Batch.init(0));

        const initial = try Batch.init(7);
        const next = try initial.doubled();

        try testing.expectEqual(@as(u64, 1), initial.repetitions);
        try testing.expectEqual(@as(u64, 7), initial.count);
        try testing.expectEqual(@as(u64, 2), next.repetitions);
        try testing.expectEqual(@as(u64, 14), next.count);

        const count_limit = try Batch.init(std.math.maxInt(u64));
        try testing.expectError(error.Overflow, count_limit.doubled());
        try testing.expectEqual(std.math.maxInt(u64), count_limit.count);

        const repetition_limit: Batch = .{ .repetitions = std.math.maxInt(u64), .count = 1 };
        try testing.expectError(error.Overflow, repetition_limit.doubled());
    }

    test "calibration propagates batch overflow" {
        var clock: FakeClock = .{};
        const options = settings(1, 1, 0);

        var sampler = try TestSampler.init(&clock, &.{});
        defer sampler.deinit();

        var execution = try Execution(Fixture(false), TestSampler).init(testing.allocator, &options, 1, &sampler);
        defer execution.deinit(testing.allocator);

        const saturated: Batch = .{ .repetitions = 1, .count = std.math.maxInt(u64) };
        try testing.expectError(error.Overflow, execution.calibrate(testing.allocator, saturated, .fromNanos(2)));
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
            var options = settings(1, 1, scenario.warmup_ns);
            options.seed = scenario.seed;

            var sampler = try TestSampler.init(&clock, &.{});
            defer sampler.deinit();

            const Measured = Execution(Fixture(true), TestSampler);
            var execution = try Measured.init(testing.allocator, &options, 3, &sampler);
            defer execution.deinit(testing.allocator);

            try testing.expectError(scenario.expected_error, execution.run(testing.allocator, options.sampling));
        }
    }
};
