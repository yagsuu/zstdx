//! In-node key bounds.

const std = @import("std");

const ctx = @import("context.zig");

pub fn Bounds(comptime K: type, comptime Context: type) type {
    return struct {
        const integer_keys = switch (@typeInfo(K)) {
            .int, .@"enum" => Context == ctx.AutoContext(K),
            else => false,
        };

        const vector_bytes = 256;

        pub const Position = struct {
            index: usize,
            found: bool,
        };

        pub fn lower(context: Context, keys: anytype, len: usize, key: *const K) usize {
            return bound(false, context, keys, len, key);
        }

        pub fn upper(context: Context, keys: anytype, len: usize, key: *const K) usize {
            return bound(true, context, keys, len, key);
        }

        pub fn find(context: Context, keys: anytype, len: usize, key: *const K) Position {
            if (integer_keys) {
                const index = lower(context, keys, len, key);
                return .{ .index = index, .found = index < len and keys[index] == key.* };
            }

            for (keys[0..len], 0..) |*stored, index| {
                switch (context.compare(stored, key)) {
                    .lt => {},
                    .eq => return .{ .index = index, .found = true },
                    .gt => return .{ .index = index, .found = false },
                }
            }

            return .{ .index = len, .found = false };
        }

        inline fn bound(comptime inclusive: bool, context: Context, keys: anytype, len: usize, key: *const K) usize {
            const capacity = @typeInfo(@typeInfo(@TypeOf(keys)).pointer.child).array.len;
            std.debug.assert(len <= capacity);

            if (integer_keys and @typeInfo(K) == .int and capacity * @sizeOf(K) <= vector_bytes) {
                const Mask = @Int(.unsigned, capacity);
                const Shift = @Int(.unsigned, capacity + 1);
                const stored: @Vector(capacity, K) = keys.*;
                const probe: @Vector(capacity, K) = @splat(key.*);
                const hits: Mask = @bitCast(if (inclusive) stored <= probe else stored < probe);
                const active: Mask = @truncate((@as(Shift, 1) << @intCast(len)) - 1);
                return @popCount(hits & active);
            }

            var index: usize = 0;
            while (index < len and before(inclusive, context, &keys[index], key)) : (index += 1) {}
            return index;
        }

        inline fn before(comptime inclusive: bool, context: Context, stored: *const K, key: *const K) bool {
            if (integer_keys) {
                const left = if (@typeInfo(K) == .@"enum") @backingInt(stored.*) else stored.*;
                const right = if (@typeInfo(K) == .@"enum") @backingInt(key.*) else key.*;
                return if (inclusive) left <= right else left < right;
            }

            const order = context.compare(stored, key);
            return if (inclusive) order != .gt else order == .lt;
        }
    };
}

pub const unit = struct {
    const testing = std.testing;

    const ForwardContext = struct {
        pub fn compare(_: ForwardContext, lhs: *const u32, rhs: *const u32) std.math.Order {
            return std.math.order(lhs.*, rhs.*);
        }
    };

    fn orderU32(probe: u32, stored: u32) std.math.Order {
        return std.math.order(probe, stored);
    }

    fn expectBounds(comptime Context: type) !void {
        const search = Bounds(u32, Context);
        const keys = [_]u32{ 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30, 32, 34 };

        for (0..keys.len + 1) |len| {
            const stored = keys[0..len];
            for (0..37) |probe_value| {
                const probe: u32 = @intCast(probe_value);
                const found = std.sort.binarySearch(u32, stored, probe, orderU32) != null;
                const lower = std.sort.lowerBound(u32, stored, probe, orderU32);
                const upper = std.sort.upperBound(u32, stored, probe, orderU32);
                const position = search.find(.{}, &keys, len, &probe);
                try testing.expectEqual(lower, position.index);
                try testing.expectEqual(lower, search.lower(.{}, &keys, len, &probe));
                try testing.expectEqual(upper, search.upper(.{}, &keys, len, &probe));
                try testing.expectEqual(found, position.found);
            }
        }
    }

    test "unit: integer and ordered-context bounds match sorted-slice bounds" {
        try expectBounds(ctx.AutoContext(u32));
        try expectBounds(ForwardContext);
    }

    test "unit: enum bounds order by integer value" {
        const Key = enum(i8) { low = -4, middle = 0, high = 7 };
        const search = Bounds(Key, ctx.AutoContext(Key));
        const keys = [_]Key{ .low, .middle, .high };

        try testing.expectEqual(@as(usize, 1), search.lower(.{}, &keys, keys.len, &Key.middle));
        try testing.expectEqual(@as(usize, 2), search.upper(.{}, &keys, keys.len, &Key.middle));
        try testing.expectEqual(@as(usize, 3), search.upper(.{}, &keys, keys.len, &Key.high));
    }
};
