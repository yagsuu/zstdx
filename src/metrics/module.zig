//! Metric recording primitives.

const counter = @import("counter.zig");
const gauge = @import("gauge.zig");

pub const Counter = counter.Counter;
pub const Gauge = gauge.Gauge;

test {
    _ = counter.unit;
    _ = gauge.unit;
}
