const std = @import("std");
const builtin = @import("builtin");

const bench = @import("bench");

const clock = @import("clock.zig");
const configuration = @import("config.zig");
const registry = @import("registry.zig");
const runner = @import("runner.zig");

const CaseResult = runner.CaseResult;
const ClockMetadata = clock.Metadata;
const ConfigSnapshot = configuration.Snapshot;
const Observation = bench.Observation;
const Result = bench.Result;
const Sample = bench.Sample;
const Writer = std.Io.Writer;

pub const Provenance = struct {
    compiler: []const u8,
    optimize: []const u8,
    target_arch: []const u8,
    target_os: []const u8,
    cpu_model: []const u8,
    revision: ?[]const u8 = null,
    runtime_os_release: ?[]const u8 = null,
    runtime_cpu_identity: ?[]const u8 = null,

    pub fn collect() Provenance {
        return .{
            .compiler = builtin.zig_version_string,
            .optimize = @tagName(builtin.mode),
            .target_arch = @tagName(builtin.cpu.arch),
            .target_os = @tagName(builtin.os.tag),
            .cpu_model = builtin.cpu.model.name,
        };
    }
};

pub const warnings: []const []const u8 = &.{
    "Runtime OS release and source revision unavailable; target CPU is build configuration. Execution metadata is reported per result when requested.",
    "Batch averages are not individual-operation latency percentiles. Timing boundaries are reported per measurement.",
};

