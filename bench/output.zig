const std = @import("std");

const config = @import("config.zig");

const File = std.Io.File;
const Io = std.Io;
const OutputSpec = config.OutputSpec;
const Writer = std.Io.Writer;

pub const Output = struct {
    io: Io,
    file: File,
    owns_file: bool,
    buffer: [4096]u8,
    file_writer: File.Writer,

    pub fn init(self: *Output, io: Io, spec: OutputSpec) !void {
        const file = switch (spec) {
            .stdout => File.stdout(),
            .file => |path| try Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }),
        };

        self.io = io;
        self.file = file;
        self.owns_file = spec == .file;
        self.file_writer = file.writer(io, &self.buffer);
    }

    pub fn writer(self: *Output) *Writer {
        return &self.file_writer.interface;
    }

    pub fn flush(self: *Output) !void {
        try self.writer().flush();
    }

    pub fn deinit(self: *Output) void {
        if (self.owns_file) {
            self.file.close(self.io);
        }
        self.* = undefined;
    }
};
