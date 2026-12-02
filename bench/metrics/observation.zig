const std = @import("std");

const stdx = @import("stdx");

const Duration = stdx.time.Duration;

pub const Kind = enum { counter, gauge };

pub const Observation = struct {
    id: []const u8,
    label: []const u8,
    value_type: []const u8,
    observation: union(Kind) {
        counter: u64,
        gauge: ?Scalar,
    },

    pub const Error = error{ InvalidObservation, NonFinite };

    pub const Scalar = union(enum) {
        unsigned: u64,
        signed: i64,
        float: f64,
        duration: Duration,
    };

    const Self = @This();

    pub fn fromCounter(comptime T: type, comptime label: []const u8, comptime id: []const u8, value: T) Self {
        return .{
            .id = id,
            .label = label,
            .value_type = @typeName(T),
            .observation = .{ .counter = value },
        };
    }

    pub fn fromGauge(comptime T: type, comptime label: []const u8, comptime id: []const u8, value: T) Self {
        const Value = switch (@typeInfo(T)) {
            .optional => |info| info.child,
            else => T,
        };
        const observed: ?Scalar = if (@typeInfo(T) == .optional)
            (if (value) |number| scalar(Value, number) else null)
        else
            scalar(T, value);

        return .{
            .id = id,
            .label = label,
            .value_type = if (Value == Duration) "Duration" else @typeName(Value),
            .observation = .{ .gauge = observed },
        };
    }

    pub fn validate(self: *const Self) Error!void {
        if (self.id.len == 0 or self.label.len == 0 or self.value_type.len == 0) {
            return error.InvalidObservation;
        }

        if (self.observation == .gauge) {
            if (self.observation.gauge) |number| {
                if (number == .float and !std.math.isFinite(number.float)) {
                    return error.NonFinite;
                }
            }
        }
    }

    fn scalar(comptime T: type, value: T) Scalar {
        if (T == Duration) {
            return .{ .duration = value };
        }

        return switch (@typeInfo(T)) {
            .int => |info| if (info.signedness == .unsigned)
                .{ .unsigned = value }
            else
                .{ .signed = value },
            .float => .{ .float = value },
            else => @compileError("unsupported bench gauge type"),
        };
    }
};
