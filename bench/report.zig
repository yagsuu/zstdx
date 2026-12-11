const std = @import("std");
const builtin = @import("builtin");

const execution = @import("execution.zig");
const result = @import("result.zig");

const Allocator = std.mem.Allocator;
const Options = execution.Options;
const Result = result.Result;
const Run = @import("runner.zig").Run;
const Table = @import("table.zig").Table;
const Target = @import("catalog.zig").Target;
const Workload = @import("workload.zig").Workload;
const Writer = std.Io.Writer;

pub const schema_version = 12;

const spread_warning = 0.02;

pub const Provenance = struct {
    compiler: []const u8 = builtin.zig_version_string,
    optimize: []const u8 = @tagName(builtin.mode),
    target: []const u8 = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag),
    cpu_model: []const u8 = builtin.cpu.model.name,
};

pub const Report = struct {
    run: *const Run,
    options: *const Options,
    targets: []const Target,

    pub const Format = enum {
        text,
        json,
    };

    pub fn write(self: Report, allocator: Allocator, writer: *Writer, format: Format) !void {
        switch (format) {
            .text => try self.writeText(allocator, writer),
            .json => try self.writeJson(writer),
        }
    }

    pub fn writeJson(self: Report, writer: *Writer) Writer.Error!void {
        try std.json.Stringify.value(.{
            .schema_version = schema_version,
            .provenance = Provenance{},
            .config = OptionsView{ .report = self },
            .platform = .{ .os = @tagName(builtin.os.tag), .cpu = self.run.cpu },
            .results = ResultsView{ .run = self.run },
        }, .{ .whitespace = .indent_2 }, writer);

        try writer.writeByte('\n');
    }

    pub fn writeText(self: Report, allocator: Allocator, writer: *Writer) !void {
        try self.writeHeader(writer);

        for (self.run.entries) |entry| {
            try self.writeWorkload(allocator, entry.workload, entry.results, writer);
        }
    }

    fn writeHeader(self: Report, writer: *Writer) Writer.Error!void {
        const provenance: Provenance = .{};
        const sampling = self.options.sampling;

        try writer.print("Benchmark report (schema {d})\n", .{schema_version});
        try writer.print("  build: zig {s}, {s}, {s}, {s}\n", .{
            provenance.compiler,
            provenance.optimize,
            provenance.target,
            provenance.cpu_model,
        });

        try writer.print("  sampling: seed {d}, {d} samples (at most {d} attempts), {d} ns per sample\n", .{
            self.options.seed,
            sampling.samples,
            sampling.samples * execution.attempt_factor,
            sampling.sample_time.nanos(),
        });

        try writer.print("  warmup: at least {d} ns, at most {d} ns\n", .{
            sampling.warmup_time.nanos(),
            @max(sampling.warmup_time.nanos(), execution.warmup_limit.nanos()),
        });

        if (self.run.cpu) |record| {
            try writer.print("  cpu: {d}, {s} {s} family {?d} model {?d} stepping {?d}\n", .{
                record.id.index(),
                record.identity.architecture,
                record.vendor(),
                record.identity.family,
                record.identity.model,
                record.identity.stepping,
            });

            if (record.frequency) |frequency| {
                if (frequency.variable()) {
                    try writer.writeAll("  warning: CPU frequency may vary\n");
                }
            }
        } else {
            try writer.writeAll("  cpu: not pinned\n");
        }
    }

    fn writeWorkload(
        self: Report,
        allocator: Allocator,
        workload: *const Workload,
        results: []const Result,
        writer: *Writer,
    ) !void {
        try writer.print("\n{s} v{d}\n  {s}\n", .{
            workload.id,
            workload.info.version,
            workload.info.description,
        });

        if (results.len == 0) {
            return;
        }

        var headers: std.ArrayList([]const u8) = .empty;
        try headers.appendSlice(allocator, &.{ "Size", "Samples", "Batch", "Median ns", "Spread %", "Min ns" });

        for (self.options.counters.slice()) |counter| {
            try headers.append(allocator, counter.name());
        }

        for (results[0].metrics.slice()) |metric| {
            try headers.append(allocator, metric.name);
        }

        var cells: std.ArrayList([]const u8) = .empty;
        for (results) |*owned| {
            try appendRow(allocator, &cells, owned);
        }

        const rows: Table = .{ .headers = headers.items, .cells = cells.items };
        try rows.write(writer, 2);

        for (results) |*owned| {
            try self.writeWarnings(owned, writer);
        }
    }

    fn writeWarnings(self: Report, owned: *const Result, writer: *Writer) Writer.Error!void {
        const requested = self.options.sampling.samples;

        if (owned.warmup.outcome == .unsettled) {
            try writer.print("  warning: size {d}: warmup reached its limit before timings settled\n", .{owned.size});
        }

        if (owned.summary.accepted < requested) {
            try writer.print("  warning: size {d}: {d} of {d} samples accepted\n", .{
                owned.size,
                owned.summary.accepted,
                requested,
            });
        }

        if (owned.summary.accepted == 0) {
            try writer.print("  warning: size {d}: summary includes rejected samples\n", .{owned.size});
        }

        if (owned.summary.spread > spread_warning) {
            try writer.print("  warning: size {d}: spread exceeds {d:.0}%\n", .{ owned.size, spread_warning * 100 });
        }
    }

    fn appendRow(allocator: Allocator, cells: *std.ArrayList([]const u8), owned: *const Result) !void {
        const summary = owned.summary;

        try cells.appendSlice(allocator, &.{
            try std.fmt.allocPrint(allocator, "{d}", .{owned.size}),
            try std.fmt.allocPrint(allocator, "{d}/{d}", .{ summary.accepted, owned.samples.len }),
            try std.fmt.allocPrint(allocator, "{d}", .{owned.batch()}),
            try std.fmt.allocPrint(allocator, "{d:.3}", .{summary.median}),
            try std.fmt.allocPrint(allocator, "{d:.2}", .{summary.spread * 100}),
            try std.fmt.allocPrint(allocator, "{d:.3}", .{summary.minimum}),
        });

        for (summary.counters.slice()) |counter| {
            try cells.append(allocator, try std.fmt.allocPrint(allocator, "{d:.3}", .{counter}));
        }

        for (owned.metrics.slice()) |metric| {
            try cells.append(allocator, switch (metric.value) {
                .unsigned => |value| try std.fmt.allocPrint(allocator, "{d}", .{value}),
                .signed => |value| try std.fmt.allocPrint(allocator, "{d}", .{value}),
                .float => |value| try std.fmt.allocPrint(allocator, "{d:.3}", .{value}),
                .none => "-",
            });
        }
    }
};

