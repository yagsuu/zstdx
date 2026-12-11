pub const description = "Collection workloads";

pub const list = @import("collections/list.zig");
pub const slot_map = @import("collections/slot_map.zig");
pub const sparse_set = @import("collections/sparse_set.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
