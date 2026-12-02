const std = @import("std");

const stdx = @import("stdx");

const observations = @import("observation.zig");
const snapshots = @import("snapshot.zig");

const Allocator = std.mem.Allocator;
const Duration = stdx.time.Duration;
const Kind = observations.Kind;
const Observation = observations.Observation;
const Snapshot = snapshots.Snapshot;

pub fn Metrics(comptime definitions: anytype) type {
    return struct {
        metrics: Recorders,

        pub const Error = Snapshot.Error;
        pub const LookupError = error{ MissingMetric, InvalidMetric };
        pub const Field = std.meta.FieldEnum(Recorders);

        const fields = @typeInfo(@TypeOf(definitions)).@"struct".field_names;
        const Recorders = recordersType();
        const Self = @This();

        pub fn init() Self {
            var self: Self = undefined;
            inline for (fields) |name| {
                @field(self.metrics, name) = @field(definitions, name);
            }

            return self;
        }

        pub fn reset(self: *Self) void {
            self.* = init();
        }

        /// Returns scalar observations by value. Metadata refers to compile-time declarations.
        pub fn view(self: *const Self) [fields.len]Observation {
            var result: [fields.len]Observation = undefined;
            inline for (fields, 0..) |name, index| {
                const Metric = Binding(@field(definitions, name));
                const value = @field(self.metrics, name).value();
                result[index] = switch (Metric.kind) {
                    .counter => Observation.fromCounter(Metric.Value, Metric.label, name, value),
                    .gauge => Observation.fromGauge(Metric.Value, Metric.label, name, value),
                };
            }

            return result;
        }

        pub fn snapshot(self: *const Self, allocator: Allocator) Snapshot.Error!Snapshot {
            const records = self.view();
            return Snapshot.init(allocator, &records);
        }

        pub fn gauge(source: *const Snapshot, comptime field: Field) LookupError!GaugeValue(field) {
            const Value = GaugeValue(field);
            const Number = switch (@typeInfo(Value)) {
                .optional => |info| info.child,
                else => Value,
            };

            for (source.view()) |record| {
                if (!std.mem.eql(u8, record.id, @tagName(field))) {
                    continue;
                }

                const observed = switch (record.observation) {
                    .gauge => |value| value,
                    else => return error.InvalidMetric,
                };
                const scalar = observed orelse {
                    if (@typeInfo(Value) == .optional) {
                        return null;
                    }

                    return error.InvalidMetric;
                };

                return try scalarValue(Number, scalar);
            }

            return error.MissingMetric;
        }

        fn recordersType() type {
            var names: [fields.len][]const u8 = undefined;
            var field_types: [fields.len]type = undefined;
            for (fields, 0..) |name, index| {
                names[index] = name;
                const Metric = Binding(@field(definitions, name));
                _ = Metric.kind;
                field_types[index] = @TypeOf(@field(definitions, name));
            }
            return @Struct(.auto, null, &names, &field_types, &@splat(.{}));
        }

        fn GaugeValue(comptime field: Field) type {
            const Metric = Binding(@field(definitions, @tagName(field)));
            if (Metric.kind != .gauge) {
                @compileError("bench metric '" ++ @tagName(field) ++ "' is not a gauge");
            }

            return Metric.Value;
        }
    };
}

fn scalarValue(comptime T: type, scalar: Observation.Scalar) error{InvalidMetric}!T {
    if (T == Duration) {
        return switch (scalar) {
            .duration => |value| value,
            else => error.InvalidMetric,
        };
    }

    return switch (@typeInfo(T)) {
        .int => |info| switch (info.signedness) {
            .unsigned => switch (scalar) {
                .unsigned => |value| std.math.cast(T, value) orelse error.InvalidMetric,
                else => error.InvalidMetric,
            },
            .signed => switch (scalar) {
                .signed => |value| std.math.cast(T, value) orelse error.InvalidMetric,
                else => error.InvalidMetric,
            },
        },
        .float => switch (scalar) {
            .float => |value| blk: {
                if (!std.math.isFinite(value) or @abs(value) > std.math.floatMax(T)) {
                    return error.InvalidMetric;
                }
                break :blk @floatCast(value);
            },
            else => error.InvalidMetric,
        },
        else => @compileError("unsupported bench gauge type"),
    };
}

fn Binding(comptime initial: anytype) type {
    return struct {
        const Initial = @TypeOf(initial);
        const Value = Initial.Value;
        const label = Initial.label;
        const kind: Kind = classify();

        fn classify() Kind {
            if (@typeInfo(Initial) != .@"struct" or !@hasDecl(Initial, "label") or !@hasDecl(Initial, "Value")) {
                @compileError("bench metrics require initialized stdx counters or gauges");
            }

            if (Initial == stdx.metrics.Gauge(label, Value)) {
                const Number = switch (@typeInfo(Value)) {
                    .optional => |info| info.child,
                    else => Value,
                };
                if (Number != Duration) {
                    switch (@typeInfo(Number)) {
                        .int => |info| {
                            if (info.bits > 64) {
                                @compileError("bench gauges require integers up to 64 bits");
                            }
                        },
                        .float => {
                            if (Number != f32 and Number != f64) {
                                @compileError("bench gauges require f32 or f64");
                            }
                        },
                        else => @compileError("unsupported bench gauge type"),
                    }
                }

                return .gauge;
            }

            switch (@typeInfo(Value)) {
                .int => |info| {
                    if (info.signedness == .unsigned and info.bits > 0 and
                        Initial == stdx.metrics.Counter(label, Value))
                    {
                        if (info.bits > 64) {
                            @compileError("bench counters require unsigned integers up to 64 bits");
                        }

                        return .counter;
                    }
                },
                else => {},
            }

            @compileError("unsupported bench metric declaration");
        }
    };
}

