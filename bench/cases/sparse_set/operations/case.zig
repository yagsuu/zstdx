const std = @import("std");

const bench = @import("bench");
const stdx = @import("stdx");

const Allocator = std.mem.Allocator;
const Result = bench.Result;
const Set = stdx.collections.SparseSet(u32);
const Writer = std.Io.Writer;

pub const LookupHit = LookupCase(.hit);
pub const LookupMiss = LookupCase(.miss);

const Metrics = bench.Metrics(.{
    .storage = stdx.metrics.Gauge("Buffer bytes", u64).init(0),
    .universe = stdx.metrics.Gauge("Universe size", u64).init(0),
});

const Lookup = enum { hit, miss };
const InsertError = error{ OutOfBounds, Full };

const Dataset = struct {
    values: []u32,
    dense: []u32,
    sparse: []u32,
    set: Set.Bounded,
    expected_sum: u64,

    fn init(allocator: Allocator, size: usize, seed: u64) !Dataset {
        const universe = try std.math.mul(usize, size, 4);
        if (universe != 0 and universe - 1 > std.math.maxInt(u32)) {
            return error.OutOfBounds;
        }

        const values = try allocator.alloc(u32, size);
        errdefer allocator.free(values);

        const dense = try allocator.alloc(u32, size);
        errdefer allocator.free(dense);

        const sparse = try allocator.alloc(u32, universe);
        errdefer allocator.free(sparse);

        var set = Set.Bounded.init(dense, sparse);
        var expected_sum: u64 = 0;
        for (values, 0..) |*value, index| {
            value.* = @intCast(index * 2);
            _ = try set.insert(value.*);
            expected_sum += value.*;
        }

        var prng = std.Random.DefaultPrng.init(seed);
        prng.random().shuffle(u32, values);

        return .{
            .values = values,
            .dense = dense,
            .sparse = sparse,
            .set = set,
            .expected_sum = expected_sum,
        };
    }

    fn deinit(self: *Dataset, allocator: Allocator) void {
        allocator.free(self.sparse);
        allocator.free(self.dense);
        allocator.free(self.values);
        self.* = undefined;
    }

    fn initMetrics(self: *const Dataset) !Metrics {
        return initSetMetrics(self.dense.len + self.sparse.len, self.set.universeSize());
    }

    fn validate(self: *const Dataset) !void {
        if (self.set.len() != self.values.len) {
            return error.InvalidContent;
        }

        self.set.assertValid();

        for (self.values) |id| {
            if (!self.set.contains(id)) {
                return error.InvalidMembership;
            }
        }
    }
};

fn initSetMetrics(buffer_items: usize, universe: usize) !Metrics {
    var metrics = Metrics.init();
    metrics.metrics.storage.set(try std.math.mul(u64, buffer_items, @sizeOf(u32)));
    metrics.metrics.universe.set(universe);

    return metrics;
}

const Report = struct {
    const Table = bench.Table(.{
        .size = .{ .label = "Size", .alignment = .right },
        .universe = .{ .label = "Universe", .alignment = .right },
        .samples = .{ .label = "Samples", .alignment = .right },
        .minimum = .{ .label = "Min ns/operation", .alignment = .right },
        .maximum = .{ .label = "Max ns/operation", .alignment = .right },
        .storage = .{ .label = "Buffer bytes", .alignment = .right },
    });

    fn write(result: *const Result, writer: *Writer) !void {
        const range = try result.normalizedRange();
        const universe = try Metrics.gauge(&result.metrics, .universe);
        const storage = try Metrics.gauge(&result.metrics, .storage);

        var size_text: bench.IntegerBuffer(usize) = undefined;
        var universe_text: bench.IntegerBuffer(u64) = undefined;
        var samples_text: bench.IntegerBuffer(usize) = undefined;
        var minimum_text: bench.DecimalBuffer(3) = undefined;
        var maximum_text: bench.DecimalBuffer(3) = undefined;
        var storage_text: bench.IntegerBuffer(u64) = undefined;

        try Table.write(writer, &.{.{
            .size = try std.fmt.bufPrint(&size_text, "{d}", .{result.options.size}),
            .universe = try std.fmt.bufPrint(&universe_text, "{d}", .{universe}),
            .samples = try std.fmt.bufPrint(&samples_text, "{d}", .{result.samples.len}),
            .minimum = try std.fmt.bufPrint(&minimum_text, "{d:.3}", .{range.minimum}),
            .maximum = try std.fmt.bufPrint(&maximum_text, "{d:.3}", .{range.maximum}),
            .storage = try std.fmt.bufPrint(&storage_text, "{d}", .{storage}),
        }});
    }
};

