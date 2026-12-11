const std = @import("std");

const Writer = std.Io.Writer;

pub const Table = struct {
    headers: []const []const u8,
    cells: []const []const u8,

    pub fn write(self: Table, writer: *Writer, indent: usize) Writer.Error!void {
        std.debug.assert(self.cells.len % self.headers.len == 0);

        var widths: [16]usize = undefined;
        std.debug.assert(self.headers.len <= widths.len);

        for (self.headers, 0..) |header, column| {
            widths[column] = width(header);
        }

        for (self.cells, 0..) |cell, position| {
            const column = position % self.headers.len;
            widths[column] = @max(widths[column], width(cell));
        }

        try writeRow(writer, indent, self.headers, widths[0..self.headers.len]);

        var row: usize = 0;
        while (row < self.cells.len) : (row += self.headers.len) {
            try writeRow(writer, indent, self.cells[row..][0..self.headers.len], widths[0..self.headers.len]);
        }
    }

    fn writeRow(
        writer: *Writer,
        indent: usize,
        row: []const []const u8,
        widths: []const usize,
    ) Writer.Error!void {
        try writer.splatByteAll(' ', indent);

        for (row, widths, 0..) |cell, column_width, column| {
            const padding = column_width - width(cell);

            if (column != 0) {
                try writer.writeAll("  ");
                try writer.splatByteAll(' ', padding);
            }

            try writer.writeAll(cell);

            if (column == 0 and row.len > 1) {
                try writer.splatByteAll(' ', padding);
            }
        }

        try writer.writeByte('\n');
    }

    fn width(text: []const u8) usize {
        return std.unicode.utf8CountCodepoints(text) catch text.len;
    }
};

pub const unit = struct {
    const testing = std.testing;

    test "columns size to their widest cell and align numbers right" {
        var buffer: [256]u8 = undefined;
        var writer = Writer.fixed(&buffer);

        const table: Table = .{
            .headers = &.{ "Size", "Median ns", "µs" },
            .cells = &.{ "16", "1.250", "x", "65536", "12.500", "yy" },
        };

        try table.write(&writer, 2);
        try testing.expectEqualStrings(
            "  Size   Median ns  µs\n" ++
                "  16         1.250   x\n" ++
                "  65536     12.500  yy\n",
            writer.buffered(),
        );
    }
};
