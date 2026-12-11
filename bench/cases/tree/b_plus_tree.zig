const std = @import("std");

const bench = @import("bench");
const stdx = @import("stdx");

const support = @import("support.zig");

const Allocator = std.mem.Allocator;
const CountingAllocator = support.CountingAllocator;

pub const description = "BPlusTree workloads";

const sizes = &.{ 16, 1024, 65536, 1048576 };
const large_sizes = &.{ 1024, 65536, 1048576 };
const mutation_sizes = &.{ 16, 1024, 65536 };
const large_mutation_sizes = &.{ 1024, 65536 };

pub const workloads = .{
    .lookup = bench.Workload.init(Lookup, .{
        .version = 2,
        .sizes = sizes,
        .description = "Find shuffled present even keys and sum values.",
    }),
    .scan = bench.Workload.init(Scan, .{
        .version = 2,
        .sizes = sizes,
        .description = "Sum values in ascending key order.",
    }),
    .build = bench.Workload.init(Build, .{
        .version = 3,
        .sizes = mutation_sizes,
        .description = "Rebuild from empty by inserting shuffled even keys.",
    }),
    .churn = bench.Workload.init(Churn, .{
        .version = 2,
        .sizes = mutation_sizes,
        .description = "Remove and reinsert each shuffled even key.",
    }),
    .lookup_miss = bench.Workload.init(LookupMiss, .{
        .version = 2,
        .sizes = sizes,
        .description = "Reject shuffled absent odd keys.",
    }),
    .lookup_ordered = bench.Workload.init(LookupOrdered, .{
        .version = 2,
        .sizes = large_sizes,
        .description = "Find present even keys in ascending order.",
    }),
    .range = bench.Workload.init(Range, .{
        .version = 2,
        .sizes = large_sizes,
        .description = "Visit 16 even-key entries per shuffled full-span range [k, k+32); time is per visited entry.",
    }),
    .build_ascending = bench.Workload.init(BuildAscending, .{
        .version = 2,
        .sizes = large_mutation_sizes,
        .description = "Rebuild from empty by inserting ascending even keys.",
    }),
    .sliding_window = bench.Workload.init(SlidingWindow, .{
        .version = 2,
        .sizes = large_mutation_sizes,
        .description = "Pop first and insert increasing even keys at constant membership.",
    }),
    .string_lookup = bench.Workload.init(StringLookup, .{
        .version = 2,
        .sizes = large_sizes,
        .description = "Find shuffled stable 24-byte strings lexicographically.",
    }),
};

pub const Lookup = Query(.present);
pub const LookupMiss = Query(.absent);
pub const LookupOrdered = Query(.ordered);
pub const StringLookup = Query(.string);
pub const Build = BuildCase(.shuffled);
pub const BuildAscending = BuildCase(.ascending);

/// A range query visits `range_entries` consecutive even keys, so it spans `range_key_span` key values.
const range_entries = 16;
const range_key_span = 2 * range_entries;

const QueryKind = enum { present, absent, ordered, string };
const Order = enum { shuffled, ascending };

const FixtureOptions = struct {
    string_keys: bool = false,
    count_nodes: bool = false,
};

fn Query(comptime kind: QueryKind) type {
    return struct {
        fixture: Fixture(.{ .string_keys = kind == .string }),

        checksum: u64 = 0,

        const Self = @This();

        pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            const self: Self = .{ .fixture = try .init(allocator, size, seed, .shuffled) };
            switch (kind) {
                .present, .string => {},
                .ordered => {
                    for (self.fixture.keys, 0..) |*key, index| {
                        key.* = index * 2;
                    }
                },
                // Stored keys are even, so each odd neighbor is absent.
                .absent => {
                    for (self.fixture.keys) |*key| {
                        key.* += 1;
                    }
                },
            }

            return self;
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.fixture.deinit(allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) u64 {
            return self.fixture.keys.len;
        }

        pub fn run(self: *Self) !void {
            var total: u64 = 0;
            if (kind == .absent) {
                for (self.fixture.keys) |key| {
                    if (self.fixture.get(key) != null) {
                        return error.UnexpectedKey;
                    }

                    total += 1;
                }
            } else {
                for (self.fixture.keys) |key| {
                    total +%= self.fixture.get(self.fixture.treeKey(key)) orelse return error.MissingKey;
                }
            }

            self.checksum = total;
            std.mem.doNotOptimizeAway(self.checksum);
        }

        pub fn validate(self: *const Self) !void {
            try self.fixture.checkMembership(0);
            if (kind == .absent) {
                for (self.fixture.keys) |key| {
                    if (self.fixture.get(key) != null) {
                        return error.UnexpectedKey;
                    }
                }
            }

            const expected = if (kind == .absent) self.fixture.keys.len else self.fixture.valueSum();
            if (self.checksum != expected) {
                return error.InvalidChecksum;
            }
        }
    };
}

