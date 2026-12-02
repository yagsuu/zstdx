const std = @import("std");

const bench = @import("bench");

const registry = @import("registry.zig");

const Allocator = std.mem.Allocator;
const CaseId = registry.CaseId;
const Selection = registry.Selection;

pub const Duration = bench.Duration;
pub const Event = bench.Event;

pub const Format = enum { text, json };

pub const OutputSpec = union(enum) {
    stdout,
    file: []const u8,
};

pub const Option = enum {
    help,
    list,
    smoke,
    case,
    size,
    seed,
    samples,
    sample_time,
    warmup_time,
    format,
    output,
    cpu,
    pmc,
};

pub const OptionSpec = struct {
    option: Option,
    argument: enum { none, value },
    repeatable: bool = false,
};

pub const options = std.StaticStringMap(OptionSpec).initComptime(.{
    .{ "--help", OptionSpec{ .option = .help, .argument = .none } },
    .{ "--list", OptionSpec{ .option = .list, .argument = .none } },
    .{ "--smoke", OptionSpec{ .option = .smoke, .argument = .none } },
    .{ "--case", OptionSpec{ .option = .case, .argument = .value, .repeatable = true } },
    .{ "--size", OptionSpec{ .option = .size, .argument = .value, .repeatable = true } },
    .{ "--seed", OptionSpec{ .option = .seed, .argument = .value } },
    .{ "--samples", OptionSpec{ .option = .samples, .argument = .value } },
    .{ "--sample-time", OptionSpec{ .option = .sample_time, .argument = .value } },
    .{ "--warmup-time", OptionSpec{ .option = .warmup_time, .argument = .value } },
    .{ "--format", OptionSpec{ .option = .format, .argument = .value } },
    .{ "--output", OptionSpec{ .option = .output, .argument = .value } },
    .{ "--cpu", OptionSpec{ .option = .cpu, .argument = .value } },
    .{ "--pmc", OptionSpec{ .option = .pmc, .argument = .value, .repeatable = true } },
});

pub const Diagnostic = struct {
    option: ?[]const u8 = null,
    value: ?[]const u8 = null,
    token: ?[]const u8 = null,

    pub fn write(self: Diagnostic, writer: anytype, err: anyerror) !void {
        try writer.print("bench: {s}", .{@errorName(err)});

        if (self.option) |option| {
            try writer.print(" for {s}", .{option});
        }

        if (self.value) |value| {
            try writer.print(" '{s}'", .{value});
        }

        if (self.token) |token| {
            try writer.print(" at '{s}'", .{token});
        }

        try writer.writeAll("\nUse --help for accepted options and values.\n");
    }
};

pub const RunRequest = struct {
    cases: []const []const u8 = &.{},
    sizes: []const usize = &.{},
    seed: ?u64 = null,
    samples: ?usize = null,
    sample_time: ?Duration = null,
    warmup_time: ?Duration = null,
    format: Format = .text,
    output: OutputSpec = .stdout,
    cpu: ?usize = null,
    pmcs: []const Event = &.{},
    smoke: bool = false,

    fn validateSmokeTiming(self: *const RunRequest, allocator: Allocator, diagnostic: *Diagnostic) !void {
        if (self.smoke) {
            if (self.samples) |samples| {
                diagnostic.* = .{
                    .option = "--samples",
                    .value = try std.fmt.allocPrint(allocator, "{d}", .{samples}),
                };
                return error.ConflictingSmokeTiming;
            }

            if (self.sample_time) |sample_time| {
                diagnostic.* = .{
                    .option = "--sample-time",
                    .value = try std.fmt.allocPrint(allocator, "{d}ns", .{sample_time.ns}),
                };
                return error.ConflictingSmokeTiming;
            }

            if (self.warmup_time) |warmup_time| {
                diagnostic.* = .{
                    .option = "--warmup-time",
                    .value = try std.fmt.allocPrint(allocator, "{d}ns", .{warmup_time.ns}),
                };
                return error.ConflictingSmokeTiming;
            }
        }
    }
};

