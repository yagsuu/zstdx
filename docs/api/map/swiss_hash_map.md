# `stdx.map.SwissHashMap(K, V, Context)`

An allocator-backed hash map with caller-defined hashing and equality.
`Map` denotes `SwissHashMap(K, V, Context).Unmanaged`.

## Construction and ownership

`Map.init(context)` creates an empty map without allocating and stores the context
by value. Use the same allocator for allocation operations and `Map.deinit()`.
Deinitialization releases map storage and leaves the map unusable until
reinitialized.

The caller owns resources held by keys, values, and context, including borrowed
string bytes. Map operations do not release these resources. Zero-sized values
are supported.

The context implements `hash(self, key) u64` and `eql(self, a, b) bool` under the
[context rules](../contexts.md). Keys are passed by value, so standard-library
hash contexts are valid. Hashes need distributed entropy in both the low bits
and high seven bits. Keep context behavior and stored key contents consistent
while entries are present. The map does not prevent hash collision attacks.

## Access and insertion

| Operation | Contract |
| --- | --- |
| `Map.get(key)` / `Map.getMut(key)` | Return a read-only / mutable value pointer, or `null` for an absent key |
| `Map.insert(allocator, key, value)` | Stores a new entry and returns `null`. For an existing key, replaces the value and returns the previous value. Replacement retains the stored key |
| `Map.getOrInsert(allocator, key)` | Returns `found`, a read-only key pointer, and a mutable value pointer. A new value is undefined and must be initialized before reading or exposing it |

Existing-key operations do not allocate or rebuild storage.
`Map.insertAssumeCapacity()` and `Map.getOrInsertAssumeCapacity()` do not allocate.
For an absent key, the caller must provide `Map.remaining() > 0`.
Existing keys require no remaining capacity.

Keys are exposed only through read-only pointers.

## Capacity and reservation

`Map.capacity()` is the live-entry limit at 7/8 of physical slots.
`Map.remaining()` is a conservative additional-insertion budget that accounts for
deleted entries. It can be less than `Map.capacity() - Map.len()`.
Ordinary insertion can reuse deleted storage when this budget is zero.
Assume-capacity insertion still requires a positive budget for an absent key.

`Map.ensureTotalCapacity(allocator, n)` reserves enough budget to reach live count
`n`. `Map.ensureUnusedCapacity(allocator, n)` reserves at least `n` additional
insertions. These guarantees assume no intervening removals.

Reservation can rebuild storage without increasing physical capacity.
Growth and rebuilding invalidate entry pointers. Allocation failure during
reservation or insertion returns `error.OutOfMemory` and leaves membership,
pointers, and capacity unchanged. Unrepresentable sizes return
`error.OutOfMemory`.

## Removal and clearing

`Map.remove(key)` returns the stored key/value pair, or `null` for an absent key.
Removal does not rebuild storage or move other entries. The caller can release
resources through the returned pair.

`Map.clearRetainingCapacity()` removes all entries without releasing storage or
resources held by keys and values.

## Iteration and invalidation

`Map.iterator().next()` yields read-only key/value pointers.
`Map.iteratorMut().next()` yields read-only key pointers and mutable value pointers.
Iteration scans physical slots in unspecified order.

Structural mutation invalidates active iterators.

| Operation | Entry pointer invalidation |
| --- | --- |
| Insertion without rebuilding | None for existing entries |
| Growth or same-size rebuilding | All entries |
| Removal | Removed entry only |
| Clear or deinitialization | All entries |

`Map.assertValid()` validates map invariants without allocating.

## References

- [SwissHashMap operations and types](../../../src/map/swiss_hash_map.zig)
- [Abseil design](https://abseil.io/about/design/swisstables)
- [Abseil container contracts](https://abseil.io/docs/cpp/guides/container)
