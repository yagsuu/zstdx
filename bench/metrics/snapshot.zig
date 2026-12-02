const std = @import("std");

const observations = @import("observation.zig");

const Allocator = std.mem.Allocator;
const Observation = observations.Observation;

pub const Snapshot = struct {
    records: []Observation = &.{},

    pub const Error = Allocator.Error || Observation.Error;

    const Self = @This();

    /// Copies scalar observations. Metadata strings must remain alive and unchanged until deinit.
    pub fn init(allocator: Allocator, source: []const Observation) Error!Self {
        for (source) |*record| {
            try record.validate();
        }

        return .{ .records = try allocator.dupe(Observation, source) };
    }

    pub fn view(self: *const Self) []const Observation {
        return self.records;
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        allocator.free(self.records);
        self.* = undefined;
    }
};

pub const unit = struct {
    fn exerciseSnapshotAllocations(allocator: Allocator) !void {
        var source = [_]Observation{
            .{ .id = "count", .label = "Count", .value_type = "u64", .observation = .{ .counter = 42 } },
            .{ .id = "depth", .label = "Depth", .value_type = "u64", .observation = .{ .gauge = null } },
        };
        var owned = try Snapshot.init(allocator, &source);
        defer owned.deinit(allocator);

        source[0].observation = .{ .counter = 0 };
        source[1].observation = .{ .gauge = .{ .unsigned = 7 } };

        try std.testing.expectEqual(@as(u64, 42), owned.view()[0].observation.counter);
        try std.testing.expect(owned.view()[1].observation.gauge == null);
    }

    test "snapshot values survive source mutation and allocation failures" {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseSnapshotAllocations, .{});
    }

    test "snapshot rejects invalid metadata and nonfinite values" {
        var source: Observation = .{
            .id = "value",
            .label = "Value",
            .value_type = "",
            .observation = .{ .counter = 1 },
        };
        try std.testing.expectError(error.InvalidObservation, Snapshot.init(std.testing.allocator, &.{source}));

        source.value_type = "f64";
        source.observation = .{ .gauge = .{ .float = std.math.nan(f64) } };
        try std.testing.expectError(error.NonFinite, Snapshot.init(std.testing.allocator, &.{source}));

        source.observation = .{ .gauge = .{ .float = std.math.inf(f64) } };
        try std.testing.expectError(error.NonFinite, Snapshot.init(std.testing.allocator, &.{source}));
    }
};
