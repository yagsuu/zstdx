pub fn Counter(comptime metric_label: []const u8, comptime T: type) type {
    if (metric_label.len == 0) {
        @compileError("metric labels must not be empty");
    }

    switch (@typeInfo(T)) {
        .int => |info| {
            if (info.signedness != .unsigned or info.bits == 0) {
                @compileError("counters require unsigned integers with at least one bit");
            }
        },
        else => @compileError("counters require unsigned integers with at least one bit"),
    }

    return struct {
        recorded: T,

        pub const label = metric_label;

        pub const Value = T;
        pub const Error = error{Overflow};

        const Self = @This();

        pub fn init() Self {
            return .{ .recorded = 0 };
        }

        pub fn add(self: *Self, amount: T) Error!void {
            const sum = @addWithOverflow(self.recorded, amount);
            if (sum[1] != 0) {
                return error.Overflow;
            }

            self.recorded = sum[0];
        }

        pub fn value(self: *const Self) T {
            return self.recorded;
        }

        pub fn reset(self: *Self) void {
            self.recorded = 0;
        }
    };
}

pub const unit = struct {
    const std = @import("std");

    test "counter overflow preserves native width and reset clears it" {
        inline for (.{ u1, u3, u64, u128 }) |T| {
            var counter = Counter("items", T).init();
            try std.testing.expectEqual(@as(T, 0), counter.value());
            try counter.add(std.math.maxInt(T));

            try std.testing.expectError(error.Overflow, counter.add(1));
            try std.testing.expectEqual(std.math.maxInt(T), counter.value());

            counter.reset();

            try std.testing.expectEqual(@as(T, 0), counter.value());
            try counter.add(1);
            try std.testing.expectEqual(@as(T, 1), counter.value());
        }
    }

    test "counter additions match a wider integer reference" {
        inline for (.{ u3, u8, u64, u128 }) |T| {
            const Wide = u256;

            const max = std.math.maxInt(T);
            const starts = [_]T{ 0, 1, max / 2, max - 1, max };
            const amounts = [_]T{ 0, 1, max / 2, max - 1, max };

            for (starts) |start| {
                for (amounts) |amount| {
                    var counter = Counter("items", T).init();
                    try counter.add(start);

                    const expected = @as(Wide, start) + @as(Wide, amount);
                    if (expected > max) {
                        try std.testing.expectError(error.Overflow, counter.add(amount));
                        try std.testing.expectEqual(start, counter.value());
                    } else {
                        try counter.add(amount);
                        try std.testing.expectEqual(@as(T, @intCast(expected)), counter.value());
                    }
                }
            }
        }
    }
};