pub const unit = struct {
    test "scalar initializers define reset values and optional absence" {
        comptime var initial_count = stdx.metrics.Counter("Count", u64).init();
        comptime initial_count.add(5) catch unreachable;
        const Measurements = Metrics(.{
            .count = comptime initial_count,
            .present = stdx.metrics.Gauge("Present", ?i64).init(-2),
            .missing = stdx.metrics.Gauge("Missing", ?u64).init(null),
        });

        var state = Measurements.init();

        try std.testing.expectEqual(@as(u64, 5), state.metrics.count.value());
        const initial = state.view();
        try std.testing.expectEqual(@as(i64, -2), initial[1].observation.gauge.?.signed);
        try std.testing.expect(initial[2].observation.gauge == null);

        try state.metrics.count.add(3);
        state.metrics.present.set(null);
        state.metrics.missing.set(0);

        var owned = try state.snapshot(std.testing.allocator);
        defer owned.deinit(std.testing.allocator);

        state.reset();
        try std.testing.expectEqual(@as(u64, 5), state.metrics.count.value());
        try std.testing.expectEqual(@as(?i64, -2), state.metrics.present.value());
        try std.testing.expect(state.metrics.missing.value() == null);

        try std.testing.expect(owned.view()[1].observation.gauge == null);
        try std.testing.expectEqual(@as(u64, 0), owned.view()[2].observation.gauge.?.unsigned);
    }

    test "gauge lookup returns typed values and explicit absence" {
        const Measurements = Metrics(.{
            .bytes = stdx.metrics.Gauge("Bytes", u64).init(0),
            .offset = stdx.metrics.Gauge("Offset", i32).init(0),
            .ratio = stdx.metrics.Gauge("Ratio", f64).init(0),
            .delay = stdx.metrics.Gauge("Delay", Duration).init(Duration.fromNanos(0)),
            .missing = stdx.metrics.Gauge("Missing", ?u16).init(null),
        });

        var state = Measurements.init();

        state.metrics.bytes.set(std.math.maxInt(u64));
        state.metrics.offset.set(-3);
        state.metrics.ratio.set(0.25);
        state.metrics.delay.set(Duration.fromNanos(-7));

        var owned = try state.snapshot(std.testing.allocator);
        defer owned.deinit(std.testing.allocator);

        try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), try Measurements.gauge(&owned, .bytes));
        try std.testing.expectEqual(@as(i32, -3), try Measurements.gauge(&owned, .offset));
        try std.testing.expectEqual(@as(f64, 0.25), try Measurements.gauge(&owned, .ratio));
        try std.testing.expectEqual(Duration.fromNanos(-7), try Measurements.gauge(&owned, .delay));
        try std.testing.expectEqual(@as(?u16, null), try Measurements.gauge(&owned, .missing));
    }

    test "gauge lookup rejects snapshots from incompatible metric declarations" {
        const Expected = Metrics(.{
            .storage = stdx.metrics.Gauge("Storage", u64).init(0),
        });
        const Signed = Metrics(.{
            .storage = stdx.metrics.Gauge("Storage", i64).init(0),
        });
        const Counted = Metrics(.{
            .storage = stdx.metrics.Counter("Storage", u64).init(),
        });
        const Other = Metrics(.{
            .members = stdx.metrics.Gauge("Members", u64).init(0),
        });

        inline for (.{ Signed, Counted }) |Source| {
            var state = Source.init();

            var owned = try state.snapshot(std.testing.allocator);
            defer owned.deinit(std.testing.allocator);

            try std.testing.expectError(error.InvalidMetric, Expected.gauge(&owned, .storage));
        }

        var state = Other.init();

        var owned = try state.snapshot(std.testing.allocator);
        defer owned.deinit(std.testing.allocator);

        try std.testing.expectError(error.MissingMetric, Expected.gauge(&owned, .storage));
    }

    test "gauge lookup checks scalar kind and narrowing without type name comparisons" {
        const Small = Metrics(.{
            .value = stdx.metrics.Gauge("Value", u8).init(0),
        });
        var state = Small.init();
        var owned = try state.snapshot(std.testing.allocator);
        defer owned.deinit(std.testing.allocator);

        owned.records[0].value_type = "report-only";
        owned.records[0].observation.gauge = .{ .unsigned = 255 };
        try std.testing.expectEqual(@as(u8, 255), try Small.gauge(&owned, .value));

        owned.records[0].observation.gauge = .{ .unsigned = 256 };
        try std.testing.expectError(error.InvalidMetric, Small.gauge(&owned, .value));

        owned.records[0].observation.gauge = .{ .signed = 1 };
        try std.testing.expectError(error.InvalidMetric, Small.gauge(&owned, .value));
    }
};