const OptionsView = struct {
    report: Report,

    pub fn jsonStringify(self: OptionsView, json: anytype) !void {
        const options = self.report.options;

        try json.write(.{
            .selection = .{ .targets = self.report.targets, .sizes = options.sizes },
            .seed = options.seed,
            .sampling = .{
                .samples = options.sampling.samples,
                .attempt_factor = execution.attempt_factor,
                .sample_time_ns = options.sampling.sample_time.nanos(),
                .warmup_time_ns = options.sampling.warmup_time.nanos(),
                .warmup_limit_ns = execution.warmup_limit.nanos(),
            },
            .cpu = options.cpu,
            .counters = options.counters.slice(),
        });
    }
};

const ResultsView = struct {
    run: *const Run,

    pub fn jsonStringify(self: ResultsView, json: anytype) !void {
        try json.beginArray();

        for (self.run.entries) |entry| {
            const workload = entry.workload;

            for (entry.results) |owned| {
                try json.write(.{
                    .id = workload.id,
                    .group = workload.group,
                    .case = workload.case,
                    .workload = workload.name,
                    .version = workload.info.version,
                    .size = owned.size,
                    .warmup = owned.warmup,
                    .summary = owned.summary,
                    .metrics = owned.metrics.slice(),
                    .samples = owned.samples,
                });
            }
        }

        try json.endArray();
    }
};

