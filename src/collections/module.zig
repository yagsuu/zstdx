//! Sequence containers, generational slot storage, and dense integer sets.

pub const list = @import("list.zig");
pub const ring = @import("ring.zig");
pub const slot_map = @import("slot_map.zig");
pub const sparse_set = @import("sparse_set.zig");

pub const List = list.List;
pub const Ring = ring.Ring;
pub const SlotMap = slot_map.SlotMap;
pub const SparseSet = sparse_set.SparseSet;

test {
    _ = list.unit;
    _ = ring.unit;
    _ = slot_map.unit;
    _ = sparse_set.unit;
}
