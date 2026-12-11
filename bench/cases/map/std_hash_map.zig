const std = @import("std");

const bench = @import("bench");
const stdx = @import("stdx");

const support = @import("support.zig");

const Allocator = std.mem.Allocator;
const Context = stdx.map.AutoContext(u64);
const Map = std.HashMapUnmanaged(u64, u64, Context, 80);
const Layout = support.Layout;

pub const Hit = Scenario(.hit, .members);
pub const Miss = Scenario(.miss, .members);
pub const Update = Scenario(.update, .members);
pub const Churn = Scenario(.churn, .members);
pub const Grow = Scenario(.grow, .members);
pub const Hit50 = Scenario(.hit, .{ .occupancy = 50 });
pub const Miss50 = Scenario(.miss, .{ .occupancy = 50 });
pub const Update50 = Scenario(.update, .{ .occupancy = 50 });
pub const Churn50 = Scenario(.churn, .{ .occupancy = 50 });
pub const Hit75 = Scenario(.hit, .{ .occupancy = 75 });
pub const Miss75 = Scenario(.miss, .{ .occupancy = 75 });
pub const Update75 = Scenario(.update, .{ .occupancy = 75 });
pub const Churn75 = Scenario(.churn, .{ .occupancy = 75 });
pub const ChurnDistinct50 = Scenario(.churn_distinct, .{ .occupancy = 50 });
pub const ChurnDistinct75 = Scenario(.churn_distinct, .{ .occupancy = 75 });

pub const description = "Zig standard hash map workloads";

const sizes = &.{ 16, 1024, 65536 };

pub const workloads = .{
    .hit = bench.Workload.init(Hit, .{
        .version = 3,
        .sizes = sizes,
        .description = "Sum values of shuffled present keys; size is member count.",
    }),
    .miss = bench.Workload.init(Miss, .{
        .version = 3,
        .sizes = sizes,
        .description = "Look up shuffled absent keys; size is member count.",
    }),
    .update = bench.Workload.init(Update, .{
        .version = 4,
        .sizes = sizes,
        .description = "Overwrite values of present keys; size is member count.",
    }),
    .churn = bench.Workload.init(Churn, .{
        .version = 3,
        .sizes = sizes,
        .description = "Remove and reinsert each shuffled key; size is member count.",
    }),
    .grow = bench.Workload.init(Grow, .{
        .version = 3,
        .sizes = sizes,
        .description = "Build the map from empty by insertion; size is member count.",
    }),
    .hit_50 = bench.Workload.init(Hit50, .{
        .version = 2,
        .sizes = sizes,
        .description = "Sum values of shuffled present keys at 50% occupancy; size is physical slots.",
    }),
    .miss_50 = bench.Workload.init(Miss50, .{
        .version = 2,
        .sizes = sizes,
        .description = "Look up shuffled absent keys at 50% occupancy; size is physical slots.",
    }),
    .hit_75 = bench.Workload.init(Hit75, .{
        .version = 2,
        .sizes = sizes,
        .description = "Sum values of shuffled present keys at 75% occupancy; size is physical slots.",
    }),
    .miss_75 = bench.Workload.init(Miss75, .{
        .version = 2,
        .sizes = sizes,
        .description = "Look up shuffled absent keys at 75% occupancy; size is physical slots.",
    }),
    .churn_75 = bench.Workload.init(Churn75, .{
        .version = 2,
        .sizes = sizes,
        .description = "Remove and reinsert each shuffled key at 75% occupancy; size is physical slots.",
    }),
    .update_50 = bench.Workload.init(Update50, .{
        .version = 3,
        .sizes = sizes,
        .description = "Overwrite values of present keys at 50% occupancy; size is physical slots.",
    }),
    .churn_50 = bench.Workload.init(Churn50, .{
        .version = 2,
        .sizes = sizes,
        .description = "Remove and reinsert each shuffled key at 50% occupancy; size is physical slots.",
    }),
    .update_75 = bench.Workload.init(Update75, .{
        .version = 3,
        .sizes = sizes,
        .description = "Overwrite values of present keys at 75% occupancy; size is physical slots.",
    }),
    .churn_distinct_50 = bench.Workload.init(ChurnDistinct50, .{
        .version = 2,
        .sizes = sizes,
        .description = "Replace each key with its low-bit neighbor at 50% occupancy; size is physical slots.",
    }),
    .churn_distinct_75 = bench.Workload.init(ChurnDistinct75, .{
        .version = 2,
        .sizes = sizes,
        .description = "Replace each key with its low-bit neighbor at 75% occupancy; size is physical slots.",
    }),
};

const Operation = enum { hit, miss, update, churn, churn_distinct, grow };

