const std = @import("std");

const bench = @import("bench");

const Allocator = std.mem.Allocator;

pub const description = "Sorted array workloads";

const sizes = &.{ 16, 1024, 65536, 1048576 };
const large_sizes = &.{ 1024, 65536, 1048576 };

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
    .string_lookup = bench.Workload.init(StringLookup, .{
        .version = 2,
        .sizes = large_sizes,
        .description = "Find shuffled stable 24-byte strings lexicographically.",
    }),
};

const Lookup = Query(.present);
const LookupMiss = Query(.absent);
const LookupOrdered = Query(.ordered);
const StringLookup = Query(.string);

/// A range query visits `range_entries` consecutive even keys, so it spans `range_key_span` key values.
const range_entries = 16;
const range_key_span = 2 * range_entries;

const QueryKind = enum { present, absent, ordered, string };

fn Query(comptime kind: QueryKind) type {
    return struct {
        fixture: Fixture(kind == .string),

        checksum: u64 = 0,

        const Self = @This();

        pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            const self: Self = .{ .fixture = try .init(allocator, size, seed) };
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
                    total +%= self.fixture.get(self.fixture.entryKey(key)) orelse return error.MissingKey;
                }
            }

            self.checksum = total;
            std.mem.doNotOptimizeAway(self.checksum);
        }

        pub fn validate(self: *const Self) !void {
            try self.fixture.checkMembership();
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

const Scan = struct {
    fixture: Fixture(false),

    checksum: u64 = 0,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        return .{ .fixture = try .init(allocator, size, seed) };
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
        try self.fixture.checkMembership();
        if (self.checksum != self.fixture.valueSum()) {
            return error.InvalidChecksum;
        }
    }
};

