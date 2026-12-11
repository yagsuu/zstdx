const std = @import("std");

const testing = @import("build/testing.zig");
const bench = @import("build/bench.zig");

const Modules = @import("build/modules.zig").Modules;

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});

    _ = Modules.init(b, target, optimize, .public);
    const test_modules = Modules.init(b, b.graph.host, .debug, .private);

    bench.add(b, &test_modules);

    const unit_step = testing.addUnitTests(b, &test_modules);
    const integration_step = testing.addIntegrationTests(b, &test_modules);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(unit_step);
    test_step.dependOn(integration_step);
    test_step.dependOn(bench.addTests(b, &test_modules));
}
