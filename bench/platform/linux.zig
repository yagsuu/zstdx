const std = @import("std");

const stdx = @import("stdx");

const pmc = @import("../pmc.zig");

const linux = std.os.linux;

const Counter = pmc.Counter;
const Counts = pmc.Counts;
const CpuId = @import("../cpu.zig").Id;
const Io = std.Io;
const List = stdx.collections.List;

pub const Activity = struct {
    preemptions: u64 = 0,
    blocks: u64 = 0,
    minor_faults: u64 = 0,
    major_faults: u64 = 0,

    pub fn read() Activity {
        var usage: linux.rusage = undefined;
        if (linux.errno(linux.getrusage(linux.rusage.THREAD, &usage)) != .SUCCESS) {
            return .{};
        }

        return .{
            .preemptions = @intCast(usage.nivcsw),
            .blocks = @intCast(usage.nvcsw),
            .minor_faults = @intCast(usage.minflt),
            .major_faults = @intCast(usage.majflt),
        };
    }

    pub fn since(end: Activity, start: Activity) Activity {
        return .{
            .preemptions = end.preemptions -| start.preemptions,
            .blocks = end.blocks -| start.blocks,
            .minor_faults = end.minor_faults -| start.minor_faults,
            .major_faults = end.major_faults -| start.major_faults,
        };
    }

    pub fn disturbed(self: Activity) bool {
        return self.preemptions != 0 or self.major_faults != 0;
    }
};

pub const CounterGroup = struct {
    fds: [pmc.counter_count]linux.fd_t,
    len: usize,

    pub const Error = error{
        CounterPermissionDenied,
        CounterUnsupported,
        InvalidCounterConfiguration,
        CounterUnavailable,
        CounterInterrupted,
        CounterSystemFailure,
        InvalidCounterRead,
    };

    pub const Snapshot = struct {
        values: List.Static(u64, pmc.counter_count) = .{},
        enabled_ns: u64 = 0,
        running_ns: u64 = 0,

        pub fn since(end: Snapshot, start: Snapshot) Counts {
            std.debug.assert(end.values.len() == start.values.len());
            std.debug.assert(end.enabled_ns >= start.enabled_ns and end.running_ns >= start.running_ns);

            var result: Counts = .{
                .complete = end.running_ns - start.running_ns == end.enabled_ns - start.enabled_ns,
            };

            for (end.values.slice(), start.values.slice()) |after, before| {
                result.values.appendAssumeCapacity(after - before);
            }

            return result;
        }
    };

    const ReadFormat = packed struct(u64) {
        total_time_enabled: bool = false,
        total_time_running: bool = false,
        id: bool = false,
        group: bool = false,
        _: u60 = 0,
    };

    pub fn open(counters: []const Counter) Error!CounterGroup {
        std.debug.assert(counters.len != 0 and counters.len <= pmc.counter_count);

        var group: CounterGroup = .{ .fds = undefined, .len = 0 };
        errdefer group.close();

        for (counters, 0..) |counter, index| {
            const leader = index == 0;
            var attr = attributes(counter, leader);

            const group_fd = if (leader) -1 else group.fds[0];
            const descriptor = linux.perf_event_open(&attr, 0, -1, group_fd, linux.PERF.FLAG.FD_CLOEXEC);
            try check(descriptor);

            group.fds[index] = @intCast(descriptor);
            group.len += 1;
        }

        return group;
    }

    pub fn read(self: *const CounterGroup) Error!Snapshot {
        var words: [3 + pmc.counter_count]u64 = undefined;
        const bytes = std.mem.sliceAsBytes(words[0 .. 3 + self.len]);

        const rc = linux.read(self.fds[0], bytes.ptr, bytes.len);
        try check(rc);

        if (rc != bytes.len) {
            return error.InvalidCounterRead;
        }

        return parse(words[0 .. 3 + self.len], self.len);
    }

    pub fn close(self: *CounterGroup) void {
        for (self.fds[0..self.len]) |fd| {
            _ = linux.close(fd);
        }

        self.* = undefined;
    }

    fn attributes(counter: Counter, leader: bool) linux.perf_event_attr {
        const format: ReadFormat = .{ .total_time_enabled = true, .total_time_running = true, .group = true };

        return .{
            .type = .HARDWARE,
            .config = hardwareConfig(counter),
            .read_format = @bitCast(format),
            .flags = .{
                .pinned = leader,
                .exclude_kernel = true,
                .exclude_hv = true,
            },
        };
    }

    fn hardwareConfig(counter: Counter) u64 {
        return switch (counter) {
            .cycles => @backingInt(linux.PERF.COUNT.HW.CPU_CYCLES),
            .instructions => @backingInt(linux.PERF.COUNT.HW.INSTRUCTIONS),
            .branches => @backingInt(linux.PERF.COUNT.HW.BRANCH_INSTRUCTIONS),
            .branch_misses => @backingInt(linux.PERF.COUNT.HW.BRANCH_MISSES),
            .cache_references => @backingInt(linux.PERF.COUNT.HW.CACHE_REFERENCES),
            .cache_misses => @backingInt(linux.PERF.COUNT.HW.CACHE_MISSES),
        };
    }

    fn parse(words: []const u64, len: usize) Error!Snapshot {
        if (words.len != 3 + len or words[0] != len) {
            return error.InvalidCounterRead;
        }

        var snapshot: Snapshot = .{ .enabled_ns = words[1], .running_ns = words[2] };
        snapshot.values.appendSlice(words[3..]) catch unreachable;

        return snapshot;
    }

    fn check(rc: usize) Error!void {
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .PERM, .ACCES => return error.CounterPermissionDenied,
            .NOENT, .NODEV, .OPNOTSUPP, .NOSYS => return error.CounterUnsupported,
            .INVAL => return error.InvalidCounterConfiguration,
            .BUSY, .NOSPC => return error.CounterUnavailable,
            .INTR => return error.CounterInterrupted,
            else => return error.CounterSystemFailure,
        }
    }
};

