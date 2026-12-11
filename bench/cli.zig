const std = @import("std");

const stdx = @import("stdx");

const catalog = @import("catalog.zig");

const Allocator = std.mem.Allocator;
const Catalog = catalog.Catalog;
const CpuId = @import("cpu.zig").Id;
const Duration = stdx.time.Duration;
const Format = @import("report.zig").Report.Format;
const Counter = @import("pmc.zig").Counter;
const Options = @import("execution.zig").Options;
const Output = @import("output.zig").Output;
const Target = catalog.Target;
const Writer = std.Io.Writer;

pub const Command = union(enum) {
    help,
    list,
    run: Config,
};

pub const Config = struct {
    targets: []const Target = &.{},
    runner: Options = .{},
    format: Format = .text,
    output: Output.Destination = .stdout,
};

const Option = enum {
    help,
    list,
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

const Spec = struct {
    option: Option,
    value: bool,
    repeatable: bool = false,
};

const options = std.StaticStringMap(Spec).initComptime(.{
    .{ "--help", Spec{ .option = .help, .value = false } },
    .{ "--list", Spec{ .option = .list, .value = false } },
    .{ "--case", Spec{ .option = .case, .value = true, .repeatable = true } },
    .{ "--size", Spec{ .option = .size, .value = true, .repeatable = true } },
    .{ "--seed", Spec{ .option = .seed, .value = true } },
    .{ "--samples", Spec{ .option = .samples, .value = true } },
    .{ "--sample-time", Spec{ .option = .sample_time, .value = true } },
    .{ "--warmup-time", Spec{ .option = .warmup_time, .value = true } },
    .{ "--format", Spec{ .option = .format, .value = true } },
    .{ "--output", Spec{ .option = .output, .value = true } },
    .{ "--cpu", Spec{ .option = .cpu, .value = true } },
    .{ "--pmc", Spec{ .option = .pmc, .value = true, .repeatable = true } },
});

pub const Parser = struct {
    args: []const []const u8,
    workloads: *const Catalog,
    index: usize = 0,
    option: ?[]const u8 = null,
    value: ?[]const u8 = null,
    token: ?[]const u8 = null,
    mode: Mode = .run,
    config: Config = .{},
    targets: std.ArrayList(Target) = .empty,
    sizes: std.ArrayList(usize) = .empty,
    seen: std.EnumSet(Option) = .empty,

    const Self = @This();

    const Mode = enum {
        run,
        help,
        list,
    };

    pub fn init(args: []const []const u8, workloads: *const Catalog) Self {
        return .{ .args = args, .workloads = workloads };
    }

    pub fn parse(self: *Self, allocator: Allocator) !Command {
        defer self.targets.deinit(allocator);
        defer self.sizes.deinit(allocator);

        while (try self.next()) |option| {
            try self.apply(allocator, option);
        }

        return self.finish(allocator);
    }

    pub fn writeError(self: *const Self, writer: *Writer, err: anyerror) Writer.Error!void {
        try writer.print("bench: {t}", .{err});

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

    fn next(self: *Self) !?Option {
        self.option = null;
        self.value = null;
        self.token = null;

        if (self.index == self.args.len) {
            return null;
        }

        self.option = self.args[self.index];
        self.index += 1;

        const spec = options.get(self.option.?) orelse return error.UnknownOption;
        if (!spec.repeatable and self.seen.contains(spec.option)) {
            return error.DuplicateOption;
        }

        self.seen.insert(spec.option);

        if (spec.value) {
            if (self.index == self.args.len or std.mem.startsWith(u8, self.args[self.index], "--")) {
                return error.MissingOptionValue;
            }

            self.value = self.args[self.index];
            self.index += 1;

            if (self.value.?.len == 0) {
                return error.EmptyOptionValue;
            }
        }

        return spec.option;
    }

    fn apply(self: *Self, allocator: Allocator, option: Option) !void {
        const value = self.value orelse "";
        const runner = &self.config.runner;

        switch (option) {
            .help => try self.enter(.help),
            .list => try self.enter(.list),
            .case => {
                const target = self.workloads.resolve(value) orelse return error.UnknownCase;
                try self.targets.append(allocator, target);
            },
            .size => {
                const size = try std.fmt.parseInt(usize, value, 10);
                if (size == 0) {
                    return error.InvalidSize;
                }

                if (std.mem.indexOfScalar(usize, self.sizes.items, size) != null) {
                    return error.DuplicateSelection;
                }

                try self.sizes.append(allocator, size);
            },
            .seed => runner.seed = try std.fmt.parseInt(u64, value, 10),
            .samples => {
                runner.sampling.samples = try std.fmt.parseInt(usize, value, 10);
                if (runner.sampling.samples == 0) {
                    return error.InvalidSampleCount;
                }
            },
            .sample_time => {
                runner.sampling.sample_time = try parseDuration(value);
                if (runner.sampling.sample_time.nanos() == 0) {
                    return error.InvalidSampleTime;
                }
            },
            .warmup_time => runner.sampling.warmup_time = try parseDuration(value),
            .format => self.config.format = std.meta.stringToEnum(Format, value) orelse return error.InvalidFormat,
            .output => self.config.output = .{ .file = value },
            .cpu => runner.cpu = .init(try std.fmt.parseInt(u32, value, 10)),
            .pmc => try self.parseCounters(value),
        }
    }

    fn enter(self: *Self, mode: Mode) error{ConflictingOptions}!void {
        if (self.args.len != 1) {
            return error.ConflictingOptions;
        }

        self.mode = mode;
    }

    fn parseCounters(self: *Self, value: []const u8) !void {
        const counters = &self.config.runner.counters;

        var names = std.mem.splitScalar(u8, value, ',');
        while (names.next()) |name| {
            self.token = name;

            if (name.len == 0) {
                return error.EmptyCounter;
            }

            if (std.mem.indexOfScalar(u8, name, ':') != null) {
                return error.UnsupportedCounterModifier;
            }

            const counter = Counter.fromName(name) orelse return error.UnknownCounter;
            if (std.mem.indexOfScalar(Counter, counters.slice(), counter) != null) {
                return error.DuplicateCounter;
            }

            counters.appendAssumeCapacity(counter);
        }

        self.token = null;
    }

    fn finish(self: *Self, allocator: Allocator) !Command {
        switch (self.mode) {
            .help => return .help,
            .list => return .list,
            .run => {},
        }

        const targets = try self.targets.toOwnedSlice(allocator);
        errdefer allocator.free(targets);

        self.config.targets = targets;
        self.config.runner.sizes = try self.sizes.toOwnedSlice(allocator);

        return .{ .run = self.config };
    }
};

fn parseDuration(value: []const u8) !Duration {
    const units = [_]struct { []const u8, i64 }{
        .{ "ns", 1 },
        .{ "us", std.time.ns_per_us },
        .{ "ms", std.time.ns_per_ms },
        .{ "s", std.time.ns_per_s },
    };

    for (units) |entry| {
        if (std.mem.endsWith(u8, value, entry[0])) {
            const amount = try std.fmt.parseInt(u64, value[0 .. value.len - entry[0].len], 10);
            const nanos = std.math.cast(i64, amount) orelse return error.Overflow;

            return .fromNanos(try std.math.mul(i64, nanos, entry[1]));
        }
    }

    return error.InvalidDuration;
}

pub fn writeHelp(writer: *Writer) Writer.Error!void {
    try writer.writeAll(
        "Usage: zig build bench -- [options]\n" ++
            "  --list\n" ++
            "  --case ID                 group, group.case, or group.case.workload; repeatable, default all\n" ++
            "  --size N                  Repeatable, default workload sizes\n" ++
            "  --seed N                  Default 1\n" ++
            "  --samples N               Accepted samples; default 30\n" ++
            "  --sample-time 10ms        Integer ns/us/ms/s; default 10ms\n" ++
            "  --warmup-time 100ms       Minimum warmup; default 100ms; zero skips warmup\n" ++
            "  --format text|json        Default text\n" ++
            "  --output PATH             New file, default stdout\n" ++
            "  --cpu N                   Pin the run to CPU N; default the starting CPU\n" ++
            "  --pmc LIST                Repeatable, comma-separated; all counters form one group\n" ++
            "                            cycles instructions branches branch-misses\n" ++
            "                            cache-references cache-misses\n" ++
            "Build: -Dbench-optimize=fast (default).\n",
    );
}

pub fn writeList(workloads: *const Catalog, writer: *Writer) Writer.Error!void {
    for (workloads.groups) |group| {
        try writer.print("{s}\n  {s}\n", .{ group.name, group.description });

        for (group.cases) |case| {
            try writer.print("  {s}\n    {s}\n", .{ case.id, case.description });

            for (case.workloads) |workload| {
                try writer.print("    {s} v{d}\n      {s}\n      sizes:", .{
                    workload.id,
                    workload.info.version,
                    workload.info.description,
                });

                for (workload.info.sizes) |size| {
                    try writer.print(" {d}", .{size});
                }

                try writer.writeByte('\n');
            }
        }
    }
}

pub const unit = struct {
    const testing = std.testing;

    const fixture = &catalog.unit.fixture;

    fn run(arena: Allocator, args: []const []const u8) !Config {
        var parser: Parser = .init(args, fixture);
        return (try parser.parse(arena)).run;
    }

    fn expectFailure(args: []const []const u8, expected: anyerror, option: []const u8, token: ?[]const u8) !void {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        var parser: Parser = .init(args, fixture);
        try testing.expectError(expected, parser.parse(arena.allocator()));
        try testing.expectEqualStrings(option, parser.option.?);

        if (token) |expected_token| {
            try testing.expectEqualStrings(expected_token, parser.token orelse "");
        }
    }

    fn allocationScenario(allocator: Allocator) !void {
        var parser: Parser = .init(&.{ "--case", "alpha.list", "--size", "7" }, fixture);
        const parsed = (try parser.parse(allocator)).run;
        defer allocator.free(parsed.targets);
        defer allocator.free(parsed.runner.sizes);

        try testing.expectEqualSlices(usize, &.{7}, parsed.runner.sizes);
    }

    test "defaults and explicit settings parse into one config" {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        const defaults = try run(arena.allocator(), &.{});
        try testing.expectEqualDeep(Config{}, defaults);

        const explicit = try run(arena.allocator(), &.{
            "--case",        "alpha.list.append", "--case",        "beta",
            "--size",        "7",                 "--samples",     "2",
            "--sample-time", "3us",               "--warmup-time", "0ns",
            "--format",      "json",              "--output",      "result.json",
            "--cpu",         "3",                 "--seed",        "9",
        });

        try testing.expectEqual(@as(usize, 2), explicit.targets.len);
        try testing.expectEqual(&fixture.groups[0].cases[0].workloads[0], explicit.targets[0].workload);
        try testing.expectEqual(&fixture.groups[1], explicit.targets[1].group);
        try testing.expectEqualSlices(usize, &.{7}, explicit.runner.sizes);
        try testing.expectEqual(@as(usize, 2), explicit.runner.sampling.samples);
        try testing.expectEqual(@as(i64, 3000), explicit.runner.sampling.sample_time.nanos());
        try testing.expectEqual(@as(i64, 0), explicit.runner.sampling.warmup_time.nanos());
        try testing.expectEqual(Format.json, explicit.format);
        try testing.expectEqualStrings("result.json", explicit.output.file);
        try testing.expectEqual(@as(?CpuId, .init(3)), explicit.runner.cpu);
        try testing.expectEqual(@as(u64, 9), explicit.runner.seed);
    }

    test "invalid options and values identify the failing argument" {
        const invalid = [_]struct { []const []const u8, anyerror, []const u8 }{
            .{ &.{"--unknown"}, error.UnknownOption, "--unknown" },
            .{ &.{"--samples"}, error.MissingOptionValue, "--samples" },
            .{ &.{ "--case", "" }, error.EmptyOptionValue, "--case" },
            .{ &.{ "--case", "alpha.lis" }, error.UnknownCase, "--case" },
            .{ &.{ "--size", "0" }, error.InvalidSize, "--size" },
            .{ &.{ "--samples", "0" }, error.InvalidSampleCount, "--samples" },
            .{ &.{ "--sample-time", "0ms" }, error.InvalidSampleTime, "--sample-time" },
            .{ &.{ "--seed", "18446744073709551616" }, error.Overflow, "--seed" },
            .{ &.{ "--sample-time", "10" }, error.InvalidDuration, "--sample-time" },
            .{ &.{ "--format", "xml" }, error.InvalidFormat, "--format" },
            .{ &.{ "--cpu", "-1" }, error.Overflow, "--cpu" },
            .{ &.{ "--seed", "1", "--seed", "2" }, error.DuplicateOption, "--seed" },
            .{ &.{ "--size", "16", "--size", "16" }, error.DuplicateSelection, "--size" },
            .{ &.{ "--list", "--help" }, error.ConflictingOptions, "--list" },
            .{ &.{ "--samples", "2", "--help" }, error.ConflictingOptions, "--help" },
        };

        for (invalid) |entry| {
            try expectFailure(entry[0], entry[1], entry[2], null);
        }
    }

    test "durations accept each unit and reject values beyond nanosecond range" {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        const units = [_]struct { []const u8, i64 }{
            .{ "ns", 1 },
            .{ "us", std.time.ns_per_us },
            .{ "ms", std.time.ns_per_ms },
            .{ "s", std.time.ns_per_s },
        };

        for (units) |entry| {
            const maximum: u64 = @intCast(@divFloor(std.math.maxInt(i64), entry[1]));
            const accepted = try std.fmt.allocPrint(arena.allocator(), "{d}{s}", .{ maximum, entry[0] });
            const rejected = try std.fmt.allocPrint(arena.allocator(), "{d}{s}", .{ maximum + 1, entry[0] });

            const parsed = try run(arena.allocator(), &.{ "--sample-time", accepted, "--warmup-time", accepted });
            const nanos = @as(i64, @intCast(maximum)) * entry[1];
            try testing.expectEqual(nanos, parsed.runner.sampling.sample_time.nanos());
            try testing.expectEqual(nanos, parsed.runner.sampling.warmup_time.nanos());

            try expectFailure(&.{ "--warmup-time", rejected }, error.Overflow, "--warmup-time", null);
        }
    }

    test "comma-separated and repeated counter options parse to one ordered group" {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        const forms = [_][]const []const u8{
            &.{ "--pmc", "cycles,instructions,branch-misses" },
            &.{ "--pmc", "cycles", "--pmc", "instructions,branch-misses" },
        };

        for (forms) |args| {
            const parsed = try run(arena.allocator(), args);
            try testing.expectEqualSlices(
                Counter,
                &.{ .cycles, .instructions, .branch_misses },
                parsed.runner.counters.slice(),
            );
        }
    }

    test "invalid counter lists identify the failing token" {
        const invalid = [_]struct { []const []const u8, anyerror, []const u8 }{
            .{ &.{ "--pmc", "cycles,,branches" }, error.EmptyCounter, "" },
            .{ &.{ "--pmc", "cycles," }, error.EmptyCounter, "" },
            .{ &.{ "--pmc", "{cycles}" }, error.UnknownCounter, "{cycles}" },
            .{ &.{ "--pmc", "branch_misses" }, error.UnknownCounter, "branch_misses" },
            .{ &.{ "--pmc", "cycles:u" }, error.UnsupportedCounterModifier, "cycles:u" },
            .{ &.{ "--pmc", "cycles", "--pmc", "cycles" }, error.DuplicateCounter, "cycles" },
        };

        for (invalid) |entry| {
            try expectFailure(entry[0], entry[1], "--pmc", entry[2]);
        }
    }

    test "selection allocations unwind on failure" {
        try testing.checkAllAllocationFailures(testing.allocator, allocationScenario, .{});
    }
};
