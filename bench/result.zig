const std = @import("std");

const stdx = @import("stdx");

const cpu = @import("cpu.zig");
const pmc = @import("pmc.zig");

const Allocator = std.mem.Allocator;
const Counts = pmc.Counts;
const CpuId = cpu.Id;
const Duration = stdx.time.Duration;
const Identity = cpu.Identity;
const List = stdx.collections.List;
const Platform = @import("platform.zig").Platform;

pub const max_metrics = 8;

pub const Cpu = struct {
    id: CpuId,
    identity: Identity,
    frequency: ?Platform.Frequency,

    pub fn vendor(self: *const Cpu) []const u8 {
        return std.mem.trimEnd(u8, &self.identity.vendor, &.{0});
    }

    pub fn jsonStringify(self: Cpu, json: anytype) !void {
        try json.write(.{
            .id = self.id,
            .architecture = self.identity.architecture,
            .vendor = self.vendor(),
            .family = self.identity.family,
            .model = self.identity.model,
            .stepping = self.identity.stepping,
            .frequency = self.frequency,
        });
    }
};

pub const Sample = struct {
    elapsed: Duration,
    repetitions: u64,
    count: u64,
    counts: Counts = .{},
    activity: Platform.Activity = .{},

    pub fn accepted(self: *const Sample) bool {
        return self.counts.complete and !self.activity.disturbed();
    }

    pub fn jsonStringify(self: Sample, json: anytype) !void {
        try json.write(.{
            .elapsed_ns = self.elapsed.nanos(),
            .repetitions = self.repetitions,
            .count = self.count,
            .accepted = self.accepted(),
            .counts = self.counts,
            .activity = self.activity,
        });
    }
};

pub const Warmup = struct {
    elapsed: Duration = .zero,
    outcome: Outcome = .skipped,

    pub const Outcome = enum {
        skipped,
        settled,
        unsettled,
    };

    pub fn jsonStringify(self: Warmup, json: anytype) !void {
        try json.write(.{ .elapsed_ns = self.elapsed.nanos(), .outcome = self.outcome });
    }
};

pub const Summary = struct {
    samples: usize,
    accepted: usize,
    minimum: f64,
    median: f64,
    maximum: f64,
    spread: f64,
    counters: List.Static(f64, pmc.counter_count) = .{},

    pub const Error = Allocator.Error || error{ MissingSamples, InvalidSample };

    pub fn init(allocator: Allocator, samples: []const Sample) Error!Summary {
        if (samples.len == 0) {
            return error.MissingSamples;
        }

        var accepted: usize = 0;
        for (samples) |*sample| {
            if (sample.count == 0 or sample.elapsed.isNegative()) {
                return error.InvalidSample;
            }

            accepted += @intFromBool(sample.accepted());
        }

        const values = try allocator.alloc(f64, samples.len);
        defer allocator.free(values);

        const fallback = accepted == 0;

        var included: usize = 0;
        for (samples) |*sample| {
            if (fallback or sample.accepted()) {
                values[included] = perCount(@intCast(sample.elapsed.nanos()), sample.count);
                included += 1;
            }
        }

        const timings = values[0..included];
        std.mem.sortUnstable(f64, timings, {}, std.sort.asc(f64));

        var summary: Summary = .{
            .samples = included,
            .accepted = accepted,
            .minimum = timings[0],
            .median = middle(timings),
            .maximum = timings[included - 1],
            .spread = 0,
        };

        for (timings) |*value| {
            value.* = @abs(value.* - summary.median);
        }

        std.mem.sortUnstable(f64, timings, {}, std.sort.asc(f64));

        if (summary.median != 0) {
            summary.spread = middle(timings) / summary.median;
        }

        for (0..samples[0].counts.slice().len) |counter| {
            summary.counters.appendAssumeCapacity(counterMedian(values, samples, counter, fallback));
        }

        return summary;
    }

    fn counterMedian(values: []f64, samples: []const Sample, counter: usize, fallback: bool) f64 {
        var included: usize = 0;
        for (samples) |*sample| {
            if (fallback or sample.accepted()) {
                values[included] = perCount(sample.counts.slice()[counter], sample.count);
                included += 1;
            }
        }

        std.mem.sortUnstable(f64, values[0..included], {}, std.sort.asc(f64));
        return middle(values[0..included]);
    }

    fn perCount(total: u64, count: u64) f64 {
        return @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(count));
    }

    fn middle(sorted: []const f64) f64 {
        const index = sorted.len / 2;
        if (sorted.len % 2 == 1) {
            return sorted[index];
        }

        return (sorted[index - 1] + sorted[index]) / 2;
    }

    pub fn jsonStringify(self: Summary, json: anytype) !void {
        try json.write(.{
            .samples = self.samples,
            .accepted = self.accepted,
            .minimum = self.minimum,
            .median = self.median,
            .maximum = self.maximum,
            .spread = self.spread,
            .counters = self.counters.slice(),
        });
    }
};

