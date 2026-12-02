const std = @import("std");

const shared = @import("../../bench/definition.zig");

const Build = std.Build;
const CachePath = Build.Cache.Path;
const Definition = shared.Definition;
const Descriptor = shared.Descriptor;
const Dir = std.Io.Dir;
const Group = shared.Group;
const LazyPath = Build.LazyPath;

pub const Case = struct {
    group_descriptor: LazyPath,
    descriptor: LazyPath,
    source: LazyPath,
    source_path: []const u8,
    definition_index: usize,
    id: []const u8,

    fn lessThan(_: void, left: Case, right: Case) bool {
        return std.mem.lessThan(u8, left.id, right.id);
    }
};

const Source = struct {
    file: LazyPath,
    path: []const u8,
};

pub const Discovery = struct {
    build: *Build,

    const Self = @This();

    pub fn discover(self: *const Self) []const Case {
        const root = self.build.path("bench/cases");
        self.build.dependOnDirectoryContents(root);

        const dir = self.openDirectory(root);
        defer dir.close(self.build.graph.io);

        var cases: std.ArrayList(Case) = .empty;
        var groups: std.StringHashMap(LazyPath) = .init(self.build.allocator);
        defer groups.deinit();

        var iterator = dir.iterate();
        while (true) {
            const next = iterator.next(self.build.graph.io) catch |err|
                std.debug.panic("enumerate benchmark groups '{f}': {t}", .{ root, err });

            const entry = next orelse break;
            if (entry.kind != .directory) {
                continue;
            }

            self.loadGroup(root.path(self.build, entry.name), &groups, &cases);
        }

        if (cases.items.len == 0) {
            std.debug.panic("no benchmark cases discovered in '{f}'", .{root});
        }

        std.mem.sort(Case, cases.items, {}, Case.lessThan);
        validateUniqueIds(cases.items);

        return cases.toOwnedSlice(self.build.allocator) catch @panic("out of memory");
    }

    fn loadGroup(
        self: *const Self,
        directory: LazyPath,
        groups: *std.StringHashMap(LazyPath),
        cases: *std.ArrayList(Case),
    ) void {
        self.build.dependOnDirectoryContents(directory);

        const descriptor = directory.path(self.build, "group.zon");
        const text = self.readDescriptor(descriptor) orelse return;
        defer self.build.allocator.free(text);

        const group = self.parse(Group, descriptor, text);
        validateGroup(descriptor, group);

        const result = groups.getOrPut(group.id) catch @panic("out of memory");
        if (result.found_existing) {
            std.debug.panic("duplicate benchmark group id '{s}' in '{f}' and '{f}'", .{
                group.id, result.value_ptr.*, descriptor,
            });
        }
        result.value_ptr.* = descriptor;

        const dir = self.openDirectory(directory);
        defer dir.close(self.build.graph.io);

        const start = cases.items.len;

        var iterator = dir.iterate();
        while (true) {
            const next = iterator.next(self.build.graph.io) catch |err|
                std.debug.panic("enumerate benchmark group '{f}': {t}", .{ descriptor, err });
            const entry = next orelse break;

            if (entry.kind != .directory) {
                continue;
            }

            self.loadCase(directory.path(self.build, entry.name), descriptor, group, cases);
        }

        if (cases.items.len == start) {
            std.debug.panic("benchmark group '{f}': no cases discovered", .{descriptor});
        }
    }

    fn loadCase(
        self: *const Self,
        directory: LazyPath,
        group_descriptor: LazyPath,
        group: Group,
        cases: *std.ArrayList(Case),
    ) void {
        self.build.dependOnDirectoryContents(directory);

        const descriptor = directory.path(self.build, "case.zon");
        const text = self.readDescriptor(descriptor) orelse return;
        defer self.build.allocator.free(text);

        const parsed = self.parse(Descriptor, descriptor, text);
        if (parsed.cases.len == 0) {
            std.debug.panic("benchmark descriptor '{f}': .cases must not be empty", .{descriptor});
        }

        const source = self.resolveSource(directory, descriptor, parsed.source);
        for (parsed.cases, 0..) |definition, index| {
            validateDefinition(descriptor, index, definition);
            cases.append(self.build.allocator, .{
                .group_descriptor = group_descriptor,
                .descriptor = descriptor,
                .source = source.file,
                .source_path = source.path,
                .definition_index = index,
                .id = self.build.fmt("{s}.{s}", .{ group.id, definition.id }),
            }) catch @panic("out of memory");
        }
    }

    fn openDirectory(self: *const Self, directory: LazyPath) Dir {
        return self.inputPath(directory).openDir(self.build.graph.io, ".", .{ .iterate = true }) catch |err|
            std.debug.panic("open benchmark directory '{f}': {t}", .{ directory, err });
    }

    fn readDescriptor(self: *const Self, descriptor: LazyPath) ?[:0]u8 {
        const path = self.inputPath(descriptor);
        const text = path.root_dir.handle.readFileAllocOptions(
            self.build.graph.io,
            path.subPathOrDot(),
            self.build.allocator,
            .unlimited,
            .of(u8),
            0,
        ) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => std.debug.panic("read benchmark descriptor '{f}': {t}", .{ descriptor, err }),
        };

        self.build.dependOnFileMetadata(descriptor);
        self.build.dependOnFileContents(descriptor);
        return text;
    }

    fn parse(self: *const Self, comptime T: type, descriptor: LazyPath, text: [:0]const u8) T {
        var diagnostics: std.zon.parse.Diagnostics = undefined;

        return std.zon.parse.fromSlice(T, .{
            .gpa = self.build.allocator,
            .arena = self.build.allocator,
            .source = text,
            .diagnostics = &diagnostics,
        }) catch |err| std.debug.panic("parse benchmark descriptor '{f}': {t}\n{f}", .{
            descriptor,
            err,
            diagnostics.fmt(self.inputPath(descriptor).toString(self.build.allocator) catch @panic("out of memory")),
        });
    }

    fn resolveSource(
        self: *const Self,
        directory: LazyPath,
        descriptor: LazyPath,
        relative: []const u8,
    ) Source {
        if (!isContainedSource(relative)) {
            std.debug.panic(
                "benchmark descriptor '{f}': .source must be a nonescaping relative .zig path, got '{s}'",
                .{ descriptor, relative },
            );
        }

        self.build.dependOnDirectoryContents(directory.path(self.build, Dir.path.dirname(relative) orelse "."));

        const source = directory.path(self.build, relative);
        self.build.dependOnFileMetadata(source);
        self.build.dependOnFileContents(source);

        const path = self.inputPath(source);
        const stat = path.root_dir.handle.statFile(self.build.graph.io, path.subPathOrDot(), .{}) catch |err|
            std.debug.panic("benchmark descriptor '{f}': .source '{s}': {t}", .{ descriptor, relative, err });

        if (stat.kind != .file) {
            std.debug.panic(
                "benchmark descriptor '{f}': .source '{s}' is not a regular file",
                .{ descriptor, relative },
            );
        }

        const resolved = path.root_dir.handle.realPathFileAlloc(
            self.build.graph.io,
            path.subPathOrDot(),
            self.build.allocator,
        ) catch |err| std.debug.panic("resolve benchmark source '{f}': {t}", .{ source, err });

        const parent = self.inputPath(directory);
        const boundary = parent.root_dir.handle.realPathFileAlloc(
            self.build.graph.io,
            parent.subPathOrDot(),
            self.build.allocator,
        ) catch |err| std.debug.panic("resolve benchmark directory '{f}': {t}", .{ directory, err });
        defer self.build.allocator.free(boundary);

        const is_contained = std.mem.startsWith(u8, resolved, boundary) and
            resolved.len > boundary.len and Dir.path.isSep(resolved[boundary.len]);

        if (!is_contained) {
            std.debug.panic("benchmark descriptor '{f}': .source '{s}' resolves outside its case directory", .{
                descriptor, relative,
            });
        }

        return .{ .file = source, .path = resolved };
    }

    fn inputPath(self: *const Self, path: LazyPath) CachePath {
        return switch (path) {
            .src_path => |src| src.owner.root.join(self.build.allocator, src.sub_path) catch @panic("out of memory"),
            .cwd_relative => |relative| .initCwd(relative),
            else => @panic("benchmark discovery requires source paths"),
        };
    }
};

