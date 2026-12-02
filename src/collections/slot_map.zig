//! Generational handles over direct slots.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub fn SlotMap(comptime T: type) type {
    return struct {
        const FreeLink = enum(u32) {
            none = std.math.maxInt(u32),
            _,
        };

        const Generation = packed struct(u32) {
            alive: u1,
            gen: u31,
        };

        pub const Handle = packed struct(u64) {
            index: u32,
            generation: Generation,
        };

        pub const Slot = struct {
            generation: Generation,
            storage: union {
                value: T,
                next_free: FreeLink,
            },

            comptime {
                if (@sizeOf(T) == 0) {
                    @compileError("SlotMap element type must have nonzero size");
                }
            }
        };

        pub const Entry = struct {
            handle: Handle,
            value: *const T,
        };

        pub const EntryMut = struct {
            handle: Handle,
            value: *T,
        };

        pub const Iterator = struct {
            slots: []const Slot,
            index: usize = 0,

            pub fn next(self: *Iterator) ?Entry {
                while (self.index < self.slots.len) {
                    const index = self.index;

                    self.index += 1;

                    const slot = &self.slots[index];
                    if (slot.generation.alive == 1) {
                        return .{
                            .handle = .{ .index = @intCast(index), .generation = slot.generation },
                            .value = &slot.storage.value,
                        };
                    }
                }

                return null;
            }
        };

        pub const IteratorMut = struct {
            slots: []Slot,
            index: usize = 0,

            pub fn next(self: *IteratorMut) ?EntryMut {
                while (self.index < self.slots.len) {
                    const index = self.index;

                    self.index += 1;

                    const slot = &self.slots[index];
                    if (slot.generation.alive == 1) {
                        return .{
                            .handle = .{ .index = @intCast(index), .generation = slot.generation },
                            .value = &slot.storage.value,
                        };
                    }
                }

                return null;
            }
        };

        pub const Bounded = struct {
            slots: []Slot,
            count: usize = 0,
            retired: usize = 0,
            free_head: FreeLink = .none,

            const Self = @This();

            pub fn init(slots: []Slot) Self {
                std.debug.assert(slots.len <= std.math.maxInt(u32));
                return .{ .slots = slots, .free_head = Impl.initSlots(T, slots, 0, .none) };
            }

            pub fn len(self: *const Self) usize {
                return self.count;
            }

            pub fn capacity(self: *const Self) usize {
                return self.slots.len - self.retired;
            }

            pub fn remaining(self: *const Self) usize {
                return self.capacity() - self.len();
            }

            pub fn isEmpty(self: *const Self) bool {
                return self.len() == 0;
            }

            pub fn isFull(self: *const Self) bool {
                return self.remaining() == 0;
            }

            pub fn insert(self: *Self, value: T) error{Full}!Handle {
                if (self.isFull()) {
                    return error.Full;
                }

                return Impl.insert(T, self.slots, &self.count, &self.free_head, value);
            }

            pub fn contains(self: *const Self, handle: Handle) bool {
                return Impl.contains(T, self.slots, handle);
            }

            pub fn get(self: *const Self, handle: Handle) ?*const T {
                return Impl.get(T, self.slots, handle);
            }

            pub fn getMut(self: *Self, handle: Handle) ?*T {
                return Impl.getMut(T, self.slots, handle);
            }

            pub fn remove(self: *Self, handle: Handle) ?T {
                return Impl.remove(T, self.slots, &self.count, &self.retired, &self.free_head, handle);
            }

            pub fn clearRetainingCapacity(self: *Self) void {
                Impl.clearRetainingCapacity(T, self.slots, &self.count, &self.retired, &self.free_head);
            }

            pub fn iterator(self: *const Self) Iterator {
                return .{ .slots = self.slots };
            }

            pub fn iteratorMut(self: *Self) IteratorMut {
                return .{ .slots = self.slots };
            }

            pub fn assertValid(self: *const Self) void {
                Impl.assertValid(T, self.slots, self.count, self.retired, self.free_head);
            }
        };

        pub const Unmanaged = struct {
            slots: []Slot = &.{},
            count: usize = 0,
            retired: usize = 0,
            free_head: FreeLink = .none,

            const Self = @This();

            pub fn init() Self {
                return .{};
            }

            pub fn deinit(self: *Self, allocator: Allocator) void {
                allocator.free(self.slots);
                self.* = undefined;
            }

            pub fn len(self: *const Self) usize {
                return self.count;
            }

            pub fn capacity(self: *const Self) usize {
                return self.slots.len - self.retired;
            }

            pub fn remaining(self: *const Self) usize {
                return self.capacity() - self.len();
            }

            pub fn isEmpty(self: *const Self) bool {
                return self.len() == 0;
            }

            pub fn isFull(self: *const Self) bool {
                return self.remaining() == 0;
            }

            /// Reserves usable capacity. Growth invalidates pointers, but preserves handles.
            pub fn ensureTotalCapacity(self: *Self, allocator: Allocator, capacity_items: usize) Allocator.Error!void {
                if (capacity_items <= self.capacity()) {
                    return;
                }

                const max_slots = @min(std.math.maxInt(u32), std.math.maxInt(usize) / @sizeOf(Slot));
                if (capacity_items > max_slots - self.retired) {
                    return error.OutOfMemory;
                }

                const required = capacity_items + self.retired;
                const grown = self.slots.len +| (self.slots.len / 2 +| 8);
                const allocation_size = @max(required, @min(grown, max_slots));
                const previous_length = self.slots.len;
                const slots = try allocator.realloc(self.slots, allocation_size);
                const free_head = Impl.initSlots(T, slots, previous_length, self.free_head);

                self.slots = slots;
                self.free_head = free_head;
            }

            pub fn insert(self: *Self, allocator: Allocator, value: T) Allocator.Error!Handle {
                if (self.isFull()) {
                    try self.ensureTotalCapacity(allocator, self.capacity() + 1);
                }

                return self.insertAssumeCapacity(value);
            }

            pub fn insertAssumeCapacity(self: *Self, value: T) Handle {
                return Impl.insert(T, self.slots, &self.count, &self.free_head, value);
            }

            pub fn contains(self: *const Self, handle: Handle) bool {
                return Impl.contains(T, self.slots, handle);
            }

            pub fn get(self: *const Self, handle: Handle) ?*const T {
                return Impl.get(T, self.slots, handle);
            }

            pub fn getMut(self: *Self, handle: Handle) ?*T {
                return Impl.getMut(T, self.slots, handle);
            }

            pub fn remove(self: *Self, handle: Handle) ?T {
                return Impl.remove(T, self.slots, &self.count, &self.retired, &self.free_head, handle);
            }

            pub fn clearRetainingCapacity(self: *Self) void {
                Impl.clearRetainingCapacity(T, self.slots, &self.count, &self.retired, &self.free_head);
            }

            pub fn iterator(self: *const Self) Iterator {
                return .{ .slots = self.slots };
            }

            pub fn iteratorMut(self: *Self) IteratorMut {
                return .{ .slots = self.slots };
            }

            pub fn assertValid(self: *const Self) void {
                Impl.assertValid(T, self.slots, self.count, self.retired, self.free_head);
            }
        };
    };
}