pub const Scan = struct {
    fixture: Fixture(.{}),

    checksum: u64 = 0,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        return .{ .fixture = try .init(allocator, size, seed, .shuffled) };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.fixture.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.fixture.keys.len;
    }

    pub fn run(self: *Self) !void {
        self.checksum = self.fixture.sum();
        std.mem.doNotOptimizeAway(self.checksum);
    }

    pub fn validate(self: *const Self) !void {
        try self.fixture.checkMembership(0);
        if (self.checksum != self.fixture.valueSum()) {
            return error.InvalidChecksum;
        }
    }
};

pub const Range = struct {
    fixture: Fixture(.{}),

    checksum: u64 = 0,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        if (size < range_entries) {
            return error.InvalidSize;
        }

        const self: Self = .{ .fixture = try .init(allocator, size, seed, .shuffled) };

        // Only the first `start_count` even keys leave `range_entries` keys inside their span.
        const start_count = size - (range_entries - 1);
        for (self.fixture.keys) |*key| {
            key.* = @mod(@divFloor(key.*, 2), start_count) * 2;
        }

        return self;
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.fixture.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.fixture.keys.len * range_entries;
    }

    pub fn run(self: *Self) !void {
        var total: u64 = 0;
        for (self.fixture.keys) |key| {
            total +%= self.fixture.rangeSum(key);
        }

        self.checksum = total;
        std.mem.doNotOptimizeAway(self.checksum);
    }

    pub fn validate(self: *const Self) !void {
        try self.fixture.checkMembership(0);

        var expected: u64 = 0;
        for (self.fixture.keys) |key| {
            expected +%= rangeValueSum(key);
        }

        if (self.checksum != expected) {
            return error.InvalidChecksum;
        }
    }

    /// Returns the value sum of the range at `first_key`: the even keys `first_key + 2 * i` for `i < range_entries`.
    fn rangeValueSum(first_key: u64) u64 {
        return range_entries * first_key + range_entries * (range_entries - 1);
    }
};

fn BuildCase(comptime order: Order) type {
    return struct {
        fixture: Fixture(.{ .count_nodes = true }),

        const Self = @This();

        pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            return .{ .fixture = try .init(allocator, size, seed, order) };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.fixture.deinit(allocator);
            self.* = undefined;
        }

        pub fn metrics(self: *const Self) struct { node_bytes: u64 } {
            return .{ .node_bytes = self.fixture.node_counter.live };
        }

        pub fn count(self: *const Self) u64 {
            return self.fixture.keys.len;
        }

        pub fn run(self: *Self) !void {
            const allocator = self.fixture.nodeAllocator();
            self.fixture.tree.clearAndFree(allocator);

            for (self.fixture.keys) |key| {
                _ = try self.fixture.tree.insert(allocator, key, key);
            }
        }

        pub fn validate(self: *const Self) !void {
            try self.fixture.checkMembership(0);
        }
    };
}

pub const Churn = struct {
    fixture: Fixture(.{}),

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        return .{ .fixture = try .init(allocator, size, seed, .shuffled) };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.fixture.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.fixture.keys.len;
    }

    pub fn run(self: *Self) !void {
        const allocator = self.fixture.nodeAllocator();
        for (self.fixture.keys) |key| {
            if (self.fixture.tree.remove(allocator, key) == null) {
                return error.MissingKey;
            }

            _ = try self.fixture.tree.insert(allocator, key, key);
        }
    }

    pub fn validate(self: *const Self) !void {
        try self.fixture.checkMembership(0);
    }
};

pub const SlidingWindow = struct {
    fixture: Fixture(.{}),

    window_start: u64 = 0,

    const Error = Allocator.Error || error{ MissingKey, InvalidMembership };
    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        return .{ .fixture = try .init(allocator, size, seed, .shuffled) };
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.fixture.deinit(allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Self) u64 {
        return self.fixture.keys.len;
    }

    pub fn run(self: *Self) !void {
        const allocator = self.fixture.nodeAllocator();
        for (self.fixture.keys) |_| {
            try self.slide(allocator);
        }
    }

    /// Removes the window's first key and inserts the even key after its last key.
    fn slide(self: *Self, allocator: Allocator) Error!void {
        const first = self.fixture.tree.popFirst(allocator) orelse return error.MissingKey;
        if (first.key != self.window_start or first.value != self.window_start) {
            return error.InvalidMembership;
        }

        const next = self.window_start + self.fixture.keys.len * 2;
        _ = try self.fixture.tree.insert(allocator, next, next);
        self.window_start += 2;
    }

    pub fn validate(self: *const Self) !void {
        try self.fixture.checkMembership(self.window_start);
    }
};