pub const Request = union(enum) {
    help,
    list,
    run: RunRequest,
};

pub const Snapshot = struct {
    cases: []const []const u8,
    sizes: []const usize,
    seed: u64,
    samples: usize,
    sample_ns: u64,
    warmup_ns: u64,
    format: Format,
    output: ?[]const u8,
    cpu: ?usize = null,
    pmcs: []const Event = &.{},
    smoke: bool,
};

pub const RunConfig = struct {
    selections: []const Selection,
    seed: u64,
    samples: usize,
    sample_time: Duration,
    warmup_time: Duration,
    format: Format,
    output: OutputSpec,
    cpu: ?usize,
    pmcs: []const Event,
    smoke: bool,
    cases: []const []const u8,
    sizes: []const usize,

    pub fn snapshot(self: RunConfig) Snapshot {
        return .{
            .cases = self.cases,
            .sizes = self.sizes,
            .seed = self.seed,
            .samples = self.samples,
            .sample_ns = self.sample_time.ns,
            .warmup_ns = self.warmup_time.ns,
            .format = self.format,
            .output = switch (self.output) {
                .stdout => null,
                .file => |path| path,
            },
            .cpu = self.cpu,
            .pmcs = self.pmcs,
            .smoke = self.smoke,
        };
    }
};

pub fn parse(allocator: Allocator, args: []const []const u8, diagnostic: *Diagnostic) !Request {
    diagnostic.* = .{};

    var state: ParseState = .{};
    defer state.cases.deinit(allocator);
    defer state.sizes.deinit(allocator);
    defer state.pmcs.deinit(allocator);

    var seen: std.EnumSet(Option) = .empty;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        diagnostic.* = .{ .option = arg };
        const spec = options.get(arg) orelse return error.UnknownOption;

        var value: []const u8 = "";
        if (spec.argument == .value) {
            index += 1;

            if (index == args.len or std.mem.startsWith(u8, args[index], "--")) {
                return error.MissingOptionValue;
            }

            value = args[index];
            diagnostic.value = value;

            if (value.len == 0) {
                return error.EmptyOptionValue;
            }
        }

        if (!spec.repeatable and seen.contains(spec.option)) {
            return error.DuplicateOption;
        }

        seen.insert(spec.option);
        try state.apply(allocator, spec.option, value, diagnostic);
    }

    if (seen.contains(.help) or seen.contains(.list)) {
        diagnostic.* = .{ .option = if (seen.contains(.help)) "--help" else "--list" };

        if (args.len != 1) {
            return error.ConflictingOptions;
        }

        return if (seen.contains(.help)) .help else .list;
    }

    state.request.cases = try state.cases.toOwnedSlice(allocator);
    errdefer allocator.free(state.request.cases);

    state.request.sizes = try state.sizes.toOwnedSlice(allocator);
    errdefer allocator.free(state.request.sizes);

    state.request.pmcs = try state.pmcs.toOwnedSlice(allocator);

    diagnostic.* = .{};
    return .{ .run = state.request };
}