pub const unit = struct {
    const testing = std.testing;

    const Sample = result.Sample;
    const Summary = result.Summary;

    const fixture: Workload = .{
        .id = "group.case.workload",
        .group = "group",
        .case = "case",
        .name = "workload",
        .info = .{ .version = 3, .sizes = &.{ 16, 1024 }, .description = "workload description" },
        .measure = undefined,
    };

    fn sample(elapsed_ns: i64, cycles: u64, complete: bool) Sample {
        var measured: Sample = .{ .elapsed = .fromNanos(elapsed_ns), .repetitions = 2, .count = 8 };
        measured.counts.values.appendAssumeCapacity(cycles);
        measured.counts.complete = complete;

        return measured;
    }

    fn owned(size: usize, samples: []const Sample) !Result {
        var metrics: @FieldType(Result, "metrics") = .{};
        metrics.appendSlice(&.{
            .{ .name = "storage_bytes", .value = .{ .unsigned = size * 8 } },
            .{ .name = "load", .value = .none },
        }) catch unreachable;

        return .{
            .size = size,
            .warmup = .{ .elapsed = .fromNanos(500), .outcome = .settled },
            .samples = samples,
            .summary = try Summary.init(testing.allocator, samples),
            .metrics = metrics,
        };
    }

    const small = [_]Sample{ sample(100, 80, true), sample(200, 160, true), sample(900, 999, false) };
    const large = [_]Sample{ sample(400, 320, true), sample(400, 320, true) };
    const rejected = [_]Sample{ sample(300, 240, false), sample(500, 400, false) };

    fn render(format: Report.Format, buffer: []u8) ![]const u8 {
        var results = [_]Result{ try owned(16, &small), try owned(1024, &large), try owned(4096, &rejected) };
        results[1].warmup.outcome = .unsettled;

        var entries = [_]Run.Entry{.{ .workload = &fixture, .results = &results }};
        const run: Run = .{ .cpu = null, .entries = &entries };

        var options: Options = .{ .sampling = .{ .samples = 2 } };
        options.counters.appendAssumeCapacity(.cycles);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        var writer = Writer.fixed(buffer);
        const report: Report = .{
            .run = &run,
            .options = &options,
            .targets = &.{.{ .workload = &fixture }},
        };
        try report.write(arena.allocator(), &writer, format);

        return writer.buffered();
    }

    test "text renders one row per size with timing, counter, and metric columns" {
        var buffer: [4096]u8 = undefined;
        const output = try render(.text, &buffer);

        const expected_table =
            "\ngroup.case.workload v3\n  workload description\n" ++
            "  Size  Samples  Batch  Median ns  Spread %  Min ns  cycles  storage_bytes  load\n" ++
            "  16        2/3      2     18.750     33.33  12.500  15.000            128     -\n" ++
            "  1024      2/2      2     50.000      0.00  50.000  40.000           8192     -\n" ++
            "  4096      0/2      2     50.000     25.00  37.500  40.000          32768     -\n" ++
            "  warning: size 16: spread exceeds 2%\n" ++
            "  warning: size 1024: warmup reached its limit before timings settled\n" ++
            "  warning: size 4096: 0 of 2 samples accepted\n" ++
            "  warning: size 4096: summary includes rejected samples\n" ++
            "  warning: size 4096: spread exceeds 2%\n";

        try testing.expect(std.mem.endsWith(u8, output, expected_table));
        try testing.expect(std.mem.indexOf(u8, output, "cpu: not pinned\n") != null);
    }

    test "JSON records schema, config, platform, and every sample" {
        var buffer: [16384]u8 = undefined;
        const output = try render(.json, &buffer);

        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, output, .{});
        defer parsed.deinit();

        const root = parsed.value.object;
        try testing.expectEqual(@as(i64, schema_version), root.get("schema_version").?.integer);
        try testing.expectEqualStrings(@tagName(builtin.os.tag), root.get("platform").?.object.get("os").?.string);

        const config = root.get("config").?.object;
        try testing.expectEqualStrings("cycles", config.get("counters").?.array.items[0].string);

        const targets = config.get("selection").?.object.get("targets").?.array.items;
        try testing.expectEqualStrings("group.case.workload", targets[0].string);

        const results = root.get("results").?.array.items;
        try testing.expectEqual(@as(usize, 3), results.len);

        const first = results[0].object;
        try testing.expectEqualStrings("group.case.workload", first.get("id").?.string);
        try testing.expectEqualStrings("workload", first.get("workload").?.string);
        try testing.expectEqual(@as(i64, 16), first.get("size").?.integer);
        try testing.expectEqual(@as(f64, 18.75), first.get("summary").?.object.get("median").?.float);

        const metrics = first.get("metrics").?.array.items;
        try testing.expectEqualStrings("storage_bytes", metrics[0].object.get("name").?.string);
        try testing.expectEqual(@as(i64, 128), metrics[0].object.get("value").?.integer);
        try testing.expect(metrics[1].object.get("value").? == .null);

        const samples = first.get("samples").?.array.items;
        try testing.expectEqual(@as(usize, 3), samples.len);
        try testing.expect(!samples[2].object.get("accepted").?.bool);
        try testing.expect(!samples[2].object.get("counts").?.object.get("complete").?.bool);
    }
};