pub const Pin = struct {
    previous: Affinity,
    id: CpuId,

    pub const Error = error{ CpuUnavailable, AffinitySystemFailure };

    const max_cpus = linux.CPU_SETSIZE * 8;

    const Affinity = struct {
        set: Set = .empty,

        const Set = std.bit_set.ArrayBitSet(usize, max_cpus);

        fn get() Error!Affinity {
            var result: Affinity = .{};
            try check(linux.sched_getaffinity(0, @sizeOf(Set), @ptrCast(&result.set.masks)));

            return result;
        }

        fn only(id: CpuId) Error!Affinity {
            if (id.index() >= max_cpus) {
                return error.CpuUnavailable;
            }

            var result: Affinity = .{};
            result.set.set(id.index());

            return result;
        }

        fn apply(self: Affinity) Error!void {
            try check(linux.syscall3(.sched_setaffinity, 0, @sizeOf(Set), @intFromPtr(&self.set.masks)));
        }

        fn contains(self: Affinity, id: CpuId) bool {
            return id.index() < max_cpus and self.set.isSet(id.index());
        }
    };

    pub fn acquire(requested: ?CpuId) Error!Pin {
        const previous = try Affinity.get();
        const id = requested orelse try currentCpu();

        if (!previous.contains(id)) {
            return error.CpuUnavailable;
        }

        try (try Affinity.only(id)).apply();
        return .{ .previous = previous, .id = id };
    }

    pub fn release(self: Pin) Error!void {
        try self.previous.apply();
    }

    pub fn pinned(self: Pin) ?CpuId {
        return self.id;
    }

    fn currentCpu() Error!CpuId {
        var index: u32 = undefined;
        try check(linux.syscall3(.getcpu, @intFromPtr(&index), 0, 0));

        return .init(index);
    }

    fn check(rc: usize) Error!void {
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INVAL => return error.CpuUnavailable,
            else => return error.AffinitySystemFailure,
        }
    }
};

pub const Frequency = struct {
    governor: Governor,

    pub const Governor = enum {
        performance,
        powersave,
        schedutil,
        ondemand,
        conservative,
        userspace,
    };

    pub fn read(io: Io, id: CpuId) ?Frequency {
        var path_buffer: [64]u8 = undefined;
        const path = std.fmt.bufPrint(
            &path_buffer,
            "/sys/devices/system/cpu/cpu{d}/cpufreq/scaling_governor",
            .{id.index()},
        ) catch unreachable;

        var buffer: [32]u8 = undefined;
        const contents = Io.Dir.cwd().readFile(io, path, &buffer) catch return null;
        const governor = std.meta.stringToEnum(Governor, std.mem.trimEnd(u8, contents, "\n")) orelse return null;

        return .{ .governor = governor };
    }

    pub fn variable(self: Frequency) bool {
        return self.governor != .performance;
    }
};

