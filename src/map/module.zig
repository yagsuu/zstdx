const std = @import("std");

pub const swiss = @import("swiss_hash_map.zig");

pub const SwissHashMap = swiss.SwissHashMap;
pub const AutoContext = std.hash_map.AutoContext;
pub const StringContext = std.hash_map.StringContext;

test {
    _ = swiss.unit;
}
