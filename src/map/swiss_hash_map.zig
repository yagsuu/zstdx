const std = @import("std");

const contract = @import("meta").contract;

const Allocator = std.mem.Allocator;

fn HashContextContract(comptime K: type) type {
    return contract.Contract("hash context", .{ .declarations = .{
        .hash = fn (contract.Self, K) u64,
        .eql = fn (contract.Self, K, K) bool,
    } });
}

pub fn SwissHashMap(comptime K: type, comptime V: type, comptime Context: type) type {
    HashContextContract(K).require(Context);

    return struct {
        const alignment = @max(@alignOf(K), @alignOf(V));

        pub const KeyValue = struct { key: K, value: V };
        pub const Entry = struct { key: *const K, value: *const V };
        pub const EntryMut = struct { key: *const K, value: *V };
        pub const GetOrInsertResult = struct { found: bool, key: *const K, value: *V };

        pub const Iterator = struct {
            map: *const Unmanaged,
            index: usize = 0,

            pub fn next(self: *Iterator) ?Entry {
                while (self.index < self.map.slot_count) {
                    const index = self.index;
                    self.index += 1;

                    if (Control.isFull(self.map.allocation[index])) {
                        return .{ .key = &self.map.keys()[index], .value = &self.map.values()[index] };
                    }
                }

                return null;
            }
        };

        pub const IteratorMut = struct {
            map: *Unmanaged,
            index: usize = 0,

            pub fn next(self: *IteratorMut) ?EntryMut {
                while (self.index < self.map.slot_count) {
                    const index = self.index;
                    self.index += 1;

                    if (Control.isFull(self.map.allocation[index])) {
                        return .{ .key = &self.map.keys()[index], .value = &self.map.values()[index] };
                    }
                }

                return null;
            }
        };

        pub const Unmanaged = struct {
            allocation: []align(alignment) u8 = &.{},
            slot_count: usize = 0,
            count: usize = 0,
            deleted: usize = 0,
            context: Context,

            const Self = @This();

            pub fn init(context: Context) Self {
                return .{ .context = context };
            }

            pub fn deinit(self: *Self, allocator: Allocator) void {
                allocator.free(self.allocation);
                self.* = undefined;
            }

            pub fn len(self: *const Self) usize {
                return self.count;
            }

            pub fn capacity(self: *const Self) usize {
                return self.slot_count - self.slot_count / 8;
            }

            pub fn remaining(self: *const Self) usize {
                return self.capacity() - self.count - self.deleted;
            }

            pub fn isEmpty(self: *const Self) bool {
                return self.count == 0;
            }

            pub fn contains(self: *const Self, key: K) bool {
                return Impl.search(false, K, V, Context, self, key, self.context.hash(key)) != null;
            }

            pub fn get(self: *const Self, key: K) ?*const V {
                const result = Impl.search(false, K, V, Context, self, key, self.context.hash(key)) orelse return null;
                return &self.values()[result];
            }

            pub fn getMut(self: *Self, key: K) ?*V {
                const result = Impl.search(false, K, V, Context, self, key, self.context.hash(key)) orelse return null;
                return &self.values()[result];
            }

            pub fn insert(self: *Self, allocator: Allocator, key: K, value: V) Allocator.Error!?V {
                const entry = try self.getOrInsert(allocator, key);
                return replace(entry, value);
            }

            pub fn getOrInsert(self: *Self, allocator: Allocator, key: K) Allocator.Error!GetOrInsertResult {
                const hash = self.context.hash(key);
                switch (Impl.search(true, K, V, Context, self, key, hash)) {
                    .found => |index| return .{
                        .found = true,
                        .key = &self.keys()[index],
                        .value = &self.values()[index],
                    },
                    .vacant => |index| {
                        if (self.allocation[index] == Control.empty and self.remaining() == 0) {
                            return self.insertAfterRebuild(allocator, key, hash);
                        }

                        Impl.insertAt(K, V, Context, self, index, key, hash);
                        return .{
                            .found = false,
                            .key = &self.keys()[index],
                            .value = &self.values()[index],
                        };
                    },
                    .unallocated => return self.insertAfterRebuild(allocator, key, hash),
                }
            }

            pub fn insertAssumeCapacity(self: *Self, key: K, value: V) ?V {
                return replace(self.getOrInsertAssumeCapacity(key), value);
            }

            fn replace(entry: GetOrInsertResult, value: V) ?V {
                if (entry.found) {
                    const previous = entry.value.*;
                    entry.value.* = value;
                    return previous;
                }

                entry.value.* = value;
                return null;
            }

            pub fn getOrInsertAssumeCapacity(self: *Self, key: K) GetOrInsertResult {
                const hash = self.context.hash(key);
                switch (Impl.search(true, K, V, Context, self, key, hash)) {
                    .found => |index| return .{
                        .found = true,
                        .key = &self.keys()[index],
                        .value = &self.values()[index],
                    },
                    .vacant => |index| {
                        std.debug.assert(self.remaining() > 0);
                        Impl.insertAt(K, V, Context, self, index, key, hash);
                        return .{
                            .found = false,
                            .key = &self.keys()[index],
                            .value = &self.values()[index],
                        };
                    },
                    .unallocated => unreachable,
                }
            }

            pub fn ensureTotalCapacity(self: *Self, allocator: Allocator, capacity_items: usize) Allocator.Error!void {
                if (capacity_items <= self.count) {
                    return;
                }

                try self.ensureUnusedCapacity(allocator, capacity_items - self.count);
            }

            pub fn ensureUnusedCapacity(self: *Self, allocator: Allocator, additional_items: usize) Allocator.Error!void {
                if (additional_items <= self.remaining()) {
                    return;
                }

                const required = std.math.add(usize, self.count, additional_items) catch return error.OutOfMemory;
                var slots = @max(Group.width, self.slot_count);

                while (slots - slots / 8 < required) {
                    slots = std.math.mul(usize, slots, 2) catch return error.OutOfMemory;
                }

                try self.rebuild(allocator, slots);
            }

            pub fn remove(self: *Self, key: K) ?KeyValue {
                const result = Impl.search(false, K, V, Context, self, key, self.context.hash(key)) orelse return null;
                const removed: KeyValue = .{ .key = self.keys()[result], .value = self.values()[result] };

                Impl.setControl(self.allocation, self.slot_count, result, Control.deleted);
                self.count -= 1;
                self.deleted += 1;

                return removed;
            }

            pub fn clearRetainingCapacity(self: *Self) void {
                if (self.slot_count != 0) {
                    @memset(self.allocation[0 .. self.slot_count + Group.width], Control.empty);
                }

                self.count = 0;
                self.deleted = 0;
            }

            pub fn iterator(self: *const Self) Iterator {
                return .{ .map = self };
            }

            pub fn iteratorMut(self: *Self) IteratorMut {
                return .{ .map = self };
            }

            pub fn assertValid(self: *const Self) void {
                if (self.slot_count == 0) {
                    std.debug.assert(self.allocation.len == 0 and self.count == 0 and self.deleted == 0);
                    return;
                }

                std.debug.assert(self.slot_count >= Group.width and std.math.isPowerOfTwo(self.slot_count));

                const layout = Layout.init(self.slot_count) catch unreachable;
                std.debug.assert(layout.byte_length == self.allocation.len);

                const keys_view = self.keys();
                var live: usize = 0;
                var deleted: usize = 0;

                for (self.allocation[0..self.slot_count], 0..) |control, index| {
                    if (Control.isFull(control)) {
                        live += 1;
                        const result = Impl.search(
                            false,
                            K,
                            V,
                            Context,
                            self,
                            keys_view[index],
                            self.context.hash(keys_view[index]),
                        );
                        std.debug.assert(result != null and result.? == index);
                    } else if (control == Control.deleted) {
                        deleted += 1;
                    } else {
                        std.debug.assert(control == Control.empty);
                    }

                    if (index < Group.width) {
                        std.debug.assert(self.allocation[self.slot_count + index] == control);
                    }
                }

                std.debug.assert(live == self.count and deleted == self.deleted);
                std.debug.assert(live + deleted <= self.capacity());
            }

            fn keys(self: *const Self) []K {
                const start = Layout.keysOffset(self.slot_count);
                const pointer: [*]K = @ptrCast(@alignCast(self.allocation.ptr + start));
                return pointer[0..self.slot_count];
            }

            fn values(self: *const Self) []V {
                const start = Layout.valuesOffset(self.slot_count);
                const pointer: [*]V = @ptrCast(@alignCast(self.allocation.ptr + start));
                std.debug.assert(@intFromPtr(pointer) != 0);
                return pointer[0..self.slot_count];
            }

            noinline fn insertAfterRebuild(
                self: *Self,
                allocator: Allocator,
                key: K,
                hash: u64,
            ) Allocator.Error!GetOrInsertResult {
                @branchHint(.cold);
                try self.ensureUnusedCapacity(allocator, 1);
                const index = Impl.emptyIndex(self.allocation, self.slot_count, hash);
                Impl.insertAt(K, V, Context, self, index, key, hash);
                return .{
                    .found = false,
                    .key = &self.keys()[index],
                    .value = &self.values()[index],
                };
            }

            noinline fn rebuild(self: *Self, allocator: Allocator, slots: usize) Allocator.Error!void {
                @branchHint(.cold);
                const layout = try Layout.init(slots);
                const allocation = try allocator.alignedAlloc(u8, .fromByteUnits(alignment), layout.byte_length);
                @memset(allocation[0 .. slots + Group.width], Control.empty);

                var replacement: Self = .{ .allocation = allocation, .slot_count = slots, .context = self.context };
                if (self.count != 0) {
                    const old_keys = self.keys();
                    const old_values = self.values();
                    const new_values = replacement.values();

                    for (self.allocation[0..self.slot_count], 0..) |control, index| {
                        if (!Control.isFull(control)) {
                            continue;
                        }

                        const key = old_keys[index];
                        const hash = self.context.hash(key);
                        const destination = Impl.emptyIndex(replacement.allocation, slots, hash);

                        Impl.insertAt(K, V, Context, &replacement, destination, key, hash);
                        new_values[destination] = old_values[index];
                    }
                }

                const previous = self.allocation;
                self.* = replacement;
                allocator.free(previous);
            }
        };

        const Layout = struct {
            byte_length: usize,

            fn keysOffset(slots: usize) usize {
                if (comptime @alignOf(K) <= Group.width) {
                    return slots + Group.width;
                }

                return std.mem.alignForward(usize, slots + Group.width, @alignOf(K));
            }

            fn valuesOffset(slots: usize) usize {
                const end = keysOffset(slots) + slots * @sizeOf(K);
                if (comptime @alignOf(V) <= Group.width) {
                    return end;
                }

                return std.mem.alignForward(usize, end, @alignOf(V));
            }

            fn init(slots: usize) Allocator.Error!Layout {
                const controls_end = std.math.add(usize, slots, Group.width) catch return error.OutOfMemory;
                const keys_padded = std.math.add(usize, controls_end, @alignOf(K) - 1) catch return error.OutOfMemory;
                const keys_start = keys_padded & ~(@as(usize, @alignOf(K)) - 1);
                const keys_bytes = std.math.mul(usize, slots, @sizeOf(K)) catch return error.OutOfMemory;
                const keys_end = std.math.add(usize, keys_start, keys_bytes) catch return error.OutOfMemory;
                const values_padded = std.math.add(usize, keys_end, @alignOf(V) - 1) catch return error.OutOfMemory;
                const values_start = values_padded & ~(@as(usize, @alignOf(V)) - 1);
                const values_bytes = std.math.mul(usize, slots, @sizeOf(V)) catch return error.OutOfMemory;
                const byte_length = std.math.add(usize, values_start, values_bytes) catch return error.OutOfMemory;

                return .{ .byte_length = byte_length };
            }
        };
    };
}