/// Owns tree storage and probe keys. Probes can differ from stored membership after workload setup or mutation.
fn Fixture(comptime options: FixtureOptions) type {
    const Key = if (options.string_keys) []const u8 else u64;
    const Context = if (options.string_keys) stdx.tree.StringContext else stdx.tree.AutoContext(u64);
    const Tree = stdx.tree.BPlusTree(Key, u64, Context).Unmanaged;

    return struct {
        tree: Tree,
        keys: []u64,
        strings: if (options.string_keys) [][24]u8 else void,
        node_counter: if (options.count_nodes) *CountingAllocator else void,
        allocator: Allocator,

        const Self = @This();

        fn init(allocator: Allocator, size: usize, seed: u64, order: Order) !Self {
            const keys = try allocator.alloc(u64, size);
            errdefer allocator.free(keys);

            const strings = if (options.string_keys) try allocator.alloc([24]u8, size) else {};
            errdefer if (options.string_keys) allocator.free(strings);

            const node_counter = if (options.count_nodes) try allocator.create(CountingAllocator) else {};
            errdefer if (options.count_nodes) allocator.destroy(node_counter);
            if (options.count_nodes) {
                node_counter.* = .{ .backing = allocator };
            }

            var self: Self = .{
                .tree = .init(.{}),
                .keys = keys,
                .strings = strings,
                .node_counter = node_counter,
                .allocator = allocator,
            };
            errdefer self.tree.deinit(self.nodeAllocator());

            for (keys, 0..) |*key, index| {
                key.* = index * 2;
                if (options.string_keys) {
                    _ = try std.fmt.bufPrint(&strings[index], "{x:0>24}", .{index});
                }
            }

            var prng = std.Random.DefaultPrng.init(seed);
            if (order == .shuffled) {
                prng.random().shuffle(u64, keys);
            }

            for (keys) |key| {
                _ = try self.tree.insert(self.nodeAllocator(), self.treeKey(key), key);
            }

            self.assertValid();
            return self;
        }

        fn deinit(self: *Self, allocator: Allocator) void {
            self.assertValid();
            self.tree.deinit(self.nodeAllocator());
            if (options.count_nodes) {
                allocator.destroy(self.node_counter);
            }

            allocator.free(self.keys);
            if (options.string_keys) {
                allocator.free(self.strings);
            }

            self.* = undefined;
        }

        /// A failed mutation can leave the tree with fewer entries than keys.
        fn assertValid(self: *const Self) void {
            std.debug.assert(self.tree.len() <= self.keys.len);
            if (options.string_keys) {
                std.debug.assert(self.strings.len == self.keys.len);
            }
        }

        fn nodeAllocator(self: *const Self) Allocator {
            return if (options.count_nodes) self.node_counter.allocator() else self.allocator;
        }

        fn treeKey(self: *const Self, value: u64) Key {
            return if (options.string_keys) &self.strings[@intCast(@divExact(value, 2))] else value;
        }

        inline fn get(self: *const Self, key: Key) ?u64 {
            return (self.tree.get(key) orelse return null).*;
        }

        fn sum(self: *const Self) u64 {
            var total: u64 = 0;
            var iterator = self.tree.iterator();
            while (iterator.next()) |entry| {
                total +%= entry.value.*;
            }

            return total;
        }

        fn rangeSum(self: *const Self, first_key: u64) u64 {
            var iterator = self.tree.range(.{ .inclusive = first_key }, .{ .exclusive = first_key + range_key_span });
            var total: u64 = 0;
            while (iterator.next()) |entry| {
                total +%= entry.value.*;
            }

            return total;
        }

        /// Returns the wrapping sum of the values `0, 2, …, 2 * (keys.len - 1)`.
        fn valueSum(self: *const Self) u64 {
            const len: u64 = self.keys.len;
            if (len == 0) {
                return 0;
            }

            return len *% (len - 1);
        }

        /// Checks that the tree maps exactly the `keys.len` even keys from `first_key` to themselves.
        fn checkMembership(self: *const Self, first_key: u64) !void {
            if (self.tree.len() != self.keys.len) {
                return error.InvalidMembership;
            }

            for (0..self.keys.len) |index| {
                const value = first_key + index * 2;
                if (self.get(self.treeKey(value)) != value) {
                    return error.InvalidValue;
                }
            }

            self.assertValid();
        }
    };
}

test {
    _ = unit;
}

pub const unit = struct {
    test "fixture initialization releases storage at every allocation failure" {
        try support.unit.expectFixtureAllocation(@import("b_plus_tree.zig"));
    }

    test "mutation workloads release storage at every allocation failure" {
        try support.unit.expectMutationAllocation(@import("b_plus_tree.zig"));
    }

    test "mutation workloads report runtime allocation failures" {
        try support.unit.expectMutationFailure(@import("b_plus_tree.zig"));
    }

    test "range queries visit exactly sixteen ordered entries per seek" {
        try support.unit.expectRange(@import("b_plus_tree.zig"));
    }

    test "range fixtures reject incomplete spans before allocating" {
        try support.unit.expectRangeSize(@import("b_plus_tree.zig"));
    }

    test "sliding windows retain membership across separate runs" {
        try support.unit.expectSlidingWindow(@import("b_plus_tree.zig"));
    }

    test "build gauges count live requested nodes without fixture storage" {
        try support.unit.expectNodeBytes(@import("b_plus_tree.zig"));
    }
};