fn validateDefinition(descriptor: LazyPath, index: usize, definition: Definition) void {
    inline for (.{ "id", "declaration" }) |field| {
        if (!isIdentifier(@field(definition, field))) {
            std.debug.panic("benchmark descriptor '{f}': .cases[{d}].{s} invalid identifier '{s}'", .{
                descriptor, index, field, @field(definition, field),
            });
        }
    }

    inline for (.{ "description", "timing", "element_type" }) |field| {
        if (@field(definition, field).len == 0) {
            std.debug.panic("benchmark descriptor '{f}': .cases[{d}].{s} must not be empty", .{
                descriptor, index, field,
            });
        }
    }

    if (definition.version == 0) {
        std.debug.panic("benchmark descriptor '{f}': .cases[{d}].version must be nonzero", .{ descriptor, index });
    }

    if (definition.sizes.len == 0) {
        std.debug.panic("benchmark descriptor '{f}': .cases[{d}].sizes must not be empty", .{ descriptor, index });
    }

    for (definition.sizes, 0..) |size, size_index| {
        if (size == 0) {
            std.debug.panic(
                "benchmark descriptor '{f}': .cases[{d}].sizes requires positive unique values, got {d}",
                .{ descriptor, index, size },
            );
        }

        const is_duplicate = std.mem.indexOfScalar(usize, definition.sizes[0..size_index], size) != null;
        if (is_duplicate) {
            std.debug.panic(
                "benchmark descriptor '{f}': .cases[{d}].sizes requires positive unique values, got {d}",
                .{ descriptor, index, size },
            );
        }
    }
}

