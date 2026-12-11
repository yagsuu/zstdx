const std = @import("std");

const bench = @import("bench");
const stdx = @import("stdx");

pub const description = "Direct-slot generational handle workloads";

const sizes = &.{ 16, 1024, 65536 };

pub const workloads = .{
    .lookup = bench.Workload.init(Lookup, .{
        .version = 2,
        .sizes = sizes,
        .description = "Resolve shuffled live handles and sum their u64 values.",
    }),
    .stale_lookup = bench.Workload.init(StaleLookup, .{
        .version = 2,
        .sizes = sizes,
        .description = "Reject shuffled stale handles after their slots have been reused.",
    }),
    .iterate = bench.Workload.init(Iterate, .{
        .version = 2,
        .sizes = sizes,
        .description = "Iterate fully occupied direct slots and sum their u64 values.",
    }),
    .sparse_iterate = bench.Workload.init(SparseIterate, .{
        .version = 2,
        .sizes = sizes,
        .description = "Iterate slots at one-quarter occupancy with deterministic scattered vacancies.",
    }),
    .churn = bench.Workload.init(Churn, .{
        .version = 2,
        .sizes = sizes,
        .description = "Remove and reinsert each value through shuffled handles without allocation.",
    }),
    .grow = bench.Workload.init(Grow, .{
        .version = 4,
        .sizes = sizes,
        .description = "Rebuild unmanaged maps through incremental insertion; retain the final map for validation.",
    }),
};

const Allocator = std.mem.Allocator;
const Map = stdx.collections.SlotMap(u64);

const Lookup = LookupCase(.live);
const StaleLookup = LookupCase(.stale);
const Iterate = IterationCase(.full);
const SparseIterate = IterationCase(.quarter);

const Handles = enum { live, stale };
const Occupancy = enum { full, quarter };

const Dataset = struct {
    slots: []Map.Slot,
    handles: []Map.Handle,
    map: Map.Bounded,
    expected_sum: u64,

    const Self = @This();

    fn init(allocator: Allocator, size: usize, seed: u64) !Self {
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

        const self: Self = .{
            .slots = slots,
            .handles = handles,
            .map = map,
            .expected_sum = expected_sum,
        };

        self.assertValid();
        return self;
    }

    fn deinit(self: *Self, allocator: Allocator) void {
        self.assertValid();
        allocator.free(self.handles);
        allocator.free(self.slots);
        self.* = undefined;
    }

    fn assertValid(self: *const Self) void {
        std.debug.assert(self.slots.len == self.handles.len);
        std.debug.assert(self.map.capacity() == self.slots.len);
        std.debug.assert(self.map.len() <= self.handles.len);
    }
};

fn LookupCase(comptime handles: Handles) type {
    return struct {
        dataset: Dataset,
        checksum: u64 = 0,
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

            return .{ .dataset = dataset };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.assertValid();
            self.dataset.deinit(allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) u64 {
            return self.dataset.handles.len;
        }

        pub fn run(self: *Self) !void {
            var sum: u64 = 0;
            for (self.dataset.handles) |handle| {
                if (self.dataset.map.get(handle)) |value| {
                    sum +%= value.*;
                }
            }

            self.checksum = sum;
            std.mem.doNotOptimizeAway(self.checksum);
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

            self.assertValid();
        }

        fn assertValid(self: *const Self) void {
            self.dataset.assertValid();
            std.debug.assert(self.dataset.map.len() == self.dataset.handles.len);
        }

        pub fn metrics(self: *const Self) struct { storage_bytes: u64 } {
            return .{ .storage_bytes = self.dataset.slots.len * @sizeOf(Map.Slot) };
        }
    };
}