pub const RunReport = struct {
    schema_version: u32 = 8,
    config: ConfigSnapshot,
    provenance: Provenance,
    clock: ClockMetadata,
    cases: []const CaseResult,
    warnings: []const []const u8,

    pub fn write(self: *const RunReport, writer: *Writer) !void {
        switch (self.config.format) {
            .json => try self.writeJson(writer),
            .text => try self.writeText(writer),
        }
    }

    pub fn writeJson(self: *const RunReport, writer: *Writer) Writer.Error!void {
        try std.json.Stringify.value(JsonRun{ .run = self }, .{ .whitespace = .indent_2 }, writer);
        try writer.writeByte('\n');
    }

    pub fn writeText(self: *const RunReport, writer: *Writer) anyerror!void {
        const output = Text.init(writer);
        try self.writeTextMetadata(output);
        try self.writeTextResults(output);
    }

    fn writeTextMetadata(self: *const RunReport, text: Text) Writer.Error!void {
        const metadata = try text.section("Sequential benchmark");
        try metadata.field("Schema version", "{d}", .{self.schema_version});

        const provenance = try metadata.section("Provenance");
        try provenance.field("Compiler", "{s}", .{self.provenance.compiler});
        try provenance.field("Optimize", "{s}", .{self.provenance.optimize});
        try provenance.field("Target", "{s}-{s}", .{ self.provenance.target_arch, self.provenance.target_os });
        try provenance.field("CPU model", "{s}", .{self.provenance.cpu_model});
        try provenance.field("Revision", "{s}", .{self.provenance.revision orelse "unavailable"});
        try provenance.field("Runtime OS release", "{s}", .{self.provenance.runtime_os_release orelse "unavailable"});
        try provenance.field("Execution metadata", "{s}", .{"per result when PMCs or CPU affinity are requested"});

        const config = try metadata.section("Configuration");
        try config.field("Seed", "{d}", .{self.config.seed});
        try config.field("Samples", "{d}", .{self.config.samples});
        try config.field("Target sample duration", "{d} ns", .{self.config.sample_ns});
        try config.field("Warmup duration", "{d} ns", .{self.config.warmup_ns});
        try config.field("Smoke", "{}", .{self.config.smoke});

        if (self.config.cases.len == 0) {
            try config.field("Case filter", "{s}", .{"all"});
        }

        for (self.config.cases) |id| {
            try config.field("Case filter", "{s}", .{id});
        }

        if (self.config.sizes.len == 0) {
            try config.field("Size filter", "{s}", .{"defaults"});
        }

        for (self.config.sizes) |size| {
            try config.field("Size filter", "{d}", .{size});
        }

        if (self.config.cpu) |cpu| {
            try config.field("CPU override", "{d}", .{cpu});
        }

        for (self.config.pmcs) |event| {
            try config.field("Counter override", "{s}", .{event.label()});
        }

        const timing = try metadata.section("Timing");
        try timing.field("Clock", "{s}", .{self.clock.name});
        try timing.field("Resolution", "{d} ns", .{self.clock.resolution_ns});

        const warning_section = try metadata.section("Warnings");
        if (self.warnings.len == 0) {
            try warning_section.field("Status", "{s}", .{"none"});
        }

        for (self.warnings) |warning| {
            try warning_section.field("Warning", "{s}", .{warning});
        }
    }

    fn writeTextResults(self: *const RunReport, text: Text) anyerror!void {
        const writer = text.writer;

        for (self.cases) |case_result| {
            inline for (registry.cases) |Case| {
                if (case_result.id == Case.info.id) {
                    const info = Case.info;

                    try text.blank();
                    try writer.print("case: {s}\n", .{info.name});
                    try writer.print("  version: {d}\n  element: {s}\n  timed: {s}\n", .{
                        info.version, info.element_type, info.timing,
                    });
                    try text.blank();

                    for (case_result.results) |*result| {
                        if (result.placement != null) {
                            try writeTextExecution(result, text);
                            try writeTextCounters(result, text);
                        }
                        try Case.format(result, writer);
                    }
                }
            }
        }
    }

    fn writeTextExecution(result: *const Result, text: Text) Writer.Error!void {
        const placement = result.placement orelse return;
        const section = try (Text{ .writer = text.writer, .depth = 1 }).section("Execution");
        try section.field("Size", "{d}", .{result.options.size});

        if (result.options.cpu) |cpu| {
            try section.field("Requested CPU", "{d}", .{cpu});
        } else {
            try section.field("Requested CPU", "{s}", .{"not specified"});
        }

        try section.indent();
        try section.writer.writeAll("Effective affinity:");
        var found = false;

        for (0..placement.affinity.words.len * 64) |cpu| {
            if (placement.affinity.contains(cpu)) {
                try section.writer.print(" {d}", .{cpu});
                found = true;
            }
        }

        if (!found) {
            try section.writer.writeAll(" unavailable");
        }
        try section.writer.writeByte('\n');

        try section.field("CPU architecture", "{s}", .{placement.cpu.architecture});
        const vendor = std.mem.trimEnd(u8, &placement.cpu.vendor, &.{0});

        if (vendor.len == 0) {
            try section.field("CPU vendor", "{s}", .{"unavailable"});
        } else {
            try section.field("CPU vendor", "{s}", .{vendor});
        }

        try section.field("CPU family", "{?d}", .{placement.cpu.family});
        try section.field("CPU model", "{?d}", .{placement.cpu.model});
        try section.field("CPU stepping", "{?d}", .{placement.cpu.stepping});

        if (result.options.pmcs.len != 0) {
            try section.field("User-only counters", "{s}", .{"true"});
        }

        try text.blank();
    }

    /// Divides each sample's counter values by its count; reports extremes across samples.
    fn writeTextCounters(result: *const Result, text: Text) Writer.Error!void {
        const events = result.options.pmcs;
        if (events.len == 0) {
            return;
        }

        const section = try (Text{ .writer = text.writer, .depth = 1 }).section("Counters per count");
        for (events, 0..) |event, index| {
            var minimum = std.math.inf(f64);
            var maximum = -std.math.inf(f64);

            for (result.samples) |sample| {
                std.debug.assert(sample.count != 0);
                std.debug.assert(sample.pmcs.counts.len == events.len);

                const counted: f64 = @floatFromInt(sample.pmcs.counts[index]);
                const count: f64 = @floatFromInt(sample.count);
                minimum = @min(minimum, counted / count);
                maximum = @max(maximum, counted / count);
            }

            try section.field(event.label(), "min {d:.3}, max {d:.3}", .{ minimum, maximum });
        }

        try text.blank();
    }
};

