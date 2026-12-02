pub fn Gauge(comptime metric_label: []const u8, comptime T: type) type {
    if (metric_label.len == 0) {
        @compileError("metric labels must not be empty");
    }

    return struct {
        recorded: T,

        pub const label = metric_label;

        pub const Value = T;

        const Self = @This();

        pub fn init(initial: T) Self {
            return .{ .recorded = initial };
        }

        pub fn set(self: *Self, observation: T) void {
            self.recorded = observation;
        }

        pub fn value(self: *const Self) T {
            return self.recorded;
        }
    };
}

pub const unit = struct {
    const std = @import("std");

    const Status = struct {
        ready: bool,
        count: u128,
    };

    test "gauges retain initial and nonfinite values" {
        inline for (.{ f32, f64 }) |T| {
            var gauge = Gauge("load", T).init(0);
            try std.testing.expectEqual(@as(T, 0), gauge.value());

            gauge.set(std.math.nan(T));
            try std.testing.expect(std.math.isNan(gauge.value()));

            gauge.set(std.math.inf(T));
            try std.testing.expectEqual(std.math.inf(T), gauge.value());

            gauge.set(-std.math.inf(T));
            try std.testing.expectEqual(-std.math.inf(T), gauge.value());
        }
    }

    test "gauges store structured values and explicit optional absence" {
        const initial: Status = .{ .ready = true, .count = std.math.maxInt(u128) };
        var gauge = Gauge("status", Status).init(initial);
        try std.testing.expectEqualDeep(initial, gauge.value());

        gauge.set(.{ .ready = false, .count = 0 });
        try std.testing.expectEqualDeep(Status{ .ready = false, .count = 0 }, gauge.value());

        var optional = Gauge("optional", ?u8).init(null);
        try std.testing.expect(optional.value() == null);

        optional.set(0);
        try std.testing.expectEqual(@as(?u8, 0), optional.value());

        optional.set(null);
        try std.testing.expect(optional.value() == null);
    }

    test "gauge slices and pointers borrow caller storage" {
        var bytes = [_]u8{ 1, 2, 3 };
        var slice = Gauge("bytes", []const u8).init(&bytes);

        bytes[1] = 9;

        try std.testing.expectEqual(@as(u8, 9), slice.value()[1]);
        try std.testing.expectEqual(bytes[0..].ptr, slice.value().ptr);

        slice.set(&.{});
        try std.testing.expectEqual(@as(u8, 9), bytes[1]);

        var pointer = Gauge("pointer", *u8).init(&bytes[0]);
        pointer.value().* = 7;

        try std.testing.expectEqual(@as(u8, 7), bytes[0]);
    }
};