fn IterationCase(comptime occupancy: Occupancy) type {
    return struct {
        dataset: Dataset,
        checksum: u64 = 0,
        const stride: usize = switch (occupancy) {
            .full => 1,
            .quarter => 4,
        };

        const Self = @This();

        pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            var dataset = try Dataset.init(allocator, size, seed);
            errdefer dataset.deinit(allocator);

            for (dataset.handles, 0..) |handle, index| {
                if (index % stride != 0) {
                    dataset.expected_sum -%= dataset.map.remove(handle) orelse return error.InvalidHandle;
                }
            }

            return .{ .dataset = dataset };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.assertValid();
            self.dataset.deinit(allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) u64 {
            return self.dataset.map.len();
        }

        pub fn run(self: *Self) !void {
            var sum: u64 = 0;
            var iterator = self.dataset.map.iterator();
            while (iterator.next()) |entry| {
                sum +%= entry.value.*;
            }

            self.checksum = sum;
            std.mem.doNotOptimizeAway(self.checksum);
        }

        pub fn validate(self: *const Self) !void {
            self.dataset.map.assertValid();

            if (self.checksum != self.dataset.expected_sum) {
                return error.InvalidChecksum;
            }

            self.assertValid();
        }

        fn assertValid(self: *const Self) void {
            self.dataset.assertValid();
            // Setup keeps every `stride`-th handle live.
            const live = std.math.divCeil(usize, self.dataset.handles.len, stride) catch unreachable;
            std.debug.assert(self.dataset.map.len() == live);
        }

        pub fn metrics(self: *const Self) struct { storage_bytes: u64 } {
            return .{ .storage_bytes = self.dataset.slots.len * @sizeOf(Map.Slot) };
        }
    };
}

const Churn = struct {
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
        return self.dataset.handles.len;
    }

    pub fn run(self: *Self) !void {
        var sum: u64 = 0;
        for (self.dataset.handles) |*handle| {
            const value = self.dataset.map.remove(handle.*) orelse return error.InvalidHandle;

            // A bounded map reports `Full` after a removal only when that slot retired.
            handle.* = self.dataset.map.insert(value) catch return error.GenerationExhausted;

            sum +%= value;
        }

        self.checksum = sum;
        std.mem.doNotOptimizeAway(self.checksum);
    }

    pub fn validate(self: *const Self) !void {
        self.dataset.map.assertValid();

        if (self.checksum != self.dataset.expected_sum) {
            return error.InvalidChecksum;
        }

        for (self.dataset.handles) |handle| {
            if (!self.dataset.map.contains(handle)) {
                return error.InvalidHandle;
            }
        }

        self.dataset.assertValid();
    }

    pub fn metrics(self: *const Self) struct { storage_bytes: u64 } {
        return .{ .storage_bytes = self.dataset.slots.len * @sizeOf(Map.Slot) };
    }
};

const Grow = struct {
    allocator: Allocator,
    map: Map.Unmanaged,
    values: []u64,
    handles: []Map.Handle,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        const values = try allocator.alloc(u64, size);
        errdefer allocator.free(values);

        const handles = try allocator.alloc(Map.Handle, size);
        errdefer allocator.free(handles);

        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (values) |*value| {
            value.* = random.int(u64);
        }

        const self: Self = .{
            .allocator = allocator,
            .map = .init(),
            .values = values,
            .handles = handles,
        };

        self.assertValid();
        return self;
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.assertValid();
        self.map.deinit(allocator);
        allocator.free(self.handles);
        allocator.free(self.values);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.values.len;
    }

    pub fn run(self: *Self) !void {
        self.map.deinit(self.allocator);
        self.map = Map.Unmanaged.init();

        for (self.values, self.handles) |value, *handle| {
            handle.* = try self.map.insert(self.allocator, value);
        }

        std.mem.doNotOptimizeAway(&self.map);
    }

    pub fn validate(self: *const Self) !void {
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

        self.assertValid();
    }

    fn assertValid(self: *const Self) void {
        std.debug.assert(self.values.len == self.handles.len);
        std.debug.assert(self.map.len() <= self.map.capacity());
        std.debug.assert(self.map.len() <= self.values.len);
    }

    pub fn metrics(self: *const Self) struct { storage_bytes: u64 } {
        return .{ .storage_bytes = self.map.capacity() * @sizeOf(Map.Slot) };
    }
};

test {
    _ = unit;
}

pub const unit = struct {
    fn growWithFailures(allocator: Allocator) !void {
        var workload = try Grow.init(allocator, 32, 42);
        defer workload.deinit(allocator);

        try workload.run();
        try workload.validate();
    }

    test "growth allocation failures release partial storage" {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, growWithFailures, .{});
    }
};