pub const unit = struct {
    const testing = std.testing;

    fn snapshot(values: []const u64, enabled_ns: u64, running_ns: u64) CounterGroup.Snapshot {
        var result: CounterGroup.Snapshot = .{ .enabled_ns = enabled_ns, .running_ns = running_ns };
        result.values.appendSlice(values) catch unreachable;

        return result;
    }

    test "activity intervals subtract, saturate, and classify disturbance" {
        const start: Activity = .{ .preemptions = 4, .blocks = 9, .minor_faults = 100, .major_faults = 1 };

        const steady_end: Activity = .{ .preemptions = 4, .blocks = 12, .minor_faults = 140, .major_faults = 1 };
        const steady = steady_end.since(start);
        try testing.expectEqual(Activity{ .blocks = 3, .minor_faults = 40 }, steady);
        try testing.expect(!steady.disturbed());

        const preempted_end: Activity = .{ .preemptions = 6, .blocks = 9, .minor_faults = 100, .major_faults = 1 };
        const preempted = preempted_end.since(start);
        try testing.expectEqual(@as(u64, 2), preempted.preemptions);
        try testing.expect(preempted.disturbed());

        const faulted_end: Activity = .{ .preemptions = 4, .blocks = 9, .minor_faults = 100, .major_faults = 3 };
        const faulted = faulted_end.since(start);
        try testing.expect(faulted.disturbed());

        try testing.expectEqual(Activity{}, (Activity{ .preemptions = 1 }).since(start));
    }

    test "group reads map values to counters by position" {
        const read = try CounterGroup.parse(&.{ 2, 100, 90, 7, 9 }, 2);
        try testing.expectEqualSlices(u64, &.{ 7, 9 }, read.values.slice());
        try testing.expectEqual(@as(u64, 100), read.enabled_ns);
        try testing.expectEqual(@as(u64, 90), read.running_ns);

        try testing.expectError(error.InvalidCounterRead, CounterGroup.parse(&.{ 1, 100, 100, 7, 9 }, 2));
        try testing.expectError(error.InvalidCounterRead, CounterGroup.parse(&.{ 2, 100, 100, 7 }, 2));
    }

    test "snapshot intervals subtract values and report incomplete scheduling" {
        const start = snapshot(&.{ 10, 20 }, 100, 100);

        const complete = snapshot(&.{ 15, 32 }, 150, 150).since(start);
        try testing.expectEqualSlices(u64, &.{ 5, 12 }, complete.slice());
        try testing.expect(complete.complete);

        try testing.expect(!snapshot(&.{ 15, 32 }, 150, 130).since(start).complete);
        try testing.expect(snapshot(&.{}, 0, 0).since(snapshot(&.{}, 0, 0)).complete);
    }

    test "counter attributes encode the hardware counter, group format, and user scope" {
        const attr = CounterGroup.attributes(.cache_misses, true);
        try testing.expectEqual(linux.PERF.TYPE.HARDWARE, attr.type);
        try testing.expectEqual(@backingInt(linux.PERF.COUNT.HW.CACHE_MISSES), attr.config);
        try testing.expectEqual(@as(u64, 1 | 2 | 8), attr.read_format);
        try testing.expect(attr.flags.pinned and !attr.flags.disabled);
        try testing.expect(attr.flags.exclude_kernel and attr.flags.exclude_hv);
        try testing.expect(!attr.flags.inherit and !attr.flags.exclude_user);

        try testing.expect(!CounterGroup.attributes(.instructions, false).flags.pinned);
    }

    test "affinity sets match the kernel layout and reject ids beyond it" {
        try testing.expectEqual(@sizeOf(linux.cpu_set_t), @sizeOf(Pin.Affinity.Set));

        const single = try Pin.Affinity.only(.init(5));
        try testing.expect(single.contains(.init(5)));
        try testing.expect(!single.contains(.init(4)));
        try testing.expect(!single.contains(.init(Pin.max_cpus)));
        try testing.expectError(error.CpuUnavailable, Pin.Affinity.only(.init(Pin.max_cpus)));
    }

    test "frequency is variable unless the performance governor is active" {
        try testing.expect(!(Frequency{ .governor = .performance }).variable());
        try testing.expect((Frequency{ .governor = .powersave }).variable());
    }
};