const Control = struct {
    const empty: u8 = 0x80;
    const deleted: u8 = 0xfe;

    fn isFull(value: u8) bool {
        return value & 0x80 == 0;
    }

    fn fingerprint(hash: u64) u8 {
        return @intCast(hash >> 57);
    }
};

const Group = struct {
    const width = 16;
    const vectorized = (std.simd.suggestVectorLength(u8) orelse 0) >= width;

    fn match(bytes: *const [width]u8, value: u8) u16 {
        if (comptime vectorized) {
            const data: @Vector(width, u8) = bytes.*;
            const matches = data == @as(@Vector(width, u8), @splat(value));
            return @bitCast(matches);
        }
        return matchScalar(bytes, value);
    }

    fn matchScalar(bytes: *const [width]u8, value: u8) u16 {
        var mask: u16 = 0;
        for (bytes, 0..) |byte, index| {
            if (byte == value) {
                mask |= @as(u16, 1) << @intCast(index);
            }
        }
        return mask;
    }
};

const Probe = struct {
    offset: usize,
    step: usize = 0,
    groups_left: usize,
    mask: usize,

    fn init(hash: u64, slots: usize) Probe {
        return .{
            .offset = @as(usize, @truncate(hash)) & (slots - 1),
            .groups_left = slots / Group.width,
            .mask = slots - 1,
        };
    }

    fn advance(self: *Probe) bool {
        std.debug.assert(self.groups_left != 0);
        self.groups_left -= 1;

        if (self.groups_left == 0) {
            return false;
        }

        self.step += Group.width;
        self.offset = (self.offset +% self.step) & self.mask;
        return true;
    }
};

