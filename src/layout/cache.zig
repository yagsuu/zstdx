//! Cache-line alignment.

const std = @import("std");
const builtin = @import("builtin");

const contract = @import("meta").contract;

pub const Line = struct {
    size: u16,
    isolation_size: u16,

    pub fn forCpu(cpu: std.Target.Cpu) Line {
        const isolation_size = std.atomic.cacheLineForCpu(cpu);
        const size: u16 = switch (cpu.arch) {
            .x86, .x86_64 => 64,
            .aarch64, .aarch64_be => if (std.mem.startsWith(u8, cpu.model.name, "apple_")) 128 else 64,
            else => isolation_size,
        };

        return .{ .size = size, .isolation_size = isolation_size };
    }
};

pub const line: Line = .forCpu(builtin.cpu);

pub fn CacheAlign(comptime T: type) type {
    contract.RuntimeValue.require(T);

    return struct {
        value: T align(@max(line.isolation_size, @alignOf(T))),
    };
}

/// Isolates adjacent values in disjoint cache lines.
pub fn CachePad(comptime T: type) type {
    contract.RuntimeValue.require(T);

    const remainder = @sizeOf(T) % line.isolation_size;
    const pad = if (remainder == 0) 0 else line.isolation_size - remainder;

    return struct {
        value: T align(@max(line.isolation_size, @alignOf(T))),
        _pad: [pad]u8 = @splat(0),
    };
}

pub const unit = struct {
    const testing = std.testing;

    test "unit: Line.forCpu selects access and isolation sizes per target" {
        const cases = .{
            .{ std.Target.Cpu.Model.generic(.x86_64).toCpu(.x86_64), Line{ .size = 64, .isolation_size = 128 } },
            .{ std.Target.Cpu.Model.generic(.aarch64).toCpu(.aarch64), Line{ .size = 64, .isolation_size = 128 } },
            .{ std.Target.aarch64.cpu.apple_m1.toCpu(.aarch64), Line{ .size = 128, .isolation_size = 128 } },
            .{ std.Target.Cpu.Model.generic(.s390x).toCpu(.s390x), Line{ .size = 256, .isolation_size = 256 } },
        };

        inline for (cases) |case| {
            try testing.expectEqual(case[1], Line.forCpu(case[0]));
        }
    }

    test "unit: Line access size never exceeds isolation size" {
        for (std.enums.values(std.Target.Cpu.Arch)) |arch| {
            const result = Line.forCpu(std.Target.Cpu.Model.generic(arch).toCpu(arch));
            try testing.expect(std.math.isPowerOfTwo(result.size));
            try testing.expect(result.size <= result.isolation_size);
        }
    }

    test "unit: CacheAlign payload alignment" {
        const Aligned = CacheAlign(u32);
        var values: [2]Aligned = undefined;

        try testing.expectEqual(line.isolation_size, @alignOf(Aligned));
        try testing.expectEqual(@as(usize, 0), @offsetOf(Aligned, "value"));

        for (&values) |*value| {
            try testing.expectEqual(@as(usize, 0), @intFromPtr(&value.value) % line.isolation_size);
        }
    }

    test "unit: CachePad isolates adjacent payloads" {
        const Padded = CachePad(u32);
        var values: [2]Padded = undefined;

        const first = @intFromPtr(&values[0].value);
        const second = @intFromPtr(&values[1].value);

        try testing.expectEqual(line.isolation_size, @alignOf(Padded));
        try testing.expectEqual(@as(usize, 0), @offsetOf(Padded, "value"));
        try testing.expectEqual(@as(usize, 0), first % line.isolation_size);
        try testing.expectEqual(@as(usize, 0), second % line.isolation_size);
        try testing.expect(second - first >= line.isolation_size);
    }

    test "unit: over-aligned payloads keep their natural alignment" {
        const alignment = 2 * @as(usize, line.isolation_size);
        const Wide = struct { bytes: [alignment]u8 align(alignment) };

        inline for (.{ CacheAlign(Wide), CachePad(Wide) }) |Wrapper| {
            var values: [2]Wrapper = undefined;

            try testing.expectEqual(alignment, @alignOf(Wrapper));
            try testing.expectEqual(alignment, @sizeOf(Wrapper));
            try testing.expectEqual(alignment, std.meta.alignment(@TypeOf(&values[1].value)));
            try testing.expectEqual(@as(usize, 0), @intFromPtr(&values[1].value) % alignment);
        }
    }
};
