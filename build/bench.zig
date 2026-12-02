const std = @import("std");

const case = @import("bench/case.zig");
const module_set = @import("modules.zig");
const registry = @import("bench/registry.zig");

const Build = std.Build;
const Case = case.Case;
const Discovery = case.Discovery;
const Module = Build.Module;
const Modules = module_set.Modules;
const OptimizeMode = std.builtin.OptimizeMode;
const Step = Build.Step;

pub fn add(b: *Build) void {
    const optimize = b.option(OptimizeMode, "bench-optimize", "Benchmark optimization mode") orelse .fast;
    const modules = Modules.init(b, b.graph.host, optimize, .private);
    const discovery: Discovery = .{ .build = b };

    const cases = discovery.discover();
    const bench = createModule(b, cases, optimize, modules.stdx);

    const executable = b.addExecutable(.{ .name = "stdx-bench", .root_module = bench });
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();

    b.step("bench", "Run sequential primitive benchmarks on the host").dependOn(&run.step);
}

pub fn addTests(b: *Build) *Step {
    const modules = Modules.init(b, b.graph.host, .debug, .private);
    const discovery: Discovery = .{ .build = b };

    const cases = discovery.discover();
    const test_bench = createModule(b, cases, .debug, modules.stdx);

    const tests = b.addTest(.{ .root_module = test_bench });
    const test_step = b.step("test-bench", "Test benchmark configuration, accounting, and output");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    return test_step;
}

fn createModule(b: *Build, cases: []const Case, optimize: OptimizeMode, stdx: *Module) *Module {
    const bench = b.createModule(.{
        .root_source_file = b.path("bench/module.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    bench.addImport("stdx", stdx);
    bench.addImport("bench", bench);
    bench.addImport("bench_registry", registry.create(b, cases, optimize, stdx, bench));

    return bench;
}