fn LookupCase(comptime lookup: Lookup) type {
    return struct {
        dataset: Dataset,
        hits: u64 = 0,
        metrics: Metrics,

        pub const label = "operation";

        const Self = @This();

        pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            var dataset = try Dataset.init(allocator, size, seed);
            errdefer dataset.deinit(allocator);

            // Stored IDs are even, so each odd neighbor is absent and inside the universe.
            if (lookup == .miss) {
                for (dataset.values) |*id| {
                    id.* += 1;
                }
            }

            return .{ .dataset = dataset, .metrics = try dataset.initMetrics() };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.dataset.deinit(allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) u64 {
            return self.dataset.values.len;
        }

        pub fn case() bench.Case(Self) {
            return .{ .run = run, .validate = validate };
        }

        pub noinline fn run(self: *Self, repetitions: u64) void {
            var repetition: u64 = 0;
            while (repetition < repetitions) : (repetition += 1) {
                std.mem.doNotOptimizeAway(self.dataset.sparse);
                std.mem.doNotOptimizeAway(self.dataset.dense);
                std.mem.doNotOptimizeAway(self.dataset.values);

                var hits: u64 = 0;
                for (self.dataset.values) |id| {
                    hits += @intFromBool(self.dataset.set.contains(id));
                }

                self.hits = hits;
                std.mem.doNotOptimizeAway(self.hits);
            }
        }

        pub fn validate(self: *const Self) !void {
            const expected: u64 = switch (lookup) {
                .hit => self.dataset.values.len,
                .miss => 0,
            };
            if (self.hits != expected or self.dataset.set.len() != self.dataset.values.len) {
                return error.InvalidMembership;
            }

            self.dataset.set.assertValid();

            for (self.dataset.values) |id| {
                if (self.dataset.set.contains(id) != (lookup == .hit)) {
                    return error.InvalidMembership;
                }
            }
        }

        pub fn format(result: *const Result, writer: *Writer) !void {
            try Report.write(result, writer);
        }
    };
}

pub const Duplicate = struct {
    dataset: Dataset,
    added: u64 = 0,
    metrics: Metrics,
    failure: ?InsertError = null,

    pub const label = "operation";

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        var dataset = try Dataset.init(allocator, size, seed);
        errdefer dataset.deinit(allocator);

        return .{ .dataset = dataset, .metrics = try dataset.initMetrics() };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.dataset.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.dataset.values.len;
    }

    pub fn case() bench.Case(Self) {
        return .{ .run = run, .validate = validate };
    }

    pub noinline fn run(self: *Self, repetitions: u64) void {
        var repetition: u64 = 0;
        while (repetition < repetitions) : (repetition += 1) {
            std.mem.doNotOptimizeAway(&self.dataset.set);
            std.mem.doNotOptimizeAway(self.dataset.values);

            var added: u64 = 0;
            for (self.dataset.values) |id| {
                const inserted = self.dataset.set.insert(id) catch |err| {
                    self.failure = err;
                    return;
                };
                added += @intFromBool(inserted);
            }

            self.added = added;
            std.mem.doNotOptimizeAway(self.added);
        }
    }

    pub fn validate(self: *const Self) !void {
        if (self.failure) |err| {
            return err;
        }

        if (self.added != 0) {
            return error.InvalidInsertion;
        }

        try self.dataset.validate();
    }

    pub fn format(result: *const Result, writer: *Writer) !void {
        try Report.write(result, writer);
    }
};

pub const Iterate = struct {
    dataset: Dataset,
    checksum: u64 = 0,
    metrics: Metrics,

    pub const label = "operation";

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        var dataset = try Dataset.init(allocator, size, seed);
        errdefer dataset.deinit(allocator);

        return .{ .dataset = dataset, .metrics = try dataset.initMetrics() };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.dataset.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.dataset.values.len;
    }

    pub fn case() bench.Case(Self) {
        return .{ .run = run, .validate = validate };
    }

    pub noinline fn run(self: *Self, repetitions: u64) void {
        var repetition: u64 = 0;
        while (repetition < repetitions) : (repetition += 1) {
            std.mem.doNotOptimizeAway(self.dataset.set.slice());

            var sum: u64 = 0;
            for (self.dataset.set.slice()) |id| {
                sum += id;
            }

            self.checksum = sum;
            std.mem.doNotOptimizeAway(self.checksum);
        }
    }

    pub fn validate(self: *const Self) !void {
        if (self.checksum != self.dataset.expected_sum) {
            return error.InvalidChecksum;
        }

        try self.dataset.validate();
    }

    pub fn format(result: *const Result, writer: *Writer) !void {
        try Report.write(result, writer);
    }
};