const Range = struct {
    fixture: Fixture(false),

    checksum: u64 = 0,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
        if (size < range_entries) {
            return error.InvalidSize;
        }

        const self: Self = .{ .fixture = try .init(allocator, size, seed) };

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
        try self.fixture.checkMembership();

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

/// Owns sorted entries and probe keys. Workload setup can change probes without changing stored membership.
fn Fixture(comptime string_keys: bool) type {
    const Key = if (string_keys) []const u8 else u64;
    const Entry = struct { key: Key, value: u64 };

    return struct {
        entries: []Entry,
        keys: []u64,
        strings: if (string_keys) [][24]u8 else void,

        const Self = @This();

        fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            const keys = try allocator.alloc(u64, size);
            errdefer allocator.free(keys);

            const strings = if (string_keys) try allocator.alloc([24]u8, size) else {};
            errdefer if (string_keys) allocator.free(strings);

            const entries = try allocator.alloc(Entry, size);
            errdefer allocator.free(entries);

            const self: Self = .{ .entries = entries, .keys = keys, .strings = strings };
            for (keys, 0..) |*key, index| {
                key.* = index * 2;
                if (string_keys) {
                    _ = try std.fmt.bufPrint(&strings[index], "{x:0>24}", .{index});
                }
            }

            var prng = std.Random.DefaultPrng.init(seed);
            prng.random().shuffle(u64, keys);
            for (entries, 0..) |*entry, index| {
                const key: u64 = index * 2;
                entry.* = .{ .key = self.entryKey(key), .value = key };
            }

            self.assertValid();
            return self;
        }

        fn deinit(self: *Self, allocator: Allocator) void {
            self.assertValid();
            allocator.free(self.entries);
            allocator.free(self.keys);
            if (string_keys) {
                allocator.free(self.strings);
            }

            self.* = undefined;
        }

        fn assertValid(self: *const Self) void {
            std.debug.assert(self.entries.len == self.keys.len);
            if (string_keys) {
                std.debug.assert(self.strings.len == self.keys.len);
            }
        }

        fn entryKey(self: *const Self, value: u64) Key {
            return if (string_keys) &self.strings[@intCast(@divExact(value, 2))] else value;
        }

        fn compare(lhs: Key, rhs: Key) std.math.Order {
            return if (string_keys) std.mem.order(u8, lhs, rhs) else std.math.order(lhs, rhs);
        }

        fn order(key: Key, entry: Entry) std.math.Order {
            return compare(key, entry.key);
        }

        fn before(key: u64, entry: Entry) bool {
            return entry.key < key;
        }

        inline fn get(self: *const Self, key: Key) ?u64 {
            const index = std.sort.binarySearch(Entry, self.entries, key, order) orelse return null;
            return self.entries[index].value;
        }

        fn sum(self: *const Self) u64 {
            var total: u64 = 0;
            for (self.entries) |entry| {
                total +%= entry.value;
            }

            return total;
        }

        fn rangeSum(self: *const Self, first_key: u64) u64 {
            const start = std.sort.partitionPoint(Entry, self.entries, first_key, before);
            var total: u64 = 0;
            for (self.entries[start..]) |entry| {
                if (entry.key >= first_key + range_key_span) {
                    break;
                }

                total +%= entry.value;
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

        /// Checks that the entries map exactly the `keys.len` even keys from zero to themselves.
        fn checkMembership(self: *const Self) !void {
            for (0..self.keys.len) |index| {
                const value: u64 = index * 2;
                if (self.get(self.entryKey(value)) != value) {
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
    fn FixtureAllocation(comptime string_keys: bool) type {
        return struct {
            fn run(allocator: Allocator) !void {
                var fixture = try Fixture(string_keys).init(allocator, 16, 42);
                defer fixture.deinit(allocator);
                try fixture.checkMembership();
            }
        };
    }

    // Exhaust allocation sites for both borrowed integer keys and owned string storage.
    test "fixture initialization releases storage at every allocation failure" {
        inline for (.{ false, true }) |string_keys| {
            try std.testing.checkAllAllocationFailures(std.testing.allocator, FixtureAllocation(string_keys).run, .{});
        }
    }

    // Compare every seek with consecutive reference entries, including both boundary spans.
    test "range queries visit exactly sixteen ordered entries per seek" {
        inline for (.{ 16, 32 }) |size| {
            var workload = try Range.init(std.testing.allocator, size, 42);
            defer workload.deinit(std.testing.allocator);

            try std.testing.expectEqual(@as(u64, size * 16), workload.count());
            var saw_first = false;
            var saw_last = false;
            var expected_checksum: u64 = 0;
            for (workload.fixture.keys) |first_key| {
                try std.testing.expectEqual(@as(u64, 0), first_key % 2);
                try std.testing.expect(first_key <= (size - 16) * 2);
                if (size == 16) {
                    try std.testing.expectEqual(@as(u64, 0), first_key);
                }

                saw_first = saw_first or first_key == 0;
                saw_last = saw_last or first_key == (size - 16) * 2;

                var expected_sum: u64 = 0;
                for (0..16) |index| {
                    expected_sum += first_key + index * 2;
                }

                var entry_count: usize = 0;
                for (workload.fixture.entries) |entry| {
                    if (entry.key < first_key or entry.key >= first_key + 32) {
                        continue;
                    }

                    try std.testing.expect(entry_count < 16);
                    const expected_key = first_key + entry_count * 2;
                    try std.testing.expectEqual(expected_key, entry.key);
                    try std.testing.expectEqual(expected_key, entry.value);
                    entry_count += 1;
                }

                try std.testing.expectEqual(@as(usize, 16), entry_count);
                try std.testing.expectEqual(expected_sum, workload.fixture.rangeSum(first_key));
                expected_checksum += expected_sum;
            }

            try std.testing.expect(saw_first);
            try std.testing.expect(saw_last);
            try workload.run();
            try std.testing.expectEqual(expected_checksum, workload.checksum);
            try workload.validate();
            workload.fixture.assertValid();
        }
    }

    test "range fixtures reject incomplete spans before allocating" {
        inline for (.{ 0, 1, range_entries - 1 }) |size| {
            try std.testing.expectError(error.InvalidSize, Range.init(std.testing.allocator, size, 42));
        }
    }
};
