# Register execution

The [data flow audit and register layout](vm-dataflow.md) describe how
the compiler assigns operands and preserves logical source positions.

[RegisterFile.zig](../src/language/machine/RegisterFile.zig) owns a contiguous
array of `Value` slots and one status byte per slot. A frame reserves
the declared local prefix and the temporary suffix assigned by the compiler.
The VM bounds the suffix by twice the instruction count before allocating.
Any reachable PC has a simple path from the entry because the assembler
requires equal heights at joins. Each instruction on that path adds at most
two slots. The largest increase comes from starting list iteration. A
combined arithmetic PC produces at most one temporary. A combined local
binding produces none. This bound still holds on physical code.

The [dispatch loop](../src/language/machine/interpreter.zig) holds the current
PC and a view of one frame. It checks the actual source indices, initialization
flags and write range on the executed path. A coalesced local load checks the
binding at its original PC without copying its value. The modes `dead` and
`unallocated` cannot execute. An externally supplied numeric mode also requires
the expected operand tags.

[Calls](vm-calls.md) save the continuation and resume PC. A direct
call can transfer the caller's temporary suffix to the callee. An
ordinary return writes into the caller's slot. Imports
complete the module on return. Default expressions use the same dispatch
loop. The waiting callee holds its supplied values until all defaults have
run, then enters the trace after argument coercion. A native callback copies
any incoming arguments before reserving a frame and restores the caller's
cursor and frame boundaries on both success and failure. Synchronous
mapping and projection callbacks validate their bound arguments and
optional shared context when borrowing them. Each new sample still gets
its own checks. The host must keep the borrowed graph stable during
sampling. Script mutations pass through the ordinary VM stores.

An isolated task runs through its final store. It charges the store and
checks the actual value at that PC, then returns the result without changing
the global. The coordinator commits the checked values in source order.
The task entry frame cannot batch across its pending assignment.
A batch of Typst requests requires each
future capture window to match the loaded registers and each store to read
the corresponding result. The VM commits those register writes and bindings
in source order. See the [register execution tests](../src/language/tests/machine/registers.zig).

## Numeric instructions

[Mode selection](../src/language/specialization.zig) runs during register
assignment, after optimization. A binding has the type established by its
last completed coercion. Within a block the compiler tracks pending operands
and local stores, including dimensions and exact small exponents. Incoming
edges discard this information. Dynamic calls, fields and indices retain
tagged dispatch. The first 64 operand facts, 64 producer indices and 32
local entries fit on the stack. Larger columns use scratch storage sized
to the function and released after layout.

The mode in `huak disassemble` lists physical operands in source order.
A single name denotes a unary input or a pair of like inputs. `int` and
`number` require i64 and f64 tags. A stored `float` can also contain a
dimensionless `quantity`. It retains quantity semantics, including for
comparison with integers above 2⁵³. Modes `to_number`, `to_length` and
`to_angle` convert at the original store or return.

A sparse column records the result of static dimension arithmetic at
each applicable PC, including compound units and known integer powers.
`[L2 A0]` denotes length squared. The VM verifies the column against the
unit library at entry, then matches actual dimensions and any required
exponent before use. Unresolved dimensions and stale hints use the same
dynamic rule as folding. Errors remain at their original events. The
column counts toward bytecode bytes and adds no dispatches.

The machine puts its cursor, step count and limits first and aligns this
prefix to the target's cache line. This keeps their relative line offsets
stable across callers. Frame storage has its ordinary alignment. To test
placement, vary the incoming stack position for the same linked code
separately from changes to code addresses. Use equal-length launch paths
when comparing executables, and record the build mode when measuring size.

[Scalar dispatch](../src/language/machine/scalars.zig) checks register
bounds and tags in source order. Equality charges the root pair before
comparing. Producers validate results. Immutable scalar and vector constants are
checked at entry, including function defaults. Errors wait for the
charged load or default binding. Graph defaults are checked at binding,
after staged defaults. Host results, external arguments and public
equality operands receive full validation. Shallow copies reuse the
builtin adapter's graph check. No host call can intervene.

Host and task callbacks default to direct global access. At the first
such invocation the VM revokes its input proofs before any re-entry.
Consumers then check inputs even on matching ownership. A table may declare `globals = .vm`
only if every write uses VM stores, including during re-entry. With finite
inputs such executions reuse producer checks on copies and conversions.
Vector arithmetic reuses the same proof for each component. A borrowed
scale factor is checked with the first component. Every new component
still receives a result check.
With preloaded graphs they instead check borrowed values on use. Prepared
nodes stay writable by their original owner. A fresh identity lets newly
created nodes retain their validation proof. See the [unit and boundary
tests](../src/language/tests/machine/numeric_inputs.zig) and [prefix
comparisons](../src/language/tests/machine/scalars.zig).

