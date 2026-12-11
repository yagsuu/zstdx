const std = @import("std");

const File = std.Io.File;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = std.Io.Writer;

/// Allocation: init owns a 4096-byte buffer until deinit. Values can move; borrowed writer pointers cannot.
/// Deinit closes owned files and frees the buffer without flushing. Stdout remains borrowed.
pub const Output = struct {
    allocator: Allocator,
    io: Io,
    file: File,
    owns_file: bool,
    buffer: []u8,
    file_writer: File.Writer,

    pub const Destination = union(enum) {
        stdout,
        file: []const u8,
    };

    pub fn init(allocator: Allocator, io: Io, destination: Destination) !Output {
        const buffer = try allocator.alloc(u8, 4096);
        errdefer allocator.free(buffer);

        const file = switch (destination) {
            .stdout => File.stdout(),
            .file => |path| try Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }),
        };

        return .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .owns_file = destination == .file,
            .buffer = buffer,
            .file_writer = file.writer(io, buffer),
        };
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

        self.allocator.free(self.buffer);
        self.* = undefined;
    }
};

pub const unit = struct {
    fn borrowedOutput(allocator: Allocator) !void {
        const before = try File.stdout().stat(std.testing.io);
        {
            var output = try Output.init(allocator, std.testing.io, .stdout);
            defer output.deinit();
            try output.flush();
        }

        const after = try File.stdout().stat(std.testing.io);
        try std.testing.expectEqual(before.inode, after.inode);
    }

    test "borrowed stdout stays open and allocation failures release storage" {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, borrowedOutput, .{});
    }

    fn movedFile(allocator: Allocator) !void {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var path_buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(
            &path_buffer,
            ".zig-cache/tmp/{s}/output.txt",
            .{temporary.sub_path},
        );
        var original = try Output.init(allocator, std.testing.io, .{ .file = path });
        original.writer().writeAll("before move\n") catch |err| {
            original.deinit();
            return err;
        };

        var final = original;
        original = undefined;
        defer final.deinit();
        try final.writer().writeAll("after move\n");
        try final.flush();
        const bytes = try temporary.dir.readFileAlloc(
            std.testing.io,
            "output.txt",
            allocator,
            .limited(4096),
        );
        defer allocator.free(bytes);
        try std.testing.expectEqualStrings("before move\nafter move\n", bytes);
    }

    test "moved output flushes pending bytes and releases resources on allocation failure" {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, movedFile, .{});
    }

    test "file creation failure releases the allocated buffer" {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var path_buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/missing/output", .{temporary.sub_path});
        try std.testing.expectError(
            error.FileNotFound,
            Output.init(std.testing.allocator, std.testing.io, .{ .file = path }),
        );
    }

    test "existing output files are left unchanged" {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();

        try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "result.json", .data = "previous" });

        var path_buffer: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/result.json", .{temporary.sub_path});
        try std.testing.expectError(
            error.PathAlreadyExists,
            Output.init(std.testing.allocator, std.testing.io, .{ .file = path }),
        );

        var buffer: [16]u8 = undefined;
        const contents = try temporary.dir.readFile(std.testing.io, "result.json", &buffer);
        try std.testing.expectEqualStrings("previous", contents);
    }
};
