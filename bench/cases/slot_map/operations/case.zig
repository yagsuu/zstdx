const std = @import("std");

const bench = @import("bench");
const stdx = @import("stdx");

const Allocator = std.mem.Allocator;
const Map = stdx.collections.SlotMap(u64);
const Result = bench.Result;
const Writer = std.Io.Writer;

pub const Lookup = LookupCase(.live);
pub const StaleLookup = LookupCase(.stale);
pub const Iterate = IterationCase(.full);
pub const SparseIterate = IterationCase(.quarter);

const Metrics = bench.Metrics(.{
    .storage = stdx.metrics.Gauge("Slot bytes", u64).init(0),
});

const Handles = enum { live, stale };
const Occupancy = enum { full, quarter };

const Dataset = struct {
    slots: []Map.Slot,
    handles: []Map.Handle,
    map: Map.Bounded,
    expected_sum: u64,

    fn init(allocator: Allocator, size: usize, seed: u64) !Dataset {
        const slots = try allocator.alloc(Map.Slot, size);
        errdefer allocator.free(slots);

        const handles = try allocator.alloc(Map.Handle, size);
        errdefer allocator.free(handles);

        var map = Map.Bounded.init(slots);
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();

        var expected_sum: u64 = 0;
        for (handles) |*handle| {
            const value = random.int(u64);
            handle.* = try map.insert(value);
            expected_sum +%= value;
        }

        random.shuffle(Map.Handle, handles);

        return .{
            .slots = slots,
            .handles = handles,
            .map = map,
            .expected_sum = expected_sum,
        };
    }

    fn deinit(self: *Dataset, allocator: Allocator) void {
        allocator.free(self.handles);
        allocator.free(self.slots);
        self.* = undefined;
    }

    fn initMetrics(self: *const Dataset) !Metrics {
        var metrics = Metrics.init();
        metrics.metrics.storage.set(try std.math.mul(u64, self.slots.len, @sizeOf(Map.Slot)));

        return metrics;
    }
};

const Report = struct {
    const Table = bench.Table(.{
        .size = .{ .label = "Size", .alignment = .right },
        .samples = .{ .label = "Samples", .alignment = .right },
        .minimum = .{ .label = "Min ns/operation", .alignment = .right },
        .maximum = .{ .label = "Max ns/operation", .alignment = .right },
        .storage = .{ .label = "Slot bytes", .alignment = .right },
    });

    fn write(result: *const Result, writer: *Writer) !void {
        const range = try result.normalizedRange();
        const storage = try Metrics.gauge(&result.metrics, .storage);

        var size_text: bench.IntegerBuffer(usize) = undefined;
        var samples_text: bench.IntegerBuffer(usize) = undefined;
        var minimum_text: bench.DecimalBuffer(3) = undefined;
        var maximum_text: bench.DecimalBuffer(3) = undefined;
        var storage_text: bench.IntegerBuffer(u64) = undefined;

        try Table.write(writer, &.{.{
            .size = try std.fmt.bufPrint(&size_text, "{d}", .{result.options.size}),
            .samples = try std.fmt.bufPrint(&samples_text, "{d}", .{result.samples.len}),
            .minimum = try std.fmt.bufPrint(&minimum_text, "{d:.3}", .{range.minimum}),
            .maximum = try std.fmt.bufPrint(&maximum_text, "{d:.3}", .{range.maximum}),
            .storage = try std.fmt.bufPrint(&storage_text, "{d}", .{storage}),
        }});
    }
};

fn LookupCase(comptime handles: Handles) type {
    return struct {
        dataset: Dataset,
        checksum: u64 = 0,
        metrics: Metrics,

        pub const label = "operation";

        const Self = @This();

        pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            var dataset = try Dataset.init(allocator, size, seed);
            errdefer dataset.deinit(allocator);

            if (handles == .stale) {
                for (dataset.handles) |handle| {
                    const value = dataset.map.remove(handle) orelse return error.InvalidHandle;
                    _ = try dataset.map.insert(value);
                }
            }

            return .{ .dataset = dataset, .metrics = try dataset.initMetrics() };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.dataset.deinit(allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) u64 {
            return self.dataset.handles.len;
        }

        pub fn case() bench.Case(Self) {
            return .{ .run = run, .validate = validate };
        }

        pub noinline fn run(self: *Self, repetitions: u64) void {
            var repetition: u64 = 0;
            while (repetition < repetitions) : (repetition += 1) {
                std.mem.doNotOptimizeAway(self.dataset.slots);
                std.mem.doNotOptimizeAway(self.dataset.handles);

                var sum: u64 = 0;
                for (self.dataset.handles) |handle| {
                    if (self.dataset.map.get(handle)) |value| {
                        sum +%= value.*;
                    }
                }

                self.checksum = sum;
                std.mem.doNotOptimizeAway(self.checksum);
            }
        }

        pub fn validate(self: *const Self) !void {
            self.dataset.map.assertValid();

            for (self.dataset.handles) |handle| {
                if (self.dataset.map.contains(handle) != (handles == .live)) {
                    return error.InvalidHandle;
                }
            }

            const expected: u64 = switch (handles) {
                .live => self.dataset.expected_sum,
                .stale => 0,
            };
            if (self.checksum != expected) {
                return error.InvalidChecksum;
            }
        }

        pub fn format(result: *const Result, writer: *Writer) !void {
            try Report.write(result, writer);
        }
    };
}