const Impl = struct {
    fn initSlots(
        comptime T: type,
        slots: []SlotMap(T).Slot,
        start: usize,
        tail: SlotMap(T).FreeLink,
    ) SlotMap(T).FreeLink {
        std.debug.assert(start <= slots.len);
        std.debug.assert(slots.len <= std.math.maxInt(u32));

        if (start == slots.len) {
            return tail;
        }

        for (slots[start..], start..) |*slot, index| {
            var next = tail;
            if (index + 1 < slots.len) {
                next = @fromBackingInt(@as(u32, @intCast(index + 1)));
            }

            slot.* = .{
                .generation = .{ .alive = 0, .gen = 1 },
                .storage = .{ .next_free = next },
            };
        }

        return @fromBackingInt(@as(u32, @intCast(start)));
    }

    fn insert(
        comptime T: type,
        slots: []SlotMap(T).Slot,
        count: *usize,
        free_head: *SlotMap(T).FreeLink,
        value: T,
    ) SlotMap(T).Handle {
        std.debug.assert(free_head.* != .none);

        const index = @backingInt(free_head.*);
        const slot = &slots[index];

        free_head.* = slot.storage.next_free;

        slot.storage = .{ .value = value };
        slot.generation.alive = 1;

        count.* += 1;

        return .{ .index = index, .generation = slot.generation };
    }

    fn contains(comptime T: type, slots: []const SlotMap(T).Slot, handle: SlotMap(T).Handle) bool {
        if (handle.index >= slots.len or handle.generation.alive == 0) {
            return false;
        }

        const generation = slots[handle.index].generation;
        return generation.alive == 1 and generation.gen == handle.generation.gen;
    }

    fn get(comptime T: type, slots: []const SlotMap(T).Slot, handle: SlotMap(T).Handle) ?*const T {
        if (!contains(T, slots, handle)) {
            return null;
        }

        return &slots[handle.index].storage.value;
    }

    fn getMut(comptime T: type, slots: []SlotMap(T).Slot, handle: SlotMap(T).Handle) ?*T {
        if (!contains(T, slots, handle)) {
            return null;
        }

        return &slots[handle.index].storage.value;
    }

    fn remove(
        comptime T: type,
        slots: []SlotMap(T).Slot,
        count: *usize,
        retired: *usize,
        free_head: *SlotMap(T).FreeLink,
        handle: SlotMap(T).Handle,
    ) ?T {
        if (!contains(T, slots, handle)) {
            return null;
        }

        const value = slots[handle.index].storage.value;
        release(T, slots, count, retired, free_head, handle.index);
        return value;
    }

    fn release(
        comptime T: type,
        slots: []SlotMap(T).Slot,
        count: *usize,
        retired: *usize,
        free_head: *SlotMap(T).FreeLink,
        index: u32,
    ) void {
        const slot = &slots[index];
        count.* -= 1;
        slot.generation.alive = 0;

        if (slot.generation.gen == std.math.maxInt(u31)) {
            slot.generation.gen = 0;
            slot.storage = undefined;
            retired.* += 1;
            return;
        }

        slot.generation.gen += 1;
        slot.storage = .{ .next_free = free_head.* };
        free_head.* = @fromBackingInt(index);
    }

    fn clearRetainingCapacity(
        comptime T: type,
        slots: []SlotMap(T).Slot,
        count: *usize,
        retired: *usize,
        free_head: *SlotMap(T).FreeLink,
    ) void {
        for (slots, 0..) |*slot, index| {
            if (slot.generation.alive == 1) {
                release(T, slots, count, retired, free_head, @intCast(index));
            }
        }
    }

    fn assertValid(
        comptime T: type,
        slots: []const SlotMap(T).Slot,
        count: usize,
        retired: usize,
        free_head: SlotMap(T).FreeLink,
    ) void {
        std.debug.assert(slots.len <= std.math.maxInt(u32));

        var live: usize = 0;
        var exhausted: usize = 0;
        for (slots) |*slot| {
            if (slot.generation.alive == 1) {
                std.debug.assert(slot.generation.gen != 0);
                live += 1;
            } else if (slot.generation.gen == 0) {
                exhausted += 1;
            }
        }

        std.debug.assert(live == count);
        std.debug.assert(exhausted == retired);

        var free: usize = 0;
        var link = free_head;
        while (link != .none) {
            const index = @backingInt(link);
            std.debug.assert(index < slots.len);

            const slot = &slots[index];
            std.debug.assert(slot.generation.alive == 0 and slot.generation.gen != 0);

            free += 1;
            std.debug.assert(free <= slots.len - live - exhausted);

            link = slot.storage.next_free;
        }

        std.debug.assert(free == slots.len - live - exhausted);
    }
};