const ParseState = struct {
    request: RunRequest = .{},
    cases: std.ArrayList([]const u8) = .empty,
    sizes: std.ArrayList(usize) = .empty,
    pmcs: std.ArrayList(Event) = .empty,
    braced_counter_groups: usize = 0,
    ungrouped_counters: bool = false,

    fn apply(
        self: *ParseState,
        allocator: Allocator,
        option: Option,
        value: []const u8,
        diagnostic: *Diagnostic,
    ) !void {
        switch (option) {
            .help, .list => {},
            .smoke => self.request.smoke = true,
            .case => {
                for (self.cases.items) |existing| {
                    if (std.mem.eql(u8, existing, value)) {
                        return error.DuplicateSelection;
                    }
                }

                try self.cases.append(allocator, value);
            },
            .size => {
                const n = try std.fmt.parseInt(usize, value, 10);
                if (n == 0) {
                    return error.InvalidSize;
                }

                for (self.sizes.items) |existing| {
                    if (existing == n) {
                        return error.DuplicateSelection;
                    }
                }

                try self.sizes.append(allocator, n);
            },
            .seed => self.request.seed = try std.fmt.parseInt(u64, value, 10),
            .samples => {
                const n = try std.fmt.parseInt(usize, value, 10);
                if (n == 0) {
                    return error.InvalidSampleCount;
                }

                self.request.samples = n;
            },
            .sample_time => {
                const ns = try parseDuration(value);
                if (ns == 0) {
                    return error.InvalidSampleTime;
                }

                self.request.sample_time = .{ .ns = ns };
            },
            .warmup_time => self.request.warmup_time = .{ .ns = try parseDuration(value) },
            .format => self.request.format = std.meta.stringToEnum(Format, value) orelse return error.InvalidFormat,
            .output => self.request.output = .{ .file = value },
            .cpu => self.request.cpu = try std.fmt.parseInt(usize, value, 10),
            .pmc => try self.parseCounters(allocator, value, diagnostic),
        }
    }

    /// Accepts `a,b` and perf-style `{a,b}`. All events form one counter group.
    fn parseCounters(self: *ParseState, allocator: Allocator, value: []const u8, diagnostic: *Diagnostic) !void {
        var rest = value;

        while (true) {
            diagnostic.token = rest;

            if (rest[0] == '{') {
                const close = std.mem.indexOfScalar(u8, rest, '}') orelse return error.InvalidCounterList;
                const group = rest[1..close];

                if (std.mem.indexOfScalar(u8, group, '{') != null) {
                    return error.InvalidCounterList;
                }

                try self.enterCounterGroup(true);

                var names = std.mem.splitScalar(u8, group, ',');
                while (names.next()) |name| {
                    try self.appendCounter(allocator, name, diagnostic);
                }

                rest = rest[close + 1 ..];
            } else {
                const end = std.mem.indexOfAny(u8, rest, ",{}") orelse rest.len;
                if (end != rest.len and rest[end] != ',') {
                    return error.InvalidCounterList;
                }

                try self.enterCounterGroup(false);
                try self.appendCounter(allocator, rest[0..end], diagnostic);

                rest = rest[end..];
            }

            if (rest.len == 0) {
                break;
            }

            diagnostic.token = rest;

            if (rest[0] != ',') {
                return error.InvalidCounterList;
            }

            rest = rest[1..];

            if (rest.len == 0) {
                return error.EmptyCounterEvent;
            }
        }

        diagnostic.token = null;
    }

    /// Counters outside braces share one implicit group; any second group is rejected.
    fn enterCounterGroup(self: *ParseState, braced: bool) error{UnsupportedCounterGroup}!void {
        if (braced) {
            self.braced_counter_groups += 1;
        } else {
            self.ungrouped_counters = true;
        }

        if (self.braced_counter_groups + @intFromBool(self.ungrouped_counters) > 1) {
            return error.UnsupportedCounterGroup;
        }
    }

    fn appendCounter(self: *ParseState, allocator: Allocator, name: []const u8, diagnostic: *Diagnostic) !void {
        diagnostic.token = name;

        if (name.len == 0) {
            return error.EmptyCounterEvent;
        }

        if (std.mem.indexOfScalar(u8, name, ':') != null) {
            return error.UnsupportedCounterModifier;
        }

        const event = Event.fromName(name) orelse return error.UnknownCounterEvent;
        for (self.pmcs.items) |existing| {
            if (std.meta.activeTag(existing) == std.meta.activeTag(event)) {
                return error.DuplicateCounterEvent;
            }
        }

        try self.pmcs.append(allocator, event);
    }

    fn parseDuration(value: []const u8) !u64 {
        const suffixes = [_][]const u8{ "ns", "us", "ms", "s" };
        const scales = [_]u64{ 1, 1_000, 1_000_000, 1_000_000_000 };
        for (suffixes, scales) |suffix, scale| {
            if (std.mem.endsWith(u8, value, suffix)) {
                return std.math.mul(
                    u64,
                    try std.fmt.parseInt(u64, value[0 .. value.len - suffix.len], 10),
                    scale,
                );
            }
        }

        return error.InvalidDuration;
    }
};

