const std = @import("std");

const bench = @import("bench");
const stdx = @import("stdx");

pub const description = "Dense/sparse integer membership workloads";

const sizes = &.{ 16, 1024, 65536 };

pub const workloads = .{
    .lookup_hit = bench.Workload.init(LookupHit, .{
        .version = 2,
        .sizes = sizes,
        .description = "Find shuffled live IDs at one-quarter universe occupancy.",
    }),
    .lookup_miss = bench.Workload.init(LookupMiss, .{
        .version = 2,
        .sizes = sizes,
        .description = "Reject shuffled absent IDs inside the universe.",
    }),
    .duplicate = bench.Workload.init(Duplicate, .{
        .version = 2,
        .sizes = sizes,
        .description = "Insert shuffled existing IDs into a full bounded dense buffer.",
    }),
    .iterate = bench.Workload.init(Iterate, .{
        .version = 2,
        .sizes = sizes,
        .description = "Sum the contiguous live prefix at one-quarter universe occupancy.",
    }),
    .churn = bench.Workload.init(Churn, .{
        .version = 2,
        .sizes = sizes,
        .description = "Swap-remove and reinsert each shuffled ID without allocation.",
    }),
    .refill = bench.Workload.init(Refill, .{
        .version = 2,
        .sizes = sizes,
        .description = "Clear and repopulate the bounded set while reusing both buffers.",
    }),
    .initialize = bench.Workload.init(Initialize, .{
        .version = 2,
        .sizes = sizes,
        .description = "Allocate and initialize the fixed sparse universe without dense storage; " ++
            "time is per universe entry.",
    }),
};

const Allocator = std.mem.Allocator;
const Set = stdx.collections.SparseSet(u32);

const LookupHit = LookupCase(.hit);
const LookupMiss = LookupCase(.miss);

const Lookup = enum { hit, miss };

const Metrics = struct {
    storage_bytes: u64,
    universe: u64,
};

const Dataset = struct {
    values: []u32,
    dense: []u32,
    sparse: []u32,
    set: Set.Bounded,
    expected_sum: u64,

    const Self = @This();

    fn init(allocator: Allocator, size: usize, seed: u64) !Self {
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

        const self: Self = .{
            .values = values,
            .dense = dense,
            .sparse = sparse,
            .set = set,
            .expected_sum = expected_sum,
        };

        self.assertValid();
        return self;
    }

    fn deinit(self: *Self, allocator: Allocator) void {
        self.assertValid();
        allocator.free(self.sparse);
        allocator.free(self.dense);
        allocator.free(self.values);
        self.* = undefined;
    }

    fn assertValid(self: *const Self) void {
        std.debug.assert(self.values.len == self.dense.len);
        std.debug.assert(self.set.universeSize() == self.sparse.len);
        std.debug.assert(self.set.len() <= self.dense.len);
        std.debug.assert(self.sparse.len == self.values.len * 4);
    }

    fn validate(self: *const Self) !void {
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

    fn metrics(self: *const Self) Metrics {
        const storage_bytes = (self.dense.len + self.sparse.len) * @sizeOf(u32);
        return .{ .storage_bytes = storage_bytes, .universe = self.set.universeSize() };
    }
};

fn LookupCase(comptime lookup: Lookup) type {
    return struct {
        dataset: Dataset,
        hits: u64 = 0,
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

            return .{ .dataset = dataset };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.dataset.deinit(allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) u64 {
            return self.dataset.values.len;
        }

        pub fn run(self: *Self) !void {
            var hits: u64 = 0;
            for (self.dataset.values) |id| {
                hits += @intFromBool(self.dataset.set.contains(id));
            }

            self.hits = hits;
            std.mem.doNotOptimizeAway(self.hits);
        }

        pub fn validate(self: *const Self) !void {
            const expected: u64 = switch (lookup) {
                .hit => self.dataset.values.len,
                .miss => 0,
            };

            if (self.hits != expected) {
                return error.InvalidMembership;
            }

            if (self.dataset.set.len() != self.dataset.values.len) {
                return error.InvalidMembership;
            }

            self.dataset.set.assertValid();

            for (self.dataset.values) |id| {
                if (self.dataset.set.contains(id) != (lookup == .hit)) {
                    return error.InvalidMembership;
                }
            }

            self.dataset.assertValid();
        }

        pub fn metrics(self: *const Self) Metrics {
            return self.dataset.metrics();
        }
    };
}

const Duplicate = struct {
    dataset: Dataset,
    added: u64 = 0,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        return .{ .dataset = try Dataset.init(allocator, size, seed) };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.dataset.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.dataset.values.len;
    }

    pub fn run(self: *Self) !void {
        var added: u64 = 0;
        for (self.dataset.values) |id| {
            added += @intFromBool(try self.dataset.set.insert(id));
        }

        self.added = added;
        std.mem.doNotOptimizeAway(self.added);
    }

    pub fn validate(self: *const Self) !void {
        if (self.added != 0) {
            return error.InvalidInsertion;
        }

        try self.dataset.validate();

        self.dataset.assertValid();
    }

    pub fn metrics(self: *const Self) Metrics {
        return self.dataset.metrics();
    }
};

