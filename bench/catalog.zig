const std = @import("std");

const Allocator = std.mem.Allocator;
const Workload = @import("workload.zig").Workload;

pub const Group = struct {
    name: []const u8,
    description: []const u8,
    cases: []const Case,
};

pub const Case = struct {
    id: []const u8,
    name: []const u8,
    description: []const u8,
    workloads: []const Workload,
};

pub const Target = union(enum) {
    all,
    group: *const Group,
    case: *const Case,
    workload: *const Workload,

    pub fn id(self: Target) []const u8 {
        return switch (self) {
            .all => "all",
            .group => |group| group.name,
            .case => |case| case.id,
            .workload => |workload| workload.id,
        };
    }

    pub fn jsonStringify(self: Target, json: anytype) !void {
        try json.write(self.id());
    }
};

pub const Catalog = struct {
    groups: []const Group,
    len: usize,

    pub fn init(comptime index: type) Catalog {
        comptime {
            var groups: []const Group = &.{};
            var len: usize = 0;

            for (@typeInfo(index).@"struct".decl_names) |group_name| {
                const group = @field(index, group_name);
                var cases: []const Case = &.{};

                for (@typeInfo(group).@"struct".decl_names) |case_name| {
                    if (std.mem.eql(u8, case_name, "description")) {
                        continue;
                    }

                    const case = @field(group, case_name);
                    const case_id = group_name ++ "." ++ case_name;

                    var workloads: []const Workload = &.{};
                    for (@typeInfo(@TypeOf(case.workloads)).@"struct".field_names) |name| {
                        var entry: Workload = @field(case.workloads, name);
                        entry.id = case_id ++ "." ++ name;
                        entry.group = group_name;
                        entry.case = case_name;
                        entry.name = name;
                        entry.index = len;

                        workloads = workloads ++ .{entry};
                        len += 1;
                    }

                    cases = cases ++ .{Case{
                        .id = case_id,
                        .name = case_name,
                        .description = case.description,
                        .workloads = freeze(Workload, workloads),
                    }};
                }

                groups = groups ++ .{Group{
                    .name = group_name,
                    .description = group.description,
                    .cases = freeze(Case, cases),
                }};
            }

            return .{ .groups = freeze(Group, groups), .len = len };
        }
    }

    pub fn resolve(self: *const Catalog, path: []const u8) ?Target {
        var segments = std.mem.splitScalar(u8, path, '.');

        const group = find(Group, self.groups, segments.first()) orelse return null;
        const case_name = segments.next() orelse return .{ .group = group };

        const case = find(Case, group.cases, case_name) orelse return null;
        const workload_name = segments.next() orelse return .{ .case = case };

        const workload = find(Workload, case.workloads, workload_name) orelse return null;

        if (segments.next() != null) {
            return null;
        }

        return .{ .workload = workload };
    }

    fn find(comptime T: type, items: []const T, name: []const u8) ?*const T {
        for (items) |*item| {
            if (std.mem.eql(u8, item.name, name)) {
                return item;
            }
        }

        return null;
    }

    fn freeze(comptime T: type, comptime items: []const T) []const T {
        const frozen = items[0..items.len].*;
        return &frozen;
    }
};

pub const unit = struct {
    const testing = std.testing;

    const Probe = struct {
        pub fn init(_: Allocator, _: usize, _: u64) !Probe {
            return .{};
        }

        pub fn deinit(_: *Probe, _: Allocator) void {}

        pub fn count(_: *const Probe) u64 {
            return 1;
        }

        pub fn run(_: *Probe) !void {}

        pub fn validate(_: *const Probe) !void {}
    };

    fn probe(comptime sizes: []const usize) Workload {
        return .init(Probe, .{ .version = 1, .sizes = sizes, .description = "probe" });
    }

    const index = struct {
        pub const alpha = struct {
            pub const description = "first group";

            pub const list = struct {
                pub const description = "list";
                pub const workloads = .{ .append = probe(&.{ 1, 2 }), .iterate = probe(&.{3}) };
            };

            pub const list_extra = struct {
                pub const description = "list extra";
                pub const workloads = .{ .append = probe(&.{4}) };
            };
        };

        pub const beta = struct {
            pub const description = "second group";

            pub const map = struct {
                pub const description = "map";
                pub const workloads = .{ .hit = probe(&.{5}) };
            };
        };
    };

    pub const fixture: Catalog = .init(index);

    test "workloads follow index order with hierarchical ids and positions" {
        const expected = [_][]const u8{
            "alpha.list.append",
            "alpha.list.iterate",
            "alpha.list_extra.append",
            "beta.map.hit",
        };

        var position: usize = 0;
        for (fixture.groups) |group| {
            for (group.cases) |case| {
                for (case.workloads) |entry| {
                    try testing.expectEqualStrings(expected[position], entry.id);
                    try testing.expectEqual(position, entry.index);
                    position += 1;
                }
            }
        }

        try testing.expectEqual(expected.len, position);
        try testing.expectEqual(expected.len, fixture.len);
        try testing.expectEqualStrings("second group", fixture.groups[1].description);
        try testing.expectEqualStrings("list extra", fixture.groups[0].cases[1].description);
        try testing.expectEqualSlices(usize, &.{ 1, 2 }, fixture.groups[0].cases[0].workloads[0].info.sizes);
    }

    test "paths resolve to the group, case, or workload they name" {
        try testing.expectEqual(&fixture.groups[1], fixture.resolve("beta").?.group);
        try testing.expectEqual(&fixture.groups[0].cases[1], fixture.resolve("alpha.list_extra").?.case);

        const iterate = &fixture.groups[0].cases[0].workloads[1];
        try testing.expectEqual(iterate, fixture.resolve("alpha.list.iterate").?.workload);
    }

    test "partial or extra segments resolve to nothing" {
        const paths = [_][]const u8{
            "",
            "alph",
            "alpha.",
            "alpha.lis",
            "alpha.list.app",
            "alpha.list.append.x",
            "beta.map.hit.",
        };

        for (paths) |path| {
            try testing.expectEqual(@as(?Target, null), fixture.resolve(path));
        }
    }
};
