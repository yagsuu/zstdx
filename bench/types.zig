const std = @import("std");

const metrics = @import("metrics/module.zig");
const pmc = @import("pmc.zig");

const Allocator = std.mem.Allocator;
const Snapshot = metrics.Snapshot;

pub const Duration = struct {
    ns: u64,
};

pub const CaseOptions = struct {
    cpu: ?usize = null,
    pmcs: []const pmc.Event = &.{},
};

pub const Options = struct {
    size: usize,
    seed: u64,
    samples: usize,
    sample_time: Duration,
    warmup_time: Duration,

    cpu: ?usize = null,
    pmcs: []const pmc.Event = &.{},
};

pub const Placement = struct {
    affinity: pmc.Affinity.Mask,
    cpu: pmc.CpuIdentity,
};

pub const Sample = struct {
    elapsed: Duration,
    repetitions: u64,
    count: u64,
    pmcs: pmc.Sample = .{},
};

pub const Range = struct {
    minimum: f64,
    maximum: f64,
};

/// Owns raw samples and a snapshot of case-owned metrics.
pub const Result = struct {
    options: Options,
    placement: ?Placement = null,
    samples: []const Sample,
    metrics: Snapshot,
    pmc_counts: []u64 = &.{},

    pub fn deinit(self: *Result, allocator: Allocator) void {
        allocator.free(self.samples);
        allocator.free(self.pmc_counts);
        freeEvents(allocator, self.options.pmcs);
        self.metrics.deinit(allocator);
        self.* = undefined;
    }

    /// Divides each sample's elapsed nanoseconds by its count.
    pub fn normalizedRange(self: *const Result) error{ MissingSamples, InvalidSample }!Range {
        if (self.samples.len == 0) {
            return error.MissingSamples;
        }

        var range: Range = .{ .minimum = std.math.inf(f64), .maximum = -std.math.inf(f64) };
        for (self.samples) |sample| {
            if (sample.count == 0) {
                return error.InvalidSample;
            }

            const elapsed: f64 = @floatFromInt(sample.elapsed.ns);
            const count: f64 = @floatFromInt(sample.count);
            range.minimum = @min(range.minimum, elapsed / count);
            range.maximum = @max(range.maximum, elapsed / count);
        }

        return range;
    }

    pub fn totalRepetitions(self: *const Result) error{ MissingSamples, Overflow }!u64 {
        if (self.samples.len == 0) {
            return error.MissingSamples;
        }

        var total: u64 = 0;
        for (self.samples) |sample| {
            total = try std.math.add(u64, total, sample.repetitions);
        }

        return total;
    }

    pub fn cloneEvents(allocator: Allocator, events: []const pmc.Event) ![]pmc.Event {
        const owned = try allocator.alloc(pmc.Event, events.len);
        errdefer allocator.free(owned);

        var completed: usize = 0;
        errdefer {
            for (owned[0..completed]) |event| {
                switch (event) {
                    .raw => |raw| allocator.free(raw.label),
                    else => {},
                }
            }
        }

        for (events, owned) |event, *destination| {
            destination.* = event;
            switch (event) {
                .raw => |raw| {
                    destination.raw.label = try allocator.dupe(u8, raw.label);
                },
                else => {},
            }
            completed += 1;
        }

        return owned;
    }

    pub fn freeEvents(allocator: Allocator, events: []const pmc.Event) void {
        for (events) |event| {
            switch (event) {
                .raw => |raw| allocator.free(raw.label),
                else => {},
            }
        }

        allocator.free(events);
    }
};

pub fn Case(comptime Self: type) type {
    return struct {
        prepare: ?*const fn (*Self, Allocator, u64) anyerror!void = null,
        run: *const fn (*Self, u64) void,
        validate: *const fn (*const Self) anyerror!void,
    };
}

pub const unit = struct {
    const testing = std.testing;

    fn eventOwnership(allocator: Allocator) !void {
        var first = [_]u8{ 'o', 'n', 'e' };
        var second = [_]u8{ 't', 'w', 'o' };
        const events: []const pmc.Event = &.{
            .cycles,
            .{ .raw = .{ .label = &first, .encoding = .{ .type = 4, .config = 1 } } },
            .{ .raw = .{ .label = &second, .encoding = .{ .type = 4, .config = 2 } } },
        };
        const owned = try Result.cloneEvents(allocator, events);
        defer Result.freeEvents(allocator, owned);

        first[0] = 'x';
        second[0] = 'x';
        try testing.expectEqualStrings("one", owned[1].raw.label);
        try testing.expectEqualStrings("two", owned[2].raw.label);
        try testing.expectEqual(@as(u64, 2), owned[2].raw.encoding.config);
    }

    fn measuredSample(elapsed_ns: u64, repetitions: u64, count: u64) Sample {
        return .{ .elapsed = .{ .ns = elapsed_ns }, .repetitions = repetitions, .count = count };
    }

    fn measuredResult(samples: []const Sample) Result {
        return .{
            .options = .{
                .size = 1,
                .seed = 0,
                .samples = samples.len,
                .sample_time = .{ .ns = 0 },
                .warmup_time = .{ .ns = 0 },
            },
            .samples = samples,
            .metrics = .{},
        };
    }

    test "owned event descriptors survive source mutation and partial allocation failure" {
        try testing.checkAllAllocationFailures(testing.allocator, eventOwnership, .{});
    }

    test "normalized range divides each sample by its own count" {
        const measured = measuredResult(&.{
            measuredSample(300, 1, 100),
            measuredSample(100, 1, 50),
            measuredSample(700, 1, 100),
        });

        const range = try measured.normalizedRange();
        try testing.expectEqual(@as(f64, 2), range.minimum);
        try testing.expectEqual(@as(f64, 7), range.maximum);
    }

    test "empty and zero-count results are rejected before calculation" {
        const empty = measuredResult(&.{});
        try testing.expectError(error.MissingSamples, empty.normalizedRange());
        try testing.expectError(error.MissingSamples, empty.totalRepetitions());

        const zero_count = measuredResult(&.{ measuredSample(10, 1, 5), measuredSample(10, 1, 0) });
        try testing.expectError(error.InvalidSample, zero_count.normalizedRange());
    }

    test "total repetitions are checked against overflow" {
        const measured = measuredResult(&.{ measuredSample(1, 3, 1), measuredSample(1, 4, 1) });
        try testing.expectEqual(@as(u64, 7), try measured.totalRepetitions());

        const overflow = measuredResult(&.{
            measuredSample(1, std.math.maxInt(u64), 1),
            measuredSample(1, 1, 1),
        });
        try testing.expectError(error.Overflow, overflow.totalRepetitions());
    }
};
