const std = @import("std");

const cli = @import("cli.zig");

const Catalog = @import("catalog.zig").Catalog;
const File = std.Io.File;
const Init = std.process.Init;
const Output = @import("output.zig").Output;
const Parser = cli.Parser;
const Report = @import("report.zig").Report;
const Runner = @import("runner.zig").Runner;
const Target = @import("catalog.zig").Target;
const Writer = std.Io.Writer;

pub const Workload = @import("workload.zig").Workload;

const catalog: Catalog = .init(@import("cases"));

pub fn main(init: Init) u8 {
    const arena = init.arena.allocator();

    var buffer: [4096]u8 = undefined;
    var stderr = File.stderr().writer(init.io, &buffer);
    const errors = &stderr.interface;
    defer errors.flush() catch {};

    const args = init.minimal.args.toSlice(arena) catch |err| return fail(errors, "{t}", .{err});

    var parser: Parser = .init(args[1..], &catalog);
    const command = parser.parse(arena) catch |err| {
        parser.writeError(errors, err) catch {};
        return 1;
    };

    const config = switch (command) {
        .help, .list => {
            var output = Output.init(init.gpa, init.io, .stdout) catch |err| return fail(errors, "{t}", .{err});
            defer output.deinit();

            const writer = output.writer();
            const written = if (command == .help) cli.writeHelp(writer) else cli.writeList(&catalog, writer);
            written catch |err| return fail(errors, "{t}", .{err});
            output.flush() catch |err| return fail(errors, "{t}", .{err});

            return 0;
        },
        .run => |config| config,
    };

    var output = Output.init(init.gpa, init.io, config.output) catch |err| return switch (config.output) {
        .stdout => fail(errors, "{t}", .{err}),
        .file => |path| fail(errors, "{t} for --output '{s}'", .{ err, path }),
    };
    defer output.deinit();

    var runner = Runner.init(init.gpa, init.io, &catalog, config.runner) catch |err| return fail(errors, "{t}", .{err});
    defer runner.deinit();

    const targets: []const Target = if (config.targets.len == 0) &.{.all} else config.targets;
    for (targets) |target| {
        runner.execute(target) catch |err| {
            const failed = runner.failure orelse return fail(errors, "{t}", .{err});
            return fail(errors, "{s}, size {d}: {t}", .{ failed.workload.id, failed.size, err });
        };
    }

    var run = runner.finish() catch |err| return fail(errors, "{t}", .{err});
    defer run.deinit(init.gpa);

    const report: Report = .{
        .run = &run,
        .options = &config.runner,
        .targets = config.targets,
    };

    report.write(arena, output.writer(), config.format) catch |err| return fail(errors, "{t}", .{err});
    output.flush() catch |err| return fail(errors, "{t}", .{err});

    return 0;
}

fn fail(writer: *Writer, comptime format: []const u8, args: anytype) u8 {
    writer.print("bench: " ++ format ++ "\n", args) catch {};
    return 1;
}

test {
    _ = @import("catalog.zig").unit;
    _ = @import("execution.zig").unit;
    _ = @import("platform.zig").Platform.unit;
    _ = @import("platform.zig").unit;
    _ = @import("pmc.zig").unit;
    _ = @import("result.zig").unit;
    _ = @import("sampler.zig").unit;
    _ = @import("table.zig").unit;
    _ = @import("workload.zig").unit;
    _ = cli.unit;
    _ = @import("output.zig").unit;
    _ = @import("report.zig").unit;
    _ = @import("runner.zig").unit;
}
