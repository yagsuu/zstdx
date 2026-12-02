# `stdx.collections.SlotMap(T)`

Direct-slot storage with stable generational handles. `T` must have nonzero size.
The map does not release resources held by values or synchronize access.

`Map` denotes either `SlotMap(T).Bounded` or `SlotMap(T).Unmanaged`.

## Storage and lifetime

| Variant | Construction and storage |
| --- | --- |
| `SlotMap(T).Bounded` | `init(slots)` creates an empty map over caller-owned `[]SlotMap(T).Slot`. Zero capacity is valid |
| `SlotMap(T).Unmanaged` | `init()` creates an empty, unallocated map. Allocation and release take an explicit allocator |

Bounded construction initializes metadata without reading values.
Keep borrowed storage alive and do not move an enclosing object whose map points
into its inline storage. Do not independently mutate copies of a map or its
storage. Treat map and slot fields as implementation details.

Use the same allocator for unmanaged allocation operations and deinitialization.
`Unmanaged.deinit(allocator)` releases storage. The caller must release resources
held by values before clearing or deinitializing a map.

## Handles

`SlotMap(T).Handle` is a packed eight-byte value shared by both variants.
Different `T` types produce different handle types. Maps with the same `T` share
a handle type.

A handle belongs to one map lifetime. Cross-map handles and handles from a
previous lifetime are invalid inputs, even when their bits match a current
handle. Deinitialization and reinitialization end the map lifetime.
Handles have no persistent serialization contract.

Removal and clearing permanently invalidate affected handles within a map
lifetime. Generation exhaustion retires a slot instead of wrapping.
A retired slot is never reused and reduces usable capacity without releasing
storage. Growth preserves handles and generation history.

The maximum physical slot count is `2^32 - 1`. Unmanaged storage is also limited
to `maxInt(usize) / @sizeOf(SlotMap(T).Slot)` slots.

## Insertion and capacity

`Map.capacity()` counts live and reusable vacant slots, excluding retired slots.
`Map.remaining()` is `Map.capacity() - Map.len()`. A full unmanaged map can grow
on insertion.

| Operation | Contract |
| --- | --- |
| `Bounded.insert(value)` | Returns a new handle. A full map returns `error.Full` without mutation |
| `Unmanaged.insert(allocator, value)` | Grows when full and returns a new handle |
| `Unmanaged.insertAssumeCapacity(value)` | Requires remaining capacity and does not allocate |
| `Unmanaged.ensureTotalCapacity(allocator, n)` | Reserves at least `n` usable slots |

Allocation failure returns `error.OutOfMemory` and leaves values, handles,
capacity, and generation history unchanged. Unrepresentable capacity requests
return `error.OutOfMemory`.

## Access and removal

| Operation | Contract |
| --- | --- |
| `Map.contains(handle)` | Tests membership for the handle's index and generation |
| `Map.get(handle)` / `Map.getMut(handle)` | Return a read-only / mutable value pointer, or `null` for a stale, vacant, or out-of-bounds handle |
| `Map.remove(handle)` | Returns the removed value, or `null` without mutation for a stale, vacant, or out-of-bounds handle |
| `Map.clearRetainingCapacity()` | Invalidates all live handles and retains storage and generation history |

Clear retains usable capacity except when it retires exhausted slots.

## Iteration and invalidation

`Map.iterator().next()` yields handles and read-only value pointers.
`Map.iteratorMut().next()` yields handles and mutable value pointers.
Iteration follows slot-index order and skips vacant and retired slots.

Insertion, removal, clearing, and reservation invalidate active iterators.
Value mutation through a mutable iterator is valid.

| Operation | Value pointer invalidation |
| --- | --- |
| Insertion without growth | None for existing values |
| Storage growth | All value pointers. Handles remain valid |
| Removal | Removed value only |
| Clear | All live values |
| Deinitialization or reinitialization | All values. Map lifetime ends |

## Cost and validation

Lookup, removal, insertion without growth, and capacity queries take O(1) time.
Growth takes O(allocated slots) time. Iteration and clearing scan allocated slots,
including vacant and retired slots.

`Map.assertValid()` validates map invariants without allocating.

## References

- [SlotMap operations and types](../../../src/collections/slot_map.zig)
