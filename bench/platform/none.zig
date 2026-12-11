const std = @import("std");

const pmc = @import("../pmc.zig");

const Counter = pmc.Counter;
const Counts = pmc.Counts;
const CpuId = @import("../cpu.zig").Id;
const Io = std.Io;

pub const Activity = struct {
    pub fn read() Activity {
        return .{};
    }

    pub fn since(_: Activity, _: Activity) Activity {
        return .{};
    }

    pub fn disturbed(_: Activity) bool {
        return false;
    }
};

pub const CounterGroup = struct {
    pub const Error = error{CountersUnsupported};

    pub const Snapshot = struct {
        pub fn since(_: Snapshot, _: Snapshot) Counts {
            return .{};
        }
    };

    pub fn open(_: []const Counter) Error!CounterGroup {
        return error.CountersUnsupported;
    }

    pub fn read(_: *const CounterGroup) Error!Snapshot {
        return .{};
    }

    pub fn close(_: *CounterGroup) void {}
};

pub const Pin = struct {
    pub const Error = error{PinningUnsupported};

    pub fn acquire(requested: ?CpuId) Error!Pin {
        if (requested != null) {
            return error.PinningUnsupported;
        }

        return .{};
    }

    pub fn release(_: Pin) Error!void {}

    pub fn pinned(_: Pin) ?CpuId {
        return null;
    }
};

pub const Frequency = struct {
    pub fn read(_: Io, _: CpuId) ?Frequency {
        return null;
    }

    pub fn variable(_: Frequency) bool {
        return false;
    }
};

pub const unit = struct {
    const testing = std.testing;

    test "inert platform pins nothing, counts nothing, and observes no activity" {
        var pin = try Pin.acquire(null);
        try testing.expectEqual(@as(?CpuId, null), pin.pinned());
        try testing.expectError(error.PinningUnsupported, Pin.acquire(.init(0)));

        try testing.expectError(error.CountersUnsupported, CounterGroup.open(&.{.cycles}));
        try testing.expect(!Activity.read().since(.{}).disturbed());
    }
};