fn IterationCase(comptime occupancy: Occupancy) type {
    const stride: usize = switch (occupancy) {
        .full => 1,
        .quarter => 4,
    };

    return struct {
        dataset: Dataset,
        checksum: u64 = 0,
        metrics: Metrics,

        pub const label = "operation";

        const Self = @This();

        pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            var dataset = try Dataset.init(allocator, size, seed);
            errdefer dataset.deinit(allocator);

            for (dataset.handles, 0..) |handle, index| {
                if (index % stride != 0) {
                    dataset.expected_sum -%= dataset.map.remove(handle) orelse return error.InvalidHandle;
                }
            }

            return .{ .dataset = dataset, .metrics = try dataset.initMetrics() };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.dataset.deinit(allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) u64 {
            return self.dataset.map.len();
        }

        pub fn case() bench.Case(Self) {
            return .{ .run = run, .validate = validate };
        }

        pub noinline fn run(self: *Self, repetitions: u64) void {
            var repetition: u64 = 0;
            while (repetition < repetitions) : (repetition += 1) {
                std.mem.doNotOptimizeAway(self.dataset.slots);

                var sum: u64 = 0;
                var iterator = self.dataset.map.iterator();
                while (iterator.next()) |entry| {
                    sum +%= entry.value.*;
                }

                self.checksum = sum;
                std.mem.doNotOptimizeAway(self.checksum);
            }
        }

        pub fn validate(self: *const Self) !void {
            self.dataset.map.assertValid();

            if (self.checksum != self.dataset.expected_sum) {
                return error.InvalidChecksum;
            }
        }

        pub fn format(result: *const Result, writer: *Writer) !void {
            try Report.write(result, writer);
        }
    };
}

pub const Churn = struct {
    dataset: Dataset,
    checksum: u64 = 0,
    metrics: Metrics,
    failure: ?Error = null,

    pub const label = "operation";

    const Error = error{ InvalidHandle, GenerationExhausted };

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
        return self.dataset.handles.len;
    }

    pub fn case() bench.Case(Self) {
        return .{ .run = run, .validate = validate };
    }

    pub noinline fn run(self: *Self, repetitions: u64) void {
        var repetition: u64 = 0;
        while (repetition < repetitions) : (repetition += 1) {
            std.mem.doNotOptimizeAway(self.dataset.slots);
            std.mem.doNotOptimizeAway(self.dataset.handles);

            var sum: u64 = 0;
            for (self.dataset.handles) |*handle| {
                const value = self.dataset.map.remove(handle.*) orelse {
                    self.failure = error.InvalidHandle;
                    return;
                };

                // A bounded map reports `Full` after a removal only when that slot retired.
                handle.* = self.dataset.map.insert(value) catch {
                    self.failure = error.GenerationExhausted;
                    return;
                };
                sum +%= value;
            }

            self.checksum = sum;
            std.mem.doNotOptimizeAway(self.checksum);
        }
    }

    pub fn validate(self: *const Self) !void {
        if (self.failure) |err| {
            return err;
        }

        self.dataset.map.assertValid();

        if (self.checksum != self.dataset.expected_sum) {
            return error.InvalidChecksum;
        }

        for (self.dataset.handles) |handle| {
            if (!self.dataset.map.contains(handle)) {
                return error.InvalidHandle;
            }
        }
    }

    pub fn format(result: *const Result, writer: *Writer) !void {
        try Report.write(result, writer);
    }
};

pub const Grow = struct {
    allocator: Allocator,
    map: Map.Unmanaged,
    values: []u64,
    handles: []Map.Handle,
    metrics: Metrics,
    failure: ?Allocator.Error = null,

    pub const label = "operation";

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        const metrics = Metrics.init();

        const values = try allocator.alloc(u64, size);
        errdefer allocator.free(values);

        const handles = try allocator.alloc(Map.Handle, size);
        errdefer allocator.free(handles);

        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (values) |*value| {
            value.* = random.int(u64);
        }

        return .{
            .allocator = allocator,
            .map = Map.Unmanaged.init(),
            .values = values,
            .handles = handles,
            .metrics = metrics,
        };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.map.deinit(allocator);
        allocator.free(self.handles);
        allocator.free(self.values);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.values.len;
    }

    pub fn case() bench.Case(Self) {
        return .{ .run = run, .validate = validate };
    }

    /// Each repetition frees the previous map, then rebuilds it through incremental insertion.
    pub noinline fn run(self: *Self, repetitions: u64) void {
        var repetition: u64 = 0;
        while (repetition < repetitions) : (repetition += 1) {
            self.map.deinit(self.allocator);
            self.map = Map.Unmanaged.init();
            std.mem.doNotOptimizeAway(self.values);

            for (self.values, self.handles) |value, *handle| {
                handle.* = self.map.insert(self.allocator, value) catch |err| {
                    self.failure = err;
                    return;
                };
            }

            std.mem.doNotOptimizeAway(&self.map);
        }

        // The allocation already holds this many bytes, so the product cannot overflow.
        self.metrics.metrics.storage.set(self.map.capacity() * @sizeOf(Map.Slot));
    }

    pub fn validate(self: *const Self) !void {
        if (self.failure) |err| {
            return err;
        }

        if (self.map.len() != self.values.len) {
            return error.InvalidContent;
        }

        self.map.assertValid();

        for (self.handles, self.values) |handle, expected| {
            const value = self.map.get(handle) orelse return error.InvalidHandle;
            if (value.* != expected) {
                return error.InvalidContent;
            }
        }
    }

    pub fn format(result: *const Result, writer: *Writer) !void {
        try Report.write(result, writer);
    }
};
