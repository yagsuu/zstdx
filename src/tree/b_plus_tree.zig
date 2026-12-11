//! Ordered key/value storage with entries in linked leaves and separator keys in internal nodes.

const std = @import("std");

const contract = @import("meta").contract;
const tree_context = @import("context.zig");
const layout = @import("layout.zig");

const Allocator = std.mem.Allocator;
const Bounds = @import("bounds.zig").Bounds;
const Options = layout.Options;

pub fn BPlusTree(comptime K: type, comptime V: type, comptime Context: type) type {
    return BPlusTreeExt(K, V, Context, .{});
}

pub fn BPlusTreeExt(comptime K: type, comptime V: type, comptime Context: type, comptime options: Options) type {
    contract.RuntimeValue.require(K);
    tree_context.OrderContextContract(K).require(Context);

    return struct {
        const Tree = Impl(K, V, Context, options);

        pub const Unmanaged = Tree;

        pub const KeyValue = Tree.KeyValue;
        pub const Entry = Tree.Entry;
        pub const EntryMut = Tree.EntryMut;

        pub const GetOrInsertResult = Tree.GetOrInsertResult;

        pub const Bound = Tree.Bound;
        pub const Iterator = Tree.Iterator;
        pub const IteratorMut = Tree.IteratorMut;
    };
}

