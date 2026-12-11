const std = @import("std");

const bench = @import("bench");
const stdx = @import("stdx");

pub const description = "Counter workloads";

pub const workloads = .{
    .add = bench.Workload.init(Counter, .{
        .version = 6,
        .sizes = &.{ 16, 1024, 65536 },
        .description = "Add deterministic u16-range amounts to a stdx u64 counter.",
    }),
};

const Allocator = std.mem.Allocator;

const Counter = struct {
    values: []u64,
    expected_count: u64,
    recorder: Recorder,

    const Recorder = stdx.metrics.Counter("Count", u64);

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        const values = try allocator.alloc(u64, size);
        errdefer allocator.free(values);

        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var expected_count: u64 = 0;
        for (values) |*value| {
            value.* = random.int(u16);
            expected_count = try std.math.add(u64, expected_count, value.*);
        }

        const self: Self = .{
            .values = values,
            .expected_count = expected_count,
            .recorder = Recorder.init(),
        };

        self.assertValid();
        return self;
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.assertValid();
        allocator.free(self.values);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.values.len;
    }

    pub fn run(self: *Self) !void {
        self.recorder.reset();

        for (self.values) |value| {
            try self.recorder.add(value);
        }

        std.mem.doNotOptimizeAway(self.recorder.value());
    }

    pub fn validate(self: *const Self) !void {
        if (self.recorder.value() != self.expected_count) {
            return error.InvalidCount;
        }

        self.assertValid();
    }

    fn assertValid(self: *const Self) void {
        std.debug.assert(self.expected_count <= @as(u128, self.values.len) * std.math.maxInt(u16));
        std.debug.assert(self.recorder.value() <= self.expected_count);
    }
};