const Impl = struct {
    const SearchResult = union(enum) {
        found: usize,
        vacant: usize,
        unallocated,
    };

    fn setControl(allocation: []u8, slots: usize, index: usize, value: u8) void {
        allocation[index] = value;
        if (index < Group.width) {
            allocation[slots + index] = value;
        }
    }

    inline fn search(
        comptime insertion: bool,
        comptime K: type,
        comptime V: type,
        comptime Context: type,
        map: *const SwissHashMap(K, V, Context).Unmanaged,
        key: K,
        hash: u64,
    ) if (insertion) SearchResult else ?usize {
        if (map.slot_count == 0) {
            if (insertion) {
                return .unallocated;
            }

            return null;
        }

        const keys = map.keys();
        const initial = @as(usize, @truncate(hash)) & (map.slot_count - 1);
        const fingerprint = Control.fingerprint(hash);
        const initial_control = map.allocation[initial];

        if (initial_control == fingerprint and map.context.eql(keys[initial], key)) {
            if (insertion) {
                return .{ .found = initial };
            }

            return initial;
        }

        var probe = Probe.init(hash, map.slot_count);
        var first_deleted: ?usize = null;

        if (comptime insertion) {
            if (initial_control == Control.deleted) {
                first_deleted = initial;

                // Exclude the modified byte from the vector load.
                // The shifted window's last lane is outside this probe group.
                const bytes: *const [Group.width]u8 = @ptrCast(map.allocation.ptr + initial + 1);
                const valid_lanes: u16 = std.math.maxInt(u16) >> 1;
                var candidates = Group.match(bytes, fingerprint) & valid_lanes;

                while (candidates != 0) {
                    const lane = @ctz(candidates);
                    candidates &= candidates - 1;

                    const index = (initial + 1 + lane) & probe.mask;
                    if (map.context.eql(keys[index], key)) {
                        return .{ .found = index };
                    }
                }

                if (Group.match(bytes, Control.empty) & valid_lanes != 0) {
                    return .{ .vacant = initial };
                }

                if (!probe.advance()) {
                    return .{ .vacant = initial };
                }
            }
        }

        var bytes: *const [Group.width]u8 = @ptrCast(map.allocation.ptr + probe.offset);
        var candidates = Group.match(bytes, fingerprint);

        if (probe.offset == initial) {
            candidates &= ~@as(u16, 1);
        }

        while (true) {
            while (candidates != 0) {
                const lane = @ctz(candidates);
                candidates &= candidates - 1;

                const index = (probe.offset + lane) & probe.mask;
                if (map.context.eql(keys[index], key)) {
                    if (insertion) {
                        return .{ .found = index };
                    }

                    return index;
                }
            }

            const empty = Group.match(bytes, Control.empty);
            if (comptime insertion) {
                if (first_deleted == null and map.deleted != 0) {
                    const deleted = Group.match(bytes, Control.deleted);
                    if (deleted != 0) {
                        first_deleted = (probe.offset + @ctz(deleted)) & probe.mask;
                    }
                }

                if (empty != 0) {
                    if (first_deleted) |index| {
                        return .{ .vacant = index };
                    }

                    return .{ .vacant = (probe.offset + @ctz(empty)) & probe.mask };
                }
            } else {
                if (empty != 0) {
                    return null;
                }
            }

            if (!probe.advance()) {
                break;
            }

            bytes = @ptrCast(map.allocation.ptr + probe.offset);
            candidates = Group.match(bytes, fingerprint);
        }

        if (comptime insertion) {
            if (first_deleted) |index| {
                return .{ .vacant = index };
            }

            unreachable;
        }

        return null;
    }

    fn emptyIndex(allocation: []const u8, slots: usize, hash: u64) usize {
        var probe = Probe.init(hash, slots);

        while (true) {
            const bytes: *const [Group.width]u8 = @ptrCast(allocation.ptr + probe.offset);
            const empty = Group.match(bytes, Control.empty);

            if (empty != 0) {
                return (probe.offset + @ctz(empty)) & probe.mask;
            }

            if (!probe.advance()) {
                unreachable;
            }
        }
    }

    fn insertAt(
        comptime K: type,
        comptime V: type,
        comptime Context: type,
        map: *SwissHashMap(K, V, Context).Unmanaged,
        index: usize,
        key: K,
        hash: u64,
    ) void {
        if (map.allocation[index] == Control.deleted) {
            map.deleted -= 1;
        }

        setControl(map.allocation, map.slot_count, index, Control.fingerprint(hash));
        map.keys()[index] = key;
        map.count += 1;
    }
};

