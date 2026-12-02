const std = @import("std");

const bench = @import("bench");

const Duration = bench.Duration;
const Io = std.Io;
const IoClock = Io.Clock;

pub const Timestamp = struct {
    ns: i96,

    pub fn durationSince(self: Timestamp, earlier: Timestamp) !Duration {
        const difference = @subWithOverflow(self.ns, earlier.ns);
        if (difference[1] != 0) {
            return error.InvalidClockReading;
        }

        return .{ .ns = std.math.cast(u64, difference[0]) orelse return error.InvalidClockReading };
    }
};

pub const Metadata = struct {
    name: []const u8 = "awake",
    resolution_ns: u64,
};

pub const Clock = struct {
    io: Io,

    pub fn init(io: Io) Clock {
        return .{ .io = io };
    }

    pub fn now(self: Clock) Timestamp {
        return .{ .ns = IoClock.awake.now(self.io).toNanoseconds() };
    }

    pub fn resolution(self: Clock) !Duration {
        const value = try IoClock.awake.resolution(self.io);
        const ns = std.math.cast(u64, value.nanoseconds) orelse return error.InvalidClockResolution;

        if (ns == 0) {
            return error.InvalidClockResolution;
        }

        return .{ .ns = ns };
    }
};

pub const unit = struct {
    test "elapsed duration rejects backward readings and overflow" {
        const start: Timestamp = .{ .ns = 100 };

        try std.testing.expectEqual(@as(u64, 50), (try (Timestamp{ .ns = 150 }).durationSince(start)).ns);
        try std.testing.expectError(error.InvalidClockReading, (Timestamp{ .ns = 99 }).durationSince(start));

        try std.testing.expectError(
            error.InvalidClockReading,
            (Timestamp{ .ns = std.math.maxInt(i96) }).durationSince(.{ .ns = std.math.minInt(i96) }),
        );
    }
};
