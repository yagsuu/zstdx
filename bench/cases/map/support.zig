const std = @import("std");

const Allocator = std.mem.Allocator;

/// `members`: size is the member count. `occupancy`: size is the physical slot count.
pub const Layout = union(enum) {
    members,
    occupancy: u7,
};

pub fn memberCount(size: usize, layout: Layout) error{ InvalidSlotCount, Overflow }!usize {
    return switch (layout) {
        .members => size,
        .occupancy => |percent| blk: {
            if (size < 16 or !std.math.isPowerOfTwo(size)) {
                return error.InvalidSlotCount;
            }

            break :blk @divFloor(try std.math.mul(usize, size, percent), 100);
        },
    };
}

pub fn generateKeys(allocator: Allocator, members: usize, seed: u64) Allocator.Error![]u64 {
    const keys = try allocator.alloc(u64, members);

    // Stored keys are even, so each odd neighbor is an absent query.
    for (keys, 0..) |*key, index| {
        key.* = index * 2;
    }

    var prng = std.Random.DefaultPrng.init(seed);
    prng.random().shuffle(u64, keys);
    return keys;
}

pub const unit = struct {
    fn AllocationScenario(comptime Case: type) type {
        return struct {
            fn run(allocator: Allocator, partial_failure: *bool) !void {
                var workload = try Case.init(allocator, 64, 42);
                defer workload.deinit(allocator);

                for (0..4) |_| {
                    workload.run() catch |err| {
                        try std.testing.expectEqual(error.OutOfMemory, err);
                        const members = if (@hasDecl(@TypeOf(workload.map), "count")) blk: {
                            break :blk workload.map.count();
                        } else blk: {
                            break :blk workload.map.len();
                        };
                        if (members > 0 and members < workload.keys.len) {
                            partial_failure.* = true;
                        }

                        return err;
                    };
                }

                try workload.validate();
            }
        };
    }

    // Sweep setup and mutation allocations while teardown owns all partial state.
    pub fn expectAllocationFailures(comptime Case: type) !void {
        inline for (.{ Case.Grow, Case.Churn, Case.ChurnDistinct50, Case.ChurnDistinct75 }) |Scenario| {
            var partial_failure = false;
            try std.testing.checkAllAllocationFailures(
                std.testing.allocator,
                AllocationScenario(Scenario).run,
                .{&partial_failure},
            );
            if (Scenario == Case.Grow) {
                try std.testing.expect(partial_failure);
            }
        }
    }

    pub fn expectDistinctChurn(comptime Case: type) !void {
        inline for (.{ Case.ChurnDistinct50, Case.ChurnDistinct75 }) |Scenario| {
            var workload = try Scenario.init(std.testing.allocator, 32, 42);
            defer workload.deinit(std.testing.allocator);
            const original_keys = try std.testing.allocator.dupe(u64, workload.keys);
            defer std.testing.allocator.free(original_keys);

            var parity: u64 = 0;
            for ([_]u64{ 1, 2, 3, 1 }) |repetitions| {
                for (0..repetitions) |_| {
                    try workload.run();
                }

                parity ^= repetitions & 1;
                for (original_keys, workload.keys) |original, current| {
                    try std.testing.expectEqual(original ^ parity, current);
                    try std.testing.expectEqual(null, workload.map.get(current ^ 1));
                }

                try workload.validate();
            }
        }
    }

    // Odd and even repetition counts preserve the update generation across invocations.
    pub fn expectUpdates(comptime Case: type) !void {
        inline for (.{ Case.Update, Case.Update50, Case.Update75 }) |Scenario| {
            var workload = try Scenario.init(std.testing.allocator, 32, 42);
            defer workload.deinit(std.testing.allocator);
            var expected: u1 = 0;
            for ([_]u64{ 1, 2, 3, 1 }) |repetitions| {
                for (0..repetitions) |_| {
                    try workload.run();
                }

                expected ^= @intCast(repetitions & 1);
                try std.testing.expectEqual(expected, workload.generation);
                try workload.validate();
            }
        }
    }
};