pub const unit = struct {
    const testing = std.testing;

    const Collision = struct {
        pub fn hash(_: @This(), _: u64) u64 {
            return 15;
        }

        pub fn eql(_: @This(), a: u64, b: u64) bool {
            return a == b;
        }
    };

    const CollisionMap = SwissHashMap(u64, u64, Collision);
    const IdentityMap = SwissHashMap(u64, u64, Identity);

    const Identity = struct {
        pub fn hash(_: @This(), key: u64) u64 {
            return key;
        }

        pub fn eql(_: @This(), a: u64, b: u64) bool {
            return a == b;
        }
    };

    const AlignedKey = struct { value: u64 align(64) };
    const AlignedKeyContext = struct {
        pub fn hash(_: @This(), key: AlignedKey) u64 {
            return key.value *% 0x9e3779b97f4a7c15;
        }

        pub fn eql(_: @This(), a: AlignedKey, b: AlignedKey) bool {
            return a.value == b.value;
        }
    };

    fn allocationFailures(allocator: Allocator) !void {
        var map = CollisionMap.Unmanaged.init(.{});
        defer map.deinit(allocator);

        for (0..40) |key| {
            _ = try map.insert(allocator, key, key * 3);
        }

        for (0..20) |key| {
            _ = map.remove(key);
        }

        try map.ensureUnusedCapacity(allocator, 40);
        for (20..40) |key| {
            try testing.expectEqual(@as(u64, key * 3), map.get(key).?.*);
        }

        map.assertValid();
    }

    test "SwissHashMap empty and deleted placements preserve insertion budget" {
        var map = CollisionMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);

        try map.ensureUnusedCapacity(testing.allocator, 10);

        const empty = map.getOrInsertAssumeCapacity(0);
        try testing.expect(!empty.found);
        empty.value.* = 10;

        const unused = map.remaining();

        _ = map.remove(0);

        const deleted = map.getOrInsertAssumeCapacity(0);
        try testing.expect(!deleted.found);
        deleted.value.* = 20;

        try testing.expectEqual(unused, map.remaining());

        const existing = map.getOrInsertAssumeCapacity(0);
        try testing.expect(existing.found);
        try testing.expectEqual(@as(u64, 20), existing.value.*);
        try testing.expectEqual(unused, map.remaining());

        _ = map.insertAssumeCapacity(1, 30);
        const after_empty = map.remaining();

        _ = map.remove(1);

        _ = map.insertAssumeCapacity(2, 40);
        try testing.expectEqual(after_empty, map.remaining());
        try testing.expect(!map.contains(1));
        map.assertValid();

        try map.ensureTotalCapacity(testing.allocator, map.capacity() + 1);
        try testing.expectEqual(@as(u64, 20), map.get(0).?.*);
        try testing.expectEqual(@as(u64, 40), map.get(2).?.*);
        map.assertValid();
    }

    test "SwissHashMap lookup handles fingerprint collisions and wrapped groups" {
        var map = IdentityMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);

        try map.ensureUnusedCapacity(testing.allocator, 14);
        _ = try map.insert(testing.allocator, 15, 10);
        _ = try map.insert(testing.allocator, 31, 20);
        const different_fingerprint = (@as(u64, 1) << 57) | 15;
        _ = try map.insert(testing.allocator, different_fingerprint, 30);

        try testing.expectEqual(@as(u64, 10), map.get(15).?.*);
        try testing.expectEqual(@as(u64, 20), map.get(31).?.*);
        try testing.expectEqual(@as(u64, 30), map.get(different_fingerprint).?.*);
        try testing.expect(map.get(47) == null);

        map.getMut(31).?.* = 21;
        _ = try map.insert(testing.allocator, 15, 11);

        try testing.expectEqual(@as(usize, 3), map.len());
        try testing.expectEqual(@as(u64, 11), map.remove(15).?.value);
        try testing.expectEqual(@as(u64, 21), map.get(31).?.*);
        map.assertValid();
    }

    test "SwissHashMap empty initial slots do not hide entries placed in reused tombstones" {
        var map = IdentityMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);

        try map.ensureUnusedCapacity(testing.allocator, 14);
        _ = try map.insert(testing.allocator, 1, 10);
        _ = map.remove(1);
        _ = try map.insert(testing.allocator, 16, 20);

        try testing.expect(map.contains(16));
        try testing.expectEqual(@as(u64, 20), map.get(16).?.*);
        try testing.expect(map.get(0) == null);

        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        const existing = try map.getOrInsert(failing.allocator(), 16);
        try testing.expect(existing.found);
        existing.value.* = 21;

        try testing.expectEqual(@as(usize, 1), map.len());
        try testing.expectEqual(@as(u64, 21), map.remove(16).?.value);
        try testing.expect(!map.contains(16));
        map.assertValid();
    }

    test "SwissHashMap tombstone search checks duplicates after an empty lane" {
        var map = IdentityMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);

        try map.ensureUnusedCapacity(testing.allocator, 14);
        _ = try map.insert(testing.allocator, 2, 10);
        _ = map.remove(2);
        _ = try map.insert(testing.allocator, 16, 20);
        _ = try map.insert(testing.allocator, 0, 30);
        _ = map.remove(0);

        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        const existing = try map.getOrInsert(failing.allocator(), 16);
        try testing.expect(existing.found);
        try testing.expectEqual(@as(u64, 20), existing.value.*);
        try testing.expectEqual(@as(usize, 1), map.len());

        _ = try map.insert(failing.allocator(), 32, 40);
        try testing.expectEqual(@as(u64, 40), map.get(32).?.*);
        try testing.expectEqual(@as(u64, 20), map.get(16).?.*);
        map.assertValid();
    }

    test "SwissHashMap duplicate detection continues beyond a full wrapped group" {
        var map = IdentityMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);
        try map.ensureUnusedCapacity(testing.allocator, 28);

        _ = try map.insert(testing.allocator, 0, 999);
        _ = map.remove(0);

        for (0..16) |index| {
            _ = try map.insert(testing.allocator, 15 + index * 32, index);
        }

        const later_key = 15 + 16 * 32;
        _ = try map.insert(testing.allocator, later_key, 100);
        _ = map.remove(15);

        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        const existing = try map.getOrInsert(failing.allocator(), later_key);
        try testing.expect(existing.found);
        try testing.expectEqual(@as(u64, 100), existing.value.*);
        try testing.expectEqual(@as(usize, 16), map.len());
        map.assertValid();
    }

    test "SwissHashMap tombstone reuse preserves wrapped entries at minimum capacity" {
        var map = IdentityMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);

        try map.ensureUnusedCapacity(testing.allocator, 14);
        _ = try map.insert(testing.allocator, 15, 10);
        _ = try map.insert(testing.allocator, 31, 20);
        _ = map.remove(15);

        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        const existing = try map.getOrInsert(failing.allocator(), 31);
        try testing.expect(existing.found);
        try testing.expectEqual(@as(u64, 20), existing.value.*);
        _ = try map.insert(failing.allocator(), 47, 30);
        try testing.expectEqual(@as(usize, 2), map.len());
        try testing.expectEqual(@as(u64, 20), map.get(31).?.*);
        try testing.expectEqual(@as(u64, 30), map.get(47).?.*);
        map.assertValid();
    }

    test "SwissHashMap lookup and removal reach the first lane of later groups" {
        var map = IdentityMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);
        try map.ensureUnusedCapacity(testing.allocator, 28);

        for (0..20) |index| {
            _ = try map.insert(testing.allocator, 15 + index * 32, index);
        }

        const later_group_key = 15 + 16 * 32;
        try testing.expectEqual(@as(u64, 16), map.get(later_group_key).?.*);

        _ = map.remove(15);
        const existing = try map.getOrInsert(testing.allocator, later_group_key);
        try testing.expect(existing.found);
        try testing.expectEqual(@as(usize, 19), map.len());
        try testing.expectEqual(@as(u64, 16), map.remove(later_group_key).?.value);
        map.assertValid();
    }

    test "SwissHashMap preserves over-aligned keys through growth" {
        const AlignedMap = SwissHashMap(AlignedKey, u8, AlignedKeyContext);
        var map = AlignedMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);

        for (0..40) |key| {
            _ = try map.insert(testing.allocator, .{ .value = key }, @intCast(key));
        }

        var entries = map.iterator();
        var count: usize = 0;

        while (entries.next()) |entry| {
            try testing.expectEqual(@as(usize, 0), @intFromPtr(entry.key) % @alignOf(AlignedKey));
            try testing.expectEqual(@as(u8, @intCast(entry.key.value)), entry.value.*);
            count += 1;
        }

        try testing.expectEqual(@as(usize, 40), count);
        try testing.expectEqual(@as(u8, 39), map.get(.{ .value = 39 }).?.*);
        const removed = map.remove(.{ .value = 17 }).?;
        try testing.expectEqual(@as(u64, 17), removed.key.value);

        map.assertValid();
    }

    test "SwissHashMap group matching agrees with scalar matching" {
        var random = std.Random.DefaultPrng.init(42);
        var bytes: [Group.width]u8 = undefined;

        for (0..256) |value| {
            random.random().bytes(&bytes);
            bytes[value % Group.width] = @intCast(value);
            try testing.expectEqual(Group.matchScalar(&bytes, @intCast(value)), Group.match(&bytes, @intCast(value)));
        }
    }

    test "SwissHashMap probes cover every physical slot exactly once" {
        inline for (.{ 16, 32, 64, 128, 256 }) |slots| {
            for ([_]u64{ 0, 15, slots - 1 }) |hash| {
                var seen: [slots]bool = @splat(false);
                var probe = Probe.init(hash, slots);
                var groups: usize = 0;

                while (true) {
                    for (0..Group.width) |lane| {
                        const index = (probe.offset + lane) & probe.mask;
                        try testing.expect(!seen[index]);
                        seen[index] = true;
                    }

                    groups += 1;

                    if (!probe.advance()) {
                        break;
                    }
                }

                try testing.expectEqual(@as(usize, slots / Group.width), groups);
                for (seen) |visited| {
                    try testing.expect(visited);
                }
            }
        }
    }

    test "SwissHashMap detects duplicates beyond tombstones and reuses vacancies without allocation" {
        var map = CollisionMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);
        try map.ensureUnusedCapacity(testing.allocator, 28);
        for (0..28) |key| {
            _ = map.insertAssumeCapacity(key, key * 3);
        }

        for (0..8) |key| {
            _ = map.remove(key);
        }

        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        const count = map.len();
        const existing = try map.getOrInsert(failing.allocator(), 27);
        try testing.expect(existing.found);
        try testing.expectEqual(@as(u64, 81), existing.value.*);
        try testing.expectEqual(count, map.len());

        for (100..108) |key| {
            const entry = try map.getOrInsert(failing.allocator(), key);
            try testing.expect(!entry.found);
            entry.value.* = key * 3;
        }

        try testing.expectEqual(@as(usize, 28), map.len());
        for (8..28) |key| {
            try testing.expectEqual(@as(u64, key * 3), map.get(key).?.*);
        }

        for (100..108) |key| {
            try testing.expectEqual(@as(u64, key * 3), map.get(key).?.*);
        }

        map.assertValid();
    }

    test "SwissHashMap failed same-size cleanup preserves entries and reservation restores insertion budget" {
        var map = CollisionMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);
        try map.ensureUnusedCapacity(testing.allocator, 14);

        for (0..14) |key| {
            _ = map.insertAssumeCapacity(key, key);
        }

        for (0..8) |key| {
            _ = map.remove(key);
        }

        const capacity = map.capacity();
        const pointer = map.get(13).?;
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        try testing.expectError(error.OutOfMemory, map.ensureUnusedCapacity(failing.allocator(), 8));
        try testing.expect(pointer == map.get(13).?);
        try testing.expectEqual(@as(u64, 13), pointer.*);

        try testing.expectEqual(capacity, map.capacity());

        try map.ensureUnusedCapacity(testing.allocator, 8);
        try testing.expectEqual(capacity, map.capacity());
        try testing.expect(map.remaining() >= 8);

        for (100..108) |key| {
            _ = map.insertAssumeCapacity(key, key);
        }

        for (8..14) |key| {
            try testing.expectEqual(@as(u64, key), map.get(key).?.*);
        }

        map.assertValid();
    }

    test "SwissHashMap collisions wrap and survive tombstone cleanup" {
        var map = CollisionMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);
        try map.ensureUnusedCapacity(testing.allocator, 100);

        for (0..100) |key| {
            _ = map.insertAssumeCapacity(key, key * 3);
        }

        for (0..50) |key| {
            try testing.expectEqual(@as(u64, key), map.remove(key).?.key);
        }

        const count = map.len();
        const existing = try map.getOrInsert(testing.allocator, 99);
        try testing.expect(existing.found);
        existing.value.* = 123;
        try testing.expectEqual(count, map.len());

        try map.ensureUnusedCapacity(testing.allocator, 60);
        for (100..160) |key| {
            _ = map.insertAssumeCapacity(key, key * 3);
        }

        try testing.expectEqual(@as(u64, 123), map.get(99).?.*);
        for (50..99) |key| {
            try testing.expectEqual(@as(u64, key * 3), map.get(key).?.*);
        }
        map.assertValid();

        map.clearRetainingCapacity();
        try testing.expect(map.isEmpty());
        try testing.expectEqual(map.capacity(), map.remaining());
        try testing.expect(map.get(99) == null);

        map.assertValid();
    }

    test "SwissHashMap failed allocation preserves entries and existing updates allocate nothing" {
        var map = CollisionMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);

        try map.ensureUnusedCapacity(testing.allocator, 14);
        for (0..14) |key| {
            _ = map.insertAssumeCapacity(key, key);
        }

        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        try testing.expectError(error.OutOfMemory, map.insert(failing.allocator(), 99, 99));
        try testing.expectEqual(@as(?u64, 3), try map.insert(failing.allocator(), 3, 42));
        try testing.expectEqual(@as(u64, 42), map.get(3).?.*);
        try testing.expect(map.get(99) == null);
        try testing.expectEqual(@as(usize, 14), map.len());

        try testing.expectError(error.OutOfMemory, map.ensureUnusedCapacity(testing.allocator, std.math.maxInt(usize)));
        map.assertValid();

        try testing.checkAllAllocationFailures(testing.allocator, allocationFailures, .{});
    }

    test "SwissHashMap keeps original string keys and permits mutable value iteration" {
        const Strings = SwissHashMap([]const u8, u64, std.hash_map.StringContext);
        var map = Strings.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);

        var first = [_]u8{ 'a', 'b' };
        var equal = first;
        try testing.expectEqual(@as(?u64, null), try map.insert(testing.allocator, &first, 1));
        try testing.expectEqual(@as(?u64, 1), try map.insert(testing.allocator, &equal, 2));

        var iterator = map.iteratorMut();
        const entry = iterator.next().?;
        try testing.expect(entry.key.*.ptr == &first);

        entry.value.* += 1;
        try testing.expect(iterator.next() == null);

        const removed = map.remove(&equal).?;
        try testing.expect(removed.key.ptr == &first);
        try testing.expectEqual(@as(u64, 3), removed.value);
    }

    test "SwissHashMap preserves over-aligned values through growth" {
        const Aligned = struct { value: u64 align(64) };
        const AlignedMap = SwissHashMap(u64, Aligned, Collision);

        var map = AlignedMap.Unmanaged.init(.{});
        defer map.deinit(testing.allocator);

        for (0..40) |key| {
            _ = try map.insert(testing.allocator, key, .{ .value = key });
        }

        for (0..40) |key| {
            const value = map.get(key).?;
            try testing.expectEqual(@as(usize, 0), @intFromPtr(value) % 64);
            try testing.expectEqual(@as(u64, key), value.value);
        }
    }

    test "SwissHashMap supports zero-sized values" {
        const Set = SwissHashMap(u64, void, Collision);
        var set = Set.Unmanaged.init(.{});
        defer set.deinit(testing.allocator);

        _ = try set.insert(testing.allocator, 42, {});
        try testing.expect(set.contains(42));
        try testing.expectEqual(@as(u64, 42), set.remove(42).?.key);
    }

    test "SwissHashMap randomized operations agree with the standard map" {
        inline for (.{ Collision, std.hash_map.AutoContext(u64) }) |Context| {
            const TestMap = SwissHashMap(u64, u64, Context);

            var map = TestMap.Unmanaged.init(.{});
            defer map.deinit(testing.allocator);

            var model: std.HashMapUnmanaged(u64, u64, Context, 80) = .{};
            defer model.deinit(testing.allocator);

            var random = std.Random.DefaultPrng.init(1234);

            for (0..2048) |_| {
                const key = random.random().uintLessThan(u64, 128);
                switch (random.random().uintLessThan(u8, 16)) {
                    0...8 => {
                        const value = random.random().int(u64);
                        const result = try map.getOrInsert(testing.allocator, key);
                        try testing.expectEqual(model.containsContext(key, .{}), result.found);
                        result.value.* = value;
                        try model.putContext(testing.allocator, key, value, .{});
                    },
                    9...13 => {
                        const removed = map.remove(key);
                        const expected = model.fetchRemoveContext(key, .{});
                        try testing.expectEqual(expected != null, removed != null);

                        if (removed) |entry| {
                            try testing.expectEqual(expected.?.value, entry.value);
                        }
                    },
                    14 => try map.ensureUnusedCapacity(testing.allocator, 32),
                    15 => {
                        map.clearRetainingCapacity();
                        model.clearRetainingCapacity();
                    },
                    else => unreachable,
                }

                try testing.expectEqual(@as(usize, model.count()), map.len());
                for (0..128) |query| {
                    const actual = map.get(query);
                    const expected = model.getContext(query, .{});
                    try testing.expectEqual(expected != null, actual != null);

                    if (actual) |value| {
                        try testing.expectEqual(expected.?, value.*);
                    }
                }

                map.assertValid();
            }
        }
    }

    test "hash contexts take keys by value" {
        const Pointers = struct {
            pub fn hash(_: @This(), key: *const u64) u64 {
                return key.*;
            }

            pub fn eql(_: @This(), a: *const u64, b: *const u64) bool {
                return a.* == b.*;
            }
        };
        const name = @typeName(Pointers);

        try testing.expectEqualStrings(
            name ++ ".hash: expected fn (" ++ name ++ ", u64) u64, found fn (" ++ name ++ ", *const u64) u64",
            comptime HashContextContract(u64).check(Pointers).?,
        );
    }
};
