# `stdx.meta.contract`

`stdx.meta.contract` defines compile-time type requirements. `check(T)` returns
the first mismatch; `require(T)` reports it as a compile error.

`contract` denotes `stdx.meta.contract`.

## Contract types

A contract is a type with these declarations:

| Declaration | Result |
| --- | --- |
| `name` | The contract name |
| `check(T)` | `null` when `T` satisfies the contract. Otherwise, the failure detail |
| `require(T)` | A compile error when `T` does not satisfy the contract |

Call `check` and `require` at compile time. Use `check` to test failure details.

For a contract from `contract.Contract`, the `require` message is
`<name>: <detail>`. For `contract.Int` and `contract.ErrorSet`, the message is
the detail. A check stops at the first failure.

## Defining a contract

`contract.Contract(name, spec)` returns a contract type. `spec` is a struct
literal with optional sections. The contract checks the sections in this order:

1. `.layout`
2. `.fields`
3. `.declarations`
4. `.where`

```zig
const contract = stdx.meta.contract;
const Self = contract.Self;

const ClockBackendContract = contract.Contract("clock backend", .{ .declarations = .{
    .now = fn (*Self) Instant,
    .sleep = contract.optional(fn (*Self, Duration) void),
} });
```

These errors in a spec cause a compile error at the definition:

- An unknown section, layout property, or layout limit.
- A field or declaration entry that is not a type pattern or `contract.optional(...)`.
- A `.where` entry that does not come from `contract.where`.
- A `contract.Member` that does not name an earlier declaration in the same contract.

### `.layout`

`.size` and `.alignment` set byte limits for `@sizeOf(T)` and `@alignOf(T)`.
An integer sets an exact value. `.{ .min = a, .max = b }` sets an inclusive
range, and each limit is optional.

### `.fields`

Each entry maps a field name to a pattern. `T` must be a struct or union.
The field type must match the pattern. A `contract.optional(pattern)` field can
be absent. When it is present, its type must match.

### `.declarations`

Each entry maps a public declaration name to a pattern. `T` must be a struct,
union, enum, or opaque type.

| Pattern | Requirement |
| --- | --- |
| Function type | A function whose type matches the pattern. Methods use `Self` for the receiver |
| Contract type | A declared type that satisfies the contract |
| `contract.Any` | The declaration exists |
| Other type `V` | A constant of type `V`. An untyped integer constant must fit an integer `V`. An untyped numeric constant matches a float `V` |
| `contract.optional(pattern)` | The declaration can be absent. When it is present, it must match `pattern` |

### `.where`

Each entry is `contract.where(description, predicate)`. `predicate` takes the
checked type and returns `bool`. When it returns false, the detail is
`<T>: <description>`. Use `.where` only for a requirement that the other
sections cannot state.

## Patterns

A pattern is a type. Placeholders:

| Placeholder | Matches |
| --- | --- |
| `contract.Self` | The checked type |
| `contract.Any` | Any type, including `anytype` parameters and generic return types. Only `contract.Any` matches these |
| `contract.Member("X")` | The type that the checked type declares as `X` |
| A contract type | A type that satisfies that contract |

Other types match structurally:

- Pointers match in size, sentinel presence and value, and the `const`,
  `volatile`, `allowzero`, address space, and alignment attributes.
- Optionals, arrays, and error-union payloads match their child types. Arrays
  also match in length and sentinel presence and value.
- `anyerror!X` matches an error union with any error set and payload `X`. Other
  error sets match only the same set.
- Functions match in parameter count, variadic state, calling convention,
  parameter types, and return type. `inline` matches the default calling
  convention. Parameter names are ignored.
  Generic functions require an `Any` parameter or return pattern. Zig reflection
  does not identify each typed `comptime` parameter; calls to an accepted generic
  function must still satisfy its compile-time requirements.
- All other types match only the same type.

## Built-in contracts

| Contract | Requirement |
| --- | --- |
| `contract.Int(options)` | An integer type |
| `contract.ErrorSet(options)` | An error set |
| `contract.RuntimeValue` | A type with nonzero size |

`contract.Int` options:

| Option | Default | Requirement |
| --- | --- | --- |
| `.signedness` | `null` | Required signedness |
| `.bits` | `.{}` | Inclusive bit-width range with optional `.min` and `.max` |
| `.byte_multiple` | `false` | When true, the bit width is a multiple of 8 |
| `.target_sized` | `true` | When false, `usize` and `isize` fail |

`contract.ErrorSet` options:

| Option | Default | Requirement |
| --- | --- | --- |
| `.explicit` | `false` | When true, `anyerror` fails |
| `.subset_of` | `null` | When set, every error is in this set. `anyerror` fails unless this set is `anyerror` |

The name of a built-in contract describes its options, for example
`unsigned integer of 1 to 64 bits`.

## References

- [Contracts](../../../src/meta/contract.zig)
