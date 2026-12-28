# Collections in the register VM

## Data and work

The [matrix input](vm/mat.huak) reads two ordinary lists in each
of 64³ inner iterations, for 524,288 indexed reads. The indices and the
arithmetic still use the ordinary VM rules. A mutable
[list](../src/language/types/ListStorage.zig) already stores one
contiguous column selected by its first element. On aarch64 macOS both
integers and numbers use 8 bytes per element. Boxing each entry as a
`Value` would use 40. One matrix input therefore holds 32,768 bytes of
numbers, or 163,840 bytes if boxed, before spare capacity and the header.

The list header has stable identity across relocation and promotion.
Each index operation checks the actual key and current bounds, and
looks up the current column. A change of tag promotes a homogeneous
column to mixed storage. No common numeric type is inferred from the
contents. Integer precision, signed zero and dimensional payloads
survive either representation. Reading a template still materializes
it before it can become a mutable child.

`List.storage()` lets a consumer borrow the current column, as in
[list equality](../src/language/machine/operators.zig). After checking the
column tag, it can read `column.int.items` or `column.number.items` directly.
An alias can replace the column even without changing its length. A reader
must reacquire it after a possible mutation or host callback.

## Comprehensions and allocation

Each element has one `list_collect` instruction at the element's source
location. It validates the item, checks ownership of the target and
appends the item as a single value even when the item is a list.
The target and item occupy independent registers, so the existing
local forwarding rule applies. Neither input register is overwritten.
Literal appends have a different contract. Their argument window
keeps both the literal's and the target's failure positions.

For one unfiltered `for` clause, the compiler puts the private cursor's
one-based slot number into the unused destination field after register
assignment. The disassembler prints the zero-based register. This is
an allocation hint. It never produces a value or changes the next PC.
Construction starts empty. A successful append with room does no count
arithmetic. A first element or a full column can consult the cursor
after checking the three iterator markers.

An ascending or descending integer range has
`floor(abs(stop - current) / abs(step)) + 1` remaining items including
the current one. The difference is computed in a wider type. An
unrepresentable count, an inexact floating traversal, an invalidated
marker or insufficient remaining edge budget disables the hint. For a
list the original length must still match. The next advance remains
responsible for diagnosing any structural change.

Zero-sized elements such as `none` use no payload storage. Their column
can grow beyond the signed integer range on a 64-bit host. Both `len` and
open-ended slices check that conversion before using the length.

For a nonzero payload and length `n`, let `g` be the standard array growth
capacity for `n + 1`. When an append grows a nonempty full column
without changing its representation, capacity is at least
`n + floor((g - n) / 2)` and at most `g`. Within these bounds the hint
trims excess space at the last growth. The first allocation
may use any capacity from 1 to `g`. Even malicious repeated hints keep
geometric growth. Large range endpoints cannot request a large initial
buffer. The actual first value chooses the payload type. The first
append with a different tag reserves exactly `n + 1` mixed slots
before publishing the new column. This promotion happens at most once.

A change of column representation uses the known batch length. An
existing representation keeps ordinary geometric growth, including
the first mixed batch in the default empty column. Sizing this batch
exactly required growth on the next append. The allocator may grow the
buffer in place or relocate it. Small displaced buffers
can stay in the execution arena until teardown. Further appends to a
mixed column skip the input tag scan. Promotion and
appending a typed column to a mixed list share one boxing loop. Self-append
reads through the shared header after reserving the destination.

## Copies and external values

A shallow copy of a read-only list with no template children needs one
fresh outer node. This includes mixed lists and lists that already hold
runtime references. Nested templates may refer back to their materialized
root, and ownerless host nodes can be claimed in place. Both cases keep
the separate shallow-copy step. A selected slice uses
the same checked sequence of indices for foreign validation and copying.
A single selected element needs no stride conversion. This matters
on wasm32, where either sign of an i64 stride can exceed usize.

Record accesses use the declaration's field name when available.
The VM still checks the actual descriptor, field count, slot and name
for external programs and pooled strings. Initial fields and later
assignments follow the same scalar and dynamic coercions as local
stores. Host results always pass external validation.

Binding a validated node owned by this execution to its exact type or
`any` keeps the original reference. Other bindings still check for
templates and conversions. A direct host writer invalidates the ownership
proof even for a node carrying the current execution's identity.

Dictionary updates use one `getOrPut` operation. A new entry owns a
copy of its key bytes. Failure to allocate those bytes undoes the
append. A shallow copy of an owned dictionary shares
immutable key bytes and preserves insertion order. Cloning a template
graph reserves its key count before materializing children and assigns
ownership only after the whole graph is valid.

Formatting tracks aggregate ancestors on the active call path. Two
siblings can refer to the same node. Only an ancestor reference emits
a cycle marker. Formatting a scalar needs no ancestor array. The depth,
node and output limits are unchanged.

See the [collection tests](../src/language/tests/machine/collections.zig),
[storage tests](../src/language/tests/types/list_storage.zig),
[slice tests](../src/language/tests/machine/slices.zig) and
[formatting tests](../src/language/runtime/formatting.zig).

