const builtin = @import("builtin");

const stdx = @import("stdx");

const cpuid = stdx.arch.x86_64.cpuid;

pub const Id = enum(u32) {
    _,

    pub fn init(cpu_index: u32) Id {
        return @fromBackingInt(cpu_index);
    }

    pub fn index(self: Id) usize {
        return @backingInt(self);
    }

    pub fn jsonStringify(self: Id, json: anytype) !void {
        try json.write(self.index());
    }
};

pub const Identity = struct {
    architecture: []const u8 = @tagName(builtin.cpu.arch),
    vendor: [12]u8 = @splat(0),
    family: ?u32 = null,
    model: ?u32 = null,
    stepping: ?u32 = null,

    pub fn collect() Identity {
        var result: Identity = .{};

        if (builtin.cpu.arch == .x86_64) {
            result.vendor = cpuid.vendorString();

            if (cpuid.maxBasicLeaf() >= 1) {
                const version = cpuid.version();

                result.family = version.family;
                result.model = version.model;
                result.stepping = version.stepping;
            }
        }

        return result;
    }
};