const Iterate = struct {
    dataset: Dataset,
    checksum: u64 = 0,
    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        return .{ .dataset = try Dataset.init(allocator, size, seed) };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.dataset.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.dataset.values.len;
    }

    pub fn run(self: *Self) !void {
        var sum: u64 = 0;
        for (self.dataset.set.slice()) |id| {
            sum += id;
        }

        self.checksum = sum;
        std.mem.doNotOptimizeAway(self.checksum);
    }

    pub fn validate(self: *const Self) !void {
        if (self.checksum != self.dataset.expected_sum) {
            return error.InvalidChecksum;
        }

        try self.dataset.validate();

        self.dataset.assertValid();
    }

    pub fn metrics(self: *const Self) Metrics {
        return self.dataset.metrics();
    }
};

const Churn = struct {
    dataset: Dataset,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        return .{ .dataset = try Dataset.init(allocator, size, seed) };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.dataset.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.dataset.values.len;
    }

    pub fn run(self: *Self) !void {
        for (self.dataset.values) |id| {
            if (!self.dataset.set.remove(id)) {
                return error.InvalidMembership;
            }

            if (!try self.dataset.set.insert(id)) {
                return error.InvalidMembership;
            }
        }
    }

    pub fn validate(self: *const Self) !void {
        try self.dataset.validate();

        self.dataset.assertValid();
    }

    pub fn metrics(self: *const Self) Metrics {
        return self.dataset.metrics();
    }
};

const Refill = struct {
    dataset: Dataset,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        return .{ .dataset = try Dataset.init(allocator, size, seed) };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.dataset.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.dataset.values.len;
    }

    pub fn run(self: *Self) !void {
        self.dataset.set.clearRetainingCapacity();

        for (self.dataset.values) |id| {
            if (!try self.dataset.set.insert(id)) {
                return error.InvalidInsertion;
            }
        }
    }

    pub fn validate(self: *const Self) !void {
        try self.dataset.validate();

        self.dataset.assertValid();
    }

    pub fn metrics(self: *const Self) Metrics {
        return self.dataset.metrics();
    }
};

const Initialize = struct {
    allocator: Allocator,
    universe: usize,
    set: ?Set.Unmanaged,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, _: u64) !Self {
        const universe = try std.math.mul(usize, size, 4);

        var set = try Set.Unmanaged.init(allocator, universe);
        errdefer set.deinit(allocator);

        const self: Self = .{
            .allocator = allocator,
            .universe = universe,
            .set = set,
        };

        self.assertValid();
        return self;
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.assertValid();
        if (self.set) |*set| {
            set.deinit(allocator);
        }

        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.universe;
    }

    pub fn run(self: *Self) !void {
        if (self.set) |*set| {
            set.deinit(self.allocator);
        }

        self.set = null;
        self.set = try Set.Unmanaged.init(self.allocator, self.universe);

        std.mem.doNotOptimizeAway(&self.set);
    }

    pub fn validate(self: *const Self) !void {
        const set = self.set orelse return error.InvalidContent;
        if (!set.isEmpty()) {
            return error.InvalidContent;
        }

        if (set.universeSize() != self.universe) {
            return error.InvalidContent;
        }

        if (set.capacity() != 0) {
            return error.InvalidContent;
        }

        set.assertValid();

        self.assertValid();
    }

    fn assertValid(self: *const Self) void {
        if (self.set) |set| {
            std.debug.assert(set.universeSize() == self.universe);
            std.debug.assert(set.capacity() == 0);
            std.debug.assert(set.isEmpty());
        }
    }

    pub fn metrics(self: *const Self) Metrics {
        const storage_bytes = if (self.set != null) self.universe * @sizeOf(u32) else 0;
        return .{ .storage_bytes = storage_bytes, .universe = self.universe };
    }
};

test {
    _ = unit;
}

pub const unit = struct {
    fn initializeWithFailures(allocator: Allocator) !void {
        var workload = try Initialize.init(allocator, 16, 42);
        defer workload.deinit(allocator);

        try workload.run();
        try workload.validate();
    }

    test "initialization allocation failures release owned state after teardown" {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, initializeWithFailures, .{});
    }
};
