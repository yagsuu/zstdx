const std = @import("std");

const bench = @import("bench");
const discovered = @import("bench_registry");

const CaseTag = std.math.IntFittingRange(0, case_names.len - 1);
const Definition = discovered.Definition;
const Result = bench.Result;
const Writer = std.Io.Writer;

const entries = discovered.entries;

pub const CaseId = @Enum(CaseTag, .exhaustive, &case_names, &std.simd.iota(CaseTag, case_names.len));

pub const CaseInfo = struct {
    id: CaseId,
    name: []const u8,
    version: u32,
    description: []const u8,
    timing: []const u8,
    label: []const u8,
    element_type: []const u8,
    default_sizes: []const usize,
};

pub const Selection = struct {
    case: CaseId,
    sizes: []const usize,
};

pub const cases = blk: {
    var types: [entries.len]type = undefined;
    for (entries, 0..) |entry, index| {
        types[index] = BoundCase(entry.id, entry.definition, entry.module);
    }

    break :blk types;
};

pub fn info(id: CaseId) CaseInfo {
    return switch (id) {
        inline else => |selected| cases[@backingInt(selected)].info,
    };
}

pub fn resolveCase(name: []const u8) error{UnknownCase}!CaseId {
    return lookup.get(name) orelse error.UnknownCase;
}

const case_names = blk: {
    var names: [entries.len][]const u8 = undefined;
    for (entries, 0..) |entry, index| {
        names[index] = entry.id;
    }

    break :blk names;
};

const lookup = std.StaticStringMap(CaseId).initComptime(blk: {
    var pairs: [cases.len]struct { []const u8, CaseId } = undefined;
    for (cases, 0..) |CaseType, index| {
        pairs[index] = .{ CaseType.info.name, CaseType.info.id };
    }

    break :blk pairs;
});

fn BoundCase(comptime full_id: []const u8, comptime definition: Definition, comptime Module: type) type {
    return struct {
        pub const Type = Module;
        pub const info: CaseInfo = .{
            .id = @field(CaseId, full_id),
            .name = full_id,
            .version = definition.version,
            .description = definition.description,
            .timing = definition.timing,
            .element_type = definition.element_type,
            .label = Module.label,
            .default_sizes = definition.sizes,
        };

        comptime {
            const operations: bench.Case(Module) = Module.case();
            _ = operations;
        }

        pub fn format(result: *const Result, writer: *Writer) anyerror!void {
            try Module.format(result, writer);
        }
    };
}

pub const unit = struct {
    test "registry binds each discovered executable case and metadata" {
        inline for (entries, cases) |entry, CaseType| {
            try std.testing.expectEqualStrings(entry.id, CaseType.info.name);
            try std.testing.expectEqualStrings(entry.id, @tagName(CaseType.info.id));
            try std.testing.expectEqual(entry.definition.version, CaseType.info.version);
            try std.testing.expectEqualStrings(entry.module.label, CaseType.info.label);
            try std.testing.expect(CaseType.Type == entry.module);
            try std.testing.expectEqualStrings(entry.definition.description, CaseType.info.description);
            try std.testing.expectEqualStrings(entry.definition.timing, CaseType.info.timing);
            try std.testing.expectEqualStrings(entry.definition.element_type, CaseType.info.element_type);
            const selection: Selection = .{
                .case = try resolveCase(entry.id),
                .sizes = CaseType.info.default_sizes,
            };
            try std.testing.expectEqual(CaseType.info.id, selection.case);
            try std.testing.expectEqualSlices(usize, entry.definition.sizes, selection.sizes);
        }
    }

    test "registry resolves each declared case" {
        inline for (cases) |CaseType| {
            const id = try resolveCase(CaseType.info.name);
            try std.testing.expectEqual(CaseType.info.id, id);
            try std.testing.expectEqualStrings(CaseType.info.name, info(id).name);
        }
    }

    test "registry rejects unknown case names" {
        try std.testing.expectError(error.UnknownCase, resolveCase(""));
        try std.testing.expectError(error.UnknownCase, resolveCase("unknown"));
    }
};
