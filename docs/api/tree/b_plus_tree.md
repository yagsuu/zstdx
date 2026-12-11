# `stdx.tree.BPlusTree(K, V, Context)`

An allocator-backed ordered map. Linked leaves hold all entries; internal nodes
hold separator-key copies.
`Family` denotes `BPlusTree(K, V, Context)`; `Tree` denotes `Family.Unmanaged`.

`BPlusTree` and `BPlusTreeExt` share the [BTree API contract](b_tree.md).

## Node sizing

Node sizing follows [BTree](b_tree.md#node-sizing). Capacities also account for
leaf links.

## Separator keys

Each separator copies the smallest key in the subtree after it.
Separator copies do not own additional resources; they reference the same data
as the stored key.
Removal updates separators and leaves no retained copy of the removed key.
The caller owns cleanup of the returned key and value.

Large keys also consume internal-node storage.

## Iteration and validation

After positioning, iteration and ranges follow leaf links without revisiting
internal nodes. Advancing an iterator takes O(1) time.

`Tree.assertValid()` also checks separators and leaf links.

## References

- [BTree API contract](b_tree.md)
- [Tree exports and options](../../../src/tree/module.zig)
- [BPlusTree operations and types](../../../src/tree/b_plus_tree.zig)
- [tlx B+ tree](https://tlx.github.io/classtlx_1_1btree__map.html)
