const std = @import("std");

const Writer = std.Io.Writer;

pub const Alignment = enum { left, right };

pub const Column = struct {
    label: []const u8,
    alignment: Alignment,
};

/// Holds decimal text for every value of `T`.
pub fn IntegerBuffer(comptime T: type) type {
    const minimum = std.fmt.count("{d}", .{std.math.minInt(T)});
    const maximum = std.fmt.count("{d}", .{std.math.maxInt(T)});

    return [@max(minimum, maximum)]u8;
}

/// Holds `{d:.precision}` text for every finite f64.
pub fn DecimalBuffer(comptime precision: u8) type {
    return [std.fmt.float.bufferSize(.decimal, f64) + @as(usize, precision)]u8;
}

/// Borrows rows, text, and writer for write(). Value formatting remains case-owned.
/// Widths count Unicode code points, not terminal-specific glyph cells.
pub fn Table(comptime columns: anytype) type {
    return struct {
        const names = @typeInfo(@TypeOf(columns)).@"struct".field_names;
        const definitions = columnDefinitions();

        const Self = @This();

        pub const Row = @Struct(.auto, null, names, &@as([names.len]type, @splat([]const u8)), &@splat(.{}));
        pub const Error = Writer.Error || error{InvalidText};

        comptime {
            if (names.len != 0 and @typeInfo(@TypeOf(columns)).@"struct".is_tuple) {
                @compileError("text table columns must have named fields");
            }

            for (definitions) |column| {
                _ = textWidth(column.label) catch @compileError("invalid text table heading");
            }
        }

        fn columnDefinitions() [names.len]Column {
            var result: [names.len]Column = undefined;
            for (names, 0..) |name, index| {
                const column = @field(columns, name);
                result[index] = .{ .label = column.label, .alignment = column.alignment };
            }

            return result;
        }

        fn textWidth(text: []const u8) error{InvalidText}!usize {
            const view = std.unicode.Utf8View.init(text) catch return error.InvalidText;
            var iterator = view.iterator();
            var width: usize = 0;
            while (iterator.nextCodepoint()) |codepoint| {
                if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f) or
                    codepoint == 0x2028 or codepoint == 0x2029)
                {
                    return error.InvalidText;
                }
                width += 1;
            }

            return width;
        }

        fn writeCell(
            writer: *Writer,
            text: []const u8,
            width: usize,
            comptime alignment: Alignment,
        ) Writer.Error!void {
            const cell_width = textWidth(text) catch unreachable;
            std.debug.assert(cell_width <= width);
            const padding = width - cell_width;
            if (alignment == .right) {
                try writer.splatByteAll(' ', padding);
            }
            try writer.writeAll(text);
            if (alignment == .left) {
                try writer.splatByteAll(' ', padding);
            }
        }

        pub fn write(writer: *Writer, rows: []const Row) Self.Error!void {
            var widths: [names.len]usize = undefined;
            inline for (names, definitions, 0..) |name, column, index| {
                widths[index] = comptime textWidth(column.label) catch unreachable;
                for (rows) |*row| {
                    widths[index] = @max(widths[index], try textWidth(@field(row, name)));
                }
            }

            inline for (definitions, 0..) |column, index| {
                if (index != 0) {
                    try writer.writeAll("  ");
                }
                try writeCell(writer, column.label, widths[index], column.alignment);
            }
            try writer.writeByte('\n');

            for (rows) |*row| {
                inline for (names, definitions, 0..) |name, column, index| {
                    if (index != 0) {
                        try writer.writeAll("  ");
                    }
                    try writeCell(writer, @field(row, name), widths[index], column.alignment);
                }
                try writer.writeByte('\n');
            }
        }
    };
}

pub const unit = struct {
    const Rows = Table(.{
        .name = .{ .label = "Name", .alignment = .left },
        .count = .{ .label = "Count", .alignment = .right },
    });

    test "rows share widths and preserve unicode and empty cells" {
        var output = Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();

        try Rows.write(&output.writer, &.{
            .{ .name = "éclair", .count = "12" },
            .{ .name = "", .count = "100000" },
        });

        try std.testing.expectEqualStrings(
            "Name     Count\néclair      12\n        100000\n",
            output.written(),
        );
    }

    test "empty rows render headings and long text remains intact" {
        var output = Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();

        try Rows.write(&output.writer, &.{});
        try std.testing.expectEqualStrings("Name  Count\n", output.written());
        output.clearRetainingCapacity();

        const long_text: [1024]u8 = @splat('x');
        try Rows.write(&output.writer, &.{.{ .name = &long_text, .count = "1" }});
        try std.testing.expect(std.mem.indexOf(u8, output.written(), &long_text) != null);
    }

    test "invalid cells are rejected before any output" {
        const invalid = [_][]const u8{ "line\nbreak", "tab\t", "\x1b", "\xff", "\xc2\x85" };
        for (invalid) |text| {
            var output = Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();

            try std.testing.expectError(error.InvalidText, Rows.write(&output.writer, &.{
                .{ .name = "valid", .count = "1" },
                .{ .name = text, .count = "2" },
            }));
            try std.testing.expectEqualStrings("", output.written());
        }
    }

    test "writer errors propagate" {
        var writer: Writer = .failing;
        try std.testing.expectError(error.WriteFailed, Rows.write(&writer, &.{
            .{ .name = "value", .count = "1" },
        }));
    }

    test "integer buffers hold signed and unsigned extremes" {
        inline for (.{ u8, i8, u64, i64, usize }) |T| {
            var buffer: IntegerBuffer(T) = undefined;
            inline for (.{ std.math.minInt(T), std.math.maxInt(T) }) |value| {
                _ = try std.fmt.bufPrint(&buffer, "{d}", .{@as(T, value)});
            }
        }
    }

    test "decimal buffers hold finite f64 extremes at their precision" {
        inline for (.{ 0, 3, 9 }) |precision| {
            var buffer: DecimalBuffer(precision) = undefined;
            const format = std.fmt.comptimePrint("{{d:.{d}}}", .{precision});
            for ([_]f64{ -std.math.floatMax(f64), std.math.floatMax(f64), -std.math.floatTrueMin(f64) }) |value| {
                _ = try std.fmt.bufPrint(&buffer, format, .{value});
            }
        }
    }
};
