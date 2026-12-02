//! Dense iteration and constant-time membership over a fixed integer universe.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub fn SparseSet(comptime T: type) type {
    switch (@typeInfo(T)) {
        .int => |integer| {
            if (integer.signedness != .unsigned or integer.bits == 0 or integer.bits > @bitSizeOf(usize)) {
                @compileError("SparseSet requires an unsigned integer with 1..usize bits");
            }
        },
        else => @compileError("SparseSet requires an unsigned integer with 1..usize bits"),
    }

    return struct {
        pub const Bounded = struct {
            dense: []T,
            sparse: []T,
            count: usize = 0,

            const Self = @This();

            pub fn init(dense: []T, sparse: []T) Self {
                std.debug.assert(dense.len <= sparse.len);
                std.debug.assert(sparse.len == 0 or sparse.len - 1 <= std.math.maxInt(T));

                if (dense.len != 0 and sparse.len != 0) {
                    const dense_start = @intFromPtr(dense.ptr);
                    const sparse_start = @intFromPtr(sparse.ptr);
                    std.debug.assert(
                        dense_start + dense.len * @sizeOf(T) <= sparse_start or
                            sparse_start + sparse.len * @sizeOf(T) <= dense_start,
                    );
                }

                @memset(sparse, 0);
                return .{ .dense = dense, .sparse = sparse };
            }

            pub fn len(self: *const Self) usize {
                return self.count;
            }

            pub fn universeSize(self: *const Self) usize {
                return self.sparse.len;
            }

            pub fn capacity(self: *const Self) usize {
                return self.dense.len;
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

            pub fn contains(self: *const Self, id: T) bool {
                return Impl.indexOf(T, self.slice(), self.sparse, id) != null;
            }

            pub fn insert(self: *Self, id: T) error{ OutOfBounds, Full }!bool {
                if (id >= self.universeSize()) {
                    return error.OutOfBounds;
                }

                if (self.contains(id)) {
                    return false;
                }

                if (self.isFull()) {
                    return error.Full;
                }

                Impl.insertAssumeCapacity(T, self.dense, self.sparse, &self.count, id);
                return true;
            }

            pub fn remove(self: *Self, id: T) bool {
                return Impl.remove(T, self.dense, self.sparse, &self.count, id);
            }

            pub fn pop(self: *Self) ?T {
                return Impl.pop(T, self.dense, &self.count);
            }

            pub fn slice(self: *const Self) []const T {
                return self.dense[0..self.count];
            }

            pub fn clearRetainingCapacity(self: *Self) void {
                self.count = 0;
            }

            pub fn assertValid(self: *const Self) void {
                Impl.assertValid(T, self.dense, self.sparse, self.count);
            }
        };

        pub const Unmanaged = struct {
            dense: []T = &.{},
            sparse: []T,
            count: usize = 0,

            const Self = @This();

            pub fn init(allocator: Allocator, universe_size: usize) error{ OutOfBounds, OutOfMemory }!Self {
                if (universe_size != 0 and universe_size - 1 > std.math.maxInt(T)) {
                    return error.OutOfBounds;
                }

                const sparse = try allocator.alloc(T, universe_size);
                @memset(sparse, 0);
                return .{ .sparse = sparse };
            }

            pub fn deinit(self: *Self, allocator: Allocator) void {
                allocator.free(self.dense);
                allocator.free(self.sparse);
                self.* = undefined;
            }

            pub fn len(self: *const Self) usize {
                return self.count;
            }

            pub fn universeSize(self: *const Self) usize {
                return self.sparse.len;
            }

            pub fn capacity(self: *const Self) usize {
                return self.dense.len;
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

            pub fn ensureTotalCapacity(
                self: *Self,
                allocator: Allocator,
                capacity_items: usize,
            ) error{ OutOfBounds, OutOfMemory }!void {
                if (capacity_items > self.universeSize()) {
                    return error.OutOfBounds;
                }

                if (capacity_items <= self.capacity()) {
                    return;
                }

                const grown = self.dense.len +| (self.dense.len / 2 +| 8);
                const allocation_size = @max(capacity_items, @min(grown, self.universeSize()));
                const dense = try allocator.realloc(self.dense, allocation_size);

                self.dense = dense;
            }

            pub fn contains(self: *const Self, id: T) bool {
                return Impl.indexOf(T, self.slice(), self.sparse, id) != null;
            }

            pub fn insert(self: *Self, allocator: Allocator, id: T) error{ OutOfBounds, OutOfMemory }!bool {
                if (id >= self.universeSize()) {
                    return error.OutOfBounds;
                }

                if (self.contains(id)) {
                    return false;
                }

                if (self.isFull()) {
                    try self.ensureTotalCapacity(allocator, self.count + 1);
                }

                Impl.insertAssumeCapacity(T, self.dense, self.sparse, &self.count, id);
                return true;
            }

            pub fn insertAssumeCapacity(self: *Self, id: T) error{OutOfBounds}!bool {
                if (id >= self.universeSize()) {
                    return error.OutOfBounds;
                }

                if (self.contains(id)) {
                    return false;
                }

                Impl.insertAssumeCapacity(T, self.dense, self.sparse, &self.count, id);
                return true;
            }

            pub fn remove(self: *Self, id: T) bool {
                return Impl.remove(T, self.dense, self.sparse, &self.count, id);
            }

            pub fn pop(self: *Self) ?T {
                return Impl.pop(T, self.dense, &self.count);
            }

            pub fn slice(self: *const Self) []const T {
                return self.dense[0..self.count];
            }

            pub fn clearRetainingCapacity(self: *Self) void {
                self.count = 0;
            }

            pub fn assertValid(self: *const Self) void {
                Impl.assertValid(T, self.dense, self.sparse, self.count);
            }
        };
    };
}

const Impl = struct {
    fn indexOf(comptime T: type, dense: []const T, sparse: []const T, id: T) ?usize {
        if (id >= sparse.len) {
            return null;
        }

        const index: usize = sparse[id];
        if (index >= dense.len or dense[index] != id) {
            return null;
        }

        return index;
    }

    fn insertAssumeCapacity(comptime T: type, dense: []T, sparse: []T, count: *usize, id: T) void {
        std.debug.assert(id < sparse.len);
        std.debug.assert(count.* < dense.len);

        dense[count.*] = id;
        sparse[id] = @intCast(count.*);
        count.* += 1;
    }

    fn remove(comptime T: type, dense: []T, sparse: []T, count: *usize, id: T) bool {
        const index = indexOf(T, dense[0..count.*], sparse, id) orelse return false;
        count.* -= 1;

        if (index != count.*) {
            const moved = dense[count.*];
            dense[index] = moved;
            sparse[moved] = @intCast(index);
        }

        return true;
    }

    fn pop(comptime T: type, dense: []const T, count: *usize) ?T {
        if (count.* == 0) {
            return null;
        }

        count.* -= 1;
        return dense[count.*];
    }

    fn assertValid(comptime T: type, dense: []const T, sparse: []const T, count: usize) void {
        std.debug.assert(count <= dense.len);
        std.debug.assert(dense.len <= sparse.len);
        std.debug.assert(sparse.len == 0 or sparse.len - 1 <= std.math.maxInt(T));

        for (dense[0..count], 0..) |id, index| {
            std.debug.assert(id < sparse.len);
            std.debug.assert(sparse[id] == index);
        }
    }
};

pub const unit = struct {
    const testing = std.testing;
    const Set = SparseSet(u8);

    fn allocationFailures(allocator: Allocator) !void {
        var set = try Set.Unmanaged.init(allocator, 32);
        defer set.deinit(allocator);

        _ = try set.insert(allocator, 0);
        _ = try set.insert(allocator, 31);

        try set.ensureTotalCapacity(allocator, 16);
        try testing.expect(set.remove(0));
        try testing.expect(set.contains(31));
        try testing.expect(try set.insertAssumeCapacity(7));
        set.assertValid();
    }

    test "SparseSet duplicate insertion succeeds when full and bounds leave membership unchanged" {
        var dense: [2]u8 = undefined;
        var sparse: [8]u8 = undefined;
        var set = Set.Bounded.init(&dense, &sparse);

        try testing.expect(try set.insert(0));
        try testing.expect(try set.insert(7));
        try testing.expect(set.isFull());
        try testing.expect(!try set.insert(0));
        try testing.expectError(error.Full, set.insert(3));
        try testing.expectError(error.OutOfBounds, set.insert(8));
        try testing.expectError(error.OutOfBounds, set.insert(255));
        try testing.expect(!set.contains(8));
        try testing.expect(!set.remove(255));
        try testing.expectEqualSlices(u8, &.{ 0, 7 }, set.slice());
        try testing.expectEqual(@as(usize, 8), set.universeSize());
        try testing.expectEqual(@as(usize, 2), set.capacity());
        set.assertValid();
    }

    test "SparseSet swap removal preserves the moved ID reverse mapping" {
        var dense: [4]u8 = undefined;
        var sparse: [16]u8 = undefined;
        var set = Set.Bounded.init(&dense, &sparse);

        for ([_]u8{ 2, 5, 8, 11 }) |id| {
            _ = try set.insert(id);
        }

        try testing.expect(set.remove(5));
        try testing.expectEqualSlices(u8, &.{ 2, 11, 8 }, set.slice());
        try testing.expect(set.contains(11));
        try testing.expect(!set.contains(5));
        try testing.expect(!set.remove(5));
        try testing.expect(set.remove(8));
        try testing.expect(try set.insert(5));
        try testing.expectEqualSlices(u8, &.{ 2, 11, 5 }, set.slice());
        set.assertValid();
    }

    test "SparseSet clear rejects stale sparse positions after dense storage is reused" {
        var dense: [4]u8 = undefined;
        var sparse: [16]u8 = undefined;
        var set = Set.Bounded.init(&dense, &sparse);

        for ([_]u8{ 1, 3, 5, 7 }) |id| {
            _ = try set.insert(id);
        }

        set.clearRetainingCapacity();
        try testing.expect(set.isEmpty());
        try testing.expectEqual(@as(usize, 4), set.remaining());
        try testing.expect(!set.contains(1));
        try testing.expect(!set.remove(7));

        _ = try set.insert(2);
        _ = try set.insert(4);

        for ([_]u8{ 1, 3, 5, 7 }) |id| {
            try testing.expect(!set.contains(id));
        }

        try testing.expect(try set.insert(7));
        try testing.expectEqualSlices(u8, &.{ 2, 4, 7 }, set.slice());
        set.clearRetainingCapacity();
        set.clearRetainingCapacity();
        set.assertValid();
    }

    test "SparseSet pop removes membership and permits rescheduling" {
        var dense: [2]u8 = undefined;
        var sparse: [8]u8 = undefined;
        var set = Set.Bounded.init(&dense, &sparse);
        _ = try set.insert(3);
        _ = try set.insert(6);

        try testing.expectEqual(@as(?u8, 6), set.pop());
        try testing.expect(!set.contains(6));
        try testing.expect(try set.insert(6));
        try testing.expectEqual(@as(?u8, 6), set.pop());
        try testing.expectEqual(@as(?u8, 3), set.pop());
        try testing.expectEqual(@as(?u8, null), set.pop());
        try testing.expect(set.isEmpty());
        set.assertValid();
    }

    test "SparseSet empty universe and zero dense capacity are distinct" {
        var empty = Set.Bounded.init(&.{}, &.{});

        try testing.expect(empty.isEmpty());
        try testing.expect(empty.isFull());
        try testing.expectError(error.OutOfBounds, empty.insert(0));
        try testing.expect(!empty.remove(0));
        try testing.expect(empty.pop() == null);
        empty.assertValid();

        var sparse: [8]u8 = undefined;
        var bounded = Set.Bounded.init(&.{}, &sparse);
        try testing.expectError(error.Full, bounded.insert(0));
        try testing.expect(!bounded.contains(0));
        bounded.assertValid();

        var owned = try Set.Unmanaged.init(testing.allocator, 0);
        defer owned.deinit(testing.allocator);
        try owned.ensureTotalCapacity(testing.allocator, 0);
        try testing.expectError(error.OutOfBounds, owned.ensureTotalCapacity(testing.allocator, 1));
        try testing.expectError(error.OutOfBounds, owned.insert(testing.allocator, 0));
        try testing.expectError(error.OutOfBounds, owned.insertAssumeCapacity(0));
        try testing.expect(owned.pop() == null);
        owned.assertValid();
    }

    test "SparseSet admits the full narrow integer universe without reserving an ID" {
        var dense: [256]u8 = undefined;
        var sparse: [256]u8 = undefined;
        var set = Set.Bounded.init(&dense, &sparse);

        for (0..256) |id| {
            try testing.expect(try set.insert(@intCast(id)));
        }

        try testing.expectEqual(@as(usize, 256), set.len());
        try testing.expect(!try set.insert(255));
        try testing.expectEqual(@as(?u8, 255), set.pop());
        try testing.expect(!set.contains(255));
        try testing.expect(try set.insert(255));
        set.assertValid();

        var owned = try SparseSet(u1).Unmanaged.init(testing.allocator, 2);
        defer owned.deinit(testing.allocator);
        try testing.expect(try owned.insert(testing.allocator, 1));
        try testing.expect(try owned.insert(testing.allocator, 0));
        try testing.expect(owned.isFull());
        try testing.expectEqualSlices(u1, &.{ 1, 0 }, owned.slice());
        owned.assertValid();
    }

    test "SparseSet owning construction and reservation reject oversized requests" {
        try testing.expectError(error.OutOfBounds, Set.Unmanaged.init(testing.allocator, 257));

        var set = try Set.Unmanaged.init(testing.allocator, 16);
        defer set.deinit(testing.allocator);

        _ = try set.insert(testing.allocator, 15);
        const capacity = set.capacity();

        try testing.expectError(error.OutOfBounds, set.ensureTotalCapacity(testing.allocator, 17));
        try testing.expectError(error.OutOfBounds, set.insertAssumeCapacity(16));
        try testing.expectEqual(capacity, set.capacity());
        try testing.expectEqualSlices(u8, &.{15}, set.slice());
        set.assertValid();
    }

    test "SparseSet failed growth preserves membership and allows allocation-free reuse" {
        var set = try Set.Unmanaged.init(testing.allocator, 32);
        defer set.deinit(testing.allocator);

        _ = try set.insert(testing.allocator, 0);

        while (!set.isFull()) {
            _ = try set.insertAssumeCapacity(@intCast(set.len()));
        }

        const capacity = set.capacity();
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
        const allocator = failing.allocator();
        try testing.expectError(error.OutOfMemory, set.insert(allocator, 31));
        try testing.expectEqual(capacity, set.capacity());
        try testing.expectEqual(capacity, set.len());
        for (0..capacity) |id| {
            try testing.expect(set.contains(@intCast(id)));
        }
        try testing.expect(!try set.insert(allocator, 0));
        try testing.expect(!try set.insertAssumeCapacity(0));

        try testing.expect(set.remove(0));
        try testing.expect(try set.insert(allocator, 31));
        try testing.expect(!set.contains(0));
        try testing.expect(set.contains(31));
        set.assertValid();

        try testing.checkAllAllocationFailures(testing.allocator, allocationFailures, .{});
    }

    test "SparseSet moving dense growth preserves sparse storage and membership" {
        var moving = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
        const allocator = moving.allocator();

        var set = try Set.Unmanaged.init(allocator, 32);
        defer set.deinit(allocator);

        for ([_]u8{ 0, 3, 7 }) |id| {
            _ = try set.insert(allocator, id);
        }

        try testing.expect(set.remove(3));

        const dense_address = @intFromPtr(set.dense.ptr);
        const sparse_address = @intFromPtr(set.sparse.ptr);
        try set.ensureTotalCapacity(allocator, set.capacity() + 1);
        try testing.expect(dense_address != @intFromPtr(set.dense.ptr));
        try testing.expectEqual(sparse_address, @intFromPtr(set.sparse.ptr));
        try testing.expectEqualSlices(u8, &.{ 0, 7 }, set.slice());
        try testing.expect(!set.contains(3));
        try testing.expect(try set.insertAssumeCapacity(3));

        set.clearRetainingCapacity();
        try testing.expect(!set.contains(7));
        try testing.expect(try set.insertAssumeCapacity(31));
        try testing.expectEqualSlices(u8, &.{31}, set.slice());
        set.assertValid();
    }

    test "SparseSet indexed traversal processes the ID swapped into a removed position" {
        var dense: [8]u8 = undefined;
        var sparse: [16]u8 = undefined;
        var set = Set.Bounded.init(&dense, &sparse);

        for (0..8) |id| {
            _ = try set.insert(@intCast(id));
        }

        var index: usize = 0;
        while (index < set.len()) {
            const id = set.slice()[index];
            if (id % 2 == 0) {
                try testing.expect(set.remove(id));
            } else {
                index += 1;
            }
        }

        for (0..16) |id| {
            try testing.expectEqual(id < 8 and id % 2 != 0, set.contains(@intCast(id)));
        }

        set.assertValid();
    }

    test "SparseSet randomized operations agree with a membership model" {
        var dense: [16]u8 = undefined;
        var sparse: [32]u8 = undefined;
        var set = Set.Bounded.init(&dense, &sparse);
        var members: [32]bool = @splat(false);
        var count: usize = 0;
        var prng = std.Random.DefaultPrng.init(0x737061727365);
        const random = prng.random();

        for (0..2048) |_| {
            const id = random.uintLessThan(u8, members.len);
            const operation = random.uintLessThan(u8, 16);
            switch (operation) {
                0...7 => {
                    if (!members[id] and count == dense.len) {
                        try testing.expectError(error.Full, set.insert(id));
                    } else {
                        try testing.expectEqual(!members[id], try set.insert(id));
                        if (!members[id]) {
                            members[id] = true;
                            count += 1;
                        }
                    }
                },
                8...13 => {
                    try testing.expectEqual(members[id], set.remove(id));
                    if (members[id]) {
                        members[id] = false;
                        count -= 1;
                    }
                },
                14 => {
                    if (set.pop()) |removed| {
                        try testing.expect(members[removed]);
                        members[removed] = false;
                        count -= 1;
                    } else {
                        try testing.expectEqual(@as(usize, 0), count);
                    }
                },
                15 => {
                    set.clearRetainingCapacity();
                    members = @splat(false);
                    count = 0;
                },
                else => unreachable,
            }

            for (members, 0..) |present, member| {
                try testing.expectEqual(present, set.contains(@intCast(member)));
            }

            try testing.expectEqual(count, set.len());
            set.assertValid();
        }
    }
};
