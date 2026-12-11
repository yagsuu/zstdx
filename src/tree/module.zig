//! Ordered tree families with allocator-backed node storage.

pub const b_plus_tree = @import("b_plus_tree.zig");
pub const b_tree = @import("b_tree.zig");
pub const context = @import("context.zig");

const bounds = @import("bounds.zig");
const layout = @import("layout.zig");

pub const AutoContext = context.AutoContext;
pub const BPlusTree = b_plus_tree.BPlusTree;
pub const BPlusTreeExt = b_plus_tree.BPlusTreeExt;
pub const BTree = b_tree.BTree;
pub const BTreeExt = b_tree.BTreeExt;
pub const Options = layout.Options;
pub const StringContext = context.StringContext;

test {
    _ = b_plus_tree.unit;
    _ = b_tree.unit;
    _ = bounds.unit;
    _ = layout.unit;
    _ = context.unit;
}