## Iteration and branches

[Lowering](../src/language/compiler/control.zig) emits the same control
flow for a statement and for each clause of a comprehension. It evaluates
the start, stop and step once in that order. The default step is +1.
`iterate_init` normalizes the operands using the actual input tags. Integer
inputs stay exact even when their static type is `any`. For a list the
three values are index zero, the list handle and its original length.

```text
    iterate_init       rT..rT+2
    iterate_test       rT, state rC..rC+2, exit
bind:
    store_local        rI <- rT
    ...body...
continue:
    iterate_advance    rT, state rC..rC+2, bind
exit:
    pop                rT
break:
```

The [instruction schema](../src/language/Instruction.zig) describes the
temporary result and the local updates separately. Both incoming edges
to the binding supply one value in the same temporary. Empty and finished
edges supply unit to the shared discard. Pending operands below that slot
survive a nested loop. A user assignment to `rI` leaves the cursor alone.

[Entry](../src/language/machine/iteration.zig) checks and stores the three
operands in reverse order, then tests the first value. On success the
cursor's status records the representation and direction. The following
slots have distinct limit and stride markers. Only entry can install the
pattern. An empty loop clears all three markers before exiting, so the
private slots cannot be read as ordinary locals on either edge. A write
to any member or an overlapping iterator invalidates the pattern.
An advance checks the frame boundary and all three roles before reading
typed payloads. Each activation owns its own markers. Calls can relocate
the frame, and returning releases the markers with the slots.

The back edge compares one new candidate against the inclusive stop and
updates only the cursor. Integer overflow and a floating result beyond
the finite stop end the range. A step rounding to the current value is
an error unless the endpoint has already been reached. Unit ranges keep
the common dimension established at entry. A list checks its length on
every advance, including the final one, and fetches each element from
the current storage so aliases can update the contents. General slices
use the same range classification and advance.

The budget counts logical work. The compact edge can batch charges
between observable operations at its single source location.

| Path | Logical steps | Work |
| --- | ---: | --- |
| Normalize | 1 | Check the range or list |
| Entry | 8 | Three stores, three reads, first test, branch |
| Successful advance | 12 | Three reads, advance, branch, cursor store, back jump, three reads, test, branch |
| Finished advance | 5 | Three reads, advance, branch |
| Binding or discard | 1 | Commit the user variable or discard the exit value |

An uninterrupted iteration therefore costs 13 loop steps. On success
the cursor changes at step six of the advance, and list materialization
can fail at step eleven. A length change or stalled step fails at step
four. A short budget stops before the first unpaid effect. Entry reads
each input when its store is charged. A damaged cursor, limit or stride
fails on the first, second or third logical read of the advance.

The propagation pass counts the same logical operations and keeps the
join states for the loop header and the continuing edge. Compressing
these edges otherwise changes which functions fit the proof budget.
That can enable folding in the rest of a function, moving a visible
store to an earlier execution step. The [budget test](../src/language/tests/optimizer/pipeline.zig)
checks both sides of the limit. Worker analysis treats list elements
as unknown even when the index is a proven integer. An element displayed
by a serial function can expose allocation order in earlier tasks.

[Register assignment](../src/language/registers.zig) marks adjacent
comparisons and conditional jumps within a block with `follow=branch`.
An adjacent leaf or binary scalar can write its local result at the same PC,
with its own source position and charge. A successful iterator edge uses
`follow=bind` to reach the shared store. The same hint applies to a separate
local store following a unary scalar operation.
The [VM](../src/language/machine/interpreter.zig) checks the actual
successor opcode, mode and input register before dispatching a pair.
A stale hint leaves the successor to ordinary dispatch. Both PCs,
register writes and charges remain observable. Symbolic execution sees
the comparison and jump separately.