pub fn resolve(allocator: Allocator, request: RunRequest, diagnostic: *Diagnostic) !RunConfig {
    diagnostic.* = .{};
    try request.validateSmokeTiming(allocator, diagnostic);

    const selections = try allocator.alloc(
        Selection,
        if (request.cases.len == 0) std.meta.tags(CaseId).len else request.cases.len,
    );
    errdefer allocator.free(selections);

    for (selections, 0..) |*selection, index| {
        const id = if (request.cases.len == 0) std.meta.tags(CaseId)[index] else blk: {
            diagnostic.* = .{ .option = "--case", .value = request.cases[index] };
            break :blk try registry.resolveCase(request.cases[index]);
        };

        const metadata = registry.info(id);
        selection.* = .{
            .case = id,
            .sizes = if (request.sizes.len != 0)
                request.sizes
            else if (request.smoke)
                &.{16}
            else
                metadata.default_sizes,
        };
    }

    diagnostic.* = .{};
    return .{
        .selections = selections,
        .seed = request.seed orelse 1,
        .samples = request.samples orelse (if (request.smoke) @as(usize, 3) else 30),
        .sample_time = request.sample_time orelse .{ .ns = if (request.smoke) 100_000 else 10_000_000 },
        .warmup_time = request.warmup_time orelse .{ .ns = if (request.smoke) 0 else 100_000_000 },
        .format = request.format,
        .output = request.output,
        .cpu = request.cpu,
        .pmcs = request.pmcs,
        .smoke = request.smoke,
        .cases = request.cases,
        .sizes = request.sizes,
    };
}

