# `stdx.layout.cache`

`stdx.layout.cache` describes target cache lines. `CacheAlign` and `CachePad`
wrap a payload with cache-line alignment.

## Cache-line model

`cache.Line` has two byte sizes. `stdx.layout.CacheLine` is the same type.

| Field | Use |
| --- | --- |
| `size` | Access line size. Use it to place data in lines, for example slab coloring |
| `isolation_size` | Distance that prevents false sharing between independent values, including adjacent-line prefetch effects. It is `std.atomic.cacheLineForCpu(cpu)` |

`Line.forCpu(cpu)` returns the model for a target CPU:

| Architecture | `size` |
| --- | --- |
| `x86`, `x86_64` | 64 |
| `aarch64`, `aarch64_be`, Apple CPU models | 128 |
| `aarch64`, `aarch64_be`, other CPU models | 64 |
| Other architectures | `isolation_size` |

`cache.line` is `Line.forCpu(builtin.cpu)`: compile-time values for the
compilation target, not read from the running CPU.

## Payload and target

Both factories require a payload type `T` that can be an ordinary runtime
struct field. `void` and zero-sized payloads are compile errors.

Wrapper size, alignment, and padding can differ between targets.

## Representation and construction

| Property | `layout.CacheAlign(T)` | `layout.CachePad(T)` |
| --- | --- | --- |
| Payload | `value: T` with the wrapper alignment. No default | Same |
| Explicit padding | None | `_pad: [pad]u8`, with a zero-filled default, including when `pad == 0` |
| Padding length | — | `0` when `@sizeOf(T)` is a multiple of `line.isolation_size`. Otherwise `line.isolation_size - (@sizeOf(T) % line.isolation_size)` |
| Wrapper alignment | The larger of `line.isolation_size` and `@alignOf(T)` | Same |
| Wrapper size | Size of a single-field struct with the stated alignment, including implicit trailing padding | Size of the aligned payload and explicit padding, rounded to the wrapper alignment |

Array elements of either wrapper are at least `line.isolation_size` bytes apart.

The factories operate at comptime without runtime allocation or waiting.
The caller manages payload ownership and lifetime and synchronizes concurrent
access according to `T`'s rules.

## References

- [Cache-line wrappers](../../../src/layout/cache.zig)
