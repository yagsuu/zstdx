//! Ordered key/value storage in balanced nodes that hold entries at every level.

const std = @import("std");

const contract = @import("meta").contract;
const tree_context = @import("context.zig");
const layout = @import("layout.zig");

const Allocator = std.mem.Allocator;
const Bounds = @import("bounds.zig").Bounds;
const Options = layout.Options;

pub fn BTree(comptime K: type, comptime V: type, comptime Context: type) type {
    return BTreeExt(K, V, Context, .{});
}

pub fn BTreeExt(comptime K: type, comptime V: type, comptime Context: type, comptime options: Options) type {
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
            if (descend(tree, root, &key, &path)) |level| {
                const entry = pathEntry(tree, &path, level);
                return .{ .found = true, .key = entry.key, .value = entry.value };
            }

            const position = path[tree.height];
            const leaf = leafOf(position.node);

            var entry: EntryMut = undefined;
            if (leaf.header.length() < Leaf.capacity) {
                @branchHint(.likely);
                leaf.insert(position.index, .{ .key = key, .value = undefined });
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
            const level = descend(tree, root, &key, &path) orelse return null;
            return removeAt(tree, allocator, &path, level);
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

        pub fn assertValid(tree: *const Self) void {
            const root = tree.root orelse {
                std.debug.assert(tree.count == 0 and tree.height == 0);
                return;
            };

            std.debug.assert(tree.height < max_height);
            std.debug.assert(root.validAt(tree.height == 0, true));
            std.debug.assert(countEntries(root, tree.height) == tree.count);

            var cursor: Cursor = .init(tree, .unbounded, .unbounded);
            var previous = cursor.next() orelse unreachable;
            var visited: usize = 1;

            while (cursor.next()) |entry| {
                std.debug.assert(tree.context.compare(previous.key, entry.key) == .lt);

                previous = entry;
                visited += 1;
            }

            std.debug.assert(visited == tree.count);
        }

        const Header = packed struct(u64) {
            len: u63,
            leaf: bool,

            fn length(self: *const Header) usize {
                return @intCast(self.len);
            }

            fn validAt(self: *const Header, expected_leaf: bool, root: bool) bool {
                const maximum: usize = if (expected_leaf) Leaf.capacity else Inner.capacity;
                const minimum: usize = if (root) 1 else if (expected_leaf) Leaf.minimum else Inner.minimum;
                return self.leaf == expected_leaf and self.length() >= minimum and self.length() <= maximum;
            }
        };

        const Kind = enum {
            leaf,
            inner,
        };

        const node_alignment = layout.alignment(options.node_size, @alignOf(Header));

        fn NodeType(comptime kind: Kind, comptime entries: usize) type {
            return struct {
                header: Header align(node_alignment),
                keys: [entries]K,
                children: if (kind == .inner) [entries + 1]*Header else void,
                values: [entries]V,

                const Node = @This();

                const capacity: usize = entries;
                const minimum: usize = (entries - 1) / 2;

                const ChildLink = if (kind == .inner) *Header else void;

                fn initRoot(
                    root: *Node,
                    left: *Header,
                    separator: KeyValue,
                    right: *Header,
                ) void {
                    std.debug.assert(root.header.length() == 0);
                    std.debug.assert(left != right);

                    root.keys[0] = separator.key;
                    root.values[0] = separator.value;
                    root.children[0] = left;
                    root.children[1] = right;
                    root.header.len = 1;
                }

                fn search(node: *const Node, context: Context, key: *const K) SearchResult {
                    return bounds.find(context, &node.keys, node.header.length(), key);
                }

                fn entry(node: *const Node, index: usize) KeyValue {
                    std.debug.assert(index < node.header.length());
                    return .{ .key = node.keys[index], .value = node.values[index] };
                }

                fn entryAt(node: *Node, index: usize) EntryMut {
                    return .{ .key = &node.keys[index], .value = &node.values[index] };
                }

                fn replace(node: *Node, index: usize, item: KeyValue) KeyValue {
                    const previous = node.entry(index);

                    node.keys[index] = item.key;
                    node.values[index] = item.value;
                    return previous;
                }

                fn insert(node: *Node, index: usize, item: KeyValue) void {
                    const count = node.header.length();
                    std.debug.assert(count < capacity and index <= count);

                    std.mem.copyBackwards(K, node.keys[index + 1 .. count + 1], node.keys[index..count]);
                    std.mem.copyBackwards(V, node.values[index + 1 .. count + 1], node.values[index..count]);

                    node.keys[index] = item.key;
                    node.values[index] = item.value;
                    node.header.len += 1;
                }

                fn remove(node: *Node, index: usize) KeyValue {
                    const previous = node.entry(index);
                    const count = node.header.length();

                    std.mem.copyForwards(K, node.keys[index .. count - 1], node.keys[index + 1 .. count]);
                    std.mem.copyForwards(V, node.values[index .. count - 1], node.values[index + 1 .. count]);

                    node.header.len -= 1;
                    return previous;
                }

                fn insertWithRightChild(node: *Node, index: usize, item: KeyValue, right: *Header) void {
                    const count = node.header.length();

                    std.mem.copyBackwards(
                        *Header,
                        node.children[index + 2 .. count + 2],
                        node.children[index + 1 .. count + 1],
                    );

                    node.children[index + 1] = right;
                    node.insert(index, item);
                }

                fn split(
                    left: *Node,
                    right: *Node,
                    index: usize,
                    item: KeyValue,
                    right_child: ChildLink,
                ) SplitResult {
                    std.debug.assert(left.header.length() == capacity);
                    std.debug.assert(index <= capacity);

                    const result = splitEntries(left, right, index, item);
                    if (kind == .inner) {
                        splitChildren(left, right, index, right_child);
                    }

                    left.header.len = ((capacity + 1) / 2);
                    right.header.len = capacity - ((capacity + 1) / 2);
                    return result;
                }

                fn splitEntries(
                    left: *Node,
                    right: *Node,
                    index: usize,
                    item: KeyValue,
                ) SplitResult {
                    const m: usize = (capacity + 1) / 2;
                    const right_len: usize = capacity - m;

                    if (index < m) {
                        copyEntries(right, 0, left, m, right_len);

                        const promoted: KeyValue = .{ .key = left.keys[m - 1], .value = left.values[m - 1] };
                        std.mem.copyBackwards(K, left.keys[index + 1 .. m], left.keys[index .. m - 1]);
                        std.mem.copyBackwards(V, left.values[index + 1 .. m], left.values[index .. m - 1]);

                        left.keys[index] = item.key;
                        left.values[index] = item.value;

                        return .{ .promoted = promoted, .inserted = .{ .left = index } };
                    }

                    if (index == m) {
                        copyEntries(right, 0, left, m, right_len);
                        return .{ .promoted = item, .inserted = .promoted };
                    }

                    const before = index - m - 1;

                    copyEntries(right, 0, left, m + 1, before);
                    right.keys[before] = item.key;
                    right.values[before] = item.value;
                    copyEntries(right, before + 1, left, index, capacity - index);

                    const promoted: KeyValue = .{ .key = left.keys[m], .value = left.values[m] };
                    return .{ .promoted = promoted, .inserted = .{ .right = before } };
                }

                fn splitChildren(
                    left: *Node,
                    right: *Node,
                    index: usize,
                    inserted: *Header,
                ) void {
                    const m: usize = (capacity + 1) / 2;
                    const end: usize = capacity + 1;
                    const right_children: usize = capacity - m + 1;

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

                fn borrowFromLeft(parent: *Node, comptime child_kind: Kind, index: usize) void {
                    const Child = if (child_kind == .leaf) Leaf else Inner;

                    const left: *Child = @alignCast(@fieldParentPtr("header", parent.children[index - 1]));
                    const node: *Child = @alignCast(@fieldParentPtr("header", parent.children[index]));
                    const last_index = left.header.length() - 1;

                    if (child_kind == .inner) {
                        const count = node.header.length();

                        std.mem.copyBackwards(
                            *Header,
                            node.children[1 .. count + 2],
                            node.children[0 .. count + 1],
                        );

                        node.children[0] = left.children[last_index + 1];
                    }

                    node.insert(0, parent.replace(index - 1, left.remove(last_index)));
                }

                fn borrowFromRight(parent: *Node, comptime child_kind: Kind, index: usize) void {
                    const Child = if (child_kind == .leaf) Leaf else Inner;

                    const node: *Child = @alignCast(@fieldParentPtr("header", parent.children[index]));
                    const right: *Child = @alignCast(@fieldParentPtr("header", parent.children[index + 1]));

                    if (child_kind == .inner) {
                        const count = right.header.length();

                        node.children[node.header.length() + 1] = right.children[0];

                        std.mem.copyForwards(
                            *Header,
                            right.children[0..count],
                            right.children[1 .. count + 1],
                        );
                    }

                    node.insert(node.header.length(), parent.replace(index, right.remove(0)));
                }

                fn mergeChildren(
                    parent: *Node,
                    comptime child_kind: Kind,
                    separator: usize,
                ) *Header {
                    const Child = if (child_kind == .leaf) Leaf else Inner;

                    const left: *Child = @alignCast(@fieldParentPtr("header", parent.children[separator]));
                    const detached = parent.children[separator + 1];
                    const right: *Child = @alignCast(@fieldParentPtr("header", detached));
                    const offset = left.header.length() + 1;

                    std.debug.assert(offset + right.header.length() <= Child.capacity);

                    left.insert(left.header.length(), parent.remove(separator));
                    Child.copyEntries(left, offset, right, 0, right.header.length());

                    if (child_kind == .inner) {
                        const count = right.header.length() + 1;
                        @memcpy(left.children[offset..][0..count], right.children[0..count]);
                    }

                    left.header.len += right.header.len;

                    const count = parent.header.length() + 1;

                    std.mem.copyForwards(
                        *Header,
                        parent.children[separator + 1 .. count],
                        parent.children[separator + 2 .. count + 1],
                    );

                    return detached;
                }
            };
        }

        fn LeafCandidate(comptime entries: usize) type {
            return NodeType(.leaf, entries);
        }

        fn InnerCandidate(comptime entries: usize) type {
            return NodeType(.inner, entries);
        }

        const Leaf = NodeType(.leaf, layout.capacity(options.node_size, LeafCandidate));
        const Inner = NodeType(.inner, layout.capacity(options.node_size, InnerCandidate));

        const max_height = layout.maxHeight(Inner.minimum + 1);

        const Position = struct {
            node: *Header,
            index: usize,
        };

        const Path = [max_height]Position;

        const SearchResult = bounds.Position;

        const Edge = enum {
            first,
            last,
        };

        const InsertedPosition = union(enum) {
            left: usize,
            right: usize,
            promoted,
        };

        const SplitResult = struct {
            promoted: KeyValue,
            inserted: InsertedPosition,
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
                std.debug.assert(path[tree.height].node.length() == Leaf.capacity);

                var first_level = tree.height;
                while (first_level > 0 and path[first_level - 1].node.length() == Inner.capacity) {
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

        inline fn find(tree: *const Self, key: *const K) ?EntryMut {
            var node = tree.root orelse return null;

            for (0..tree.height) |_| {
                const inner = innerOf(node);

                const result = inner.search(tree.context, key);
                if (result.found) {
                    @branchHint(.unlikely);
                    return inner.entryAt(result.index);
                }

                node = inner.children[result.index];
            }

            const leaf = leafOf(node);

            const result = leaf.search(tree.context, key);
            return if (result.found) leaf.entryAt(result.index) else null;
        }

        /// Records the child index taken at each level. Returns the level holding `key`, if present.
        fn descend(
            tree: *const Self,
            root: *Header,
            key: *const K,
            path: *Path,
        ) ?usize {
            var node = root;

            for (0..tree.height) |level| {
                const inner = innerOf(node);
                const result = inner.search(tree.context, key);

                path[level] = .{ .node = node, .index = result.index };
                if (result.found) {
                    @branchHint(.unlikely);
                    return level;
                }

                node = inner.children[result.index];
            }

            const result = leafOf(node).search(tree.context, key);

            path[tree.height] = .{ .node = node, .index = result.index };
            return if (result.found) tree.height else null;
        }

        fn pathEntry(tree: *const Self, path: *const Path, level: usize) EntryMut {
            const position = path[level];
            if (level == tree.height) {
                return leafOf(position.node).entryAt(position.index);
            }

            return innerOf(position.node).entryAt(position.index);
        }

        fn edge(tree: *const Self, comptime side: Edge) ?EntryMut {
            var node = tree.root orelse return null;

            for (0..tree.height) |_| {
                node = innerOf(node).children[if (side == .first) 0 else node.length()];
            }

            const leaf = leafOf(node);
            std.debug.assert(leaf.header.length() > 0);

            return leaf.entryAt(if (side == .first) 0 else leaf.header.length() - 1);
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

        /// Inserts `key` with an undefined value, splitting full levels bottom-up with reserved nodes.
        fn insertSplitting(
            tree: *Self,
            allocator: Allocator,
            path: *const Path,
            key: K,
        ) Allocator.Error!EntryMut {
            const spare = try SplitReservation.init(tree, allocator, path);

            const position = path[tree.height];
            const leaf = leafOf(position.node);

            const split = leaf.split(spare.leaf, position.index, .{ .key = key, .value = undefined }, {});
            var placed: ?EntryMut = switch (split.inserted) {
                .left => |index| leaf.entryAt(index),
                .right => |index| spare.leaf.entryAt(index),
                .promoted => null,
            };

            var pending = split.promoted;
            var pending_child: *Header = &spare.leaf.header;

            var level = tree.height;
            while (level > spare.first_level) {
                level -= 1;

                const inner = innerOf(path[level].node);
                const sibling = spare.inners[level];

                const result = inner.split(sibling, path[level].index, pending, pending_child);
                if (placed == null) {
                    placed = switch (result.inserted) {
                        .left => |index| inner.entryAt(index),
                        .right => |index| sibling.entryAt(index),
                        .promoted => null,
                    };
                }

                pending = result.promoted;
                pending_child = &sibling.header;
            }

            if (level > 0) {
                const parent = path[level - 1];
                const inner = innerOf(parent.node);

                inner.insertWithRightChild(parent.index, pending, pending_child);
                return placed orelse inner.entryAt(parent.index);
            }

            const root = spare.root.?;
            root.initRoot(path[0].node, pending, pending_child);

            tree.root = &root.header;
            tree.height += 1;

            return placed orelse root.entryAt(0);
        }

        fn pop(tree: *Self, allocator: Allocator, comptime side: Edge) ?KeyValue {
            var node = tree.root orelse return null;

            var path: Path = undefined;
            for (0..tree.height) |level| {
                const index: usize = if (side == .first) 0 else node.length();

                path[level] = .{ .node = node, .index = index };
                node = innerOf(node).children[index];
            }

            const index: usize = if (side == .first) 0 else node.length() - 1;

            path[tree.height] = .{ .node = node, .index = index };
            return removeAt(tree, allocator, &path, tree.height);
        }

        fn removeAt(
            tree: *Self,
            allocator: Allocator,
            path: *Path,
            level: usize,
        ) KeyValue {
            if (level < tree.height) {
                @branchHint(.unlikely);
                const removed = replaceWithPredecessor(tree, path, level);

                _ = removeLeafEntry(tree, allocator, path);
                return removed;
            }

            return removeLeafEntry(tree, allocator, path);
        }

        fn removeLeafEntry(tree: *Self, allocator: Allocator, path: *const Path) KeyValue {
            const position = path[tree.height];
            const leaf = leafOf(position.node);
            const removed = leaf.remove(position.index);

            tree.count -= 1;

            const count = leaf.header.length();
            if (count < Leaf.minimum and (tree.height > 0 or count == 0)) {
                rebalance(tree, allocator, path);
            }

            return removed;
        }

        fn replaceWithPredecessor(tree: *const Self, path: *Path, level: usize) KeyValue {
            const position = path[level];
            const inner = innerOf(position.node);

            var node = inner.children[position.index];
            for (level + 1..tree.height) |depth| {
                const last_child = node.length();

                path[depth] = .{ .node = node, .index = last_child };
                node = innerOf(node).children[last_child];
            }

            const leaf = leafOf(node);
            const predecessor = leaf.header.length() - 1;

            path[tree.height] = .{ .node = node, .index = predecessor };
            return inner.replace(position.index, leaf.entry(predecessor));
        }

        fn rebalance(tree: *Self, allocator: Allocator, path: *const Path) void {
            if (tree.height > 0 and !repair(allocator, path[tree.height - 1], .leaf)) {
                var level = tree.height - 1;
                while (level > 0 and path[level].node.length() < Inner.minimum) : (level -= 1) {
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

            if (index > 0 and parent.children[index - 1].length() > Child.minimum) {
                parent.borrowFromLeft(kind, index);
                return true;
            }

            if (index < parent.header.length() and parent.children[index + 1].length() > Child.minimum) {
                parent.borrowFromRight(kind, index);
                return true;
            }

            const detached = parent.mergeChildren(kind, if (index > 0) index - 1 else index);
            allocator.destroy(@as(*Child, @alignCast(@fieldParentPtr("header", detached))));

            return false;
        }

        fn shrinkRoot(tree: *Self, allocator: Allocator) void {
            const root = tree.root.?;
            if (root.length() > 0) {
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

        const Run = struct {
            keys: [*]const K,
            values: [*]V,
            index: usize,
            end: usize,
        };

        const Cursor = struct {
            run: Run,
            path: Path,
            len: usize,
            height: usize,
            upper: Bound,
            context: Context,

            inline fn init(tree: *const Self, lower: Bound, upper: Bound) Cursor {
                var cursor: Cursor = undefined;

                cursor.run.index = 0;
                cursor.run.end = 0;
                cursor.len = 0;
                cursor.height = tree.height;
                cursor.upper = upper;
                cursor.context = tree.context;

                if (tree.root) |root| {
                    cursor.seek(root, &lower);
                }

                return cursor;
            }

            inline fn next(self: *Cursor) ?EntryMut {
                if (self.run.index == self.run.end) {
                    @branchHint(.unlikely);
                    if (!self.refill()) {
                        return null;
                    }
                }

                const index = self.run.index;
                self.run.index = index + 1;

                return .{ .key = &self.run.keys[index], .value = &self.run.values[index] };
            }

            fn seek(self: *Cursor, root: *Header, lower: *const Bound) void {
                var node = root;

                for (0..self.height) |depth| {
                    const inner = innerOf(node);

                    const result = start(self.context, &inner.keys, inner.header.length(), lower);
                    if (result.found) {
                        self.path[depth] = .{ .node = node, .index = result.index + 1 };
                        self.len = depth + 1;

                        _ = self.load(&inner.keys, &inner.values, result.index, result.index + 1);
                        return;
                    }

                    self.path[depth] = .{ .node = node, .index = result.index };
                    node = inner.children[result.index];
                }

                const leaf = leafOf(node);
                const result = start(self.context, &leaf.keys, leaf.header.length(), lower);

                self.path[self.height] = .{ .node = node, .index = 0 };
                self.len = self.height + 1;

                _ = self.load(&leaf.keys, &leaf.values, result.index, leaf.header.length());
            }

            inline fn refill(self: *Cursor) bool {
                if (self.len > self.height) {
                    self.len -= 1;

                    while (self.len > 0) {
                        const top = &self.path[self.len - 1];
                        const inner = innerOf(top.node);

                        if (top.index < inner.header.length()) {
                            const separator = top.index;
                            top.index = separator + 1;

                            return self.load(&inner.keys, &inner.values, separator, separator + 1);
                        }

                        self.len -= 1;
                    }

                    return false;
                }

                if (self.len == 0) {
                    return false;
                }

                const top = self.path[self.len - 1];

                var node = innerOf(top.node).children[top.index];
                while (self.len < self.height) {
                    self.path[self.len] = .{ .node = node, .index = 0 };
                    self.len += 1;

                    node = innerOf(node).children[0];
                }

                self.path[self.len] = .{ .node = node, .index = 0 };
                self.len += 1;

                const leaf = leafOf(node);
                return self.load(&leaf.keys, &leaf.values, 0, leaf.header.length());
            }

            fn load(self: *Cursor, keys: anytype, values: [*]V, index: usize, end: usize) bool {
                self.run = .{ .keys = keys, .values = values, .index = index, .end = end };

                if (index == end) {
                    return false;
                }

                switch (self.upper) {
                    .unbounded => return true,
                    .inclusive => |*bound| {
                        if (self.context.compare(&keys[end - 1], bound) != .gt) {
                            return true;
                        }

                        self.run.end = @max(index, bounds.upper(self.context, keys, end, bound));
                    },
                    .exclusive => |*bound| {
                        if (self.context.compare(&keys[end - 1], bound) == .lt) {
                            return true;
                        }

                        self.run.end = @max(index, bounds.lower(self.context, keys, end, bound));
                    },
                }

                self.len = 0;
                return index < self.run.end;
            }

            fn start(context: Context, keys: anytype, count: usize, lower: *const Bound) SearchResult {
                return switch (lower.*) {
                    .unbounded => .{ .index = 0, .found = false },
                    .inclusive => |*key| bounds.find(context, keys, count, key),
                    .exclusive => |*key| .{ .index = bounds.upper(context, keys, count, key), .found = false },
                };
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
                if (depth < height and position.index <= position.node.length()) {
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

        /// Counts entries and checks occupancy of every non-root node.
        fn countEntries(root: *Header, height: usize) usize {
            std.debug.assert(height < max_height);

            var frames: Path = undefined;
            var depth: usize = 0;
            var total: usize = root.length();

            frames[0] = .{ .node = root, .index = 0 };

            while (true) {
                const position = &frames[depth];
                if (depth < height and position.index <= position.node.length()) {
                    const next = innerOf(position.node).children[position.index];
                    std.debug.assert(next.validAt(depth + 1 == height, false));

                    position.index += 1;
                    depth += 1;

                    frames[depth] = .{ .node = next, .index = 0 };

                    total += next.length();
                    continue;
                }

                if (depth == 0) {
                    return total;
                }

                depth -= 1;
            }
        }

        fn create(allocator: Allocator, comptime Node: type) Allocator.Error!*Node {
            const node = try allocator.create(Node);
            node.header = .{ .len = 0, .leaf = Node == Leaf };

            return node;
        }

        fn leafOf(node: *Header) *Leaf {
            return @alignCast(@fieldParentPtr("header", node));
        }

        fn innerOf(node: *Header) *Inner {
            return @alignCast(@fieldParentPtr("header", node));
        }
    };
}

pub const unit = struct {
    const testing = std.testing;
    const Order = std.math.Order;

    const Small = BTreeExt(u32, u32, tree_context.AutoContext(u32), .{ .node_size = 8 });
    const Strings = BTreeExt([]const u8, u32, tree_context.StringContext, .{ .node_size = 8 });
    const Set = BTreeExt(u32, void, tree_context.AutoContext(u32), .{ .node_size = 8 });

    const AlignedKey = struct {
        value: u32 align(64),
    };

    const AlignedContext = struct {
        pub fn compare(_: AlignedContext, lhs: *const AlignedKey, rhs: *const AlignedKey) Order {
            return std.math.order(lhs.value, rhs.value);
        }
    };

    const Aligned = BTree(AlignedKey, u8, AlignedContext);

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

    fn expectParentRepair(comptime leaf: bool) !void {
        const Tree = Small.Unmanaged;
        const Child = if (leaf) Tree.Leaf else Tree.Inner;
        const kind = if (leaf) .leaf else .inner;

        var parent: Tree.Inner = undefined;
        parent.header = .{ .len = 1, .leaf = false };

        var left: Child = undefined;
        left.header = .{ .len = 0, .leaf = leaf };

        const right = try testing.allocator.create(Child);
        defer testing.allocator.destroy(right);

        right.header = .{ .len = 0, .leaf = leaf };

        parent.children[0] = &left.header;
        parent.children[1] = &right.header;

        var descendants: [2][Child.capacity + 1]Tree.Header = undefined;
        if (!leaf) {
            for (0..Child.capacity + 1) |index| {
                descendants[0][index] = .{ .len = 1, .leaf = true };
                descendants[1][index] = .{ .len = 1, .leaf = true };

                left.children[index] = &descendants[0][index];
                right.children[index] = &descendants[1][index];
            }
        }

        for (0..Child.minimum + 1) |index| {
            left.insert(index, .{ .key = @intCast(index), .value = @intCast(index + 100) });
        }

        for (0..Child.minimum - 1) |index| {
            right.insert(index, .{ .key = @intCast(index + 20), .value = @intCast(index + 120) });
        }

        parent.keys[0] = 10;
        parent.values[0] = 110;

        parent.borrowFromLeft(kind, 1);
        try testing.expectEqual(Child.minimum, left.header.length());
        try testing.expectEqual(Child.minimum, right.header.length());
        try testing.expectEqual(@as(u32, @intCast(Child.minimum)), parent.entry(0).key);
        try testing.expectEqual(Small.KeyValue{ .key = 10, .value = 110 }, right.entry(0));

        if (!leaf) {
            try testing.expectEqual(&descendants[0][Child.minimum + 1], right.children[0]);
            try testing.expectEqual(&descendants[1][0], right.children[1]);
        }

        _ = left.remove(left.header.length() - 1);
        right.insert(right.header.length(), .{ .key = 30, .value = 130 });

        parent.borrowFromRight(kind, 0);
        try testing.expectEqual(Child.minimum, left.header.length());
        try testing.expectEqual(Child.minimum, right.header.length());
        try testing.expectEqual(Small.KeyValue{ .key = 10, .value = 110 }, parent.entry(0));
        try testing.expectEqual(@as(u32, @intCast(Child.minimum)), left.entry(Child.minimum - 1).key);

        if (!leaf) {
            try testing.expectEqual(&descendants[0][Child.minimum + 1], left.children[Child.minimum]);
            try testing.expectEqual(&descendants[1][0], right.children[0]);
        }

        const detached = parent.mergeChildren(kind, 0);
        try testing.expectEqual(&right.header, detached);
        try testing.expectEqual(@as(usize, 0), parent.header.length());
        try testing.expectEqual(&left.header, parent.children[0]);
        try testing.expectEqual(Child.minimum * 2 + 1, left.header.length());
        try testing.expectEqual(Small.KeyValue{ .key = 10, .value = 110 }, left.entry(Child.minimum));
        try testing.expectEqual(Small.KeyValue{ .key = 30, .value = 130 }, left.entry(left.header.length() - 1));
        try testing.expectEqual(Child.minimum, right.header.length());

        if (!leaf) {
            try testing.expectEqual(&descendants[1][0], left.children[Child.minimum + 1]);
        }
    }

    test "parent repairs borrow both directions and detach merged leaves" {
        try expectParentRepair(true);
    }

    test "parent repairs borrow both directions and detach merged inner nodes" {
        try expectParentRepair(false);
    }

    test "leaf merge collapses an emptied root and preserves remaining entries" {
        const Tree = Small.Unmanaged;

        var tree = Tree.init(.{});
        defer tree.deinit(testing.allocator);

        const nodes = blk: {
            const left = try Tree.create(testing.allocator, Tree.Leaf);
            errdefer testing.allocator.destroy(left);

            const right = try Tree.create(testing.allocator, Tree.Leaf);
            errdefer testing.allocator.destroy(right);

            const root = try Tree.create(testing.allocator, Tree.Inner);
            break :blk .{ left, right, root };
        };

        const left = nodes[0];
        const right = nodes[1];
        const root = nodes[2];
        const minimum = Tree.Leaf.minimum;

        for (0..minimum) |index| {
            left.insert(index, .{ .key = @intCast(index), .value = @intCast(index + 100) });
            right.insert(index, .{
                .key = @intCast(minimum + 1 + index),
                .value = @intCast(minimum + 101 + index),
            });
        }

        root.initRoot(&left.header, .{ .key = minimum, .value = minimum + 100 }, &right.header);

        tree.root = &root.header;
        tree.height = 1;
        tree.count = minimum * 2 + 1;

        try testing.expectEqual(Small.KeyValue{ .key = 0, .value = 100 }, tree.remove(testing.allocator, 0).?);
        try testing.expectEqual(&left.header, tree.root.?);
        try testing.expectEqual(@as(usize, 0), tree.height);
        tree.assertValid();

        var iterator = tree.iterator();
        for (1..minimum * 2 + 1) |index| {
            const item = iterator.next().?;
            try testing.expectEqual(@as(u32, @intCast(index)), item.key.*);
            try testing.expectEqual(@as(u32, @intCast(index + 100)), item.value.*);
        }

        try testing.expect(iterator.next() == null);
    }

    test "packed header encodes occupancy and leaf tag" {
        try testing.expectEqual(@as(usize, 8), @sizeOf(Small.Unmanaged.Header));

        const header: Small.Unmanaged.Header = .{ .len = 17, .leaf = true };
        try testing.expectEqual((@as(u64, 1) << 63) | 17, @as(u64, @bitCast(header)));
    }

    test "node invariants reject invalid root occupancy and depth tags" {
        var header: Small.Unmanaged.Header = .{ .len = 0, .leaf = true };
        try testing.expect(!header.validAt(true, true));

        header.len = Small.Unmanaged.Leaf.capacity + 1;
        try testing.expect(!header.validAt(true, true));

        header.len = 1;
        try testing.expect(header.validAt(true, true));
        try testing.expect(!header.validAt(false, true));

        header.leaf = false;
        try testing.expect(!header.validAt(true, true));

        header.len = Small.Unmanaged.Inner.capacity + 1;
        try testing.expect(!header.validAt(false, true));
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

    test "reinserted returns the previous value and retains the stored key" {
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
            try testing.expectEqual(@as(u32, @intCast(index)), removed.value);

            // A retained copy of these bytes would break the order check below.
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

    test "unequal leaf and inner capacities split and merge at their own boundaries" {
        const Unequal = BTree(u32, u32, tree_context.AutoContext(u32));

        try testing.expect(Unequal.Unmanaged.Leaf.capacity > Unequal.Unmanaged.Inner.capacity);
        try testing.expect(@sizeOf(Unequal.Unmanaged.Leaf) <= 256);
        try testing.expect(@sizeOf(Unequal.Unmanaged.Inner) <= 256);

        var tree = Unequal.Unmanaged.init(.{});
        defer tree.deinit(testing.allocator);

        for (0..2000) |index| {
            const key: u32 = @intCast((index * 997) % 2000);
            _ = try tree.insert(testing.allocator, key, key + 1);
        }

        tree.assertValid();

        var iterator = tree.iterator();
        for (0..2000) |index| {
            const entry = iterator.next().?;
            try testing.expectEqual(@as(u32, @intCast(index)), entry.key.*);
            try testing.expectEqual(@as(u32, @intCast(index + 1)), entry.value.*);
        }

        try testing.expect(iterator.next() == null);

        for (0..2000) |index| {
            const key: u32 = @intCast((index * 997) % 2000);
            try testing.expectEqual(key + 1, tree.remove(testing.allocator, key).?.value);

            if (index % 31 == 0) {
                tree.assertValid();
            }
        }

        tree.assertValid();
        try testing.expect(tree.isEmpty());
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
                const Sized = BTreeExt(types[0], types[1], types[2], .{ .node_size = bytes });
                inline for (.{ Sized.Unmanaged.Leaf, Sized.Unmanaged.Inner }) |Node| {
                    try testing.expect(Node.capacity >= 8);
                    try testing.expect(@sizeOf(Node) <= bytes or Node.capacity == 8);
                }
            }
        }
    }
};