fn Scenario(comptime operation: Operation, comptime layout: Layout) type {
    return struct {
        map: Map,
        keys: []u64,
        allocator: Allocator,
        checksum: u64 = 0,
        generation: u1 = 0,

        const Error = Allocator.Error || error{MissingKey};
        const Self = @This();

        pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            const members = try support.memberCount(size, layout);
            const keys = try support.generateKeys(allocator, members, seed);
            errdefer allocator.free(keys);

            const map = try buildMap(allocator, keys, size);
            const self: Self = .{
                .map = map,
                .keys = keys,
                .allocator = allocator,
            };

            self.assertValid();
            return self;
        }

        fn buildMap(allocator: Allocator, keys: []const u64, size: usize) !Map {
            var map: Map = .{};
            errdefer map.deinit(allocator);

            if (layout == .occupancy) {
                const capacity = std.math.cast(Map.Size, keys.len) orelse return error.Overflow;
                try map.ensureTotalCapacity(allocator, capacity);
            }

            if (operation != .grow) {
                for (keys) |key| {
                    try map.put(allocator, key, key);
                }
            }

            if (layout == .occupancy) {
                if (map.capacity() != size) {
                    return error.UnexpectedSlotCount;
                }
            }

            return map;
        }

        fn assertValid(self: *const Self) void {
            std.debug.assert(self.map.count() <= self.map.capacity());
            std.debug.assert(self.map.count() <= self.keys.len);
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.assertValid();
            self.map.deinit(allocator);
            allocator.free(self.keys);
            self.* = undefined;
        }

        pub fn count(self: *const Self) u64 {
            return self.keys.len;
        }

        pub fn run(self: *Self) !void {
            switch (operation) {
                .hit, .miss => self.lookup(),
                .update => try self.update(),
                .churn, .churn_distinct => try self.churn(),
                .grow => try self.grow(),
            }
        }

        inline fn lookup(self: *Self) void {
            const offset: u64 = @intFromBool(operation == .miss);

            var sum: u64 = 0;
            for (self.keys) |key| {
                if (self.map.get(key + offset)) |value| {
                    sum +%= value;
                }
            }

            self.checksum = sum;
            std.mem.doNotOptimizeAway(self.checksum);
        }

        inline fn update(self: *Self) Error!void {
            const generation: u64 = self.generation ^ 1;
            self.generation = @intCast(generation);
            for (self.keys) |key| {
                const value = key ^ generation;
                try self.map.put(self.allocator, key, value);
            }
        }

        /// Same-key churn reinserts each removed key; distinct-key churn alternates its low bit.
        inline fn churn(self: *Self) Error!void {
            for (self.keys) |*key| {
                if (!self.map.remove(key.*)) {
                    return error.MissingKey;
                }

                const incoming = if (operation == .churn_distinct) key.* ^ 1 else key.*;
                try self.map.put(self.allocator, incoming, incoming);

                if (operation == .churn_distinct) {
                    key.* = incoming;
                }
            }
        }

        inline fn grow(self: *Self) Error!void {
            self.map.deinit(self.allocator);
            self.map = .{};

            for (self.keys) |key| {
                try self.map.put(self.allocator, key, key);
            }
        }

        pub fn validate(self: *const Self) !void {
            const expected = try self.validateMembership();
            try self.validateChecksum(expected);
            self.assertValid();
        }

        fn validateMembership(self: *const Self) !u64 {
            if (self.map.count() != self.keys.len) {
                return error.InvalidMembership;
            }

            var expected: u64 = 0;
            for (self.keys) |key| {
                const value = self.map.get(key) orelse return error.MissingKey;
                const expected_value = if (operation == .update) key ^ @as(u64, self.generation) else key;
                if (value != expected_value) {
                    return error.InvalidValue;
                }

                if (operation == .miss and self.map.get(key + 1) != null) {
                    return error.UnexpectedKey;
                }

                expected +%= key;
            }

            return expected;
        }

        fn validateChecksum(self: *const Self, expected: u64) !void {
            const expected_checksum: u64 = switch (operation) {
                .hit => expected,
                .miss => 0,
                else => return,
            };

            if (self.checksum != expected_checksum) {
                return error.InvalidChecksum;
            }
        }

        pub fn metrics(self: *const Self) struct { members: u64, slots: u64 } {
            return .{ .members = self.keys.len, .slots = self.map.capacity() };
        }
    };
}

test {
    _ = unit;
}

const Case = @This();

pub const unit = struct {
    test "grow and churn release storage at every allocation failure" {
        try support.unit.expectAllocationFailures(Case);
    }

    test "distinct churn alternates original key membership across run calls" {
        try support.unit.expectDistinctChurn(Case);
    }

    test "updates alternate values across repeated run calls" {
        try support.unit.expectUpdates(Case);
    }
};
