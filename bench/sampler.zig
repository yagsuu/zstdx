const std = @import("std");

const stdx = @import("stdx");

const pmc = @import("pmc.zig");

const Activity = Platform.Activity;
const Clock = stdx.time.Clock;
const Counter = pmc.Counter;
const Counts = pmc.Counts;
const Duration = stdx.time.Duration;
const Instant = stdx.time.Instant;
const Platform = @import("platform.zig").Platform;

pub fn Sampler(comptime ClockBackend: type, comptime Backend: type) type {
    return struct {
        clock: Clock(ClockBackend),
        group: ?CounterGroup,

        const Self = @This();
        const CounterGroup = Backend.CounterGroup;

        pub const Error = CounterGroup.Error;

        pub const Reading = struct {
            elapsed: Duration,
            counts: Counts,
            activity: Activity,
        };

        pub const Scope = struct {
            sampler: *Self,
            activity: Activity,
            snapshot: ?CounterGroup.Snapshot,
            start: Instant,

            pub fn end(scope: Scope) Error!Reading {
                const finish = scope.sampler.clock.now();
                const snapshot = try scope.sampler.read();
                const activity = Backend.Activity.read();

                var counts: Counts = .{};
                if (snapshot) |reached| {
                    counts = reached.since(scope.snapshot.?);
                }

                return .{
                    .elapsed = finish.since(scope.start),
                    .counts = counts,
                    .activity = activity.since(scope.activity),
                };
            }
        };

        pub fn init(clock: ClockBackend, counters: []const Counter) Error!Self {
            var group: ?CounterGroup = null;
            if (counters.len != 0) {
                group = try CounterGroup.open(counters);
            }

            return .{ .clock = .init(clock), .group = group };
        }

        pub fn deinit(self: *Self) void {
            if (self.group) |*group| {
                group.close();
            }

            self.* = undefined;
        }

        pub fn begin(self: *Self) Error!Scope {
            const activity = Backend.Activity.read();
            const snapshot = try self.read();

            return .{ .sampler = self, .activity = activity, .snapshot = snapshot, .start = self.clock.now() };
        }

        fn read(self: *const Self) Error!?CounterGroup.Snapshot {
            const group = &(self.group orelse return null);
            return try group.read();
        }
    };
}

pub const unit = struct {
    const testing = std.testing;

    const Step = enum { activity, counters, clock };

    const Script = struct {
        var steps: [8]Step = undefined;
        var len: usize = 0;
        var reads: u64 = 0;
        var fail_at: ?u64 = null;

        fn record(step: Step) void {
            steps[len] = step;
            len += 1;
        }
    };

    const FakeClock = struct {
        tick: u64 = 0,

        pub fn now(self: *FakeClock) Instant {
            Script.record(.clock);
            self.tick += 1;

            return Instant.fromNanos(@intCast(self.tick));
        }
    };

    const ScriptedGroup = struct {
        pub const Error = error{CounterUnavailable};

        pub const Snapshot = struct {
            reads: u64,

            pub fn since(end: Snapshot, start: Snapshot) Counts {
                var counts: Counts = .{ .complete = false };
                counts.values.appendAssumeCapacity(end.reads - start.reads);

                return counts;
            }
        };

        pub fn open(_: []const Counter) Error!ScriptedGroup {
            return .{};
        }

        pub fn read(_: *const ScriptedGroup) Error!Snapshot {
            Script.record(.counters);
            Script.reads += 1;

            if (Script.fail_at == Script.reads) {
                return error.CounterUnavailable;
            }

            return .{ .reads = Script.reads };
        }

        pub fn close(_: *ScriptedGroup) void {}
    };

    const ScriptedBackend = struct {
        pub const CounterGroup = ScriptedGroup;

        pub const Activity = struct {
            pub fn read() Platform.Activity {
                Script.record(.activity);
                return .{};
            }
        };
    };

    const TestSampler = Sampler(*FakeClock, ScriptedBackend);

    test "scopes nest the clock inside counters and activity and time only the region" {
        Script.len = 0;
        Script.reads = 0;

        var clock: FakeClock = .{};
        var sampler = try TestSampler.init(&clock, &.{.cycles});
        defer sampler.deinit();

        const scope = try sampler.begin();
        clock.tick += 40;
        const reading = try scope.end();

        try testing.expectEqualSlices(
            Step,
            &.{ .activity, .counters, .clock, .clock, .counters, .activity },
            Script.steps[0..Script.len],
        );
        try testing.expectEqual(@as(i64, 41), reading.elapsed.nanos());
        try testing.expectEqualSlices(u64, &.{1}, reading.counts.slice());
        try testing.expect(!reading.counts.complete);
    }

    test "scopes without counters skip the group and report complete empty counts" {
        Script.len = 0;

        var clock: FakeClock = .{};
        var sampler = try TestSampler.init(&clock, &.{});
        defer sampler.deinit();

        const reading = try (try sampler.begin()).end();

        try testing.expectEqualSlices(Step, &.{ .activity, .clock, .clock, .activity }, Script.steps[0..Script.len]);
        try testing.expectEqual(@as(usize, 0), reading.counts.slice().len);
        try testing.expect(reading.counts.complete);
    }

    test "counter read failures propagate from both ends of a scope" {
        var clock: FakeClock = .{};
        var sampler = try TestSampler.init(&clock, &.{.cycles});
        defer sampler.deinit();

        defer Script.fail_at = null;

        inline for (.{ 1, 2 }) |failing_read| {
            Script.len = 0;
            Script.reads = 0;
            Script.fail_at = failing_read;

            const outcome = if (sampler.begin()) |scope| scope.end() else |err| err;
            try testing.expectError(error.CounterUnavailable, outcome);
        }
    }
};
