const std = @import("std");

const stdx = @import("stdx");

const List = stdx.collections.List;

pub const counter_count = std.enums.values(Counter).len;

pub const Counter = enum {
    cycles,
    instructions,
    branches,
    branch_misses,
    cache_references,
    cache_misses,

    pub fn name(self: Counter) []const u8 {
        return switch (self) {
            .cycles => "cycles",
            .instructions => "instructions",
            .branches => "branches",
            .branch_misses => "branch-misses",
            .cache_references => "cache-references",
            .cache_misses => "cache-misses",
        };
    }

    pub fn fromName(text: []const u8) ?Counter {
        for (std.enums.values(Counter)) |counter| {
            if (std.mem.eql(u8, text, counter.name())) {
                return counter;
            }
        }

        return null;
    }

    pub fn jsonStringify(self: Counter, json: anytype) !void {
        try json.write(self.name());
    }
};

pub const Counters = List.Static(Counter, counter_count);

pub const Counts = struct {
    values: List.Static(u64, counter_count) = .{},
    complete: bool = true,

    pub fn slice(self: *const Counts) []const u64 {
        return self.values.slice();
    }

    pub fn jsonStringify(self: Counts, json: anytype) !void {
        try json.write(.{ .values = self.slice(), .complete = self.complete });
    }
};

pub const unit = struct {
    const testing = std.testing;

    test "counter names round-trip and reject other spellings" {
        for (std.enums.values(Counter)) |counter| {
            try testing.expectEqual(@as(?Counter, counter), Counter.fromName(counter.name()));
        }

        try testing.expectEqual(@as(?Counter, null), Counter.fromName("branch_misses"));
        try testing.expectEqual(@as(?Counter, null), Counter.fromName("cycle"));
    }
};
