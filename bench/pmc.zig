const std = @import("std");
const builtin = @import("builtin");

const stdx = @import("stdx");

const linux = std.os.linux;
const cpuid = stdx.arch.x86_64.cpuid;

const Allocator = std.mem.Allocator;

pub const RawEvent = struct {
    label: []const u8,
    encoding: Encoding,

    pub const Encoding = struct {
        type: u32,
        config: u64,
        config1: u64 = 0,
        config2: u64 = 0,
    };
};

pub const Event = union(enum) {
    cycles,
    instructions,
    branches,
    branch_misses,
    cache_references,
    cache_misses,
    raw: RawEvent,

    pub fn label(self: Event) []const u8 {
        return switch (self) {
            .cycles => "cycles",
            .instructions => "instructions",
            .branches => "branches",
            .branch_misses => "branch-misses",
            .cache_references => "cache-references",
            .cache_misses => "cache-misses",
            .raw => |raw| raw.label,
        };
    }

    /// Resolves a generic event by its perf name. Raw events have no generic name.
    pub fn fromName(name: []const u8) ?Event {
        inline for (.{ .cycles, .instructions, .branches, .branch_misses, .cache_references, .cache_misses }) |tag| {
            const event: Event = tag;
            if (std.mem.eql(u8, name, event.label())) {
                return event;
            }
        }

        return null;
    }

    fn attributes(self: Event, leader: bool) linux.perf_event_attr {
        var attr: linux.perf_event_attr = .{
            .type = .HARDWARE,
            .read_format = 1 | 2 | 4 | 8,
            .flags = .{
                .disabled = leader,
                .pinned = leader,
                .exclude_kernel = true,
                .exclude_hv = true,
            },
        };

        attr.config = switch (self) {
            .cycles => @backingInt(linux.PERF.COUNT.HW.CPU_CYCLES),
            .instructions => @backingInt(linux.PERF.COUNT.HW.INSTRUCTIONS),
            .cache_references => @backingInt(linux.PERF.COUNT.HW.CACHE_REFERENCES),
            .cache_misses => @backingInt(linux.PERF.COUNT.HW.CACHE_MISSES),
            .branches => @backingInt(linux.PERF.COUNT.HW.BRANCH_INSTRUCTIONS),
            .branch_misses => @backingInt(linux.PERF.COUNT.HW.BRANCH_MISSES),
            .raw => |raw| blk: {
                attr.type = @fromBackingInt(raw.encoding.type);
                attr.config1 = raw.encoding.config1;
                attr.config2 = raw.encoding.config2;
                break :blk raw.encoding.config;
            },
        };

        return attr;
    }
};

pub const Sample = struct {
    counts: []const u64 = &.{},
    time_enabled_ns: u64 = 0,
    time_running_ns: u64 = 0,

    pub fn wasMultiplexed(self: Sample) bool {
        return self.time_enabled_ns != self.time_running_ns;
    }
};

pub const Affinity = struct {
    previous: Mask,

    pub const Mask = struct {
        words: [16]u64 = @splat(0),

        pub fn contains(self: Mask, cpu: usize) bool {
            if (cpu >= self.words.len * @bitSizeOf(u64)) {
                return false;
            }

            const word = self.words[cpu / @bitSizeOf(u64)];
            const bit = @as(u64, 1) << @intCast(cpu % @bitSizeOf(u64));
            return word & bit != 0;
        }

        pub fn first(self: Mask) ?usize {
            for (self.words, 0..) |word, i| {
                if (word != 0) {
                    return i * 64 + @ctz(word);
                }
            }

            return null;
        }
    };

    pub fn current() !Mask {
        if (builtin.os.tag != .linux) {
            return error.UnsupportedPlatform;
        }

        var native: linux.cpu_set_t = @splat(0);
        try check(linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &native));

        var result: Mask = .{};
        for (0..1024) |cpu| {
            const bits = @bitSizeOf(usize);
            if ((native[cpu / bits] & (@as(usize, 1) << @intCast(cpu % bits))) != 0) {
                result.words[cpu / 64] |= @as(u64, 1) << @intCast(cpu % 64);
            }
        }

        return result;
    }

    fn apply(mask: Mask) !void {
        if (builtin.os.tag != .linux) {
            return error.UnsupportedPlatform;
        }

        var native: linux.cpu_set_t = @splat(0);
        for (0..1024) |cpu| {
            if (mask.contains(cpu)) {
                native[cpu / @bitSizeOf(usize)] |= @as(usize, 1) << @intCast(cpu % @bitSizeOf(usize));
            }
        }

        try check(linux.syscall3(.sched_setaffinity, 0, @sizeOf(linux.cpu_set_t), @intFromPtr(&native)));
    }

    pub fn pin(cpu: usize) !Affinity {
        const previous = try current();
        if (!previous.contains(cpu)) {
            return error.CpuUnavailable;
        }

        var selected: Mask = .{};
        selected.words[cpu / 64] = @as(u64, 1) << @intCast(cpu % 64);
        try apply(selected);

        return .{ .previous = previous };
    }

    pub fn restore(self: Affinity) !void {
        try apply(self.previous);
    }
};

