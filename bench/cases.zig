pub const collections = @import("cases/collections.zig");
pub const map = @import("cases/map.zig");
pub const metrics = @import("cases/metrics.zig");
pub const tree = @import("cases/tree.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
