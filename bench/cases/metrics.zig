pub const description = "Metric recording workloads";

pub const counter = @import("metrics/counter.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