pub const Churn = struct {
    dataset: Dataset,
    metrics: Metrics,
    failure: ?Error = null,

    pub const label = "operation";

    const Error = InsertError || error{InvalidMembership};
    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        var dataset = try Dataset.init(allocator, size, seed);
        errdefer dataset.deinit(allocator);

        return .{ .dataset = dataset, .metrics = try dataset.initMetrics() };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.dataset.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.dataset.values.len;
    }

    pub fn case() bench.Case(Self) {
        return .{ .run = run, .validate = validate };
    }

    pub noinline fn run(self: *Self, repetitions: u64) void {
        var repetition: u64 = 0;
        while (repetition < repetitions) : (repetition += 1) {
            std.mem.doNotOptimizeAway(&self.dataset.set);
            std.mem.doNotOptimizeAway(self.dataset.values);

            for (self.dataset.values) |id| {
                if (!self.dataset.set.remove(id)) {
                    self.failure = error.InvalidMembership;
                    return;
                }

                const inserted = self.dataset.set.insert(id) catch |err| {
                    self.failure = err;
                    return;
                };
                if (!inserted) {
                    self.failure = error.InvalidMembership;
                    return;
                }
            }
        }
    }

    pub fn validate(self: *const Self) !void {
        if (self.failure) |err| {
            return err;
        }

        try self.dataset.validate();
    }

    pub fn format(result: *const Result, writer: *Writer) !void {
        try Report.write(result, writer);
    }
};

pub const Refill = struct {
    dataset: Dataset,
    metrics: Metrics,
    failure: ?Error = null,

    pub const label = "operation";

    const Error = InsertError || error{InvalidInsertion};
    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        var dataset = try Dataset.init(allocator, size, seed);
        errdefer dataset.deinit(allocator);

        return .{ .dataset = dataset, .metrics = try dataset.initMetrics() };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.dataset.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.dataset.values.len;
    }

    pub fn case() bench.Case(Self) {
        return .{ .run = run, .validate = validate };
    }

    pub noinline fn run(self: *Self, repetitions: u64) void {
        var repetition: u64 = 0;
        while (repetition < repetitions) : (repetition += 1) {
            std.mem.doNotOptimizeAway(&self.dataset.set);
            std.mem.doNotOptimizeAway(self.dataset.values);
            self.dataset.set.clearRetainingCapacity();

            for (self.dataset.values) |id| {
                const inserted = self.dataset.set.insert(id) catch |err| {
                    self.failure = err;
                    return;
                };
                if (!inserted) {
                    self.failure = error.InvalidInsertion;
                    return;
                }
            }
        }
    }

    pub fn validate(self: *const Self) !void {
        if (self.failure) |err| {
            return err;
        }

        try self.dataset.validate();
    }

    pub fn format(result: *const Result, writer: *Writer) !void {
        try Report.write(result, writer);
    }
};

pub const Initialize = struct {
    allocator: Allocator,
    universe: usize,
    set: ?Set.Unmanaged,
    metrics: Metrics,
    failure: ?InitError = null,

    pub const label = "operation";

    const InitError = error{ OutOfBounds, OutOfMemory };
    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, _: u64) !Self {
        const universe = try std.math.mul(usize, size, 4);

        var set = try Set.Unmanaged.init(allocator, universe);
        errdefer set.deinit(allocator);

        return .{
            .allocator = allocator,
            .universe = universe,
            .set = set,
            .metrics = try initSetMetrics(universe, universe),
        };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        if (self.set) |*set| {
            set.deinit(allocator);
        }
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.universe;
    }

    pub fn case() bench.Case(Self) {
        return .{ .run = run, .validate = validate };
    }

    pub noinline fn run(self: *Self, repetitions: u64) void {
        var repetition: u64 = 0;
        while (repetition < repetitions) : (repetition += 1) {
            if (self.set) |*set| {
                set.deinit(self.allocator);
            }
            self.set = null;

            self.set = Set.Unmanaged.init(self.allocator, self.universe) catch |err| {
                self.failure = err;
                return;
            };
            std.mem.doNotOptimizeAway(&self.set);
        }
    }

    pub fn validate(self: *const Self) !void {
        if (self.failure) |err| {
            return err;
        }

        const set = self.set orelse return error.InvalidContent;
        if (!set.isEmpty() or set.universeSize() != self.universe or set.capacity() != 0) {
            return error.InvalidContent;
        }

        set.assertValid();
    }

    pub fn format(result: *const Result, writer: *Writer) !void {
        try Report.write(result, writer);
    }
};
