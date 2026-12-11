# Contexts

A context is a value that supplies an ordering, equality, or hash relation to a
primitive. The context type declares the relation as methods.

## Supplying a context

- A primitive that keeps a context takes a `Context` type parameter and receives
  the context value in `init(context)`.
- An operation that uses a context once takes `context: anytype`.
- A context without state is `.{}`.
- Each method takes the context by value as its first parameter.
- The primitive checks the context methods at compile time. A missing method or
  a different signature causes a compile error.

## Methods

| Method | Signature | Law |
| --- | --- | --- |
| `compare` | `fn (self, lhs: *const T, rhs: *const T) std.math.Order` | Total order. `compare(a, b) == .lt` implies `compare(b, a) == .gt`. Ordering and `.eq` are transitive |
| `lessThan` | `fn (self, lhs: *const T, rhs: *const T) bool` | Strict weak order: irreflexive, asymmetric, transitive, and transitively incomparable |
| `eql` | `fn (self, lhs: *const T, rhs: *const T) bool` | Equivalence relation: reflexive, symmetric, and transitive |
| `hash` | `fn (self, key: K) u64` | With `eql`, `eql(a, b)` implies `hash(a) == hash(b)`. Collisions are permitted |

Operands are read-only pointers. Hash contexts take keys by value, as in
`std.hash_map`: `hash(self, key: K) u64` and `eql(self, a: K, b: K) bool`.
`std.hash_map.AutoContext(K)` is a valid hash context.

The laws hold for every value that the primitive stores or processes.

## Rules for methods

A context method MUST NOT:

- Allocate or wait.
- Mutate the collection, the stored values, or the algorithm input.
- Re-enter the same primitive instance.
- Keep operand pointers after it returns.

A context method MUST return the same result for the same operands while the
values are stored.

Hash the key value, not its address.

## Consumers

| Primitive | Methods |
| --- | --- |
| [`tree.BTree`, `tree.BPlusTree`](tree/b_tree.md) | `compare` |
| [`map.SwissHashMap`](map/swiss_hash_map.md) | `hash`, `eql` |
| [`ranges.RangeMap.coalesceAdjacent`](ranges/map.md) | `eql` |
| [`intrusive.heap.Heap`](intrusive/heap.md) | `lessThan` |