pub const CpuIdentity = struct {
    architecture: []const u8 = @tagName(builtin.cpu.arch),
    vendor: [12]u8 = @splat(0),
    family: ?u32 = null,
    model: ?u32 = null,
    stepping: ?u32 = null,

    pub fn collect() !CpuIdentity {
        if (builtin.os.tag != .linux) {
            return error.UnsupportedPlatform;
        }

        var result: CpuIdentity = .{};
        if (builtin.cpu.arch == .x86_64) {
            result.vendor = cpuid.vendorString();

            if (cpuid.maxBasicLeaf() >= 1) {
                const version = cpuid.version();
                result.family = version.family;
                result.model = version.model;
                result.stepping = version.stepping;
            }
        }

        return result;
    }
};

pub const Group = struct {
    fds: []i32 = &.{},
    ids: []u64 = &.{},
    buffer: []u64 = &.{},

    baseline_enabled_ns: u64 = 0,
    baseline_running_ns: u64 = 0,

    pub fn open(gpa: Allocator, events: []const Event) !Group {
        if (events.len == 0) {
            return .{};
        }

        if (builtin.os.tag != .linux) {
            return error.UnsupportedPlatform;
        }

        var group: Group = .{};
        errdefer group.deinit(gpa);

        group.fds = try gpa.alloc(i32, events.len);
        @memset(group.fds, -1);

        group.ids = try gpa.alloc(u64, events.len);

        const values_length = try std.math.mul(usize, 2, events.len);
        const buffer_length = try std.math.add(usize, 3, values_length);
        group.buffer = try gpa.alloc(u64, buffer_length);

        for (events, 0..) |event, index| {
            const leader = index == 0;
            var group_fd: i32 = -1;

            if (!leader) {
                group_fd = group.fds[0];
            }

            var attr = event.attributes(leader);
            const descriptor = linux.perf_event_open(&attr, 0, -1, group_fd, linux.PERF.FLAG.FD_CLOEXEC);
            try check(descriptor);
            group.fds[index] = @intCast(descriptor);

            const id_pointer = @intFromPtr(&group.ids[index]);
            try check(linux.ioctl(group.fds[index], linux.PERF.EVENT_IOC.ID, id_pointer));

            for (group.ids[0..index]) |id| {
                if (id == group.ids[index]) {
                    return error.InvalidCounterRead;
                }
            }
        }

        return group;
    }

    pub fn deinit(self: *Group, gpa: Allocator) void {
        if (builtin.os.tag == .linux) {
            if (self.fds.len != 0 and self.fds[0] >= 0) {
                _ = linux.ioctl(self.fds[0], linux.PERF.EVENT_IOC.DISABLE, linux.PERF.IOC_FLAG_GROUP);
            }

            for (self.fds) |fd| {
                if (fd >= 0) {
                    _ = linux.close(fd);
                }
            }
        }

        gpa.free(self.buffer);
        gpa.free(self.ids);
        gpa.free(self.fds);

        self.* = .{};
    }

    fn control(self: *Group, request: u32) !void {
        try check(linux.ioctl(self.fds[0], request, linux.PERF.IOC_FLAG_GROUP));
    }

    pub fn start(self: *Group) !void {
        if (self.fds.len == 0) {
            return;
        }

        try self.control(linux.PERF.EVENT_IOC.RESET);
        try self.read();

        self.baseline_enabled_ns = self.buffer[1];
        self.baseline_running_ns = self.buffer[2];

        try self.control(linux.PERF.EVENT_IOC.ENABLE);
    }

    pub fn stop(self: *Group, destination: []u64) !Sample {
        if (self.fds.len == 0) {
            return .{};
        }

        try self.control(linux.PERF.EVENT_IOC.DISABLE);

        try self.read();
        try subtractBaseline(self.buffer, self.baseline_enabled_ns, self.baseline_running_ns);

        return parse(self.buffer, self.ids, destination);
    }

    fn read(self: *Group) !void {
        const bytes = std.mem.sliceAsBytes(self.buffer);
        const rc = linux.read(self.fds[0], bytes.ptr, bytes.len);
        try check(rc);

        if (rc != bytes.len or self.buffer[0] != self.ids.len) {
            return error.InvalidCounterRead;
        }
    }

    fn subtractBaseline(words: []u64, enabled: u64, running: u64) !void {
        if (words[1] < enabled or words[2] < running) {
            return error.InvalidCounterRead;
        }

        words[1] -= enabled;
        words[2] -= running;
    }

    fn parse(words: []const u64, ids: []const u64, destination: []u64) !Sample {
        if (destination.len != ids.len or words.len != 3 + 2 * ids.len or words[0] != ids.len) {
            return error.InvalidCounterRead;
        }

        if (words[2] == 0) {
            return error.CounterNotRunning;
        }

        if (words[1] != words[2]) {
            return error.CounterMultiplexed;
        }

        for (0..ids.len) |entry| {
            const id = words[4 + 2 * entry];
            for (0..entry) |previous| {
                if (words[4 + 2 * previous] == id) {
                    return error.InvalidCounterRead;
                }
            }

            const index = std.mem.indexOfScalar(u64, ids, id) orelse return error.InvalidCounterRead;
            destination[index] = words[3 + 2 * entry];
        }

        return .{
            .counts = destination,
            .time_enabled_ns = words[1],
            .time_running_ns = words[2],
        };
    }
};

