//! Strongly typed tag values for tag allocator domains.

const std = @import("std");

const contract = @import("meta").contract;

pub fn Tag(comptime DomainT: type, comptime IntT: type) type {
    contract.Int(.{ .signedness = .unsigned, .bits = .{ .min = 1, .max = 64 } }).require(IntT);

    return enum(IntT) {
        _,

        const Self = @This();

        pub const Domain = DomainT;
        pub const Int = IntT;

        pub fn from(value: IntT) Self {
            return @fromBackingInt(value);
        }

        pub fn raw(self: Self) IntT {
            return @backingInt(self);
        }
    };
}

pub const unit = struct {
    const DomainA = struct {};
    const DomainB = struct {};

    test "raw values round-trip" {
        const T = Tag(DomainA, u16);

        try std.testing.expectEqual(@as(u16, 0), T.from(0).raw());
        try std.testing.expectEqual(@as(u16, 0x4321), T.from(0x4321).raw());
        try std.testing.expectEqual(@as(u16, std.math.maxInt(u16)), T.from(std.math.maxInt(u16)).raw());
        try std.testing.expectEqual(@as(u1, 0), Tag(DomainA, u1).from(0).raw());
        try std.testing.expectEqual(@as(u1, 1), Tag(DomainA, u1).from(1).raw());
        try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), Tag(DomainA, u64).from(std.math.maxInt(u64)).raw());
    }

    test "type identity" {
        comptime {
            std.debug.assert(Tag(DomainA, u16) != Tag(DomainB, u16));
            std.debug.assert(Tag(DomainA, u16) != Tag(DomainA, u32));
            std.debug.assert(Tag(DomainA, u16) == Tag(DomainA, u16));
        }
    }
};