pub const Metric = struct {
    name: []const u8,
    value: Value,

    pub const Value = union(enum) {
        unsigned: u64,
        signed: i64,
        float: f64,
        none,

        pub fn jsonStringify(self: Value, json: anytype) !void {
            switch (self) {
                .none => try json.write(null),
                inline else => |value| try json.write(value),
            }
        }
    };

    pub fn collect(comptime T: type, state: *const T) Metrics {
        var metrics: Metrics = .{};
        if (!@hasDecl(T, "metrics")) {
            return metrics;
        }

        const values = state.metrics();
        inline for (@typeInfo(@TypeOf(values)).@"struct".field_names) |name| {
            metrics.appendAssumeCapacity(.{ .name = name, .value = valueOf(@field(values, name)) });
        }

        return metrics;
    }

    fn valueOf(number: anytype) Value {
        return switch (@typeInfo(@TypeOf(number))) {
            .optional => if (number) |present| valueOf(present) else .none,
            .float, .comptime_float => .{ .float = number },
            .int, .comptime_int => if (number < 0)
                .{ .signed = @intCast(number) }
            else
                .{ .unsigned = @intCast(number) },
            else => comptime unreachable,
        };
    }
};

pub const Metrics = List.Static(Metric, max_metrics);

pub const Result = struct {
    size: usize,
    warmup: Warmup,
    samples: []const Sample,
    summary: Summary,
    metrics: Metrics,

    pub fn deinit(self: *Result, allocator: Allocator) void {
        allocator.free(self.samples);
        self.* = undefined;
    }

    pub fn batch(self: *const Result) u64 {
        return self.samples[self.samples.len - 1].repetitions;
    }

    pub fn rejected(self: *const Result) usize {
        return self.samples.len - self.summary.accepted;
    }
};