pub const unit = struct {
    const InvalidArguments = struct {
        args: []const []const u8,
        expected_error: anyerror,
    };

    const SmokeTimingConflict = struct {
        option: []const u8,
        value: []const u8,
        resolved_value: []const u8,
    };

    test "reject invalid command line values with context" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        var diagnostic: Diagnostic = .{};
        const invalid = [_]InvalidArguments{
            .{ .args = &.{"--unknown"}, .expected_error = error.UnknownOption },
            .{ .args = &.{"--samples"}, .expected_error = error.MissingOptionValue },
            .{ .args = &.{"--case"}, .expected_error = error.MissingOptionValue },
            .{ .args = &.{"--implementation"}, .expected_error = error.UnknownOption },
            .{ .args = &.{ "--case", "" }, .expected_error = error.EmptyOptionValue },
            .{ .args = &.{ "--size", "0" }, .expected_error = error.InvalidSize },
            .{ .args = &.{ "--samples", "0" }, .expected_error = error.InvalidSampleCount },
            .{ .args = &.{ "--sample-time", "0ns" }, .expected_error = error.InvalidSampleTime },
            .{ .args = &.{ "--sample-time", "18446744073709551615s" }, .expected_error = error.Overflow },
            .{ .args = &.{ "--seed", "18446744073709551616" }, .expected_error = error.Overflow },
            .{ .args = &.{ "--seed", "1", "--seed", "2" }, .expected_error = error.DuplicateOption },
            .{ .args = &.{ "--size", "16", "--size", "16" }, .expected_error = error.DuplicateSelection },
            .{ .args = &.{ "--help", "--list" }, .expected_error = error.ConflictingOptions },
        };

        inline for (invalid) |entry| {
            try std.testing.expectError(entry.expected_error, parse(arena.allocator(), entry.args, &diagnostic));
            try std.testing.expect(diagnostic.option != null);
        }
    }

    test "resolve case defaults smoke and explicit settings" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        const allocator = arena.allocator();
        var diagnostic: Diagnostic = .{};
        const defaults = try resolve(allocator, (try parse(allocator, &.{}, &diagnostic)).run, &diagnostic);

        try std.testing.expectEqual(std.meta.tags(CaseId).len, defaults.selections.len);
        for (defaults.selections, std.meta.tags(CaseId)) |selection, id| {
            try std.testing.expectEqual(id, selection.case);
            try std.testing.expectEqualSlices(usize, registry.info(id).default_sizes, selection.sizes);
        }

        const smoke = try resolve(allocator, (try parse(allocator, &.{"--smoke"}, &diagnostic)).run, &diagnostic);
        try std.testing.expectEqual(@as(usize, 3), smoke.samples);
        try std.testing.expectEqual(@as(u64, 100_000), smoke.sample_time.ns);
        try std.testing.expectEqual(@as(u64, 0), smoke.warmup_time.ns);
        try std.testing.expectEqualSlices(usize, &.{16}, smoke.selections[0].sizes);

        const explicit_args: []const []const u8 = &.{
            "--case",
            "list.append_reserved",
            "--size",
            "7",
            "--samples",
            "2",
            "--sample-time",
            "3us",
            "--warmup-time",
            "0ns",
            "--format",
            "json",
            "--output",
            "result.json",
        };
        const explicit_request = try parse(allocator, explicit_args, &diagnostic);
        const explicit = try resolve(allocator, explicit_request.run, &diagnostic);

        try std.testing.expectEqual(@as(usize, 1), explicit.selections.len);
        try std.testing.expectEqual(CaseId.@"list.append_reserved", explicit.selections[0].case);
        try std.testing.expectEqualSlices(usize, &.{7}, explicit.selections[0].sizes);
        try std.testing.expectEqual(@as(u64, 3000), explicit.sample_time.ns);
        try std.testing.expectEqualStrings("result.json", explicit.snapshot().output.?);
        try std.testing.expectEqual(Format.json, explicit.format);
    }

    test "resolve rejects unknown names" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        var diagnostic: Diagnostic = .{};
        try std.testing.expectError(
            error.UnknownCase,
            resolve(
                arena.allocator(),
                (try parse(arena.allocator(), &.{ "--case", "unknown" }, &diagnostic)).run,
                &diagnostic,
            ),
        );
        try std.testing.expectEqualStrings("--case", diagnostic.option.?);
        try std.testing.expectEqualStrings("unknown", diagnostic.value.?);
    }

    test "resolve preserves explicit case order" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        var diagnostic: Diagnostic = .{};
        const allocator = arena.allocator();
        const request = try parse(
            allocator,
            &.{
                "--case",
                "list.iterate",
                "--case",
                "list.append_reserved",
                "--size",
                "7",
            },
            &diagnostic,
        );
        const selected = try resolve(allocator, request.run, &diagnostic);

        try std.testing.expectEqual(@as(usize, 2), selected.selections.len);
        for (selected.selections, [_]CaseId{ .@"list.iterate", .@"list.append_reserved" }) |selection, id| {
            try std.testing.expectEqual(id, selection.case);
            try std.testing.expectEqualSlices(usize, &.{7}, selection.sizes);
        }
    }

    test "resolve rejects explicit smoke timing with context" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        const allocator = arena.allocator();
        var diagnostic: Diagnostic = .{};
        const conflicts = [_]SmokeTimingConflict{
            .{ .option = "--samples", .value = "3", .resolved_value = "3" },
            .{ .option = "--sample-time", .value = "100us", .resolved_value = "100000ns" },
            .{ .option = "--warmup-time", .value = "0ns", .resolved_value = "0ns" },
        };

        for (conflicts) |conflict| {
            const request = try parse(allocator, &.{ "--smoke", conflict.option, conflict.value }, &diagnostic);
            try std.testing.expectError(error.ConflictingSmokeTiming, resolve(allocator, request.run, &diagnostic));
            try std.testing.expectEqualStrings(conflict.option, diagnostic.option.?);
            try std.testing.expectEqualStrings(conflict.resolved_value, diagnostic.value.?);
        }
    }

    test "comma, braced, and repeated counter options resolve to one ordered group" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        const allocator = arena.allocator();
        var diagnostic: Diagnostic = .{};
        const forms = [_][]const []const u8{
            &.{ "--pmc", "cycles,instructions,branch-misses" },
            &.{ "--pmc", "{cycles,instructions,branch-misses}" },
            &.{ "--pmc", "cycles", "--pmc", "instructions,branch-misses" },
        };

        for (forms) |args| {
            const request = (try parse(allocator, args, &diagnostic)).run;
            const resolved = try resolve(allocator, request, &diagnostic);

            try std.testing.expectEqualDeep(
                @as([]const Event, &.{ .cycles, .instructions, .branch_misses }),
                resolved.snapshot().pmcs,
            );
        }

        const pinned = (try parse(allocator, &.{ "--cpu", "3" }, &diagnostic)).run;
        try std.testing.expectEqual(@as(?usize, 3), (try resolve(allocator, pinned, &diagnostic)).cpu);
    }

    test "invalid counter options identify the argument and failing token" {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        const Invalid = struct {
            args: []const []const u8,
            expected_error: anyerror,
            token: []const u8,
        };
        const invalid = [_]Invalid{
            .{ .args = &.{ "--pmc", "cycles,,branches" }, .expected_error = error.EmptyCounterEvent, .token = "" },
            .{ .args = &.{ "--pmc", "cycles," }, .expected_error = error.EmptyCounterEvent, .token = "," },
            .{ .args = &.{ "--pmc", "{}" }, .expected_error = error.EmptyCounterEvent, .token = "" },
            .{ .args = &.{ "--pmc", "{cycles" }, .expected_error = error.InvalidCounterList, .token = "{cycles" },
            .{ .args = &.{ "--pmc", "{{cycles}}" }, .expected_error = error.InvalidCounterList, .token = "{{cycles}}" },
            .{ .args = &.{ "--pmc", "cycles}" }, .expected_error = error.InvalidCounterList, .token = "cycles}" },
            .{
                .args = &.{ "--pmc", "{cycles}branches" },
                .expected_error = error.InvalidCounterList,
                .token = "branches",
            },
            .{ .args = &.{ "--pmc", "cycle" }, .expected_error = error.UnknownCounterEvent, .token = "cycle" },
            .{
                .args = &.{ "--pmc", "branch_misses" },
                .expected_error = error.UnknownCounterEvent,
                .token = "branch_misses",
            },
            .{
                .args = &.{ "--pmc", "cycles:u" },
                .expected_error = error.UnsupportedCounterModifier,
                .token = "cycles:u",
            },
            .{
                .args = &.{ "--pmc", "cycles", "--pmc", "cycles" },
                .expected_error = error.DuplicateCounterEvent,
                .token = "cycles",
            },
            .{
                .args = &.{ "--pmc", "{cycles},{branches}" },
                .expected_error = error.UnsupportedCounterGroup,
                .token = "{branches}",
            },
            .{
                .args = &.{ "--pmc", "{cycles}", "--pmc", "branches" },
                .expected_error = error.UnsupportedCounterGroup,
                .token = "branches",
            },
            .{
                .args = &.{ "--pmc", "cycles,{branches}" },
                .expected_error = error.UnsupportedCounterGroup,
                .token = "{branches}",
            },
            .{ .args = &.{ "--cpu", "-1" }, .expected_error = error.Overflow, .token = "" },
        };

        for (invalid) |entry| {
            var diagnostic: Diagnostic = .{};
            const option = entry.args[entry.args.len - 2];
            const value = entry.args[entry.args.len - 1];

            try std.testing.expectError(entry.expected_error, parse(arena.allocator(), entry.args, &diagnostic));
            try std.testing.expectEqualStrings(option, diagnostic.option.?);
            try std.testing.expectEqualStrings(value, diagnostic.value.?);
            try std.testing.expectEqualStrings(entry.token, diagnostic.token orelse "");
        }
    }
};
