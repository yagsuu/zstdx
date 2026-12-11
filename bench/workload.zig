const std = @import("std");

const contract = @import("stdx").meta.contract;

const execution = @import("execution.zig");

const Allocator = std.mem.Allocator;
const Context = execution.Context(execution.SystemSampler);
const Execution = execution.Execution;
const Metrics = @import("result.zig").Metrics;
const Result = @import("result.zig").Result;
const SystemSampler = execution.SystemSampler;

const Self = contract.Self;

const WorkloadMetricsContract = contract.Contract("workload metrics", .{ .where = .{
    contract.where(
        "must be a struct of integers or floats up to 64 bits, optionally nullable",
        isMetrics,
    ),
    contract.where(
        std.fmt.comptimePrint("must have at most {d} metric fields", .{(Metrics{}).capacity()}),
        fitsMetrics,
    ),
} });

const WorkloadContract = contract.Contract("workload", .{ .declarations = .{
    .init = fn (Allocator, usize, u64) anyerror!Self,
    .deinit = fn (*Self, Allocator) void,
    .count = fn (*const Self) u64,
    .run = fn (*Self) anyerror!void,
    .validate = fn (*const Self) anyerror!void,
    .prepare = contract.optional(fn (*Self, Allocator, u64) anyerror!void),
    .metrics = contract.optional(fn (*const Self) WorkloadMetricsContract),
} });

pub const Workload = struct {
    id: []const u8 = "",
    group: []const u8 = "",
    case: []const u8 = "",
    name: []const u8 = "",
    index: usize = 0,
    info: Info,
    measure: *const fn (*const Context, usize) anyerror!Result,

    pub const Info = struct {
        version: u32,
        sizes: []const usize,
        description: []const u8,
    };

    pub fn init(comptime T: type, comptime info: Info) Workload {
        comptime WorkloadContract.require(T);

        if (info.sizes.len == 0) {
            @compileError(@typeName(T) ++ ": workload declares no default sizes");
        }

        return .{ .info = info, .measure = &Execution(T, SystemSampler).measure };
    }
};

fn isMetrics(comptime T: type) bool {
    const fields = switch (@typeInfo(T)) {
        .@"struct" => |info| info.field_types,
        else => return false,
    };

    for (fields) |Field| {
        const Value = switch (@typeInfo(Field)) {
            .optional => |optional| optional.child,
            else => Field,
        };

        switch (@typeInfo(Value)) {
            .int => |info| {
                if (info.bits > 64) {
                    return false;
                }
            },
            .float => |info| {
                if (info.bits > 64) {
                    return false;
                }
            },
            else => return false,
        }
    }

    return true;
}

fn fitsMetrics(comptime T: type) bool {
    return @typeInfo(T).@"struct".field_names.len <= (Metrics{}).capacity();
}

pub const unit = struct {
    const testing = std.testing;

    fn Probe(comptime Size: type, comptime Values: type) type {
        return struct {
            pub fn init(_: Allocator, _: Size, _: u64) !@This() {
                return .{};
            }

            pub fn deinit(_: *@This(), _: Allocator) void {}

            pub fn count(_: *const @This()) u64 {
                return 1;
            }

            pub fn run(_: *@This()) !void {}

            pub fn validate(_: *const @This()) !void {}

            pub fn metrics(_: *const @This()) Values {
                return undefined;
            }
        };
    }

    test "workloads with numeric metrics meet the contract" {
        try testing.expectEqual(@as(?[]const u8, null), comptime WorkloadContract.check(Probe(usize, struct {
            bytes: u64,
            ratio: ?f64,
        })));
    }

    test "workloads report missing functions, parameter mismatches, and non-numeric metrics" {
        const Missing = struct {};
        const Narrow = Probe(u32, struct { bytes: u64 });
        const Labeled = Probe(usize, struct { label: []const u8 });

        const allocator = @typeName(Allocator);
        const missing = @typeName(Missing);
        try testing.expectEqualStrings(
            missing ++ " is missing init: fn (" ++ allocator ++ ", usize, u64) anyerror!" ++ missing,
            comptime WorkloadContract.check(Missing).?,
        );

        const narrow = @typeName(Narrow);
        try testing.expectEqualStrings(
            narrow ++ ".init: expected fn (" ++ allocator ++ ", usize, u64) anyerror!" ++ narrow ++ ", found " ++
                @typeName(@TypeOf(Narrow.init)),
            comptime WorkloadContract.check(Narrow).?,
        );

        const Values = @typeInfo(@TypeOf(Labeled.metrics)).@"fn".return_type.?;
        try testing.expectEqualStrings(
            @typeName(Labeled) ++ ".metrics: " ++ @typeName(Values) ++
                ": must be a struct of integers or floats up to 64 bits, optionally nullable",
            comptime WorkloadContract.check(Labeled).?,
        );
    }

    test "metric fields must fit the result capacity" {
        const Eight = struct { a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, h: u64 };
        const Nine = struct { a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, h: u64, i: u64 };

        try testing.expectEqual(@as(?[]const u8, null), comptime WorkloadMetricsContract.check(Eight));
        try testing.expectEqualStrings(
            @typeName(Nine) ++ ": must have at most 8 metric fields",
            comptime WorkloadMetricsContract.check(Nine).?,
        );
    }

    test "metric types must fit their stored representation" {
        const Supported = struct {
            unsigned: u64,
            signed: i64,
            float: f64,
            optional_unsigned: ?u64,
            optional_signed: ?i64,
            optional_float: ?f64,
        };
        try testing.expectEqual(
            @as(?[]const u8, null),
            comptime WorkloadMetricsContract.check(Supported),
        );

        inline for (.{ u65, i65, f80, comptime_int }) |Wide| {
            inline for (.{ Wide, ?Wide }) |Field| {
                const Unsupported = struct { value: Field };
                try testing.expectEqualStrings(
                    @typeName(Unsupported) ++
                        ": must be a struct of integers or floats up to 64 bits, optionally nullable",
                    comptime WorkloadMetricsContract.check(Unsupported).?,
                );
            }
        }
    }
};