fn check(rc: usize) !void {
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .PERM, .ACCES => return error.CounterPermissionDenied,
        .NOSYS => return error.UnsupportedPlatform,
        .NOENT, .NODEV, .OPNOTSUPP => return error.CounterUnsupported,
        .INVAL => return error.InvalidCounterConfiguration,
        .BUSY, .NOSPC => return error.CounterUnavailable,
        .INTR => return error.CounterInterrupted,
        else => return error.CounterSystemFailure,
    }
}

pub const unit = struct {
    const testing = std.testing;

    test "group read maps IDs to requested order" {
        var counts: [2]u64 = undefined;
        const sample = try Group.parse(&.{ 2, 100, 100, 7, 22, 9, 11 }, &.{ 11, 22 }, &counts);
        try testing.expectEqualSlices(u64, &.{ 9, 7 }, sample.counts);
    }

    test "group read rejects malformed and multiplexed samples" {
        var counts: [2]u64 = undefined;
        try testing.expectError(error.InvalidCounterRead, Group.parse(&.{ 2, 100, 100, 7, 11, 9, 11 }, &.{ 11, 22 }, &counts));
        try testing.expectError(error.InvalidCounterRead, Group.parse(&.{ 2, 100, 100, 7, 11, 9, 33 }, &.{ 11, 22 }, &counts));
        try testing.expectError(error.InvalidCounterRead, Group.parse(&.{ 1, 100, 100, 7, 11, 9, 22 }, &.{ 11, 22 }, &counts));
        try testing.expectError(error.CounterNotRunning, Group.parse(&.{ 2, 100, 0, 7, 11, 9, 22 }, &.{ 11, 22 }, &counts));
        try testing.expectError(error.CounterMultiplexed, Group.parse(&.{ 2, 100, 99, 7, 11, 9, 22 }, &.{ 11, 22 }, &counts));
        try testing.expectError(error.InvalidCounterRead, Group.parse(&.{ 2, 100, 100, 7, 11 }, &.{ 11, 22 }, &counts));
    }

    test "empty groups require no platform operations" {
        var group = try Group.open(testing.allocator, &.{});
        defer group.deinit(testing.allocator);
        try group.start();
        const sample = try group.stop(&.{});
        try testing.expectEqual(@as(usize, 0), sample.counts.len);
    }

    test "affinity masks preserve CPU indexes" {
        var mask: Affinity.Mask = .{};
        try testing.expectEqual(@as(?usize, null), mask.first());
        mask.words[2] = 8;
        try testing.expect(mask.contains(131));
        try testing.expect(!mask.contains(1024));
        try testing.expectEqual(@as(?usize, 131), mask.first());
    }

    test "event attributes preserve raw encoding and user scope" {
        const event: Event = .{ .raw = .{
            .label = "raw",
            .encoding = .{ .type = 19, .config = 42, .config1 = 87, .config2 = 99 },
        } };
        const attr = event.attributes(true);
        try testing.expectEqual(@as(u32, 19), @backingInt(attr.type));
        try testing.expectEqual(@as(u64, 42), attr.config);
        try testing.expectEqual(@as(u64, 87), attr.config1);
        try testing.expectEqual(@as(u64, 99), attr.config2);
        try testing.expect(attr.flags.pinned and attr.flags.disabled);
        try testing.expect(attr.flags.exclude_kernel and attr.flags.exclude_hv);
        try testing.expect(!attr.flags.inherit and !attr.flags.exclude_user);
        const follower = Event.attributes(.instructions, false);
        try testing.expect(!follower.flags.pinned);
    }

    test "repeated intervals use timing deltas rather than cumulative time" {
        var counts: [1]u64 = undefined;
        var words = [_]u64{ 1, 150, 130, 42, 11 };
        try Group.subtractBaseline(&words, 100, 80);
        const sample = try Group.parse(&words, &.{11}, &counts);
        try testing.expectEqual(@as(u64, 50), sample.time_enabled_ns);
        try testing.expectEqual(@as(u64, 50), sample.time_running_ns);
        try testing.expect(!sample.wasMultiplexed());
        words = .{ 1, 200, 170, 42, 11 };
        try Group.subtractBaseline(&words, 150, 130);
        try testing.expectError(error.CounterMultiplexed, Group.parse(&words, &.{11}, &counts));
        words = .{ 1, 150, 130, 42, 11 };
        try Group.subtractBaseline(&words, 150, 130);
        try testing.expectError(error.CounterNotRunning, Group.parse(&words, &.{11}, &counts));
        try testing.expectError(error.InvalidCounterRead, Group.subtractBaseline(&words, 1, 1));
    }

    test "hardware counters with explicit root opt-in" {
        const root = @import("root");
        if (!@hasDecl(root, "pmc_hardware_tests")) {
            return error.SkipZigTest;
        }
        if (!root.pmc_hardware_tests) {
            return error.SkipZigTest;
        }
        var group = Group.open(testing.allocator, &.{.cycles}) catch |err| switch (err) {
            error.CounterPermissionDenied, error.CounterUnsupported, error.UnsupportedPlatform => return error.SkipZigTest,
            else => return err,
        };
        defer group.deinit(testing.allocator);
        try group.start();
        var counts: [1]u64 = undefined;
        _ = try group.stop(&counts);
    }

    test "affinity pin and restore with explicit root opt-in" {
        const root = @import("root");
        if (!@hasDecl(root, "pmc_hardware_tests")) {
            return error.SkipZigTest;
        }
        if (!root.pmc_hardware_tests) {
            return error.SkipZigTest;
        }
        if (builtin.os.tag != .linux) {
            return error.SkipZigTest;
        }
        const previous = try Affinity.current();
        const cpu = previous.first() orelse return error.CpuUnavailable;
        const affinity = try Affinity.pin(cpu);
        errdefer affinity.restore() catch {};
        const pinned = try Affinity.current();
        try testing.expectEqual(cpu, pinned.first().?);
        for (0..1024) |index| {
            try testing.expectEqual(index == cpu, pinned.contains(index));
        }
        _ = try CpuIdentity.collect();
        try affinity.restore();
        const restored = try Affinity.current();
        try testing.expectEqualSlices(u64, &previous.words, &restored.words);
    }
};