fn isContainedSource(relative: []const u8) bool {
    if (Dir.path.isAbsolute(relative)) {
        return false;
    }

    if (!std.mem.endsWith(u8, relative, ".zig")) {
        return false;
    }

    if (std.mem.indexOfScalar(u8, relative, '\\') != null) {
        return false;
    }

    var components = std.mem.tokenizeScalar(u8, relative, '/');
    var depth: usize = 0;

    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "..")) {
            if (depth == 0) {
                return false;
            }

            depth -= 1;
        } else if (!std.mem.eql(u8, component, ".")) {
            depth += 1;
        }
    }

    return true;
}

fn isIdentifier(name: []const u8) bool {
    if (name.len == 0) {
        return false;
    }

    const valid_start = std.ascii.isAlphabetic(name[0]) or name[0] == '_';
    if (!valid_start) {
        return false;
    }

    for (name[1..]) |byte| {
        const valid_character = std.ascii.isAlphanumeric(byte) or byte == '_';
        if (!valid_character) {
            return false;
        }
    }

    return true;
}

fn validateGroup(descriptor: LazyPath, group: Group) void {
    if (!isIdentifier(group.id)) {
        std.debug.panic("benchmark group '{f}': invalid .id '{s}'", .{ descriptor, group.id });
    }

    if (group.description.len == 0) {
        std.debug.panic("benchmark group '{f}': .description must not be empty", .{descriptor});
    }
}

fn validateUniqueIds(cases: []const Case) void {
    for (cases[1..], cases[0 .. cases.len - 1]) |current, previous| {
        if (std.mem.eql(u8, current.id, previous.id)) {
            std.debug.panic("duplicate benchmark id '{s}' in '{f}' and '{f}'", .{
                current.id, previous.descriptor, current.descriptor,
            });
        }
    }
}
