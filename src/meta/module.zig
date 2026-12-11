//! Compile-time type contracts.

pub const contract = @import("contract.zig");

test {
    _ = contract.unit;
}
