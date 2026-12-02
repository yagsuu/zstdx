const std = @import("std");

const case_discovery = @import("case.zig");

const Build = std.Build;
const Case = case_discovery.Case;
const LazyPath = Build.LazyPath;
const Module = Build.Module;
const OptimizeMode = std.builtin.OptimizeMode;
const WriteFile = Build.Step.WriteFile;
const Writer = std.Io.Writer;

pub fn create(
    b: *Build,
    cases: []const Case,
    optimize: OptimizeMode,
    stdx: *Module,
    bench: *Module,
) *Module {
    const indices = resolveIndices(b, cases);
    const files = b.addWriteFiles();
    const registry = b.createModule(.{
        .root_source_file = generate(b, files, cases, indices),
        .target = b.graph.host,
        .optimize = optimize,
    });

    registry.addImport("bench_definition", b.createModule(.{
        .root_source_file = b.path("bench/definition.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }));

    for (cases, indices, 0..) |case, canonical, index| {
        if (canonical.source != index) {
            continue;
        }

        const module = b.createModule(.{
            .root_source_file = case.source,
            .target = b.graph.host,
            .optimize = optimize,
        });

        module.addImport("stdx", stdx);
        module.addImport("bench", bench);
        registry.addImport(b.fmt("case_{d}", .{index}), module);
    }

    return registry;
}
const Indices = struct {
    source: usize,
    descriptor: usize,
    group: usize,
};

fn resolveIndices(b: *Build, cases: []const Case) []const Indices {
    const indices = b.allocator.alloc(Indices, cases.len) catch @panic("out of memory");
    for (cases, indices, 0..) |case, *canonical, index| {
        canonical.* = .{ .source = index, .descriptor = index, .group = index };
        for (cases[0..index], indices[0..index]) |previous, resolved| {
            if (canonical.source == index and std.mem.eql(u8, previous.source_path, case.source_path)) {
                canonical.source = resolved.source;
            }

            if (canonical.descriptor == index and std.meta.eql(previous.descriptor, case.descriptor)) {
                canonical.descriptor = resolved.descriptor;
            }

            if (canonical.group == index and std.meta.eql(previous.group_descriptor, case.group_descriptor)) {
                canonical.group = resolved.group;
            }
        }
    }

    return indices;
}

fn generate(b: *Build, files: *WriteFile, cases: []const Case, indices: []const Indices) LazyPath {
    var output: Writer.Allocating = .init(b.allocator);
    defer output.deinit();

    const writer = &output.writer;
    writer.writeAll(
        \\const std = @import("std");
        \\
        \\const descriptors = @import("bench_definition");
        \\
        \\pub const Definition = descriptors.Definition;
        \\
        \\const Descriptor = descriptors.Descriptor;
        \\const Group = descriptors.Group;
        \\
        \\pub const entries = .{
        \\
    ) catch @panic("out of memory");

    for (cases, indices, 0..) |case, canonical, index| {
        copyDescriptors(b, files, case, canonical, index);
        writeEntry(writer, case, canonical, b.fmt("{f}", .{case.descriptor})) catch @panic("out of memory");
    }

    writer.writeAll("};\n") catch @panic("out of memory");

    return files.add("bench_registry.zig", output.written());
}

fn copyDescriptors(b: *Build, files: *WriteFile, case: Case, canonical: Indices, index: usize) void {
    if (canonical.descriptor == index) {
        _ = files.addCopyFile(case.descriptor, b.fmt("case_{d}.zon", .{index}));
    }

    if (canonical.group == index) {
        _ = files.addCopyFile(case.group_descriptor, b.fmt("group_{d}.zon", .{index}));
    }
}

fn writeEntry(writer: *Writer, case: Case, canonical: Indices, origin: []const u8) Writer.Error!void {
    try writer.print(
        \\    blk: {{
        \\        const group = @as(Group, @import("group_{d}.zon"));
        \\        const definition = @as(Descriptor, @import("case_{d}.zon")).cases[{d}];
        \\        const source = @import("case_{d}");
        \\        const id = group.id ++ "." ++ definition.id;
        \\        const origin = "{f}";
        \\        if (!@hasDecl(source, definition.declaration)) {{
        \\            @compileError(std.fmt.comptimePrint(
        \\                "benchmark '{{s}}' descriptor {{s}} .cases[{d}]: missing export '{{s}}'",
        \\                .{{ id, origin, definition.declaration }},
        \\            ));
        \\        }}
        \\        const selected = @field(source, definition.declaration);
        \\        if (@TypeOf(selected) != type) {{
        \\            @compileError("benchmark '" ++ id ++ "': selected declaration must be a type");
        \\        }}
        \\        break :blk .{{ .id = id, .definition = definition, .module = selected }};
        \\    }},
        \\
    , .{
        canonical.group,
        canonical.descriptor,
        case.definition_index,
        canonical.source,
        std.zig.fmtString(origin),
        case.definition_index,
    });
}
