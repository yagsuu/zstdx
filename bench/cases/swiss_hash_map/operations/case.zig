const std = @import("std");

const bench = @import("bench");
const stdx = @import("stdx");

const Allocator = std.mem.Allocator;
const Context = stdx.map.AutoContext(u64);
const Result = bench.Result;
const Writer = std.Io.Writer;

pub const StdxHit = Workload(.stdx, .hit, .members);
pub const StdHit = Workload(.std, .hit, .members);
pub const StdxMiss = Workload(.stdx, .miss, .members);
pub const StdMiss = Workload(.std, .miss, .members);
pub const StdxUpdate = Workload(.stdx, .update, .members);
pub const StdUpdate = Workload(.std, .update, .members);
pub const StdxChurn = Workload(.stdx, .churn, .members);
pub const StdChurn = Workload(.std, .churn, .members);
pub const StdxGrow = Workload(.stdx, .grow, .members);
pub const StdGrow = Workload(.std, .grow, .members);

pub const StdxHit50 = Workload(.stdx, .hit, .{ .occupancy = 50 });
pub const StdHit50 = Workload(.std, .hit, .{ .occupancy = 50 });
pub const StdxMiss50 = Workload(.stdx, .miss, .{ .occupancy = 50 });
pub const StdMiss50 = Workload(.std, .miss, .{ .occupancy = 50 });
pub const StdxUpdate50 = Workload(.stdx, .update, .{ .occupancy = 50 });
pub const StdUpdate50 = Workload(.std, .update, .{ .occupancy = 50 });
pub const StdxChurn50 = Workload(.stdx, .churn, .{ .occupancy = 50 });
pub const StdChurn50 = Workload(.std, .churn, .{ .occupancy = 50 });
pub const StdxHit75 = Workload(.stdx, .hit, .{ .occupancy = 75 });
pub const StdHit75 = Workload(.std, .hit, .{ .occupancy = 75 });
pub const StdxMiss75 = Workload(.stdx, .miss, .{ .occupancy = 75 });
pub const StdMiss75 = Workload(.std, .miss, .{ .occupancy = 75 });
pub const StdxUpdate75 = Workload(.stdx, .update, .{ .occupancy = 75 });
pub const StdUpdate75 = Workload(.std, .update, .{ .occupancy = 75 });
pub const StdxChurn75 = Workload(.stdx, .churn, .{ .occupancy = 75 });
pub const StdChurn75 = Workload(.std, .churn, .{ .occupancy = 75 });
pub const StdxChurnDistinct50 = Workload(.stdx, .churn_distinct, .{ .occupancy = 50 });
pub const StdChurnDistinct50 = Workload(.std, .churn_distinct, .{ .occupancy = 50 });
pub const StdxChurnDistinct75 = Workload(.stdx, .churn_distinct, .{ .occupancy = 75 });
pub const StdChurnDistinct75 = Workload(.std, .churn_distinct, .{ .occupancy = 75 });

const Metrics = bench.Metrics(.{
    .members = stdx.metrics.Gauge("Members", u64).init(0),
    .slots = stdx.metrics.Gauge("Physical slots", u64).init(0),
});

const Implementation = enum { stdx, std };
const Operation = enum { hit, miss, update, churn, churn_distinct, grow };

/// `members`: size is the member count. `occupancy`: size is the physical slot count.
const Layout = union(enum) {
    members,
    occupancy: u7,
};

/// Bridges API differences so workloads use one operation vocabulary.
fn Adapter(comptime implementation: Implementation) type {
    return switch (implementation) {
        .stdx => struct {
            const Map = stdx.map.SwissHashMap(u64, u64, Context).Unmanaged;

            fn empty() Map {
                return Map.init(.{});
            }

            fn reserve(map: *Map, allocator: Allocator, members: usize) Allocator.Error!void {
                try map.ensureTotalCapacity(allocator, members);
            }

            inline fn get(map: *const Map, key: u64) ?u64 {
                const value = map.get(key) orelse return null;
                return value.*;
            }

            inline fn remove(map: *Map, key: u64) bool {
                return map.remove(key) != null;
            }

            fn len(map: *const Map) usize {
                return map.len();
            }

            fn physicalSlots(map: *const Map) usize {
                return map.slot_count;
            }
        },
        .std => struct {
            const Map = std.HashMapUnmanaged(u64, u64, Context, 80);

            fn empty() Map {
                return .{};
            }

            fn reserve(map: *Map, allocator: Allocator, members: usize) (Allocator.Error || error{Overflow})!void {
                const capacity = std.math.cast(Map.Size, members) orelse return error.Overflow;
                try map.ensureTotalCapacity(allocator, capacity);
            }

            inline fn get(map: *const Map, key: u64) ?u64 {
                return map.get(key);
            }

            inline fn remove(map: *Map, key: u64) bool {
                return map.remove(key);
            }

            fn len(map: *const Map) usize {
                return map.count();
            }

            fn physicalSlots(map: *const Map) usize {
                return map.capacity();
            }
        },
    };
}