pub fn writeHelp(writer: *Writer) Writer.Error!void {
    try writer.writeAll(
        "Usage: zig build bench -- [options]\n" ++
            "  --list\n" ++
            "  --case ID                 Repeatable, default all\n" ++
            "  --size N                  Repeatable, default case sizes\n" ++
            "  --seed N                  Default 1\n" ++
            "  --samples N               Default 30\n" ++
            "  --sample-time 10ms         Integer ns/us/ms/s; default 10ms\n" ++
            "  --warmup-time 100ms        Default 100ms; zero allowed\n" ++
            "  --format text|json         Default text\n" ++
            "  --output PATH             Exclusive file, default stdout\n" ++
            "  --cpu N                   Pin each case execution to CPU N\n" ++
            "  --pmc LIST                Repeatable; a,b or {a,b}; all events form one group\n" ++
            "                            cycles instructions branches branch-misses\n" ++
            "                            cache-references cache-misses; user-only counting\n" ++
            "  --smoke                   3 samples, 100us target, no warmup\n" ++
            "Build: -Dbench-optimize=fast (default); no per-op clock reads.\n",
    );
}

pub fn writeCases(writer: *Writer) Writer.Error!void {
    inline for (registry.cases) |Case| {
        const info = Case.info;

        try writer.print("{s} v{d}\n  {s}\n  timed: {s}\n", .{
            info.name,
            info.version,
            info.description,
            info.timing,
        });

        try writer.writeAll("  sizes:");
        for (info.default_sizes) |size| {
            try writer.print(" {d}", .{size});
        }

        try writer.writeByte('\n');
    }
}

const JsonRun = struct {
    run: *const RunReport,

    pub fn jsonStringify(self: JsonRun, json: *std.json.Stringify) Writer.Error!void {
        const run = self.run;

        try json.beginObject();
        try json.objectField("schema_version");
        try json.write(run.schema_version);
        try json.objectField("config");
        try json.write(run.config);
        try json.objectField("provenance");
        try json.write(run.provenance);
        try json.objectField("clock");
        try json.write(run.clock);
        try json.objectField("results");
        try json.beginArray();

        for (run.cases) |case_result| {
            const info = registry.info(case_result.id);
            for (case_result.results) |*result| {
                try json.write(JsonResult{ .info = info, .result = result });
            }
        }

        try json.endArray();
        try json.objectField("warnings");
        try json.write(run.warnings);
        try json.endObject();
    }
};

const JsonResult = struct {
    info: registry.CaseInfo,
    result: *const Result,

    pub fn jsonStringify(self: JsonResult, json: *std.json.Stringify) Writer.Error!void {
        const info = self.info;
        const result = self.result;

        try json.beginObject();
        try json.objectField("case_id");
        try json.write(info.name);
        try json.objectField("case_version");
        try json.write(info.version);
        try json.objectField("timing_boundary");
        try json.write(info.timing);
        try json.objectField("element_type");
        try json.write(info.element_type);

        try json.objectField("label");
        try json.write(info.label);

        try json.objectField("options");
        try json.write(result.options);
        try json.objectField("placement");
        try json.write(result.placement);
        try json.objectField("samples");
        try json.beginArray();

        for (result.samples) |sample| {
            try json.write(.{
                .elapsed_ns = sample.elapsed.ns,
                .repetitions = sample.repetitions,
                .count = sample.count,
                .pmcs = sample.pmcs,
            });
        }

        try json.endArray();
        try json.objectField("metrics");
        try json.beginArray();

        for (result.metrics.view()) |observation| {
            try json.write(JsonMetric{ .observation = observation });
        }

        try json.endArray();
        try json.endObject();
    }
};

