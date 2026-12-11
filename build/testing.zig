const std = @import("std");

const Modules = @import("modules.zig").Modules;

const Suite = struct {
    name: []const u8,
    module: *std.Build.Module,
};

pub fn addUnitTests(b: *std.Build, modules: *const Modules) *std.Build.Step {
    const suites = [_]Suite{
        .{ .name = "addr", .module = modules.addr },
        .{ .name = "algo", .module = modules.algo },
        .{ .name = "arch", .module = modules.arch },
        .{ .name = "barrier", .module = modules.barrier },
        .{ .name = "bits", .module = modules.bits },
        .{ .name = "bytes", .module = modules.bytes },
        .{ .name = "collections", .module = modules.collections },
        .{ .name = "concurrent", .module = modules.concurrent },
        .{ .name = "core", .module = modules.core },
        .{ .name = "cpu", .module = modules.cpu },
        .{ .name = "diag", .module = modules.diag },
        .{ .name = "dispatch", .module = modules.dispatch },
        .{ .name = "dma", .module = modules.dma },
        .{ .name = "graph", .module = modules.graph },
        .{ .name = "intrusive", .module = modules.intrusive },
        .{ .name = "io", .module = modules.io },
        .{ .name = "layout", .module = modules.layout },
        .{ .name = "map", .module = modules.map },
        .{ .name = "mem", .module = modules.mem },
        .{ .name = "meta", .module = modules.meta },
        .{ .name = "metrics", .module = modules.metrics },
        .{ .name = "ranges", .module = modules.ranges },
        .{ .name = "sync", .module = modules.sync },
        .{ .name = "tags", .module = modules.tags },
        .{ .name = "time", .module = modules.time },
        .{ .name = "tree", .module = modules.tree },
    };

    const unit_step = b.step("test-unit", "Run all unit tests");

    for (suites) |suite| {
        const category_step = b.step(
            b.fmt("test-{s}", .{suite.name}),
            b.fmt("Run {s} unit tests", .{suite.name}),
        );

        const tests = b.addTest(.{
            .name = b.fmt("unit-{s}", .{suite.name}),
            .root_module = suite.module,
        });

        const run_tests = b.addRunArtifact(tests);
        category_step.dependOn(&run_tests.step);
        unit_step.dependOn(category_step);

        if (suite.module == modules.meta) {
            addContractErrors(b, category_step, suite.module);
        }
    }

    return unit_step;
}

const contract_errors = [_]struct { name: []const u8, source: []const u8, message: []const u8 }{
    .{
        .name = "require",
        .source = "const ClockBackendContract = contract.Contract(\"clock backend\", .{ .declarations = .{\n" ++
            "    .now = fn (*contract.Self) u64,\n" ++
            "} });\n" ++
            "const Probe = struct {};\n" ++
            "comptime { ClockBackendContract.require(Probe); }\n",
        .message = "clock backend: require.Probe is missing now: fn (*require.Probe) u64",
    },
    .{
        .name = "helper",
        .source = "comptime { contract.Int(.{ .signedness = .unsigned }).require(i8); }\n",
        .message = "expected unsigned integer, found i8",
    },
    .{
        .name = "section",
        .source = "const TypoContract = contract.Contract(\"typo\", .{ .feilds = .{} });\n" ++
            "comptime { _ = TypoContract; }\n",
        .message = "Contract \"typo\": unknown section 'feilds'",
    },
    .{
        .name = "member",
        .source = "const EarlyMemberContract = contract.Contract(\"early member\", .{ .declarations = .{\n" ++
            "    .from = fn (contract.Member(\"Int\")) contract.Self,\n" ++
            "    .Int = contract.Int(.{}),\n" ++
            "} });\n" ++
            "comptime { _ = EarlyMemberContract; }\n",
        .message = "Contract \"early member\": 'from' uses Member(\"Int\"), which must name an earlier declaration",
    },
    .{
        .name = "entry",
        .source = "const ValueEntryContract = contract.Contract(\"value entry\", .{\n" ++
            "    .declarations = .{ .limit = 5 },\n" ++
            "});\n" ++
            "comptime { _ = ValueEntryContract; }\n",
        .message = "Contract \"value entry\": 'limit' must be a type pattern or contract.optional(...)",
    },
    .{
        .name = "negative-bound",
        .source = "const NegativeContract = contract.Contract(\"negative\", .{\n" ++
            "    .layout = .{ .alignment = @as(i16, -1) },\n" ++
            "});\ncomptime { _ = NegativeContract; }\n",
        .message = "Contract \"negative\": layout alignment must fit usize",
    },
    .{
        .name = "oversized-bound",
        .source = "const OversizedContract = contract.Contract(\"oversized\", .{\n" ++
            "    .layout = .{ .size = @as(u128, 1) << @bitSizeOf(usize) },\n" ++
            "});\ncomptime { _ = OversizedContract; }\n",
        .message = "Contract \"oversized\": layout size must fit usize",
    },
};

fn addContractErrors(b: *std.Build, step: *std.Build.Step, meta: *std.Build.Module) void {
    const sources = b.addWriteFiles();

    for (contract_errors) |case| {
        const path = sources.add(
            b.fmt("{s}.zig", .{case.name}),
            b.fmt("const contract = @import(\"meta\").contract;\n{s}", .{case.source}),
        );

        const probe = b.createModule(.{ .root_source_file = path, .target = b.graph.host });
        probe.addImport("meta", meta);

        const check = b.addObject(.{ .name = b.fmt("contract-{s}", .{case.name}), .root_module = probe });
        check.expect_errors = .{ .contains = case.message };

        step.dependOn(&check.step);
    }
}

pub fn addIntegrationTests(b: *std.Build, modules: *const Modules) *std.Build.Step {
    const root = b.createModule(.{
        .root_source_file = b.path("test/all.zig"),
        .target = b.graph.host,
        .optimize = modules.stdx.optimize.?,
        .imports = &.{.{ .name = "stdx", .module = modules.stdx }},
    });

    const tests = b.addTest(.{
        .name = "integration",
        .root_module = root,
    });

    const run_tests = b.addRunArtifact(tests);
    const integration_step = b.step("test-integration", "Run cross-module integration tests");
    integration_step.dependOn(&run_tests.step);

    return integration_step;
}
