pub const Group = struct {
    id: []const u8,
    description: []const u8,
};

pub const Descriptor = struct {
    source: []const u8 = "case.zig",
    cases: []const Definition,
};

pub const Definition = struct {
    id: []const u8,
    declaration: []const u8,
    version: u32,
    description: []const u8,
    timing: []const u8,
    element_type: []const u8,
    sizes: []const usize,
};
