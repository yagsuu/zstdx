pub const description = "Ordered tree lookup, scan, build, and churn workloads";

pub const b_plus_tree = @import("tree/b_plus_tree.zig");
pub const b_tree = @import("tree/b_tree.zig");
pub const sorted_array = @import("tree/sorted_array.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("tree/support.zig");
}
