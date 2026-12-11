const std = @import("std");
const builtin = @import("builtin");

const Instant = @import("stdx").time.Instant;
const Io = std.Io;

pub const linux = @import("platform/linux.zig");
pub const none = @import("platform/none.zig");

pub const Platform = switch (builtin.os.tag) {
    .linux => linux,
    else => none,
};

pub const SystemClock = struct {
    io: Io,

    pub fn now(self: *SystemClock) Instant {
        return .fromNanos(@intCast(Io.Clock.awake.now(self.io).toNanoseconds()));
    }
};

pub const unit = struct {
    const testing = std.testing;

    const Interface = struct {
        name: []const u8,
        functions: []const []const u8,
    };

    const interface = [_]Interface{
        .{ .name = "Activity", .functions = &.{ "read", "since", "disturbed" } },
        .{ .name = "CounterGroup", .functions = &.{ "open", "read", "close" } },
        .{ .name = "Pin", .functions = &.{ "acquire", "release", "pinned" } },
        .{ .name = "Frequency", .functions = &.{ "read", "variable" } },
    };

    fn expectSignatures(comptime Left: type, comptime Right: type, comptime functions: []const []const u8) !void {
        inline for (functions) |function| {
            const left = @typeInfo(@TypeOf(@field(Left, function))).@"fn";
            const right = @typeInfo(@TypeOf(@field(Right, function))).@"fn";

            try testing.expectEqual(left.param_types.len, right.param_types.len);

            inline for (left.param_types, right.param_types) |left_param, right_param| {
                const left_type = left_param.?;
                const right_type = right_param.?;

                if (left_type != right_type) {
                    try testing.expect(left_type == *Left or left_type == *const Left or left_type == Left);
                    try testing.expect(right_type == *Right or right_type == *const Right or right_type == Right);
                }
            }
        }
    }

    test "every backend provides the same platform interface" {
        inline for (interface) |entry| {
            const Linux = @field(linux, entry.name);
            const None = @field(none, entry.name);

            try expectSignatures(Linux, None, entry.functions);
        }

        try expectSignatures(linux.CounterGroup.Snapshot, none.CounterGroup.Snapshot, &.{"since"});

        inline for (.{ "Error", "Snapshot" }) |name| {
            try testing.expect(@hasDecl(linux.CounterGroup, name) and @hasDecl(none.CounterGroup, name));
        }

        try testing.expect(@hasDecl(linux.Pin, "Error") and @hasDecl(none.Pin, "Error"));
    }
};