const JsonMetric = struct {
    observation: Observation,

    pub fn jsonStringify(self: JsonMetric, json: *std.json.Stringify) Writer.Error!void {
        const observation = self.observation;
        try json.beginObject();
        try json.objectField("id");
        try json.write(observation.id);
        try json.objectField("label");
        try json.write(observation.label);
        try json.objectField("kind");
        try json.write(std.meta.activeTag(observation.observation));
        try json.objectField("value_type");
        try json.write(observation.value_type);
        switch (observation.observation) {
            .counter => |value| {
                try json.objectField("value");
                try json.write(value);
            },
            .gauge => |value| {
                try json.objectField("value");
                if (value) |observed| {
                    switch (observed) {
                        .unsigned => |number| try json.write(number),
                        .duration => |duration| try json.write(duration.nanos()),
                        .signed => |number| try json.write(number),
                        .float => |number| try json.write(number),
                    }
                } else {
                    try json.write(null);
                }
            },
        }
        try json.endObject();
    }
};

const Text = struct {
    writer: *Writer,
    depth: usize = 0,

    pub fn init(writer: *Writer) Text {
        return .{ .writer = writer };
    }

    pub fn section(self: Text, label: []const u8) Writer.Error!Text {
        try self.indent();
        try self.writer.writeAll(label);
        try self.writer.writeByte('\n');

        return .{ .writer = self.writer, .depth = self.depth + 1 };
    }

    pub fn field(self: Text, label: []const u8, comptime fmt: []const u8, args: anytype) Writer.Error!void {
        try self.indent();
        try self.writer.writeAll(label);
        try self.writer.writeAll(": ");
        try self.writer.print(fmt, args);
        try self.writer.writeByte('\n');
    }

    pub fn blank(self: Text) Writer.Error!void {
        try self.writer.writeByte('\n');
    }

    fn indent(self: Text) Writer.Error!void {
        for (0..self.depth) |_| {
            try self.writer.writeAll("  ");
        }
    }
};

