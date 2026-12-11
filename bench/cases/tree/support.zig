const std = @import("std");

const Allocator = std.mem.Allocator;

pub const CountingAllocator = struct {
    backing: Allocator,
    live: usize = 0,

    const vtable: Allocator.VTable = .{
        .alloc = allocate,
        .resize = Allocator.noResize,
        .remap = Allocator.noRemap,
        .free = free,
    };

    pub fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.live += len;
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        self.live -= memory.len;
    }
};

test {
    _ = unit;
}

pub const unit = struct {
    fn FixtureAllocation(comptime Scenario: type) type {
        return struct {
            fn run(allocator: Allocator) !void {
                var workload = try Scenario.init(allocator, 32, 42);
                defer workload.deinit(allocator);
            }
        };
    }

    fn MutationAllocation(comptime Scenario: type) type {
        return struct {
            fn run(allocator: Allocator) !void {
                var workload = try Scenario.init(allocator, 32, 42);
                defer workload.deinit(allocator);

                for (0..2) |_| {
                    try workload.run();
                }

                try workload.validate();
            }
        };
    }

    pub fn expectFixtureAllocation(comptime Case: type) !void {
        inline for (.{ Case.Lookup, Case.StringLookup, Case.Build }) |Scenario| {
            try std.testing.checkAllAllocationFailures(std.testing.allocator, FixtureAllocation(Scenario).run, .{});
        }
    }

    pub fn expectMutationAllocation(comptime Case: type) !void {
        inline for (.{ Case.Build, Case.BuildAscending, Case.Churn, Case.SlidingWindow }) |Scenario| {
            try std.testing.checkAllAllocationFailures(std.testing.allocator, MutationAllocation(Scenario).run, .{});
        }
    }

    pub fn expectMutationFailure(comptime Case: type) !void {
        inline for (.{ Case.Build, Case.BuildAscending, Case.Churn, Case.SlidingWindow }) |Scenario| {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            const allocator = failing.allocator();
            var workload = try Scenario.init(allocator, 1, 42);
            defer workload.deinit(allocator);

            failing.fail_index = failing.alloc_index;
            try std.testing.expectError(error.OutOfMemory, workload.run());
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(@as(usize, 0), workload.fixture.tree.len());
        }
    }

    pub fn expectRange(comptime Case: type) !void {
        inline for (.{ 16, 32 }) |size| {
            var workload = try Case.Range.init(std.testing.allocator, size, 42);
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
                var iterator = workload.fixture.tree.range(
                    .{ .inclusive = first_key },
                    .{ .exclusive = first_key + 32 },
                );
                while (iterator.next()) |entry| {
                    try std.testing.expect(entry_count < 16);
                    const expected_key = first_key + entry_count * 2;
                    try std.testing.expectEqual(expected_key, entry.key.*);
                    try std.testing.expectEqual(expected_key, entry.value.*);
                    entry_count += 1;
                }

                try std.testing.expectEqual(@as(usize, 16), entry_count);
                expected_checksum += expected_sum;
            }

            try std.testing.expect(saw_first);
            try std.testing.expect(saw_last);
            for (0..2) |_| {
                try workload.run();
            }

            try std.testing.expectEqual(expected_checksum, workload.checksum);
            try workload.validate();
        }
    }

    pub fn expectRangeSize(comptime Case: type) !void {
        inline for (.{ 0, 1, 15 }) |size| {
            try std.testing.expectError(error.InvalidSize, Case.Range.init(std.testing.allocator, size, 42));
        }
    }

    pub fn expectSlidingWindow(comptime Case: type) !void {
        var workload = try Case.SlidingWindow.init(std.testing.allocator, 32, 42);
        defer workload.deinit(std.testing.allocator);

        for (0..2) |_| {
            try workload.run();
        }

        try workload.validate();

        for (0..3) |_| {
            try workload.run();
        }

        try workload.validate();
        try std.testing.expectEqual(@as(u64, 5 * 32 * 2), workload.window_start);
        try std.testing.expectEqual(@as(u64, 32), workload.count());
    }

    pub fn expectNodeBytes(comptime Case: type) !void {
        inline for (.{ Case.Build, Case.BuildAscending }) |Scenario| {
            var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            const allocator = backing.allocator();
            {
                var workload = try Scenario.init(allocator, 32, 42);
                defer workload.deinit(allocator);
                const fixture_bytes = 32 * @sizeOf(u64) + @sizeOf(CountingAllocator);

                for ([_]u64{ 0, 1, 2 }) |repetitions| {
                    for (0..repetitions) |_| {
                        try workload.run();
                    }

                    try workload.validate();
                    const node_bytes = backing.allocated_bytes - backing.freed_bytes - fixture_bytes;
                    try std.testing.expect(node_bytes > 0);
                    try std.testing.expectEqual(node_bytes, workload.fixture.node_counter.live);
                    try std.testing.expectEqual(node_bytes, workload.metrics().node_bytes);
                }
            }

            try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
        }
    }

    // Separate allocations verify that live bytes exclude released storage.
    test "counting allocator tracks requested live bytes and releases them" {
        var counter: CountingAllocator = .{ .backing = std.testing.allocator };
        const allocator = counter.allocator();

        {
            const words = try allocator.alloc(u64, 3);
            defer allocator.free(words);
            {
                const bytes = try allocator.alloc(u8, 17);
                defer allocator.free(bytes);
                try std.testing.expectEqual(@as(usize, 41), counter.live);
            }

            try std.testing.expectEqual(@as(usize, 24), counter.live);
        }

        try std.testing.expectEqual(@as(usize, 0), counter.live);
    }
};
