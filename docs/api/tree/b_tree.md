# `stdx.tree.BTree(K, V, Context)`

An allocator-backed ordered map. Nodes hold entries at every level.
`Family` denotes `BTree(K, V, Context)`; `Tree` denotes `Family.Unmanaged`.
[`BPlusTree`](b_plus_tree.md) shares this contract.
`K` must have nonzero size. Zero-sized values are supported.

## Construction and ownership

`Tree.init(context)` creates an empty tree without allocating and stores the
context by value. Use the same allocator for insertion, removal, and release.
`Tree.clearAndFree(allocator)` releases nodes and leaves an empty reusable tree.
`Tree.deinit(allocator)` releases nodes and leaves the tree unusable until
reinitialized.

The tree copies keys and values. The caller owns resources referenced or held by
keys, values, and context. Tree operations do not release these resources.
Do not independently mutate or deinitialize copies of a live tree.
Synchronize shared mutable access and coordinate storage lifetime with readers.

## Ordering

The context implements `compare(self, lhs: *const K, rhs: *const K) std.math.Order`
under the [context rules](../contexts.md). `.eq` defines key equivalence.
Keep context behavior and stored key contents consistent while entries are present.

| Context | Keys |
| --- | --- |
| `stdx.tree.AutoContext(K)` | Integers and enums, by numeric value |
| `stdx.tree.StringContext` | `[]const u8`, lexicographically by unsigned byte |

## Queries

| Operation | Result |
| --- | --- |
| `Tree.len()` / `Tree.isEmpty()` | Entry count / emptiness |
| `Tree.contains(key)` | Key membership |
| `Tree.get(key)` / `Tree.getMut(key)` | Read-only / mutable value pointer, or `null` |
| `Tree.getEntry(key)` | Read-only stored key/value pointers, or `null` |
| `Tree.first()` / `Tree.last()` | Smallest / largest entry, or `null` when empty |

`Family.Entry` contains read-only key/value pointers. `Family.EntryMut` contains
a read-only key pointer and a mutable value pointer.
`Family.KeyValue` contains key/value copies. Result, iterator, and bound types
are declared on `Family`, not `Tree`.

## Insertion and failure

`Tree.insert(allocator, key, value)` stores a new entry and returns `null`.
For an existing key, it replaces the value and returns the previous value.
Replacement retains the stored key; the caller keeps ownership of the passed key.

`Tree.getOrInsert(allocator, key)` returns `Family.GetOrInsertResult` with
`found`, a read-only key pointer, and a mutable value pointer.
A new value is undefined and must be initialized before reading or exposing it.

Existing-key operations do not allocate. Allocation failure returns
`error.OutOfMemory` and leaves entries, existing pointers, and iterators unchanged.

## Removal

`Tree.remove(allocator, key)`, `Tree.popFirst(allocator)`, and
`Tree.popLast(allocator)` return the stored `Family.KeyValue`, or `null`.
Removal does not allocate. The caller owns cleanup of the returned key and value.
After removal returns, the tree holds no copy of the removed key.

## Iteration and ranges

`Tree.iterator().next()` yields `Family.Entry` in ascending key order.
`Tree.iteratorMut().next()` yields `Family.EntryMut`; value mutation is valid.
Keys remain read-only.

`Tree.range(lower, upper)` and `Tree.rangeMut(lower, upper)` yield entries within
the bounds. Each `Family.Bound` is `.unbounded`, `.{ .inclusive = key }`, or
`.{ .exclusive = key }`. An empty or inverted range yields no entries.

Iterators borrow node storage and copy the context and upper bound by value.
Keep data referenced by those copies alive and consistent during iteration.

## Invalidation

| Operation | Entry pointers and iterators |
| --- | --- |
| Queries, iteration, value mutation | Preserved |
| Replacement of an existing value | Preserved |
| New-key insertion, removal, or pop | Reacquire all pointers and iterators |
| `Tree.clearAndFree(allocator)` or `Tree.deinit(allocator)` | All invalidated |

## Node sizing

`BTreeExt(K, V, Context, .{ .node_size = n })` sets the target node size through
`stdx.tree.Options`. The default is 256 bytes.
Leaf and internal capacities are calculated separately from the complete node
size, including headers, pointers, and padding.
Each capacity is at least eight; nodes can exceed the target.
When `node_size` is at least `stdx.layout.cache.line.size`, each node is
aligned to at least that line size.
The option changes layout and type identity, not ordering or results.

## Cost and validation

`len()` and `isEmpty()` take O(1) time.
Lookup, insertion, removal, and range positioning visit O(log n) nodes.
Iteration costs amortized O(1) per entry. Clearing visits every node.

`Tree.assertValid()` checks tree invariants without allocating.

## References

- [Tree exports and options](../../../src/tree/module.zig)
- [BTree operations and types](../../../src/tree/b_tree.zig)
- [Ordering contexts](../../../src/tree/context.zig)
- [BPlusTree](b_plus_tree.md)
- [Rust `BTreeMap`](https://doc.rust-lang.org/std/collections/struct.BTreeMap.html)
- [Abseil B-tree containers](https://abseil.io/about/design/btree)