fn Impl(comptime K: type, comptime V: type, comptime Context: type, comptime options: Options) type {
    return struct {
        root: ?*Header = null,
        height: usize = 0,
        count: usize = 0,
        context: Context,

        const Self = @This();

        const bounds = Bounds(K, Context);

        const KeyValue = struct {
            key: K,
            value: V,
        };

        const Entry = struct {
            key: *const K,
            value: *const V,
        };

        const EntryMut = struct {
            key: *const K,
            value: *V,
        };

        const GetOrInsertResult = struct {
            found: bool,
            key: *const K,
            value: *V,
        };

        const Bound = union(enum) {
            unbounded,
            inclusive: K,
            exclusive: K,
        };

        const Iterator = struct {
            cursor: Cursor,

            pub fn next(self: *Iterator) ?Entry {
                const entry = self.cursor.next() orelse return null;
                return .{ .key = entry.key, .value = entry.value };
            }
        };

        const IteratorMut = struct {
            cursor: Cursor,

            pub fn next(self: *IteratorMut) ?EntryMut {
                return self.cursor.next();
            }
        };

        pub fn init(context: Context) Self {
            return .{ .context = context };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.clearAndFree(allocator);
            self.* = undefined;
        }

        pub fn clearAndFree(tree: *Self, allocator: Allocator) void {
            const root = tree.root orelse return;
            destroyTree(allocator, root, tree.height);

            tree.root = null;
            tree.height = 0;
            tree.count = 0;
        }

        pub fn len(self: *const Self) usize {
            return self.count;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.count == 0;
        }

        pub fn contains(self: *const Self, key: K) bool {
            return find(self, &key) != null;
        }

        pub fn get(self: *const Self, key: K) ?*const V {
            const entry = find(self, &key) orelse return null;
            return entry.value;
        }

        pub fn getMut(self: *Self, key: K) ?*V {
            const entry = find(self, &key) orelse return null;
            return entry.value;
        }

        pub fn getEntry(self: *const Self, key: K) ?Entry {
            const entry = find(self, &key) orelse return null;
            return .{ .key = entry.key, .value = entry.value };
        }

        pub fn first(self: *const Self) ?Entry {
            const entry = edge(self, .first) orelse return null;
            return .{ .key = entry.key, .value = entry.value };
        }

        pub fn last(self: *const Self) ?Entry {
            const entry = edge(self, .last) orelse return null;
            return .{ .key = entry.key, .value = entry.value };
        }

        /// Replaces an existing value and returns it. The stored key is retained and `key` is not stored.
        pub fn insert(self: *Self, allocator: Allocator, key: K, value: V) Allocator.Error!?V {
            const result = try self.getOrInsert(allocator, key);
            if (result.found) {
                const previous = result.value.*;
                result.value.* = value;
                return previous;
            }

            result.value.* = value;
            return null;
        }

        /// A new entry has an undefined value. Initialize it before reading or exposing the entry.
        /// Allocation failure leaves the tree unchanged.
        pub fn getOrInsert(
            tree: *Self,
            allocator: Allocator,
            key: K,
        ) Allocator.Error!GetOrInsertResult {
            const root = tree.root orelse return insertFirst(tree, allocator, key);

            var path: Path = undefined;
            const found = descend(tree, root, &key, &path);

            const position = path[tree.height];
            const leaf = leafOf(position.node);

            if (found) {
                const entry = leaf.entryAt(position.index);
                return .{ .found = true, .key = entry.key, .value = entry.value };
            }

            var entry: EntryMut = undefined;
            if (leaf.header.len < Leaf.capacity) {
                @branchHint(.likely);
                leaf.insert(position.index, key);
                entry = leaf.entryAt(position.index);
            } else {
                entry = try insertSplitting(tree, allocator, &path, key);
            }

            tree.count += 1;
            return .{ .found = false, .key = entry.key, .value = entry.value };
        }

        /// Frees emptied nodes with `allocator`. The tree retains no copy of the removed key.
        pub fn remove(
            tree: *Self,
            allocator: Allocator,
            key: K,
        ) ?KeyValue {
            const root = tree.root orelse return null;

            var path: Path = undefined;
            if (!descend(tree, root, &key, &path)) {
                return null;
            }

            return removeAt(tree, allocator, &path);
        }

        pub fn popFirst(self: *Self, allocator: Allocator) ?KeyValue {
            return pop(self, allocator, .first);
        }

        pub fn popLast(self: *Self, allocator: Allocator) ?KeyValue {
            return pop(self, allocator, .last);
        }

        pub fn iterator(self: *const Self) Iterator {
            return .{ .cursor = .init(self, .unbounded, .unbounded) };
        }

        pub fn iteratorMut(self: *Self) IteratorMut {
            return .{ .cursor = .init(self, .unbounded, .unbounded) };
        }

        /// Visits entries within the bounds in ascending order. Inverted bounds visit nothing.
        pub fn range(self: *const Self, lower: Bound, upper: Bound) Iterator {
            return .{ .cursor = .init(self, lower, upper) };
        }

        pub fn rangeMut(self: *Self, lower: Bound, upper: Bound) IteratorMut {
            return .{ .cursor = .init(self, lower, upper) };
        }

        /// Checks occupancy, key order, separators against subtree minimums, and leaf links.
        pub fn assertValid(tree: *const Self) void {
            const root = tree.root orelse {
                std.debug.assert(tree.count == 0 and tree.height == 0);
                return;
            };

            std.debug.assert(tree.height < max_height);
            std.debug.assert(root.len > 0);

            const total = checkTree(tree.context, root, tree.height);
            std.debug.assert(total == tree.count);
        }

        const Header = struct {
            len: usize,
        };

        const Kind = enum {
            leaf,
            inner,
        };

        const node_alignment = layout.alignment(options.node_size, @alignOf(Header));

        fn LeafType(comptime entries: usize) type {
            return struct {
                header: Header align(node_alignment),
                next: ?*Node,
                keys: [entries]K,
                values: [entries]V,

                const Node = @This();

                const capacity: usize = entries;
                const minimum: usize = entries / 2;

                fn search(node: *const Node, context: Context, key: *const K) SearchResult {
                    return bounds.find(context, &node.keys, node.header.len, key);
                }

                fn entryAt(node: *Node, index: usize) EntryMut {
                    return .{ .key = &node.keys[index], .value = &node.values[index] };
                }

                fn insert(node: *Node, index: usize, key: K) void {
                    const count = node.header.len;
                    std.debug.assert(count < capacity and index <= count);

                    std.mem.copyBackwards(K, node.keys[index + 1 .. count + 1], node.keys[index..count]);
                    std.mem.copyBackwards(V, node.values[index + 1 .. count + 1], node.values[index..count]);

                    node.keys[index] = key;
                    node.header.len += 1;
                }

                fn remove(node: *Node, index: usize) void {
                    const count = node.header.len;
                    std.debug.assert(index < count);

                    std.mem.copyForwards(K, node.keys[index .. count - 1], node.keys[index + 1 .. count]);
                    std.mem.copyForwards(V, node.values[index .. count - 1], node.values[index + 1 .. count]);

                    node.header.len -= 1;
                }

                fn split(left: *Node, right: *Node, index: usize, key: K) LeafPosition {
                    std.debug.assert(left.header.len == capacity);
                    std.debug.assert(index <= capacity);

                    const m = (capacity + 1) / 2;
                    const right_len = capacity + 1 - m;

                    right.next = left.next;
                    left.next = right;
                    right.header.len = right_len;

                    if (index < m) {
                        right.copyEntries(0, left, m - 1, right_len);

                        left.header.len = m - 1;
                        left.insert(index, key);

                        return .{ .leaf = left, .index = index };
                    }

                    const before = index - m;

                    right.copyEntries(0, left, m, before);
                    right.keys[before] = key;
                    right.copyEntries(before + 1, left, index, capacity - index);

                    left.header.len = m;
                    return .{ .leaf = right, .index = before };
                }

                fn copyEntries(
                    target: *Node,
                    target_index: usize,
                    source: *const Node,
                    source_index: usize,
                    count: usize,
                ) void {
                    @memcpy(target.keys[target_index..][0..count], source.keys[source_index..][0..count]);
                    @memcpy(target.values[target_index..][0..count], source.values[source_index..][0..count]);
                }
            };
        }

        /// Each separator equals the minimum key of the subtree after it, so every separator is a live key.
        fn InnerType(comptime entries: usize) type {
            return struct {
                header: Header align(node_alignment),
                keys: [entries]K,
                children: [entries + 1]*Header,

                const Node = @This();

                const capacity: usize = entries;
                const minimum: usize = (entries - 1) / 2;

                fn childIndex(node: *const Node, context: Context, key: *const K) usize {
                    return bounds.upper(context, &node.keys, node.header.len, key);
                }

                fn insert(
                    node: *Node,
                    index: usize,
                    separator: K,
                    right: *Header,
                ) void {
                    const count = node.header.len;
                    std.debug.assert(count < capacity and index <= count);

                    std.mem.copyBackwards(K, node.keys[index + 1 .. count + 1], node.keys[index..count]);
                    std.mem.copyBackwards(
                        *Header,
                        node.children[index + 2 .. count + 2],
                        node.children[index + 1 .. count + 1],
                    );

                    node.keys[index] = separator;
                    node.children[index + 1] = right;
                    node.header.len += 1;
                }

                fn split(
                    left: *Node,
                    right: *Node,
                    index: usize,
                    separator: K,
                    right_child: *Header,
                ) K {
                    std.debug.assert(left.header.len == capacity);
                    std.debug.assert(index <= capacity);

                    const m = (capacity + 1) / 2;
                    const end = capacity;
                    const right_len = end - m;

                    var median: K = undefined;
                    if (index < m) {
                        median = left.keys[m - 1];

                        @memcpy(right.keys[0..right_len], left.keys[m..end]);
                        std.mem.copyBackwards(K, left.keys[index + 1 .. m], left.keys[index .. m - 1]);

                        left.keys[index] = separator;
                    } else if (index == m) {
                        median = separator;

                        @memcpy(right.keys[0..right_len], left.keys[m..end]);
                    } else {
                        const before = index - m - 1;

                        median = left.keys[m];

                        @memcpy(right.keys[0..before], left.keys[m + 1 .. index]);
                        right.keys[before] = separator;
                        @memcpy(right.keys[before + 1 .. right_len], left.keys[index..end]);
                    }

                    left.splitChildren(right, index, right_child);

                    left.header.len = m;
                    right.header.len = right_len;

                    return median;
                }

                fn splitChildren(
                    left: *Node,
                    right: *Node,
                    index: usize,
                    inserted: *Header,
                ) void {
                    const m = (capacity + 1) / 2;
                    const end = capacity + 1;
                    const right_children = capacity - m + 1;

                    if (index < m) {
                        @memcpy(right.children[0..right_children], left.children[m..end]);

                        std.mem.copyBackwards(
                            *Header,
                            left.children[index + 2 .. m + 1],
                            left.children[index + 1 .. m],
                        );

                        left.children[index + 1] = inserted;
                        return;
                    }

                    if (index == m) {
                        right.children[0] = inserted;
                        @memcpy(right.children[1..right_children], left.children[m + 1 .. end]);
                        return;
                    }

                    const before = index - m;

                    @memcpy(right.children[0..before], left.children[m + 1 .. index + 1]);
                    right.children[before] = inserted;
                    @memcpy(right.children[before + 1 .. right_children], left.children[index + 1 .. end]);
                }

                fn initRoot(
                    root: *Node,
                    left: *Header,
                    separator: K,
                    right: *Header,
                ) void {
                    std.debug.assert(root.header.len == 0);
                    std.debug.assert(left != right);

                    root.keys[0] = separator;
                    root.children[0] = left;
                    root.children[1] = right;
                    root.header.len = 1;
                }

                fn remove(node: *Node, index: usize) void {
                    const count = node.header.len;
                    std.debug.assert(index < count);

                    std.mem.copyForwards(K, node.keys[index .. count - 1], node.keys[index + 1 .. count]);
                    std.mem.copyForwards(
                        *Header,
                        node.children[index + 1 .. count],
                        node.children[index + 2 .. count + 1],
                    );

                    node.header.len -= 1;
                }

                fn borrowFromLeft(parent: *Node, comptime child_kind: Kind, index: usize) void {
                    if (child_kind == .leaf) {
                        const left = leafOf(parent.children[index - 1]);
                        const node = leafOf(parent.children[index]);
                        const last_index = left.header.len - 1;

                        node.insert(0, left.keys[last_index]);
                        node.values[0] = left.values[last_index];
                        left.header.len -= 1;

                        parent.keys[index - 1] = node.keys[0];
                        return;
                    }

                    const left = innerOf(parent.children[index - 1]);
                    const node = innerOf(parent.children[index]);
                    const count = node.header.len;
                    const last_index = left.header.len - 1;

                    std.mem.copyBackwards(K, node.keys[1 .. count + 1], node.keys[0..count]);
                    std.mem.copyBackwards(
                        *Header,
                        node.children[1 .. count + 2],
                        node.children[0 .. count + 1],
                    );

                    node.keys[0] = parent.keys[index - 1];
                    node.children[0] = left.children[last_index + 1];
                    node.header.len += 1;

                    parent.keys[index - 1] = left.keys[last_index];
                    left.header.len -= 1;
                }

                fn borrowFromRight(parent: *Node, comptime child_kind: Kind, index: usize) void {
                    if (child_kind == .leaf) {
                        const node = leafOf(parent.children[index]);
                        const right = leafOf(parent.children[index + 1]);
                        const end = node.header.len;

                        node.insert(end, right.keys[0]);
                        node.values[end] = right.values[0];
                        right.remove(0);

                        parent.keys[index] = right.keys[0];
                        return;
                    }

                    const node = innerOf(parent.children[index]);
                    const right = innerOf(parent.children[index + 1]);
                    const count = node.header.len;
                    const right_len = right.header.len;

                    node.keys[count] = parent.keys[index];
                    node.children[count + 1] = right.children[0];
                    node.header.len += 1;

                    parent.keys[index] = right.keys[0];

                    std.mem.copyForwards(K, right.keys[0 .. right_len - 1], right.keys[1..right_len]);
                    std.mem.copyForwards(
                        *Header,
                        right.children[0..right_len],
                        right.children[1 .. right_len + 1],
                    );

                    right.header.len -= 1;
                }

                fn mergeChildren(parent: *Node, comptime child_kind: Kind, separator: usize) *Header {
                    const detached = parent.children[separator + 1];

                    if (child_kind == .leaf) {
                        const left = leafOf(parent.children[separator]);
                        const right = leafOf(detached);

                        std.debug.assert(left.header.len + right.header.len <= Leaf.capacity);
                        std.debug.assert(left.next == right);

                        left.copyEntries(left.header.len, right, 0, right.header.len);
                        left.header.len += right.header.len;
                        left.next = right.next;
                    } else {
                        const left = innerOf(parent.children[separator]);
                        const right = innerOf(detached);
                        const offset = left.header.len + 1;
                        const right_len = right.header.len;

                        std.debug.assert(offset + right_len <= capacity);

                        left.keys[left.header.len] = parent.keys[separator];
                        @memcpy(left.keys[offset..][0..right_len], right.keys[0..right_len]);
                        @memcpy(left.children[offset..][0 .. right_len + 1], right.children[0 .. right_len + 1]);

                        left.header.len += right_len + 1;
                    }

                    parent.remove(separator);
                    return detached;
                }
            };
        }

        const Leaf = LeafType(layout.capacity(options.node_size, LeafType));
        const Inner = InnerType(layout.capacity(options.node_size, InnerType));

        const max_height = layout.maxHeight(Inner.minimum + 1);

        const Position = struct {
            node: *Header,
            index: usize,
        };

        const LeafPosition = struct {
            leaf: *Leaf,
            index: usize,
        };

        const Path = [max_height]Position;

        const SearchResult = bounds.Position;

        const Edge = enum {
            first,
            last,
        };

        const SplitReservation = struct {
            first_level: usize,
            leaf: *Leaf,
            inners: [max_height]*Inner = undefined,
            root: ?*Inner = null,

            fn init(
                tree: *const Self,
                allocator: Allocator,
                path: *const Path,
            ) Allocator.Error!SplitReservation {
                std.debug.assert(path[tree.height].node.len == Leaf.capacity);

                var first_level = tree.height;
                while (first_level > 0 and path[first_level - 1].node.len == Inner.capacity) {
                    first_level -= 1;
                }

                var spare: SplitReservation = .{ .first_level = first_level, .leaf = try create(allocator, Leaf) };
                errdefer allocator.destroy(spare.leaf);

                var allocated = first_level;
                errdefer {
                    for (spare.inners[first_level..allocated]) |inner| {
                        allocator.destroy(inner);
                    }
                }

                while (allocated < tree.height) : (allocated += 1) {
                    spare.inners[allocated] = try create(allocator, Inner);
                }

                if (first_level == 0) {
                    std.debug.assert(tree.height + 2 <= max_height);
                    spare.root = try create(allocator, Inner);
                }

                return spare;
            }
        };

        fn edge(tree: *const Self, comptime side: Edge) ?EntryMut {
            var node = tree.root orelse return null;

            for (0..tree.height) |_| {
                node = innerOf(node).children[if (side == .first) 0 else node.len];
            }

            const leaf = leafOf(node);
            std.debug.assert(leaf.header.len > 0);

            return leaf.entryAt(if (side == .first) 0 else leaf.header.len - 1);
        }

        inline fn find(tree: *const Self, key: *const K) ?EntryMut {
            var node = tree.root orelse return null;

            for (0..tree.height) |_| {
                const inner = innerOf(node);
                node = inner.children[inner.childIndex(tree.context, key)];
            }

            const leaf = leafOf(node);

            const result = leaf.search(tree.context, key);
            return if (result.found) leaf.entryAt(result.index) else null;
        }

        /// Records the child index taken at each level and the leaf position. Returns whether `key` is present.
        fn descend(
            tree: *const Self,
            root: *Header,
            key: *const K,
            path: *Path,
        ) bool {
            var node = root;

            for (0..tree.height) |level| {
                const inner = innerOf(node);
                const index = inner.childIndex(tree.context, key);

                path[level] = .{ .node = node, .index = index };
                node = inner.children[index];
            }

            const result = leafOf(node).search(tree.context, key);
            std.debug.assert(result.index <= node.len);

            path[tree.height] = .{ .node = node, .index = result.index };
            return result.found;
        }

        fn insertFirst(
            tree: *Self,
            allocator: Allocator,
            key: K,
        ) Allocator.Error!GetOrInsertResult {
            std.debug.assert(tree.root == null);
            std.debug.assert(tree.count == 0);

            const leaf = try create(allocator, Leaf);

            leaf.keys[0] = key;
            leaf.header.len = 1;

            tree.root = &leaf.header;
            tree.height = 0;
            tree.count = 1;

            return .{ .found = false, .key = &leaf.keys[0], .value = &leaf.values[0] };
        }

        /// Inserts `key` with an undefined value. Split separators are copies of live leaf minimums.
        fn insertSplitting(
            tree: *Self,
            allocator: Allocator,
            path: *const Path,
            key: K,
        ) Allocator.Error!EntryMut {
            const spare = try SplitReservation.init(tree, allocator, path);

            const position = path[tree.height];
            const placed = leafOf(position.node).split(spare.leaf, position.index, key);

            var separator = spare.leaf.keys[0];
            var right_child: *Header = &spare.leaf.header;

            var level = tree.height;
            while (level > spare.first_level) {
                level -= 1;

                const sibling = spare.inners[level];

                separator = innerOf(path[level].node).split(sibling, path[level].index, separator, right_child);
                right_child = &sibling.header;
            }

            if (level > 0) {
                const parent = path[level - 1];

                innerOf(parent.node).insert(parent.index, separator, right_child);
                return placed.leaf.entryAt(placed.index);
            }

            const root = spare.root.?;
            root.initRoot(path[0].node, separator, right_child);

            tree.root = &root.header;
            tree.height += 1;

            return placed.leaf.entryAt(placed.index);
        }

        fn pop(tree: *Self, allocator: Allocator, comptime side: Edge) ?KeyValue {
            var node = tree.root orelse return null;

            var path: Path = undefined;
            for (0..tree.height) |level| {
                const index: usize = if (side == .first) 0 else node.len;

                path[level] = .{ .node = node, .index = index };
                node = innerOf(node).children[index];
            }

            const index: usize = if (side == .first) 0 else node.len - 1;

            path[tree.height] = .{ .node = node, .index = index };
            return removeAt(tree, allocator, &path);
        }

        fn removeAt(
            tree: *Self,
            allocator: Allocator,
            path: *const Path,
        ) KeyValue {
            const position = path[tree.height];
            const leaf = leafOf(position.node);
            const removed: KeyValue = .{ .key = leaf.keys[position.index], .value = leaf.values[position.index] };

            leaf.remove(position.index);
            tree.count -= 1;

            const count = leaf.header.len;

            // The removed leaf minimum can be one ancestor separator. Replace it with the new minimum.
            if (position.index == 0 and count > 0) {
                replaceSeparator(tree, path, &removed.key, leaf.keys[0]);
            }

            if (count < Leaf.minimum and (tree.height > 0 or count == 0)) {
                rebalance(tree, allocator, path);
            }

            return removed;
        }

        /// The separator equal to a leaf minimum sits at the deepest level the path enters through a nonzero child.
        fn replaceSeparator(
            tree: *const Self,
            path: *const Path,
            removed: *const K,
            minimum: K,
        ) void {
            var level = tree.height;
            while (level > 0) {
                level -= 1;

                const index = path[level].index;
                if (index > 0) {
                    const inner = innerOf(path[level].node);
                    std.debug.assert(tree.context.compare(&inner.keys[index - 1], removed) == .eq);

                    inner.keys[index - 1] = minimum;
                    return;
                }
            }
        }

        fn rebalance(tree: *Self, allocator: Allocator, path: *const Path) void {
            if (tree.height > 0 and !repair(allocator, path[tree.height - 1], .leaf)) {
                var level = tree.height - 1;
                while (level > 0 and path[level].node.len < Inner.minimum) : (level -= 1) {
                    if (repair(allocator, path[level - 1], .inner)) {
                        break;
                    }
                }
            }

            shrinkRoot(tree, allocator);
        }

        fn repair(allocator: Allocator, parent_position: Position, comptime kind: Kind) bool {
            const Child = if (kind == .leaf) Leaf else Inner;

            const parent = innerOf(parent_position.node);
            const index = parent_position.index;

            if (index > 0 and parent.children[index - 1].len > Child.minimum) {
                parent.borrowFromLeft(kind, index);
                return true;
            }

            if (index < parent.header.len and parent.children[index + 1].len > Child.minimum) {
                parent.borrowFromRight(kind, index);
                return true;
            }

            const detached = parent.mergeChildren(kind, if (index > 0) index - 1 else index);
            allocator.destroy(@as(*Child, @alignCast(@fieldParentPtr("header", detached))));

            return false;
        }

        fn shrinkRoot(tree: *Self, allocator: Allocator) void {
            const root = tree.root.?;
            if (root.len > 0) {
                return;
            }

            if (tree.height == 0) {
                std.debug.assert(tree.count == 0);

                allocator.destroy(leafOf(root));
                tree.root = null;
                return;
            }

            tree.root = innerOf(root).children[0];
            tree.height -= 1;

            allocator.destroy(innerOf(root));
        }

        const Cursor = struct {
            leaf: *Leaf,
            index: usize,
            end: usize,
            following: ?*Leaf,
            upper: Bound,
            context: Context,

            fn init(tree: *const Self, lower: Bound, upper: Bound) Cursor {
                var cursor: Cursor = .{
                    .leaf = undefined,
                    .index = 0,
                    .end = 0,
                    .following = null,
                    .upper = upper,
                    .context = tree.context,
                };

                var node = tree.root orelse return cursor;
                for (0..tree.height) |_| {
                    const inner = innerOf(node);
                    const index = switch (lower) {
                        .unbounded => 0,
                        .inclusive, .exclusive => |*key| inner.childIndex(tree.context, key),
                    };

                    node = inner.children[index];
                }

                const leaf = leafOf(node);
                const index = switch (lower) {
                    .unbounded => 0,
                    .inclusive => |*key| bounds.lower(tree.context, &leaf.keys, leaf.header.len, key),
                    .exclusive => |*key| bounds.upper(tree.context, &leaf.keys, leaf.header.len, key),
                };

                _ = cursor.load(leaf, index);
                return cursor;
            }

            inline fn next(self: *Cursor) ?EntryMut {
                if (self.index == self.end) {
                    @branchHint(.unlikely);
                    if (!self.refill()) {
                        return null;
                    }
                }

                const index = self.index;
                self.index = index + 1;

                return self.leaf.entryAt(index);
            }

            inline fn refill(self: *Cursor) bool {
                const leaf = self.following orelse return false;
                return self.load(leaf, 0);
            }

            fn load(self: *Cursor, leaf: *Leaf, index: usize) bool {
                const end = leaf.header.len;

                self.leaf = leaf;
                self.index = index;
                self.end = end;
                self.following = leaf.next;

                if (leaf.next) |following| {
                    @prefetch(following, .{});
                }

                if (index == end) {
                    return false;
                }

                switch (self.upper) {
                    .unbounded => return true,
                    .inclusive => |*bound| {
                        if (self.context.compare(&leaf.keys[end - 1], bound) != .gt) {
                            return true;
                        }

                        self.end = @max(index, bounds.upper(self.context, &leaf.keys, end, bound));
                    },
                    .exclusive => |*bound| {
                        if (self.context.compare(&leaf.keys[end - 1], bound) == .lt) {
                            return true;
                        }

                        self.end = @max(index, bounds.lower(self.context, &leaf.keys, end, bound));
                    },
                }

                self.following = null;
                return index < self.end;
            }
        };

        /// Frees every node after its children, using a path bounded by the maximum height.
        fn destroyTree(allocator: Allocator, root: *Header, height: usize) void {
            std.debug.assert(height < max_height);

            var frames: Path = undefined;
            var depth: usize = 0;

            frames[0] = .{ .node = root, .index = 0 };

            while (true) {
                const position = &frames[depth];
                if (depth < height and position.index <= position.node.len) {
                    const next = innerOf(position.node).children[position.index];

                    position.index += 1;
                    depth += 1;

                    frames[depth] = .{ .node = next, .index = 0 };
                    continue;
                }

                if (depth == height) {
                    allocator.destroy(leafOf(position.node));
                } else {
                    allocator.destroy(innerOf(position.node));
                }

                if (depth == 0) {
                    return;
                }

                depth -= 1;
            }
        }

        /// Visits nodes depth-first, checks every node, and returns the entry count.
        fn checkTree(context: Context, root: *Header, height: usize) usize {
            std.debug.assert(height < max_height);

            var frames: Path = undefined;
            var depth: usize = 0;
            var chain: ?*Leaf = leftmostLeaf(root, height);
            var previous: ?*const K = null;
            var total: usize = 0;

            frames[0] = .{ .node = root, .index = 0 };

            while (true) {
                const position = &frames[depth];
                if (depth == height) {
                    const leaf = leafOf(position.node);
                    std.debug.assert(chain == leaf);

                    previous = checkLeaf(context, leaf, previous);
                    chain = leaf.next;
                    total += leaf.header.len;
                } else if (position.index <= position.node.len) {
                    if (position.index == 0) {
                        checkInner(context, innerOf(position.node), height - depth - 1);
                    }

                    const next = innerOf(position.node).children[position.index];
                    std.debug.assert(next.len >= if (depth + 1 == height) Leaf.minimum else Inner.minimum);

                    position.index += 1;
                    depth += 1;

                    frames[depth] = .{ .node = next, .index = 0 };
                    continue;
                }

                if (depth == 0) {
                    std.debug.assert(chain == null);
                    return total;
                }

                depth -= 1;
            }
        }

        fn checkLeaf(
            context: Context,
            leaf: *const Leaf,
            previous: ?*const K,
        ) ?*const K {
            std.debug.assert(leaf.header.len > 0 and leaf.header.len <= Leaf.capacity);

            var previous_key = previous;
            for (leaf.keys[0..leaf.header.len]) |*key| {
                if (previous_key) |prior| {
                    std.debug.assert(context.compare(prior, key) == .lt);
                }

                previous_key = key;
            }

            return previous_key;
        }

        /// Each separator must equal the minimum of the subtree after it. `child_levels` counts levels below.
        fn checkInner(context: Context, inner: *Inner, child_levels: usize) void {
            std.debug.assert(inner.header.len > 0 and inner.header.len <= Inner.capacity);

            for (inner.keys[0..inner.header.len], 0..) |*separator, index| {
                const minimum = &leftmostLeaf(inner.children[index + 1], child_levels).keys[0];
                std.debug.assert(context.compare(separator, minimum) == .eq);
            }
        }

        fn leftmostLeaf(root: *Header, levels: usize) *Leaf {
            var node = root;

            for (0..levels) |_| {
                node = innerOf(node).children[0];
            }

            return leafOf(node);
        }

        fn create(allocator: Allocator, comptime Node: type) Allocator.Error!*Node {
            const node = try allocator.create(Node);
            node.header.len = 0;

            if (Node == Leaf) {
                node.next = null;
            }

            return node;
        }

        /// Headers are allocated inside `Leaf` or `Inner`, so the parent pointer has its alignment.
        fn leafOf(header: *Header) *Leaf {
            return @alignCast(@fieldParentPtr("header", header));
        }

        fn innerOf(header: *Header) *Inner {
            return @alignCast(@fieldParentPtr("header", header));
        }
    };
}

