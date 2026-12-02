# `stdx.collections.SparseSet(T)`

A set of unsigned integer IDs from a fixed universe, with dense iteration.
`Set` denotes either `SparseSet(T).Bounded` or `SparseSet(T).Unmanaged`.

`T` must be an unsigned integer with one to `@bitSizeOf(usize)` bits.
No ID is reserved as a sentinel.

## Storage and construction

| Variant | Construction and storage |
| --- | --- |
| `SparseSet(T).Bounded` | `init(dense, sparse)` borrows both buffers |
| `SparseSet(T).Unmanaged` | `init(allocator, universe_size)` owns both buffers and starts with zero dense capacity |

`Bounded.init()` requires non-overlapping buffers, `dense.len <= sparse.len`, and
representability of every ID below `sparse.len` by `T`. Violations fail assertions
in Debug and ReleaseSafe. Keep both buffers alive and do not mutate them through
aliases. Do not move an enclosing object whose set points into its inline buffers.

`Unmanaged.init()` returns `error.OutOfBounds` for an unrepresentable universe and
`error.OutOfMemory` for allocation failure. Use the same allocator for reservation,
insertion, and `Unmanaged.deinit()`. Deinitialization releases both buffers.
Do not independently mutate copies of a set or duplicate ownership of its storage.
The caller must synchronize shared access.

Construction initializes sparse storage to zero and leaves spare dense storage
undefined. The universe remains fixed for the set's lifetime. A zero universe
is valid.

Dense and sparse storage use
`(Set.capacity() + Set.universeSize()) * @sizeOf(T)` bytes, excluding the set value.
Keep sparse entries defined, including entries for absent IDs.

## Membership and insertion

Valid IDs are in `[0, Set.universeSize())`. `Set.contains(id)` returns `false` for
an absent or out-of-universe ID.

Insertion returns `true` for a new member and `false` for a duplicate.
An out-of-universe ID returns `error.OutOfBounds` before any capacity check.
Duplicate insertion requires no remaining capacity and does not allocate.

| Operation | New-member capacity requirement |
| --- | --- |
| `Bounded.insert(id)` | Returns `error.Full` when dense storage is full |
| `Unmanaged.insert(allocator, id)` | Grows dense storage when full |
| `Unmanaged.insertAssumeCapacity(id)` | Caller must provide remaining dense capacity. Violation fails an assertion in Debug and ReleaseSafe |

`Unmanaged.insertAssumeCapacity()` still checks bounds and duplicates.
`Set.capacity()` counts IDs that fit in dense storage.
`Set.remaining()` is `Set.capacity() - Set.len()`.
A full unmanaged set can grow on insertion.

`Unmanaged.ensureTotalCapacity(allocator, n)` reserves at least `n` dense entries.
A request beyond the universe returns `error.OutOfBounds`.
Growth preserves membership. Allocation failure returns `error.OutOfMemory`.
All error returns leave buffers, capacity, and membership unchanged.

## Removal and clearing

`Set.remove(id)` returns `false` for an absent or out-of-universe ID.
Otherwise, it replaces the removed ID with the last live ID and returns `true`.
Insertion appends IDs. Removal can change their order.

`Set.pop()` removes the last live ID, or returns `null` when empty.
A popped ID can be inserted again.

`Set.clearRetainingCapacity()` removes all members without scanning or releasing
either buffer.

## Views and invalidation

`Set.slice()` returns a borrowed read-only view of all live IDs in dense order.
Structural mutation invalidates borrowed slices and dense positions.
Dense growth can relocate storage.

## Cost and validation

Membership, removal, insertion without growth, and clearing take O(1) time.
Construction takes O(universe size) time. Iteration visits only live IDs.

`Set.assertValid()` validates invariants in O(live count) time without allocating
or scanning the universe.

## References

- [SparseSet operations and types](../../../src/collections/sparse_set.zig)
- [LLVM SparseSet source](https://www.llvm.org/docs/doxygen/SparseSet_8h_source.html)
- [EnTT sparse-set design discussion](https://skypjack.github.io/2020-08-02-ecs-baf-part-9/)