const Report = struct {
    const Table = bench.Table(.{
        .size = .{ .label = "Size", .alignment = .right },
        .members = .{ .label = "Members", .alignment = .right },
        .slots = .{ .label = "Slots", .alignment = .right },
        .minimum = .{ .label = "Min ns/operation", .alignment = .right },
        .maximum = .{ .label = "Max ns/operation", .alignment = .right },
    });

    fn write(result: *const Result, writer: *Writer) !void {
        const range = try result.normalizedRange();
        const members = try Metrics.gauge(&result.metrics, .members);
        const slots = try Metrics.gauge(&result.metrics, .slots);

        var size_text: bench.IntegerBuffer(usize) = undefined;
        var members_text: bench.IntegerBuffer(u64) = undefined;
        var slots_text: bench.IntegerBuffer(u64) = undefined;
        var minimum_text: bench.DecimalBuffer(3) = undefined;
        var maximum_text: bench.DecimalBuffer(3) = undefined;

        try Table.write(writer, &.{.{
            .size = try std.fmt.bufPrint(&size_text, "{d}", .{result.options.size}),
            .members = try std.fmt.bufPrint(&members_text, "{d}", .{members}),
            .slots = try std.fmt.bufPrint(&slots_text, "{d}", .{slots}),
            .minimum = try std.fmt.bufPrint(&minimum_text, "{d:.3}", .{range.minimum}),
            .maximum = try std.fmt.bufPrint(&maximum_text, "{d:.3}", .{range.maximum}),
        }});
    }
};

fn Workload(comptime implementation: Implementation, comptime operation: Operation, comptime layout: Layout) type {
    const Api = Adapter(implementation);

    return struct {
        map: Api.Map,
        keys: []u64,
        allocator: Allocator,
        checksum: u64 = 0,
        metrics: Metrics,
        failure: ?Error = null,

        pub const label = "operation";

        const Error = Allocator.Error || error{MissingKey};
        const Self = @This();

        pub fn init(allocator: Allocator, size: usize, seed: u64) !Self {
            const members = switch (layout) {
                .members => size,
                .occupancy => |percent| blk: {
                    if (size < 16 or !std.math.isPowerOfTwo(size)) {
                        return error.InvalidSlotCount;
                    }

                    break :blk try std.math.mul(usize, size, percent) / 100;
                },
            };

            const keys = try allocator.alloc(u64, members);
            errdefer allocator.free(keys);

            // Stored keys are even, so each odd neighbor is an absent query.
            for (keys, 0..) |*key, index| {
                key.* = index * 2;
            }

            var prng = std.Random.DefaultPrng.init(seed);
            prng.random().shuffle(u64, keys);

            var self: Self = .{
                .map = Api.empty(),
                .keys = keys,
                .allocator = allocator,
                .metrics = Metrics.init(),
            };
            errdefer self.map.deinit(allocator);

            if (layout == .occupancy) {
                try Api.reserve(&self.map, allocator, members);
            }

            if (operation != .grow) {
                for (keys) |key| {
                    try self.map.put(allocator, key, key);
                }
            }

            if (layout == .occupancy and Api.physicalSlots(&self.map) != size) {
                return error.UnexpectedSlotCount;
            }

            self.metrics.metrics.members.set(keys.len);
            self.metrics.metrics.slots.set(Api.physicalSlots(&self.map));

            return self;
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.map.deinit(allocator);
            allocator.free(self.keys);
            self.* = undefined;
        }

        pub fn count(self: *const Self) u64 {
            return self.keys.len;
        }

        pub fn case() bench.Case(Self) {
            return .{ .run = run, .validate = validate };
        }

        pub noinline fn run(self: *Self, repetitions: u64) void {
            var repetition: u64 = 0;
            while (repetition < repetitions) : (repetition += 1) {
                std.mem.doNotOptimizeAway(&self.map);
                std.mem.doNotOptimizeAway(self.keys);

                const outcome = switch (operation) {
                    .hit, .miss => self.lookup(),
                    .update => self.update(),
                    .churn, .churn_distinct => self.churn(),
                    .grow => self.grow(),
                };

                outcome catch |err| {
                    self.failure = err;
                    return;
                };
            }

            self.metrics.metrics.slots.set(Api.physicalSlots(&self.map));
        }

        inline fn lookup(self: *Self) Error!void {
            const offset: u64 = @intFromBool(operation == .miss);

            var sum: u64 = 0;
            for (self.keys) |key| {
                if (Api.get(&self.map, key + offset)) |value| {
                    sum +%= value;
                }
            }

            self.checksum = sum;
            std.mem.doNotOptimizeAway(self.checksum);
        }

        inline fn update(self: *Self) Error!void {
            for (self.keys) |key| {
                try self.map.put(self.allocator, key, key);
            }
        }

        /// Same-key churn reinserts each removed key; distinct-key churn alternates its low bit.
        inline fn churn(self: *Self) Error!void {
            for (self.keys) |*key| {
                if (!Api.remove(&self.map, key.*)) {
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
            self.map = Api.empty();

            for (self.keys) |key| {
                try self.map.put(self.allocator, key, key);
            }
        }

        pub fn validate(self: *const Self) !void {
            if (self.failure) |err| {
                return err;
            }

            if (Api.len(&self.map) != self.keys.len) {
                return error.InvalidMembership;
            }

            var expected: u64 = 0;
            for (self.keys) |key| {
                const value = Api.get(&self.map, key) orelse return error.MissingKey;
                if (value != key) {
                    return error.InvalidValue;
                }

                expected +%= key;
            }

            const expected_checksum: u64 = switch (operation) {
                .hit => expected,
                .miss => 0,
                else => return,
            };

            if (self.checksum != expected_checksum) {
                return error.InvalidChecksum;
            }
        }

        pub fn format(result: *const Result, writer: *Writer) !void {
            try Report.write(result, writer);
        }
    };
}