pub const unit = struct {
    const testing = std.testing;
    const Order = std.math.Order;

    const Small = BPlusTreeExt(u32, u32, tree_context.AutoContext(u32), .{ .node_size = 8 });
    const Strings = BPlusTreeExt([]const u8, u32, tree_context.StringContext, .{ .node_size = 8 });
    const Set = BPlusTreeExt(u32, void, tree_context.AutoContext(u32), .{ .node_size = 8 });

    const AlignedKey = struct {
        value: u32 align(64),
    };

    const AlignedContext = struct {
        pub fn compare(_: AlignedContext, lhs: *const AlignedKey, rhs: *const AlignedKey) Order {
            return std.math.order(lhs.value, rhs.value);
        }
    };

    const Aligned = BPlusTree(AlignedKey, u8, AlignedContext);

    const Model = struct {
        entries: std.ArrayList(Small.KeyValue) = .empty,

        fn position(self: *const Model, key: u32) struct {
            index: usize,
            found: bool,
        } {
            for (self.entries.items, 0..) |entry, index| {
                if (entry.key >= key) {
                    return .{ .index = index, .found = entry.key == key };
                }
            }

            return .{ .index = self.entries.items.len, .found = false };
        }

        fn insert(self: *Model, allocator: Allocator, key: u32, value: u32) !?u32 {
            const at = self.position(key);
            if (at.found) {
                const previous = self.entries.items[at.index].value;
                self.entries.items[at.index].value = value;
                return previous;
            }

            try self.entries.insert(allocator, at.index, .{ .key = key, .value = value });
            return null;
        }

        fn remove(self: *Model, key: u32) ?Small.KeyValue {
            const at = self.position(key);
            if (!at.found) {
                return null;
            }

            return self.entries.orderedRemove(at.index);
        }
    };

    fn expectMatches(tree: *const Small.Unmanaged, model: *const Model) !void {
        tree.assertValid();
        try testing.expectEqual(model.entries.items.len, tree.len());

        var iterator = tree.iterator();
        for (model.entries.items) |expected| {
            const entry = iterator.next().?;
            try testing.expectEqual(expected.key, entry.key.*);
            try testing.expectEqual(expected.value, entry.value.*);
        }

        try testing.expect(iterator.next() == null);
    }

    fn expectRange(tree: *const Small.Unmanaged, lower: Small.Bound, upper: Small.Bound, expected: []const u32) !void {
        var iterator = tree.range(lower, upper);
        for (expected) |key| {
            try testing.expectEqual(key, iterator.next().?.key.*);
        }

        try testing.expect(iterator.next() == null);
    }

    fn fillWithFailures(allocator: Allocator) !void {
        var tree = Small.Unmanaged.init(.{});
        defer tree.deinit(allocator);

        var model: Model = .{};
        defer model.entries.deinit(testing.allocator);

        for (0..300) |step| {
            const key: u32 = @intCast((step * 37) % 300);
            const inserted = tree.insert(allocator, key, key + 1) catch |err| {
                try expectMatches(&tree, &model);
                return err;
            };

            try testing.expectEqual(try model.insert(testing.allocator, key, key + 1), inserted);
        }

        try expectMatches(&tree, &model);
    }

    test "leaf siblings borrow in both directions and merge without losing linked entries" {
        const Tree = BPlusTreeExt(u32, u32, tree_context.AutoContext(u32), .{ .node_size = 256 }).Unmanaged;

        var left: Tree.Leaf = undefined;
        var right: Tree.Leaf = undefined;
        var tail: Tree.Leaf = undefined;
        var parent: Tree.Inner = undefined;

        left.header.len = 2;
        left.keys[0..2].* = .{ 10, 20 };
        left.values[0..2].* = .{ 100, 200 };
        left.next = &right;

        right.header.len = 1;
        right.keys[0] = 30;
        right.values[0] = 300;
        right.next = &tail;

        parent.header.len = 1;
        parent.keys[0] = 30;
        parent.children[0] = &left.header;
        parent.children[1] = &right.header;

        parent.borrowFromLeft(.leaf, 1);
        try testing.expectEqualSlices(u32, &.{ 20, 30 }, right.keys[0..right.header.len]);
        try testing.expectEqualSlices(u32, &.{ 200, 300 }, right.values[0..right.header.len]);
        try testing.expectEqual(@as(u32, 20), parent.keys[0]);

        parent.borrowFromRight(.leaf, 0);
        try testing.expectEqualSlices(u32, &.{ 10, 20 }, left.keys[0..left.header.len]);
        try testing.expectEqualSlices(u32, &.{ 100, 200 }, left.values[0..left.header.len]);
        try testing.expectEqual(@as(u32, 30), parent.keys[0]);

        try testing.expect(parent.mergeChildren(.leaf, 0) == &right.header);
        try testing.expectEqualSlices(u32, &.{ 10, 20, 30 }, left.keys[0..left.header.len]);
        try testing.expectEqualSlices(u32, &.{ 100, 200, 300 }, left.values[0..left.header.len]);
        try testing.expect(left.next == &tail);
        try testing.expectEqual(@as(usize, 0), parent.header.len);
        try testing.expect(parent.children[0] == &left.header);
    }

    test "inner siblings rotate both directions and merge separator and child pointers" {
        const Tree = BPlusTreeExt(u32, u32, tree_context.AutoContext(u32), .{ .node_size = 256 }).Unmanaged;

        var children: [5]Tree.Header = @splat(.{ .len = 0 });
        var left: Tree.Inner = undefined;
        var right: Tree.Inner = undefined;
        var parent: Tree.Inner = undefined;

        left.header.len = 2;
        left.keys[0..2].* = .{ 10, 20 };
        left.children[0..3].* = .{ &children[0], &children[1], &children[2] };

        right.header.len = 1;
        right.keys[0] = 40;
        right.children[0..2].* = .{ &children[3], &children[4] };

        parent.header.len = 1;
        parent.keys[0] = 30;
        parent.children[0] = &left.header;
        parent.children[1] = &right.header;

        parent.borrowFromLeft(.inner, 1);
        try testing.expectEqualSlices(u32, &.{ 30, 40 }, right.keys[0..right.header.len]);
        try testing.expectEqual(@as(u32, 20), parent.keys[0]);
        try testing.expectEqualSlices(
            *Tree.Header,
            &.{ &children[2], &children[3], &children[4] },
            right.children[0 .. right.header.len + 1],
        );

        parent.borrowFromRight(.inner, 0);
        try testing.expectEqualSlices(u32, &.{ 10, 20 }, left.keys[0..left.header.len]);
        try testing.expectEqual(@as(u32, 30), parent.keys[0]);
        try testing.expectEqualSlices(
            *Tree.Header,
            &.{ &children[0], &children[1], &children[2] },
            left.children[0 .. left.header.len + 1],
        );

        try testing.expect(parent.mergeChildren(.inner, 0) == &right.header);
        try testing.expectEqualSlices(u32, &.{ 10, 20, 30, 40 }, left.keys[0..left.header.len]);
        try testing.expectEqualSlices(
            *Tree.Header,
            &.{ &children[0], &children[1], &children[2], &children[3], &children[4] },
            left.children[0 .. left.header.len + 1],
        );
        try testing.expectEqual(@as(usize, 0), parent.header.len);
        try testing.expect(parent.children[0] == &left.header);
    }

    test "leaf underflow merges siblings and collapses the root" {
        const Tree = Small.Unmanaged;
        const allocator = testing.allocator;

        var tree = Tree.init(.{});
        const surviving_leaf = allocated: {
            const left = try Tree.create(allocator, Tree.Leaf);
            errdefer allocator.destroy(left);

            const right = try Tree.create(allocator, Tree.Leaf);
            errdefer allocator.destroy(right);

            const root = try Tree.create(allocator, Tree.Inner);
            root.initRoot(&left.header, @intCast(Tree.Leaf.minimum), &right.header);

            left.header.len = Tree.Leaf.minimum;
            right.header.len = Tree.Leaf.minimum;
            left.next = right;

            for (0..Tree.Leaf.minimum) |index| {
                left.keys[index] = @intCast(index);
                left.values[index] = @intCast(index + 100);
                right.keys[index] = @intCast(index + Tree.Leaf.minimum);
                right.values[index] = @intCast(index + Tree.Leaf.minimum + 100);
            }

            tree.root = &root.header;
            tree.height = 1;
            tree.count = Tree.Leaf.minimum * 2;

            break :allocated left;
        };
        defer tree.deinit(allocator);

        tree.assertValid();
        try testing.expectEqual(@as(u32, 100), tree.remove(allocator, 0).?.value);
        try testing.expectEqual(@as(usize, 0), tree.height);
        try testing.expect(tree.root == &surviving_leaf.header);
        tree.assertValid();

        var iterator = tree.iterator();
        for (1..Tree.Leaf.minimum * 2) |key| {
            const entry = iterator.next().?;
            try testing.expectEqual(@as(u32, @intCast(key)), entry.key.*);
            try testing.expectEqual(@as(u32, @intCast(key + 100)), entry.value.*);
        }

        try testing.expect(iterator.next() == null);
    }

    test "random operations match a sorted model across splits and merges" {
        var tree = Small.Unmanaged.init(.{});
        defer tree.deinit(testing.allocator);

        var model: Model = .{};
        defer model.entries.deinit(testing.allocator);

        var prng = std.Random.DefaultPrng.init(0x5eed);
        const random = prng.random();

        for (0..6000) |step| {
            const key = random.uintLessThan(u32, 700);
            switch (random.uintLessThan(u8, 10)) {
                0...5 => {
                    const value: u32 = @intCast(step);
                    const expected = try model.insert(testing.allocator, key, value);
                    try testing.expectEqual(expected, try tree.insert(testing.allocator, key, value));
                },
                6...8 => try testing.expectEqual(model.remove(key), tree.remove(testing.allocator, key)),
                else => {
                    const expected = if (model.entries.items.len == 0) null else model.entries.orderedRemove(0);
                    try testing.expectEqual(expected, tree.popFirst(testing.allocator));
                },
            }

            if (step % 97 == 0) {
                try expectMatches(&tree, &model);
            }
        }

        try expectMatches(&tree, &model);
        try testing.expect(tree.height >= 2);

        while (model.entries.pop()) |expected| {
            try testing.expectEqual(expected, tree.popLast(testing.allocator).?);
        }

        try expectMatches(&tree, &model);
        try testing.expect(tree.root == null);
    }

    test "allocation failure during insertion leaves the tree unchanged" {
        try testing.checkAllAllocationFailures(testing.allocator, fillWithFailures, .{});
    }

    test "replacement returns the previous value and retains the stored key" {
        var tree = Strings.Unmanaged.init(.{});
        defer tree.deinit(testing.allocator);

        const stored: []const u8 = "alpha";
        const lookup = "alpha".*;

        try testing.expectEqual(@as(?u32, null), try tree.insert(testing.allocator, stored, 1));
        try testing.expectEqual(@as(?u32, 1), try tree.insert(testing.allocator, &lookup, 2));

        const entry = tree.getEntry(&lookup).?;
        try testing.expectEqual(stored.ptr, entry.key.ptr);
        try testing.expectEqual(@as(u32, 2), entry.value.*);

        const existing = try tree.getOrInsert(testing.allocator, &lookup);
        try testing.expect(existing.found);
        try testing.expectEqual(stored.ptr, existing.key.ptr);
        try testing.expectEqual(@as(usize, 1), tree.len());
    }

    test "removed owned keys can be overwritten and freed immediately" {
        var tree = Strings.Unmanaged.init(.{});
        defer tree.deinit(testing.allocator);

        var owned: [400][]u8 = undefined;
        for (&owned, 0..) |*name, index| {
            name.* = try std.fmt.allocPrint(testing.allocator, "key-{d:0>4}", .{index});
            _ = try tree.insert(testing.allocator, name.*, @intCast(index));
        }

        tree.assertValid();
        for (0..owned.len) |step| {
            const index = (step * 151) % owned.len;
            const removed = tree.remove(testing.allocator, owned[index]).?;
            try testing.expectEqual(owned[index].ptr, removed.key.ptr);

            // A separator still referring to these bytes would fail the separator check below.
            @memset(owned[index], '#');
            testing.allocator.free(owned[index]);

            tree.assertValid();
        }

        try testing.expect(tree.isEmpty());
    }

    test "ranges honor inclusive, exclusive, unbounded, empty, and inverted bounds" {
        var tree = Small.Unmanaged.init(.{});
        defer tree.deinit(testing.allocator);

        for (0..60) |index| {
            _ = try tree.insert(testing.allocator, @intCast(index * 2), 0);
        }

        try expectRange(&tree, .{ .inclusive = 10 }, .{ .inclusive = 16 }, &.{ 10, 12, 14, 16 });
        try expectRange(&tree, .{ .exclusive = 10 }, .{ .exclusive = 16 }, &.{ 12, 14 });
        try expectRange(&tree, .{ .inclusive = 11 }, .{ .exclusive = 15 }, &.{ 12, 14 });
        try expectRange(&tree, .unbounded, .{ .exclusive = 4 }, &.{ 0, 2 });
        try expectRange(&tree, .{ .exclusive = 114 }, .unbounded, &.{ 116, 118 });
        try expectRange(&tree, .{ .inclusive = 13 }, .{ .exclusive = 14 }, &.{});
        try expectRange(&tree, .{ .inclusive = 30 }, .{ .inclusive = 20 }, &.{});
        try expectRange(&tree, .{ .exclusive = 118 }, .unbounded, &.{});

        var count: usize = 0;
        var all = tree.range(.unbounded, .unbounded);
        while (all.next()) |_| {
            count += 1;
        }

        try testing.expectEqual(@as(usize, 60), count);
    }

    test "ranges starting at every leaf boundary reach the end" {
        var tree = Small.Unmanaged.init(.{});
        defer tree.deinit(testing.allocator);

        for (0..200) |index| {
            _ = try tree.insert(testing.allocator, @intCast(index), 0);
        }

        for (0..201) |start| {
            var remaining: usize = 0;
            var iterator = tree.range(.{ .inclusive = @intCast(start) }, .unbounded);
            while (iterator.next()) |_| {
                remaining += 1;
            }

            try testing.expectEqual(200 - start, remaining);
        }
    }

    fn selects(key: u32, lower: Small.Bound, upper: Small.Bound) bool {
        const above = switch (lower) {
            .unbounded => true,
            .inclusive => |bound| key >= bound,
            .exclusive => |bound| key > bound,
        };

        const below = switch (upper) {
            .unbounded => true,
            .inclusive => |bound| key <= bound,
            .exclusive => |bound| key < bound,
        };

        return above and below;
    }

    test "every bound pair visits exactly the keys a filtered model selects" {
        var tree = Small.Unmanaged.init(.{});
        defer tree.deinit(testing.allocator);

        for (0..60) |index| {
            _ = try tree.insert(testing.allocator, @intCast(index * 2), @intCast(index));
        }

        try testing.expect(tree.height >= 2);

        var limits: [2 * 122 + 1]Small.Bound = undefined;
        limits[0] = .unbounded;
        for (0..122) |value| {
            limits[1 + value * 2] = .{ .inclusive = @intCast(value) };
            limits[2 + value * 2] = .{ .exclusive = @intCast(value) };
        }

        for (limits) |lower| {
            for (limits) |upper| {
                var iterator = tree.range(lower, upper);
                for (0..60) |index| {
                    const key: u32 = @intCast(index * 2);
                    if (selects(key, lower, upper)) {
                        const entry = iterator.next().?;
                        try testing.expectEqual(key, entry.key.*);
                        try testing.expectEqual(@as(u32, @intCast(index)), entry.value.*);
                    }
                }

                try testing.expect(iterator.next() == null);
            }
        }
    }

    test "mutable iteration updates values in key order" {
        var tree = Small.Unmanaged.init(.{});
        defer tree.deinit(testing.allocator);

        for (0..100) |index| {
            _ = try tree.insert(testing.allocator, @intCast(99 - index), 0);
        }

        var iterator = tree.iteratorMut();
        var expected: u32 = 0;
        while (iterator.next()) |entry| {
            try testing.expectEqual(expected, entry.key.*);
            entry.value.* = expected * 3;
            expected += 1;
        }

        var window = tree.rangeMut(.{ .inclusive = 50 }, .{ .inclusive = 50 });
        window.next().?.value.* = 7;

        try testing.expectEqual(@as(u32, 7), tree.get(50).?.*);
        try testing.expectEqual(@as(u32, 297), tree.get(99).?.*);
    }

    test "first, last, and pops handle empty and populated trees" {
        var tree = Small.Unmanaged.init(.{});
        defer tree.deinit(testing.allocator);

        try testing.expect(tree.first() == null);
        try testing.expect(tree.last() == null);
        try testing.expect(tree.popFirst(testing.allocator) == null);
        try testing.expect(tree.popLast(testing.allocator) == null);
        try testing.expect(tree.remove(testing.allocator, 1) == null);

        for (10..90) |key| {
            _ = try tree.insert(testing.allocator, @intCast(key), @intCast(key * 2));
        }

        try testing.expectEqual(@as(u32, 10), tree.first().?.key.*);
        try testing.expectEqual(@as(u32, 89), tree.last().?.key.*);
        try testing.expectEqual(Small.KeyValue{ .key = 10, .value = 20 }, tree.popFirst(testing.allocator).?);
        try testing.expectEqual(Small.KeyValue{ .key = 89, .value = 178 }, tree.popLast(testing.allocator).?);
        try testing.expectEqual(@as(u32, 11), tree.first().?.key.*);
        tree.assertValid();
    }

    test "clearing frees nodes and leaves a reusable tree" {
        var tree = Small.Unmanaged.init(.{});
        defer tree.deinit(testing.allocator);

        for (0..500) |key| {
            _ = try tree.insert(testing.allocator, @intCast(key), 0);
        }

        tree.clearAndFree(testing.allocator);
        try testing.expect(tree.isEmpty());
        try testing.expect(tree.first() == null);
        tree.assertValid();

        _ = try tree.insert(testing.allocator, 5, 9);
        try testing.expectEqual(@as(u32, 9), tree.get(5).?.*);
    }

    test "zero-sized values form an ordered set" {
        var set = Set.Unmanaged.init(.{});
        defer set.deinit(testing.allocator);

        for (0..200) |index| {
            _ = try set.insert(testing.allocator, @intCast((index * 7) % 200), {});
        }

        try testing.expectEqual(@as(usize, 200), set.len());
        try testing.expect(set.contains(123));
        try testing.expect(set.remove(testing.allocator, 123) != null);
        try testing.expect(!set.contains(123));
        set.assertValid();
    }

    test "over-aligned keys keep their alignment through splits" {
        var tree = Aligned.Unmanaged.init(.{});
        defer tree.deinit(testing.allocator);

        for (0..100) |index| {
            _ = try tree.insert(testing.allocator, .{ .value = @intCast(index) }, @intCast(index % 251));
        }

        var iterator = tree.iterator();
        while (iterator.next()) |entry| {
            try testing.expect(std.mem.isAligned(@intFromPtr(entry.key), 64));
        }

        tree.assertValid();
    }

    test "node byte targets fit complete layouts unless minimum capacity requires larger nodes" {
        const AlignedValue = struct {
            value: u8 align(128),
        };

        inline for (.{
            .{ u64, u64, tree_context.AutoContext(u64) },
            .{ AlignedKey, u8, AlignedContext },
            .{ u8, AlignedValue, tree_context.AutoContext(u8) },
            .{ u32, void, tree_context.AutoContext(u32) },
        }) |types| {
            inline for (.{ 0, 8, 256, 4096 }) |bytes| {
                const Sized = BPlusTreeExt(types[0], types[1], types[2], .{ .node_size = bytes });
                inline for (.{ Sized.Unmanaged.Leaf, Sized.Unmanaged.Inner }) |Node| {
                    try testing.expect(Node.capacity >= 8);
                    try testing.expect(@sizeOf(Node) <= bytes or Node.capacity == 8);
                }
            }
        }
    }
};