pub const unit = struct {
    const stdx = @import("stdx");

    const Duration = stdx.time.Duration;

    test "help and case reports propagate writer failures" {
        var writer = Writer.failing;
        try std.testing.expectError(error.WriteFailed, writeHelp(&writer));
        try std.testing.expectError(error.WriteFailed, writeCases(&writer));
    }

    test "JSON records value types and work labels without semantic units" {
        var info = registry.cases[0].info;
        info.label = "byte";
        const snapshots = [_]Observation{
            .{
                .id = "copied",
                .label = "Copied bytes",
                .value_type = "u64",
                .observation = .{ .counter = 12 },
            },
            .{
                .id = "delay",
                .label = "Delay",
                .value_type = "Duration",
                .observation = .{ .gauge = .{ .duration = Duration.fromNanos(42) } },
            },
            .{
                .id = "ratio",
                .label = "Ratio",
                .value_type = "f32",
                .observation = .{ .gauge = .{ .float = 0.25 } },
            },
        };
        var owned: Result = blk: {
            const samples = try std.testing.allocator.dupe(Sample, &.{
                .{ .elapsed = .{ .ns = 24 }, .repetitions = 3, .count = 12 },
            });
            errdefer std.testing.allocator.free(samples);
            const snapshot = try bench.Snapshot.init(std.testing.allocator, &snapshots);
            break :blk .{
                .options = .{
                    .size = 4,
                    .seed = 1,
                    .samples = 1,
                    .sample_time = .{ .ns = 100 },
                    .warmup_time = .{ .ns = 0 },
                },
                .samples = samples,
                .metrics = snapshot,
            };
        };
        defer owned.deinit(std.testing.allocator);

        var buffer: [4096]u8 = undefined;
        var writer = Writer.fixed(&buffer);
        try std.json.Stringify.value(
            JsonResult{
                .info = info,
                .result = &owned,
            },
            .{},
            &writer,
        );

        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, writer.buffered(), .{});
        defer parsed.deinit();

        const object = parsed.value.object;
        try std.testing.expectEqualStrings("byte", object.get("label").?.string);

        try std.testing.expect(!object.contains("implementation"));
        try std.testing.expect(!object.contains("statistics"));
        try std.testing.expect(!object.contains("sample_repetitions"));
        try std.testing.expect(!object.contains("repetitions_per_sample"));
        try std.testing.expect(!object.contains("size"));
        try std.testing.expect(!object.contains("pmc_events"));
        try std.testing.expect(!object.contains("execution"));
        const options = object.get("options").?.object;
        try std.testing.expectEqual(@as(i64, 4), options.get("size").?.integer);
        try std.testing.expectEqual(@as(i64, 1), options.get("seed").?.integer);
        try std.testing.expectEqual(@as(i64, 1), options.get("samples").?.integer);
        try std.testing.expectEqual(@as(i64, 100), options.get("sample_time").?.object.get("ns").?.integer);
        try std.testing.expectEqual(@as(i64, 0), options.get("warmup_time").?.object.get("ns").?.integer);

        const metrics = object.get("metrics").?.array.items;
        try std.testing.expectEqualStrings("counter", metrics[0].object.get("kind").?.string);
        try std.testing.expectEqualStrings("u64", metrics[0].object.get("value_type").?.string);
        try std.testing.expectEqual(@as(i64, 12), metrics[0].object.get("value").?.integer);
        try std.testing.expectEqualStrings("Duration", metrics[1].object.get("value_type").?.string);
        try std.testing.expectEqual(@as(i64, 42), metrics[1].object.get("value").?.integer);
        try std.testing.expectEqualStrings("gauge", metrics[2].object.get("kind").?.string);
        try std.testing.expectEqual(@as(f64, 0.25), metrics[2].object.get("value").?.float);

        const sample = object.get("samples").?.array.items[0].object;
        try std.testing.expectEqual(@as(i64, 24), sample.get("elapsed_ns").?.integer);
        try std.testing.expectEqual(@as(i64, 3), sample.get("repetitions").?.integer);
        try std.testing.expectEqual(@as(i64, 12), sample.get("count").?.integer);
        const pmcs = sample.get("pmcs").?.object;
        try std.testing.expectEqual(@as(usize, 0), pmcs.get("counts").?.array.items.len);
        try std.testing.expectEqual(@as(i64, 0), pmcs.get("time_enabled_ns").?.integer);
        try std.testing.expectEqual(@as(i64, 0), pmcs.get("time_running_ns").?.integer);
        try std.testing.expectEqual(@as(usize, 0), options.get("pmcs").?.array.items.len);
        try std.testing.expect(options.get("cpu").? == .null);
        try std.testing.expect(object.get("placement").? == .null);
    }

    test "JSON retains resolved options placement and sample scheduling times" {
        const counts = [_]u64{987};
        var samples = [_]Sample{.{
            .elapsed = .{ .ns = 100 },
            .repetitions = 2,
            .count = 8,
            .pmcs = .{
                .counts = &counts,
                .time_enabled_ns = 90,
                .time_running_ns = 90,
            },
        }};
        var result: Result = .{
            .options = .{
                .size = 4,
                .seed = 2,
                .samples = 1,
                .sample_time = .{ .ns = 100 },
                .warmup_time = .{ .ns = 0 },
                .cpu = 3,
                .pmcs = &.{.{ .raw = .{
                    .label = "raw cycles",
                    .encoding = .{ .type = 4, .config = 60, .config1 = 7, .config2 = 9 },
                } }},
            },
            .samples = &samples,
            .metrics = try bench.Snapshot.init(std.testing.allocator, &.{}),
            .placement = .{
                .affinity = .{},
                .cpu = .{ .vendor = "GenuineIntel".*, .family = 6, .model = 42, .stepping = 7 },
            },
        };
        defer result.metrics.deinit(std.testing.allocator);
        result.placement.?.affinity.words[0] = 8;
        var results = [_]Result{result};
        const cases = [_]CaseResult{.{ .id = registry.cases[0].info.id, .results = &results }};
        const report: RunReport = .{
            .config = .{
                .cases = &.{},
                .sizes = &.{},
                .seed = 1,
                .samples = 1,
                .sample_ns = 100,
                .warmup_ns = 0,
                .format = .json,
                .output = null,
                .smoke = false,
            },
            .provenance = Provenance.collect(),
            .clock = .{ .resolution_ns = 1 },
            .cases = &cases,
            .warnings = &.{},
        };
        var buffer: [16384]u8 = undefined;
        var writer = Writer.fixed(&buffer);
        try report.writeJson(&writer);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, writer.buffered(), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, 8), parsed.value.object.get("schema_version").?.integer);
        const object = parsed.value.object.get("results").?.array.items[0].object;
        try std.testing.expect(!object.contains("size"));
        try std.testing.expect(!object.contains("pmc_events"));
        try std.testing.expect(!object.contains("execution"));
        const options = object.get("options").?.object;
        try std.testing.expectEqual(@as(i64, 4), options.get("size").?.integer);
        try std.testing.expectEqual(@as(i64, 2), options.get("seed").?.integer);
        try std.testing.expectEqual(@as(i64, 1), options.get("samples").?.integer);
        try std.testing.expectEqual(@as(i64, 100), options.get("sample_time").?.object.get("ns").?.integer);
        try std.testing.expectEqual(@as(i64, 0), options.get("warmup_time").?.object.get("ns").?.integer);
        const raw = options.get("pmcs").?.array.items[0].object.get("raw").?.object;
        try std.testing.expectEqualStrings("raw cycles", raw.get("label").?.string);
        const encoding = raw.get("encoding").?.object;
        try std.testing.expectEqual(@as(i64, 4), encoding.get("type").?.integer);
        try std.testing.expectEqual(@as(i64, 60), encoding.get("config").?.integer);
        try std.testing.expectEqual(@as(i64, 7), encoding.get("config1").?.integer);
        try std.testing.expectEqual(@as(i64, 9), encoding.get("config2").?.integer);
        const placement = object.get("placement").?.object;
        try std.testing.expectEqual(@as(i64, 3), options.get("cpu").?.integer);
        try std.testing.expect(!placement.contains("requested_cpu"));
        try std.testing.expect(!placement.contains("user_only"));
        try std.testing.expectEqual(@as(i64, 8), placement.get("affinity").?.object.get("words").?.array.items[0].integer);
        try std.testing.expectEqual(@as(i64, 42), placement.get("cpu").?.object.get("model").?.integer);
        const pmcs = object.get("samples").?.array.items[0].object.get("pmcs").?.object;
        try std.testing.expectEqual(@as(i64, 987), pmcs.get("counts").?.array.items[0].integer);
        try std.testing.expectEqual(@as(i64, 90), pmcs.get("time_enabled_ns").?.integer);
        try std.testing.expectEqual(@as(i64, 90), pmcs.get("time_running_ns").?.integer);
        writer = Writer.fixed(&buffer);
        try RunReport.writeTextExecution(&result, Text.init(&writer));
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Requested CPU: 3\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Effective affinity: 3\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "CPU vendor: GenuineIntel\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "User-only counters: true\n") != null);
        writer = Writer.fixed(&buffer);
        try RunReport.writeTextCounters(&result, Text.init(&writer));
        try std.testing.expectEqualStrings(
            "  Counters per count\n    raw cycles: min 123.375, max 123.375\n\n",
            writer.buffered(),
        );
        result.options.pmcs = &.{};
        writer = Writer.fixed(&buffer);
        try RunReport.writeTextCounters(&result, Text.init(&writer));
        try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
        writer = Writer.fixed(&buffer);
        try RunReport.writeTextExecution(&result, Text.init(&writer));
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "User-only counters:") == null);
        result.placement = null;
        writer = Writer.fixed(&buffer);
        try RunReport.writeTextExecution(&result, Text.init(&writer));
        try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    }
};
