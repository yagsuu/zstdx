const std = @import("std");

const bench = @import("bench");
const stdx = @import("stdx");

pub const description = "List workloads";

const sizes = &.{ 16, 1024, 65536 };

pub const workloads = .{
    .append_reserved = bench.Workload.init(AppendReserved, .{
        .version = 5,
        .sizes = sizes,
        .description = "Append deterministic u64 values one at a time into an exactly reserved list.",
    }),
    .iterate = bench.Workload.init(Iterate, .{
        .version = 4,
        .sizes = sizes,
        .description = "Iterate over deterministic u64 values in a prefilled list and compute their wrapping sum.",
    }),
};

const Allocator = std.mem.Allocator;
const List = stdx.collections.List.Bounded(u64);

const AppendReserved = struct {
    values: []u64,
    list: List,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        const values = try allocator.alloc(u64, size);
        errdefer allocator.free(values);

        const buffer = try allocator.alloc(u64, size);
        errdefer allocator.free(buffer);

        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();

        for (values) |*value| {
            value.* = random.int(u64);
        }

        const self: Self = .{
            .values = values,
            .list = List.wrap(buffer),
        };

        self.assertValid();
        return self;
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.assertValid();
        allocator.free(self.list.buffer);
        allocator.free(self.values);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.values.len;
    }

    pub fn run(self: *Self) !void {
        self.list.clearRetainingCapacity();

        for (self.values) |value| {
            try self.list.append(value);
        }

        std.mem.doNotOptimizeAway(self.list.slice());
    }

    pub fn validate(self: *const Self) !void {
        if (!std.mem.eql(u64, self.list.slice(), self.values)) {
            return error.InvalidContent;
        }

        self.assertValid();
    }

    fn assertValid(self: *const Self) void {
        std.debug.assert(self.list.buffer.len == self.values.len);
        std.debug.assert(self.list.slice().len <= self.list.buffer.len);
    }

    pub fn metrics(self: *const Self) struct { storage_bytes: u64 } {
        return .{ .storage_bytes = self.list.buffer.len * @sizeOf(u64) };
    }
};

const Iterate = struct {
    values: []u64,
    expected_sum: u64,
    list: List,
    checksum: u64 = 0,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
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

        const self: Self = .{
            .values = values,
            .expected_sum = expected_sum,
            .list = list,
        };

        self.assertValid();
        return self;
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.assertValid();
        allocator.free(self.list.buffer);
        allocator.free(self.values);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.values.len;
    }

    pub fn run(self: *Self) !void {
        var sum: u64 = 0;
        for (self.list.slice()) |value| {
            sum +%= value;
        }

        self.checksum = sum;
        std.mem.doNotOptimizeAway(self.checksum);
    }

    pub fn validate(self: *const Self) !void {
        if (!std.mem.eql(u64, self.list.slice(), self.values)) {
            return error.InvalidContent;
        }

        if (self.checksum != self.expected_sum) {
            return error.InvalidChecksum;
        }

        self.assertValid();
    }

    fn assertValid(self: *const Self) void {
        std.debug.assert(self.list.buffer.len == self.values.len);
        std.debug.assert(self.list.slice().len == self.list.buffer.len);
    }

    pub fn metrics(self: *const Self) struct { storage_bytes: u64 } {
        return .{ .storage_bytes = self.list.buffer.len * @sizeOf(u64) };
    }
};
