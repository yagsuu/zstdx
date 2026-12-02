const std = @import("std");

const bench = @import("bench");
const stdx = @import("stdx");

const Allocator = std.mem.Allocator;
const Result = bench.Result;
const Writer = std.Io.Writer;

pub const Counter = struct {
    values: []u64,
    expected_count: u64,
    recorder: Recorder,
    metrics: Metrics,
    failure: ?Recorder.Error = null,

    pub const label = "addition";

    const Recorder = stdx.metrics.Counter("Count", u64);
    const Metrics = bench.Metrics(.{});
    const Table = bench.Table(.{
        .size = .{ .label = "Size", .alignment = .right },
        .samples = .{ .label = "Samples", .alignment = .right },
        .repetitions = .{ .label = "Total reps", .alignment = .right },
        .minimum = .{ .label = "Min ns/addition", .alignment = .right },
        .maximum = .{ .label = "Max ns/addition", .alignment = .right },
    });
    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        const metrics = Metrics.init();

        const values = try allocator.alloc(u64, size);
        errdefer allocator.free(values);

        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var expected_count: u64 = 0;
        for (values) |*value| {
            value.* = random.int(u16);
            expected_count = try std.math.add(u64, expected_count, value.*);
        }

        return .{
            .values = values,
            .expected_count = expected_count,
            .recorder = Recorder.init(),
            .metrics = metrics,
        };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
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
            self.recorder.reset();
            std.mem.doNotOptimizeAway(self.values);

            for (self.values) |value| {
                self.recorder.add(value) catch |err| {
                    self.failure = err;
                    return;
                };
            }

            std.mem.doNotOptimizeAway(self.recorder.value());
        }
    }

    pub fn validate(self: *const Self) !void {
        if (self.failure) |err| {
            return err;
        }

        if (self.recorder.value() != self.expected_count) {
            return error.InvalidCount;
        }
    }

    pub fn format(result: *const Result, writer: *Writer) !void {
        const range = try result.normalizedRange();
        const repetitions = try result.totalRepetitions();

        var size_text: bench.IntegerBuffer(usize) = undefined;
        var samples_text: bench.IntegerBuffer(usize) = undefined;
        var repetitions_text: bench.IntegerBuffer(u64) = undefined;
        var minimum_text: bench.DecimalBuffer(3) = undefined;
        var maximum_text: bench.DecimalBuffer(3) = undefined;

        try Table.write(writer, &.{.{
            .size = try std.fmt.bufPrint(&size_text, "{d}", .{result.options.size}),
            .samples = try std.fmt.bufPrint(&samples_text, "{d}", .{result.samples.len}),
            .repetitions = try std.fmt.bufPrint(&repetitions_text, "{d}", .{repetitions}),
            .minimum = try std.fmt.bufPrint(&minimum_text, "{d:.3}", .{range.minimum}),
            .maximum = try std.fmt.bufPrint(&maximum_text, "{d:.3}", .{range.maximum}),
        }});
    }
};