pub const unit = struct {
    const testing = std.testing;

    fn measured(elapsed_ns: i64, count: u64) Sample {
        return .{ .elapsed = Duration.fromNanos(elapsed_ns), .repetitions = 1, .count = count };
    }

    fn rejected(elapsed_ns: i64, count: u64) Sample {
        var sample = measured(elapsed_ns, count);
        sample.counts.complete = false;

        return sample;
    }

    fn counted(elapsed_ns: i64, count: u64, counters: []const u64) Sample {
        var sample = measured(elapsed_ns, count);
        sample.counts.values.appendSlice(counters) catch unreachable;

        return sample;
    }

    fn sortedMedian(allocator: Allocator, values: []const f64) !f64 {
        const sorted = try allocator.dupe(f64, values);
        defer allocator.free(sorted);

        std.mem.sort(f64, sorted, {}, std.sort.asc(f64));

        const index = sorted.len / 2;
        return if (sorted.len % 2 == 1) sorted[index] else (sorted[index - 1] + sorted[index]) / 2;
    }

    test "summary statistics match a sorted oracle over accepted samples" {
        const cases: []const []const Sample = &.{
            &.{ measured(300, 100), measured(100, 50), measured(700, 100) },
            &.{ measured(400, 100), measured(100, 50), measured(700, 100), measured(900, 100) },
            &.{ measured(500, 100), rejected(1, 100), measured(300, 100), rejected(9000, 100), measured(400, 100) },
        };

        for (cases) |samples| {
            var values: std.ArrayList(f64) = .empty;
            defer values.deinit(testing.allocator);

            for (samples) |sample| {
                if (sample.accepted()) {
                    const elapsed: f64 = @floatFromInt(sample.elapsed.nanos());
                    try values.append(testing.allocator, elapsed / @as(f64, @floatFromInt(sample.count)));
                }
            }

            const center = try sortedMedian(testing.allocator, values.items);

            var deviations: std.ArrayList(f64) = .empty;
            defer deviations.deinit(testing.allocator);

            for (values.items) |value| {
                try deviations.append(testing.allocator, @abs(value - center));
            }

            const summary = try Summary.init(testing.allocator, samples);
            try testing.expectEqual(values.items.len, summary.samples);
            try testing.expectEqual(values.items.len, summary.accepted);
            try testing.expectEqual(std.mem.min(f64, values.items), summary.minimum);
            try testing.expectEqual(std.mem.max(f64, values.items), summary.maximum);
            try testing.expectEqual(center, summary.median);
            try testing.expectEqual((try sortedMedian(testing.allocator, deviations.items)) / center, summary.spread);
        }
    }

    test "summary counter medians are per count and skip rejected samples" {
        var noisy = counted(10, 4, &.{ 999, 999 });
        noisy.counts.complete = false;

        const samples = [_]Sample{ counted(10, 4, &.{ 40, 8 }), noisy, counted(10, 2, &.{ 30, 2 }) };

        const summary = try Summary.init(testing.allocator, &samples);
        try testing.expectEqualSlices(f64, &.{ 12.5, 1.5 }, summary.counters.slice());
    }

    test "summary falls back to every sample when none is accepted" {
        var first = counted(100, 10, &.{50});
        var second = counted(300, 10, &.{70});
        first.counts.complete = false;
        second.counts.complete = false;

        const summary = try Summary.init(testing.allocator, &.{ first, second });
        try testing.expectEqual(@as(usize, 0), summary.accepted);
        try testing.expectEqual(@as(usize, 2), summary.samples);
        try testing.expectEqual(@as(f64, 10), summary.minimum);
        try testing.expectEqual(@as(f64, 20), summary.median);
        try testing.expectEqual(@as(f64, 30), summary.maximum);
        try testing.expectEqualSlices(f64, &.{6}, summary.counters.slice());
    }

    test "summary rejects missing, zero-count, and negative samples" {
        try testing.expectError(error.MissingSamples, Summary.init(testing.allocator, &.{}));
        try testing.expectError(
            error.InvalidSample,
            Summary.init(testing.allocator, &.{ measured(10, 5), measured(10, 0) }),
        );
        try testing.expectError(error.InvalidSample, Summary.init(testing.allocator, &.{measured(-1, 1)}));
    }

    test "metrics reflect numeric fields in declaration order" {
        const State = struct {
            pub fn metrics(_: *const @This()) struct { bytes: u64, delta: i32, ratio: f64, slots: ?u32 } {
                return .{ .bytes = 4096, .delta = -3, .ratio = 0.5, .slots = null };
            }
        };

        const collected = Metric.collect(State, &.{});
        try testing.expectEqualDeep(@as([]const Metric, &.{
            .{ .name = "bytes", .value = .{ .unsigned = 4096 } },
            .{ .name = "delta", .value = .{ .signed = -3 } },
            .{ .name = "ratio", .value = .{ .float = 0.5 } },
            .{ .name = "slots", .value = .none },
        }), collected.slice());
    }
};