At worker entry and during task scheduling, only a numeric operation
with no extra charge can dispatch its store within the current [fetch
bound](vm-budget.md#checking-a-straight-line-prefix). Other pairs
dispatch separately there. See the [iteration tests](../src/language/tests/machine/iteration.zig)
and [store fusion tests](../src/language/tests/machine/fusion.zig).

### Compile scratch after restoring the logical joins

For the matrix workload, the added states exposed growth of nested arenas.
Propagation and folding each own a temporary arena. A further arena around
both passes kept scratch capacity until the end of the optimization round.
The passes now release scratch directly to the backing allocator. The next
round takes ownership of the folded instructions without an extra copy.

| Matrix compilation | Allocations | Cumulative bytes | Peak live bytes | Retained program bytes |
| --- | ---: | ---: | ---: | ---: |
| Stack baseline | 24 | 514558 | 303070 | 16662 |
| Initial compact edges | 27 | 349214 | 220446 | 15654 |
| Logical joins with nested arenas | 29 | 1030386 | 561032 | 15654 |
| Per-pass scratch | 38 | 448338 | 257918 | 15654 |

The per-pass allocation count is higher. The reduction in peak capacity
comes from shorter scratch lifetimes and excludes process RSS.

### Initial comparison with numeric register execution

This ReleaseFast sample compares `be2eabe` with the first loop build
on aarch64 macOS using Zig 0.17.1 and the [VM benchmark](vm.md). Each
time is a median over 14 samples. Both runs had the same logical step
counts, execution allocation counts and peak live execution capacity
for each input. Each complete loop in these inputs lost 13 physical
instructions and their source entries, saving 208 bytes of code and 156
bytes of compact locations.

| Input | Before ms | Loops ms | Ratio | Compile µs before | Compile µs loops |
| --- | ---: | ---: | ---: | ---: | ---: |
| pi | 56.986 | 32.470 | 1.755 | 14.88 | 12.85 |
| fib | 34.638 | 13.518 | 2.562 | 19.52 | 13.65 |
| poly | 60.910 | 38.617 | 1.577 | 14.33 | 13.28 |
| call | 75.342 | 53.358 | 1.412 | 15.91 | 14.69 |
| trig | 78.179 | 57.050 | 1.370 | 13.13 | 11.84 |
| rec | 354.185 | 330.184 | 1.073 | 10.91 | 11.41 |
| mandel | 133.222 | 123.617 | 1.078 | 38.15 | 34.46 |
| mat | 76.448 | 44.369 | 1.723 | 57.79 | 44.04 |
| list | 41.684 | 16.360 | 2.548 | 22.70 | 18.54 |
| units | 37.875 | 24.559 | 1.542 | 19.30 | 16.75 |

The recursive case retained its code size and took 0.50 µs longer to
compile in this sample. Peak live compilation capacity for `poly` rose
from 45,402 to 46,064 bytes. The program for `call` retained 11,012
bytes, up from 10,712. Process high-water RSS rose for `trig` by 24,576
bytes, `rec` by 57,344 and `list` by 139,264. These process readings include
shared library residency. This first comparison covers the ten inputs
shown above.

## Slot storage experiment

A separate Zig 0.17.1 ReleaseFast experiment on aarch64 macOS compared
the actual 40-byte `Value` layout with homogeneous 8-byte `f64` or `i64`
slots. Both loops used preassigned offsets for about four million dependent
operations per measurement. Floating-point steps averaged two values and
checked finiteness. Integer steps used checked subtraction. For a frame
of length N, the first two slots held constants. Each of the next N − 2
slots received the result of combining the preceding slot with alternating
constant inputs. A variant passed the last two values to a simulated native
call after each sequence, boxing the two inputs for scalar storage. Both
variants checked the same result. Each of two runs used one warmup and
11 alternating measurements.

The table gives median time with `Value` divided by median time with
scalar slots. Ranges span both runs.

| Slots | Steps per sequence | f64 | f64 with call | i64 | i64 with call |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 9 | 7 | 1.099–1.109 | 0.957–0.966 | 1.180–1.235 | 2.643–2.805 |
| 14 | 12 | 1.065–1.078 | 1.020–1.035 | 1.170–1.202 | 1.884–1.983 |
| 40 | 38 | 1.014–1.020 | 1.071–1.083 | 1.038–1.047 | 1.178–1.189 |
| 1024 | 1022 | 1.014–1.015 | 1.016–1.019 | 0.993–1.000 | 0.986–1.009 |

At nine slots, the call variant favored scalar integers and tagged
floating-point values. The ratios converged near one for both integer
variants at 1,024 slots. This synthetic experiment
omits dispatch, class selection and layout metadata. It does not measure
whole-program speed. The [full interpreter comparison](vm-storage.md)
measures both indexed and statically grouped scalar storage, including
dispatch, recursive frames and host re-entry.

## First measurements with register execution

The [benchmark](vm.md) compared the stack machine at `9b36257` with an
early build of the interpreter in `0bee24e`. Measurements preceded the
final task metadata and indirect call diagnostic checks. They include the
instruction encoding and register assignment changes. Both builds used
Zig 0.17.1 ReleaseFast on aarch64 macOS with bytecode optimization enabled.
For every input the source hash, parameter, result and charged instruction
count matched. Each version ran twice per input, in separate processes.
The time columns are medians of 14 samples per version after warmup. The
ratio divides stack time by register time. The compiler columns include
the additional register assignment pass in the new build.

| Input | Stack ms | Registers ms | Ratio | Compile µs, stack | Compile µs, registers |
| --- | ---: | ---: | ---: | ---: | ---: |
| pi | 79.966 | 71.691 | 1.115 | 11.69 | 13.68 |
| fib | 56.533 | 51.654 | 1.094 | 17.44 | 18.67 |
| poly | 92.876 | 84.076 | 1.105 | 12.82 | 14.30 |
| call | 107.691 | 96.971 | 1.111 | 15.62 | 16.45 |
| trig | 100.547 | 93.846 | 1.071 | 11.17 | 12.47 |
| rec | 394.812 | 375.792 | 1.051 | 9.95 | 10.62 |
| mandel | 236.239 | 199.117 | 1.186 | 36.34 | 45.01 |
| mat | 105.077 | 95.605 | 1.099 | 50.47 | 61.00 |
| string | 54.704 | 54.741 | 0.999 | 13.67 | 16.05 |
| list | 58.051 | 58.863 | 0.986 | 20.04 | 26.06 |
| dict | 17.119 | 14.244 | 1.202 | 16.41 | 18.02 |
| record | 27.223 | 27.420 | 0.993 | 16.47 | 21.22 |
| units | 52.815 | 47.269 | 1.117 | 17.57 | 19.73 |

Compilation took longer for all inputs. Execution medians increased for
`string`, `list` and `record` by 0.037, 0.812 and 0.197 ms respectively.
This sample does not establish how repeatable those differences are.
The largest compiler peak increase occurred on `mandel`, from 182,082
to 224,226 bytes. The largest increase in retained program capacity was
on `mat`, from 16,662 to 18,150 bytes.

### Execution storage

The warmup counter measures peak live capacity requested from the backing
allocator in bytes. Cumulative requested capacity was equal to the peak
except for `dict`, which requested 5,950,440 and 5,950,526 bytes respectively.
Register execution needed one fewer allocation per input. The last two
columns are the median of two process high-water RSS readings per version
in bytes, including the dynamic library. They are sensitive to page
residency and cannot isolate VM storage.

| Input | Stack peak | Registers peak | Allocations, stack → registers | Stack RSS | Registers RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| pi | 1383 | 1229 | 5 → 4 | 6930432 | 6938624 |
| fib | 1512 | 1557 | 5 → 4 | 6971392 | 6971392 |
| poly | 1143 | 1188 | 5 → 4 | 6823936 | 6914048 |
| call | 1143 | 1188 | 5 → 4 | 7020544 | 7094272 |
| trig | 1143 | 1188 | 5 → 4 | 6971392 | 7061504 |
| rec | 5025 | 7425 | 5 → 4 | 6963200 | 7036928 |
| mandel | 198828 | 198873 | 12 → 11 | 7536640 | 7430144 |
| mat | 125606 | 125452 | 13 → 12 | 7528448 | 7561216 |
| string | 3211854 | 3211858 | 205 → 204 | 13475840 | 11927552 |
| list | 1333275 | 1333361 | 12 → 11 | 9420800 | 9379840 |
| dict | 3075132 | 3075218 | 44 → 43 | 17440768 | 17170432 |
| record | 8045257 | 8045261 | 500 → 499 | 23298048 | 19300352 |
| units | 1266 | 1311 | 5 → 4 | 6955008 | 7004160 |

### Recursion before transferring argument windows

A separate Debug probe ran [fib(30)](vm/rec.huak) in both VMs and read
the retained array capacities after each returned 832040. The observed
capacities account for the entire ReleaseFast allocation peak.

| Component | Stack bytes | Register bytes |
| --- | ---: | ---: |
| Value arena, 96-byte payload and 32-byte header | 128 | 128 |
| Call frame metadata, 42 records of 64 bytes | 2688 | 2688 |
| Initialization flags | 129 | 129 |
| Local slots and operand stack, 33 + 19 values | 2080 | 0 |
| Register file, 112 values | 0 | 4480 |
| Pending defaults | 0 | 0 |
| Total | 5025 | 7425 |

The entry needs one register. Each of the 30 simultaneous calls to `fib`
reserves three more, including temporaries unused during the recursive
call. The register file grows to a capacity of 112 to hold 91 slots. The
extra 60 slots of capacity at 40 bytes each account for the 2,400-byte
increase. Reuse of a caller's suffix requires a proof that the overwritten
registers are dead across that call. The VM accepts hand-built layouts in
which registers above the argument window stay live until after return.
See [transferred calls](vm-calls.md) for the new contract and measured capacity.
