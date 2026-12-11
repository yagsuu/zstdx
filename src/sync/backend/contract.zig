const std = @import("std");

const contract = @import("meta").contract;

pub const WaitBackendContract = contract.Contract("wait backend", .{ .declarations = .{
    .WaitError = contract.ErrorSet(.{ .explicit = true }),
    .wait = fn (*contract.Self, contract.Any, contract.Any) anyerror!void,
    .wakeAll = fn (*contract.Self, contract.Any) void,
} });

pub const unit = struct {
    const testing = std.testing;

    test "wait backends must declare an explicit error set" {
        const Open = struct {
            pub const WaitError = anyerror;

            pub fn wait(_: *@This(), _: *const anyopaque, _: anytype) WaitError!void {}

            pub fn wakeAll(_: *@This(), _: *const anyopaque) void {}
        };

        try testing.expectEqualStrings(
            @typeName(Open) ++ ".WaitError: expected explicit error set, found anyerror",
            comptime WaitBackendContract.check(Open).?,
        );
    }
};
