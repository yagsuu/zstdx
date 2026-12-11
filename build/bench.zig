const std = @import("std");

const module_set = @import("modules.zig");

const Build = std.Build;
const Modules = module_set.Modules;
const OptimizeMode = std.builtin.OptimizeMode;
const Step = Build.Step;

pub fn add(b: *Build, host_debug: *const Modules) void {
    const optimize = b.option(OptimizeMode, "bench-optimize", "Benchmark optimization mode") orelse .fast;
    const modules = if (optimize == .debug) host_debug.* else Modules.init(b, b.graph.host, optimize, .private);

    const executable = b.addExecutable(.{ .name = "stdx-bench", .root_module = createEngine(b, optimize, modules) });
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();

    b.step("bench", "Run sequential primitive benchmarks on the host").dependOn(&run.step);
}

pub fn addTests(b: *Build, modules: *const Modules) *Step {
    const engine = createEngine(b, .debug, modules.*);

    const test_step = b.step("test-bench", "Test the benchmark engine and cases");
    addTestRoot(b, test_step, "test-bench", engine);
    addTestRoot(b, test_step, "test-bench-cases", engine.import_table.get("cases").?);

    return test_step;
}

fn createEngine(b: *Build, optimize: OptimizeMode, modules: Modules) *Build.Module {
    const engine = b.createModule(.{
        .root_source_file = b.path("bench/module.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });

    const cases = b.createModule(.{
        .root_source_file = b.path("bench/cases.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });

    engine.addImport("stdx", modules.stdx);
    engine.addImport("cases", cases);
    cases.addImport("bench", engine);
    cases.addImport("stdx", modules.stdx);

    return engine;
}

fn addTestRoot(b: *Build, test_step: *Step, name: []const u8, module: *Build.Module) void {
    const tests = b.addTest(.{ .name = name, .root_module = module });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
