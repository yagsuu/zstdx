//! Ordering contexts shared by the tree families.

const std = @import("std");

const contract = @import("meta").contract;

const Order = std.math.Order;

pub fn OrderContextContract(comptime K: type) type {
    return contract.Contract("order context", .{ .declarations = .{
        .compare = fn (contract.Self, *const K, *const K) Order,
    } });
}

/// Orders integers numerically and enums by their integer value.
pub fn AutoContext(comptime K: type) type {
    switch (@typeInfo(K)) {
        .int, .@"enum" => {},
        else => @compileError("AutoContext requires an integer or enum key"),
    }

    return struct {
        const Self = @This();

        pub fn compare(_: Self, lhs: *const K, rhs: *const K) Order {
            if (@typeInfo(K) == .@"enum") {
                return std.math.order(@backingInt(lhs.*), @backingInt(rhs.*));
            }

            return std.math.order(lhs.*, rhs.*);
        }
    };
}

/// Orders byte strings lexicographically by unsigned byte value.
pub const StringContext = struct {
    pub fn compare(_: StringContext, lhs: *const []const u8, rhs: *const []const u8) Order {
        return std.mem.order(u8, lhs.*, rhs.*);
    }
};

pub const unit = struct {
    const testing = std.testing;

    const Color = enum(u8) { blue = 2, red = 1 };

    test "contexts order integers, enums, and byte strings" {
        const integers: AutoContext(i32) = .{};
        try testing.expectEqual(Order.lt, integers.compare(&-5, &3));
        try testing.expectEqual(Order.eq, integers.compare(&7, &7));

        const colors: AutoContext(Color) = .{};
        try testing.expectEqual(Order.gt, colors.compare(&Color.blue, &Color.red));

        const strings: StringContext = .{};
        const short: []const u8 = "ab";
        const long: []const u8 = "abc";
        const high: []const u8 = &.{0xff};
        try testing.expectEqual(Order.lt, strings.compare(&short, &long));
        try testing.expectEqual(Order.gt, strings.compare(&high, &long));
    }

    test "order contexts must return std.math.Order" {
        const Boolean = struct {
            pub fn compare(_: @This(), lhs: *const u32, rhs: *const u32) bool {
                return lhs.* < rhs.*;
            }
        };
        const name = @typeName(Boolean);

        try testing.expectEqualStrings(
            name ++ ".compare: expected fn (" ++ name ++ ", *const u32, *const u32) " ++ @typeName(Order) ++
                ", found fn (" ++ name ++ ", *const u32, *const u32) bool",
            comptime OrderContextContract(u32).check(Boolean).?,
        );
    }
};