pub const unit = struct {
    const testing = std.testing;
    const Map = SlotMap(u64);

    const Entity = struct {
        parent: ?Entities.Handle,
        value: u64,
    };

    const Entities = SlotMap(Entity);

    const Aligned = struct {
        bytes: [32]u8 align(64),
    };

    fn allocationFailures(allocator: Allocator) !void {
        var map = Map.Unmanaged.init();
        defer map.deinit(allocator);

        const first = try map.insert(allocator, 11);
        try map.ensureTotalCapacity(allocator, 64);
        const second = map.insertAssumeCapacity(22);

        try testing.expectEqual(@as(u64, 11), map.get(first).?.*);
        try testing.expectEqual(@as(u64, 22), map.get(second).?.*);
        try testing.expectEqual(@as(?u64, 11), map.remove(first));
        map.assertValid();
    }

    test "SlotMap rejects stale and malformed handles without disturbing live values" {
        var slots: [2]Map.Slot = undefined;
        var map = Map.Bounded.init(&slots);
        const first = try map.insert(11);
        const second = try map.insert(22);
        const second_pointer = map.get(second).?;

        try testing.expect(map.isFull());
        try testing.expectError(error.Full, map.insert(33));
        try testing.expectEqual(@as(?u64, 11), map.remove(first));
        try testing.expectEqual(@as(?u64, null), map.remove(first));
        try testing.expect(map.get(first) == null);
        try testing.expect(map.getMut(first) == null);

        const replacement = try map.insert(33);
        try testing.expectEqual(first.index, replacement.index);
        try testing.expect(first.generation.gen != replacement.generation.gen);
        try testing.expect(!map.contains(first));
        try testing.expect(map.get(second).? == second_pointer);
        try testing.expectEqual(@as(u64, 22), second_pointer.*);

        const malformed = [_]Map.Handle{
            .{ .index = std.math.maxInt(u32), .generation = second.generation },
            .{ .index = second.index, .generation = .{ .alive = 0, .gen = 0 } },
            .{ .index = second.index, .generation = .{ .alive = 0, .gen = second.generation.gen } },
            .{ .index = second.index, .generation = .{ .alive = 1, .gen = second.generation.gen + 1 } },
        };

        for (malformed) |handle| {
            try testing.expect(!map.contains(handle));
            try testing.expect(map.remove(handle) == null);
        }

        map.assertValid();
    }

    test "SlotMap clear preserves history and reuses capacity" {
        var slots: [3]Map.Slot = undefined;
        var map = Map.Bounded.init(&slots);
        const first = try map.insert(10);
        const second = try map.insert(20);
        _ = map.remove(first);

        map.clearRetainingCapacity();
        map.clearRetainingCapacity();

        try testing.expect(map.isEmpty());
        try testing.expectEqual(@as(usize, 3), map.capacity());
        try testing.expectEqual(@as(usize, 3), map.remaining());
        try testing.expect(!map.contains(first));
        try testing.expect(!map.contains(second));

        for (0..3) |value| {
            _ = try map.insert(value);
        }

        try testing.expect(!map.contains(first));
        try testing.expect(!map.contains(second));
        map.assertValid();
    }

    test "SlotMap exhausted generations retire slots on removal and clear" {
        var slots: [2]Map.Slot = undefined;
        var map = Map.Bounded.init(&slots);
        var first = try map.insert(10);
        first.generation.gen = std.math.maxInt(u31) - 1;
        slots[first.index].generation = first.generation;

        try testing.expectEqual(@as(?u64, 10), map.remove(first));
        const last = try map.insert(11);
        try testing.expectEqual(@as(u1, 1), last.generation.alive);
        try testing.expectEqual(std.math.maxInt(u31), last.generation.gen);
        try testing.expectEqual(@as(?u64, 11), map.remove(last));
        try testing.expectEqual(@as(usize, 1), map.capacity());

        var second = try map.insert(20);
        second.generation.gen = std.math.maxInt(u31);
        slots[second.index].generation = second.generation;
        map.clearRetainingCapacity();

        try testing.expect(map.isEmpty());
        try testing.expect(map.isFull());
        try testing.expectEqual(@as(usize, 0), map.capacity());
        try testing.expectError(error.Full, map.insert(30));
        try testing.expect(!map.contains(first));
        try testing.expect(!map.contains(last));
        try testing.expect(!map.contains(second));
        map.assertValid();
    }

    test "SlotMap iterators skip vacancies and expose matching handles" {
        var slots: [4]Map.Slot = undefined;
        var map = Map.Bounded.init(&slots);
        const first = try map.insert(10);
        const removed = try map.insert(20);
        const third = try map.insert(30);
        _ = map.remove(removed);

        var mutable = map.iteratorMut();
        while (mutable.next()) |entry| {
            try testing.expect(map.getMut(entry.handle).? == entry.value);
            entry.value.* += 1;
        }

        var iterator = map.iterator();
        const a = iterator.next().?;
        const b = iterator.next().?;
        try testing.expectEqual(first, a.handle);
        try testing.expectEqual(third, b.handle);
        try testing.expectEqual(@as(u64, 11), a.value.*);
        try testing.expectEqual(@as(u64, 31), b.value.*);
        try testing.expect(iterator.next() == null);
        try testing.expect(iterator.next() == null);
        map.assertValid();
    }

    test "SlotMap zero capacity rejects insertion and has empty iterators" {
        var map = Map.Bounded.init(&.{});
        try testing.expect(map.isEmpty());
        try testing.expect(map.isFull());
        try testing.expectError(error.Full, map.insert(1));

        var iterator = map.iterator();
        var mutable = map.iteratorMut();
        try testing.expect(iterator.next() == null);
        try testing.expect(mutable.next() == null);
        map.clearRetainingCapacity();
        map.assertValid();
    }

    test "SlotMap growth preserves handles and retired history" {
        var map = Map.Unmanaged.init();
        defer map.deinit(testing.allocator);

        var first = try map.insert(testing.allocator, 10);
        const second = try map.insert(testing.allocator, 20);
        try map.ensureTotalCapacity(testing.allocator, 64);
        try testing.expectEqual(@as(u64, 10), map.get(first).?.*);
        map.getMut(second).?.* = 21;

        first.generation.gen = std.math.maxInt(u31);
        map.slots[first.index].generation = first.generation;
        _ = map.remove(first);
        const capacity = map.capacity();
        try map.ensureTotalCapacity(testing.allocator, capacity + 1);

        try testing.expect(map.capacity() >= capacity + 1);
        try testing.expect(!map.contains(first));
        try testing.expectEqual(@as(u64, 21), map.get(second).?.*);
        map.clearRetainingCapacity();
        const replacement = map.insertAssumeCapacity(30);
        try testing.expect(replacement.index != first.index);
        try testing.expect(!map.contains(second));
        map.assertValid();
    }

    test "SlotMap moving growth preserves small values, vacancies, and retirement" {
        const Small = SlotMap(u8);
        var moving = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
        const allocator = moving.allocator();
        var map = Small.Unmanaged.init();
        defer map.deinit(allocator);

        const first = try map.insert(allocator, 7);
        const removed = try map.insert(allocator, 19);
        const third = try map.insert(allocator, 31);
        var retired = try map.insert(allocator, 43);
        retired.generation.gen = std.math.maxInt(u31);
        map.slots[retired.index].generation = retired.generation;
        _ = map.remove(removed);
        _ = map.remove(retired);

        const original_address = @intFromPtr(map.slots.ptr);
        try map.ensureTotalCapacity(allocator, map.capacity() + 1);

        try testing.expect(original_address != @intFromPtr(map.slots.ptr));
        try testing.expectEqual(@as(u8, 7), map.get(first).?.*);
        try testing.expectEqual(@as(u8, 31), map.get(third).?.*);
        try testing.expect(!map.contains(removed));
        try testing.expect(!map.contains(retired));

        while (!map.isFull()) {
            const replacement = map.insertAssumeCapacity(99);
            try testing.expect(replacement.index != retired.index);
        }

        try testing.expectEqual(@as(u8, 7), map.get(first).?.*);
        try testing.expectEqual(@as(u8, 31), map.get(third).?.*);
        try testing.expect(!map.contains(removed));
        map.assertValid();
    }

    test "SlotMap moving growth preserves over-aligned values" {
        const AlignedMap = SlotMap(Aligned);
        const values = [_]Aligned{
            .{ .bytes = @splat(0x12) },
            .{ .bytes = @splat(0x34) },
            .{ .bytes = @splat(0x56) },
        };
        var handles: [values.len]AlignedMap.Handle = undefined;
        var moving = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
        const allocator = moving.allocator();
        var map = AlignedMap.Unmanaged.init();
        defer map.deinit(allocator);

        for (values, &handles) |value, *handle| {
            handle.* = try map.insert(allocator, value);
        }

        for (0..2) |_| {
            const original_address = @intFromPtr(map.slots.ptr);
            try map.ensureTotalCapacity(allocator, map.capacity() + 1);

            try testing.expect(original_address != @intFromPtr(map.slots.ptr));
            for (values, handles) |expected, handle| {
                const value = map.get(handle).?;
                try testing.expectEqual(@as(usize, 0), @intFromPtr(value) % @alignOf(Aligned));
                try testing.expectEqualSlices(u8, &expected.bytes, &value.bytes);
            }

            map.assertValid();
        }
    }

    test "SlotMap allocation failure preserves values and free list" {
        var map = Map.Unmanaged.init();
        defer map.deinit(testing.allocator);

        const first = try map.insert(testing.allocator, 10);
        while (!map.isFull()) {
            _ = map.insertAssumeCapacity(20);
        }

        const capacity = map.capacity();
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
        try testing.expectError(error.OutOfMemory, map.insert(failing.allocator(), 30));
        try testing.expectEqual(capacity, map.capacity());
        try testing.expectEqual(capacity, map.len());
        try testing.expectEqual(@as(u64, 10), map.get(first).?.*);
        map.assertValid();

        _ = map.remove(first);
        const replacement = try map.insert(failing.allocator(), 40);

        try testing.expectEqual(@as(u64, 40), map.get(replacement).?.*);
        try testing.expect(!map.contains(first));
        map.assertValid();

        try testing.checkAllAllocationFailures(testing.allocator, allocationFailures, .{});
    }

    test "SlotMap values can contain handles to their own family" {
        var slots: [2]Entities.Slot = undefined;
        var entities = Entities.Bounded.init(&slots);
        const parent = try entities.insert(.{ .parent = null, .value = 10 });
        const child = try entities.insert(.{ .parent = parent, .value = 20 });

        _ = entities.remove(parent);
        const replacement = try entities.insert(.{ .parent = null, .value = 30 });
        const relationship = entities.get(child).?.parent.?;

        try testing.expect(entities.get(relationship) == null);
        try testing.expectEqual(parent.index, replacement.index);
        try testing.expectEqual(@as(u64, 30), entities.get(replacement).?.value);
        entities.assertValid();
    }

    test "SlotMap oversized reservation leaves the map unchanged" {
        var map = Map.Unmanaged.init();
        defer map.deinit(testing.allocator);

        const handle = try map.insert(testing.allocator, 10);
        const capacity = map.capacity();

        try testing.expectError(
            error.OutOfMemory,
            map.ensureTotalCapacity(testing.allocator, std.math.maxInt(usize)),
        );

        try testing.expectEqual(capacity, map.capacity());
        try testing.expectEqual(@as(u64, 10), map.get(handle).?.*);
        map.assertValid();
    }

    test "SlotMap randomized recycling preserves every live value" {
        var slots: [32]Map.Slot = undefined;
        var map = Map.Bounded.init(&slots);
        var handles: [32]?Map.Handle = @splat(null);
        var values: [32]u64 = @splat(0);
        var prng = std.Random.DefaultPrng.init(0x736c6f746d6170);
        const random = prng.random();

        for (0..2048) |_| {
            const index = random.uintLessThan(usize, handles.len);
            if (handles[index]) |handle| {
                try testing.expectEqual(@as(?u64, values[index]), map.remove(handle));
                try testing.expect(!map.contains(handle));
                handles[index] = null;
            } else {
                values[index] = random.int(u64);
                handles[index] = try map.insert(values[index]);
            }

            var count: usize = 0;
            for (handles, values) |handle, value| {
                if (handle) |live| {
                    try testing.expectEqual(value, map.get(live).?.*);
                    count += 1;
                }
            }

            try testing.expectEqual(count, map.len());
            map.assertValid();
        }
    }
};
