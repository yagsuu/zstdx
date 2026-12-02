const std = @import("std");

const bench = @import("bench");
const stdx = @import("stdx");

const Allocator = std.mem.Allocator;
const List = stdx.collections.List.Bounded(u64);
const Result = bench.Result;
const Writer = std.Io.Writer;

pub const Iterate = struct {
    values: []u64,
    expected_sum: u64,
    list: List,
    checksum: u64 = 0,
    metrics: Metrics,

    pub const label = "element";

    const Metrics = bench.Metrics(.{
        .storage = stdx.metrics.Gauge("Container storage", u64).init(0),
    });
    const Table = bench.Table(.{
        .size = .{ .label = "Size", .alignment = .right },
        .samples = .{ .label = "Samples", .alignment = .right },
        .repetitions = .{ .label = "Total reps", .alignment = .right },
        .minimum = .{ .label = "Min ns/element", .alignment = .right },
        .maximum = .{ .label = "Max ns/element", .alignment = .right },
        .storage = .{ .label = "Storage bytes", .alignment = .right },
    });
    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        var metrics = Metrics.init();

        const values = try allocator.alloc(u64, size);
        errdefer allocator.free(values);

        const buffer = try allocator.alloc(u64, size);
        errdefer allocator.free(buffer);

        var list = List.wrap(buffer);
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var expected_sum: u64 = 0;
        for (values) |*value| {
            value.* = random.int(u64);
            expected_sum +%= value.*;
            list.appendAssumeCapacity(value.*);
        }

        metrics.metrics.storage.set(try std.math.mul(u64, size, @sizeOf(u64)));

        return .{
            .values = values,
            .expected_sum = expected_sum,
            .list = list,
            .metrics = metrics,
        };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        allocator.free(self.list.buffer);
        allocator.free(self.values);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.values.len;
    }

    pub fn case() bench.Case(Self) {
        return .{ .run = run, .validate = validate };
    }

    pub noinline fn run(self: *Self, repetitions: u64) void {
        var repetition: u64 = 0;
        while (repetition < repetitions) : (repetition += 1) {
            std.mem.doNotOptimizeAway(self.values);
            std.mem.doNotOptimizeAway(self.list.slice());

            var sum: u64 = 0;
            for (self.list.slice()) |value| {
                sum +%= value;
            }

            self.checksum = sum;
            std.mem.doNotOptimizeAway(self.checksum);
        }
    }

    pub fn validate(self: *const Self) !void {
        if (!std.mem.eql(u64, self.list.slice(), self.values)) {
            return error.InvalidContent;
        }

        if (self.checksum != self.expected_sum) {
            return error.InvalidChecksum;
        }
    }

    pub fn format(result: *const Result, writer: *Writer) !void {
        const range = try result.normalizedRange();
        const repetitions = try result.totalRepetitions();
        const storage = try Metrics.gauge(&result.metrics, .storage);

        var size_text: bench.IntegerBuffer(usize) = undefined;
        var samples_text: bench.IntegerBuffer(usize) = undefined;
        var repetitions_text: bench.IntegerBuffer(u64) = undefined;
        var minimum_text: bench.DecimalBuffer(3) = undefined;
        var maximum_text: bench.DecimalBuffer(3) = undefined;
        var storage_text: bench.IntegerBuffer(u64) = undefined;

        try Table.write(writer, &.{.{
            .size = try std.fmt.bufPrint(&size_text, "{d}", .{result.options.size}),
            .samples = try std.fmt.bufPrint(&samples_text, "{d}", .{result.samples.len}),
            .repetitions = try std.fmt.bufPrint(&repetitions_text, "{d}", .{repetitions}),
            .minimum = try std.fmt.bufPrint(&minimum_text, "{d:.3}", .{range.minimum}),
            .maximum = try std.fmt.bufPrint(&maximum_text, "{d:.3}", .{range.maximum}),
            .storage = try std.fmt.bufPrint(&storage_text, "{d}", .{storage}),
        }});
    }
};
