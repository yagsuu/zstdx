# `stdx.metrics`

Typed counters and gauges record independent values.

Both factories take a nonempty compile-time label before the value type:
`Counter(label, T)` and `Gauge(label, T)`. The label describes the metric.
Empty labels cause compile errors.

## Counters

[`Counter`](../../src/metrics/counter.zig) accepts unsigned runtime integer types
with at least one bit, including `u128`. Unsupported types cause compile errors.

`Counter.init()` and `Counter.reset()` set the value to zero.
If addition exceeds the declared integer width, `Counter.add(amount)` returns
`error.Overflow` and leaves the value unchanged.

## Gauges

[`Gauge`](../../src/metrics/gauge.zig) accepts any runtime-storable type `T`,
including structures, optional values, pointers, and slices.
Types that require compile-time storage cause compile errors.

`Gauge.init(initial)` requires an initial value. `Gauge.set(observation)` replaces
the value without numeric limits, including nonfinite floats.
Use an optional `T` and `Gauge.init(null)` when absence is required.
Use `Gauge.set()` to clear or restore a gauge.

Gauge assignment copies `T` without acquiring ownership of referenced storage.
Pointers and slices borrow their targets. Callers must keep those targets alive
for every access through the recorded value. Construction and replacement do not free
or modify the targets.

## Shared access

Counter and gauge operations do not allocate or wait. Callers must synchronize
shared mutation and access. Copying a counter or gauge copies its recorded value.
Copies of pointer or slice values continue to reference the same targets.