## Work after the call changes

The dispatch probe at `a8edbcb` counted 100,000 `list_collect` operations,
100,000 indexed reads and 100,000 indexed writes in [list](vm/list.huak).
In [record](vm/record.huak) it counted 50,000 constructions, 200,000 field
reads and 50,000 field writes, all field operations using declared slots.
Repeated execution samples showed both bindings of each record reaching
the general conversion path. The ownership check above covers these two
bindings while retaining the descriptor and field checks at access time.

## Earlier measurements at `8db3a46`

Sampling a ReleaseFast build at `52da3d7` pointed to two different
costs. Reading the current list element repeatedly switched on its
representation. For `dict`, formatting the integer key also cleared 257
optional ancestor entries on every call. The `str` operation now visits
the active path only for aggregates. Record construction and field
writes use the same scalar checks as local stores. A matching scalar
no longer needs a stack frame large enough to materialize a graph.

The [benchmark](vm.md) compared `1b06e09` with `8db3a46` using Zig
0.17.1 ReleaseFast on aarch64 macOS with bytecode optimization enabled.
For each input, four runs per build in separate processes yielded 28
timed samples per build after warmup. The table gives sample medians.
The ratio divides the earlier execution time by the new one. Each
compile sample averages 16 compilations. Parameters, source hashes,
results, logical steps and bytecode sizes matched between builds.
The instructions themselves changed, including the operands of
comprehension appends.

| Input | Before ms | After ms | Ratio | Compile µs before | Compile µs after |
| --- | ---: | ---: | ---: | ---: | ---: |
| mat | 45.729 | 42.934 | 1.065 | 50.08 | 49.57 |
| list | 16.720 | 14.253 | 1.173 | 20.61 | 18.90 |
| dict | 9.148 | 6.574 | 1.391 | 14.69 | 14.32 |
| record | 17.685 | 12.290 | 1.439 | 16.07 | 16.44 |
| string | 37.726 | 25.523 | 1.478 | 13.52 | 13.95 |
| mandel | 125.033 | 122.679 | 1.019 | 36.49 | 35.46 |
| pi | 31.975 | 32.847 | 0.973 | 12.89 | 13.15 |

Compiler allocation counts, total bytes, peaks and retained program
bytes were unchanged. Execution allocation counts also matched.
The `list` execution peak fell by 115,736
bytes with the same 11 allocation requests. The two comprehensions
in `mat` each have two loops and use ordinary geometric growth.
The last column gives median process high-water marks in bytes.
These include the runtime, compiler, libraries and allocator overhead.

| Input | Compile peak | Execution peak | Execution allocations | Process peak RSS |
| --- | ---: | ---: | ---: | ---: |
| mat | 257094 | 125452 | 12 | 7593984 → 7651328 |
| list | 69540 | 1333361 → 1217625 | 11 | 10272768 → 9666560 |
| dict | 44713 | 3075218 | 43 | 15015936 → 15122432 |
| record | 55828 | 8045261 | 499 | 19374080 → 23470080 |
| string | 46232 | 3211858 | 204 | 10526720 → 13721600 |
| mandel | 113394 | 198873 | 11 | 7651328 → 7831552 |
| pi | 41303 | 1229 | 4 | 7061504 → 7094272 |

For `record`, the earlier build alone ranged from 15,335,424 to
23,445,504 RSS bytes. For `string` all four new processes used more
resident memory in this run. In a repeat with eight fresh processes
per build, the `record` medians were 23,429,120 and 23,486,464 bytes,
and both `string` medians were 13,713,408 bytes. The earlier build
sometimes reached a lower RSS while the new build consistently reached
the higher level. Both requested exactly the same live and cumulative
allocation sizes for these inputs.

### Control runs

An intermediate version increased the `mandel` median from 124.695 to
131.525 ms in 42 samples per version. Moving the uncommon assignment
path into a separate function shrank the common assignment frame on
this target from 320 to 80 bytes. The final comparison above no longer
shows that slowdown.

Here are additional execution ratios relative to `1b06e09`, measured
in separate runs. A blank entry means the input was skipped in that
run. The `pi` medians moved in both directions, and `poly` was slower
in both comparisons. The size of the `poly` change is uncertain.
For example, individual process medians in the longer run ranged
from 38.9 to 57.6 ms before the change and from 41.1 to 58.1 ms after.

| Input | 21 samples per build | 56 samples per build |
| --- | ---: | ---: |
| pi | 0.998 | 1.095 |
| poly | 0.982 | 0.969 |
| trig | 0.984 | 1.033 |
| units | 0.977 | 1.000 |
| call | 1.012 | |
| rec | 1.034 | |
| fib | 1.017 | |
| record | | 1.453 |
| string | | 1.557 |

A further control ran `poly` in 12 triplets, each with two processes
using the same `1b06e09` binary and one using `8db3a46`. Each process
reported the median of seven samples. The six possible orders each
ran twice. In this higher-load run the median absolute difference
between identical binaries was 12.92% of the first control. The new
build took longer than both controls in two triplets. These data
cannot resolve a 2–3% change. The earlier slowdowns remain open.
