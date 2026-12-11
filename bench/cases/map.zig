pub const description = "Hash map workloads";

pub const std_hash_map = @import("map/std_hash_map.zig");
pub const swiss_hash_map = @import("map/swiss_hash_map.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("map/support.zig");
}
