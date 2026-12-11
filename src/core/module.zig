//! core primitives

const result = @import("result.zig");

pub const debug = @import("debug.zig");

pub const Result = result.Result;
pub const ResultExt = result.ResultExt;

test {
    _ = result.unit;
}
