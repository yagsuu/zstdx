const std = @import("std");

const cache_line = @import("layout").cache.line;

pub const Options = struct {
    /// Target node size.
    /// Changes node layout and the resulting type, not observable ordering.
    node_size: usize = 256,
};

pub fn capacity(comptime node_size: usize, comptime Node: anytype) comptime_int {
    var low: usize = 8;
    var high: usize = @max(8, node_size);
    while (low < high) {
        const candidate = low + @divFloor(high - low + 1, 2);
        if (@sizeOf(Node(candidate)) <= node_size) {
            low = candidate;
        } else {
            high = candidate - 1;
        }
    }

    return low;
}

pub fn alignment(comptime node_size: usize, comptime natural: comptime_int) comptime_int {
    return if (node_size >= cache_line.size) @max(cache_line.size, natural) else natural;
}

pub fn maxHeight(comptime min_children: comptime_int) comptime_int {
    std.debug.assert(min_children >= 2);

    var levels = 2;
    var leaves: u128 = 2;

    while (leaves <= std.math.maxInt(usize)) : (levels += 1) {
        leaves *= min_children;
    }

    return levels;
}

pub const unit = struct {
    fn Candidate(comptime entries: usize) type {
        return struct {
            len: usize,
            keys: [entries]u64,
            children: [entries + 1]*anyopaque,
        };
    }

    test "capacity selects the largest fitting node or the minimum capacity" {
        inline for (.{ 0, 1, 128, 256, 512 }) |node_size| {
            const selected = capacity(node_size, Candidate);
            try std.testing.expect(selected >= 8);

            if (@sizeOf(Candidate(selected)) > node_size) {
                try std.testing.expectEqual(8, selected);
            } else {
                try std.testing.expect(@sizeOf(Candidate(selected + 1)) > node_size);
            }
        }
    }
};
