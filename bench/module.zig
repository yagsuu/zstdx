const std = @import("std");

const clock = @import("clock.zig");
const config = @import("config.zig");
const metrics = @import("metrics/module.zig");
const output_module = @import("output.zig");
pub const pmc = @import("pmc.zig");
const report = @import("report.zig");
const runner = @import("runner.zig");
const table = @import("table.zig");
pub const types = @import("types.zig");

const Clock = clock.Clock;
const Diagnostic = config.Diagnostic;
const File = std.Io.File;
const Init = std.process.Init;
const Output = output_module.Output;
const Provenance = report.Provenance;
const RunReport = report.RunReport;
const Writer = std.Io.Writer;

pub const CaseOptions = types.CaseOptions;
pub const Duration = types.Duration;
pub const Event = pmc.Event;
pub const Observation = metrics.Observation;
pub const Options = types.Options;
pub const Placement = types.Placement;
pub const Range = types.Range;
pub const Result = types.Result;
pub const Runner = runner.Runner;
pub const Sample = types.Sample;
pub const Snapshot = metrics.Snapshot;

pub const Case = types.Case;
pub const DecimalBuffer = table.DecimalBuffer;
pub const IntegerBuffer = table.IntegerBuffer;
pub const Metrics = metrics.Metrics;
pub const Table = table.Table;

pub fn main(init: Init) u8 {
    var error_buffer: [4096]u8 = undefined;
    var errors = File.stderr().writer(init.io, &error_buffer);
    var diagnostic: Diagnostic = .{};

    execute(init, &diagnostic, &errors.interface) catch |err| {
        if (diagnostic.option != null) {
            diagnostic.write(&errors.interface, err) catch {};
        } else {
            errors.interface.print("{t}\n", .{err}) catch {};
        }

        errors.interface.flush() catch {};
        return 1;
    };

    return 0;
}

fn execute(
    init: Init,
    diagnostic: *Diagnostic,
    errors: *Writer,
) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const request = try config.parse(arena, args[1..], diagnostic);

    switch (request) {
        .help, .list => {
            var output: Output = undefined;
            try output.init(init.io, .stdout);
            defer output.deinit();

            switch (request) {
                .help => try report.writeHelp(output.writer()),
                .list => try report.writeCases(output.writer()),
                .run => unreachable,
            }

            try output.flush();
        },
        .run => |requested| {
            const resolved = try config.resolve(arena, requested, diagnostic);

            diagnostic.* = switch (resolved.output) {
                .file => |path| .{ .option = "--output", .value = path },
                .stdout => .{},
            };

            var output: Output = undefined;
            try output.init(init.io, resolved.output);
            defer output.deinit();

            diagnostic.* = .{};

            const timer = Clock.init(init.io);
            const resolution = try timer.resolution();

            var execution = Runner.init(init.gpa, timer, &resolved, errors);
            var results = try execution.run();
            defer results.deinit(init.gpa);

            const run: RunReport = .{
                .config = resolved.snapshot(),
                .provenance = Provenance.collect(),
                .clock = .{ .resolution_ns = resolution.ns },
                .cases = results.cases,
                .warnings = report.warnings,
            };

            try run.write(output.writer());
            try output.flush();
        },
    }
}

test {
    _ = clock.unit;
    _ = config.unit;
    _ = metrics.unit;
    _ = @import("registry.zig").unit;
    _ = report.unit;
    _ = runner.unit;
    _ = table.unit;
    _ = pmc.unit;
    _ = types.unit;
}
