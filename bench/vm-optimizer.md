# Optimizing the register VM

The [benchmark](vm.md) measures compilation and execution separately.
Comparisons here use Zig 0.17.1 in ReleaseFast on arm64 macOS. The baseline
for this pass is the register interpreter at `4158b0e`. Each comparison
checks the same program, result and logical step count in both builds.
Optimized and unoptimized compilations can have different budgets. Preserve
each configuration's original accounting independently.

## Compile-time work and ownership

The built-in precedence groups have immutable names, associativity and a
fixed transitive closure. [The precedence table](../src/language/precedence.zig)
derives them once at comptime. A successful custom declaration starts a
private table and only a custom table needs to publish its own metadata.
Syntax storage owns per-module lookups, staging columns and temporary loop
fixups. The program owns the linked descriptors, their payloads, final code
and source locations. A specialized parameter default can still create
other functions, constants and diagnostics during lowering. Its temporary
code can expire without dropping those effects or resequencing defaults.

[Propagation](../src/language/optimizer/propagation.zig) starts with unknown
bindings. Only literals can seed a known value, and only a compatible store
can make it available to another binding read. The validation pass checks
for a literal and a matching read/write domain before building a control
flow graph. At joins all executable predecessors must agree, including the
bits of signed zero, quantity dimensions and possible handle operations.
Loop back edges can revoke earlier replacements. Host effects invalidate
knowledge about bindings while previously evaluated operands retain their
values. Work, size and iteration bounds remain independent of VM limits.

[Folding](../src/language/optimizer/folding.zig) uses the same numeric rules
as execution. Failures remain at their original source sites. Removing a
known branch can expose new propagation opportunities on the next round.
Once a block contracts, its input boundary marks can serve as the reachability
bitmap. The target map has room for entry plus one pending target per visited
instruction. The same scratch then holds the final indices of surviving PCs.
Backward edges, including self-jumps, retain their charge.

The [register proof](../src/language/registers.zig) records entry heights
and block boundaries in one allocation per function. Each reachable PC
enters the worklist once. At `d940464`, a private copy of the instructions
linked pending PCs through unused destinations. The current layout uses
the `position` column for these links, then reuses it for relocation.
The task planner borrows the heights and boundaries before the compiler
releases them. Opcode descriptions supply operand counts for both fixed
and variable-width windows.

The table uses the [counting allocator](support/Counter.zig) for one
optimized compilation of each standard input. Bytes include allocator
capacity. Peak covers concurrent live requests during compilation and
retained counts only the returned program. These metrics exclude the
native stack and process RSS.

| Input | Allocations before → after | Peak bytes before → after | Retained bytes before → after |
| --- | ---: | ---: | ---: |
| pi | 32 → 28 | 41,303 → 35,710 | 6,892 → 4,792 |
| fib | 34 → 30 | 46,586 → 45,732 | 7,516 → 5,224 |
| poly | 32 → 28 | 42,007 → 36,074 | 7,048 → 4,972 |
| call | 42 → 32 | 48,924 → 43,550 | 5,992 → 5,392 |
| trig | 31 → 26 | 29,910 → 28,880 | 6,430 → 2,418 |
| rec | 41 → 22 | 29,646 → 27,588 | 5,406 → 2,474 |
| mandel | 36 → 31 | 113,394 → 108,494 | 13,388 → 7,724 |
| mat | 38 → 33 | 257,094 → 258,050 | 13,594 → 8,180 |
| string | 32 → 28 | 46,232 → 36,274 | 7,358 → 5,300 |
| list | 34 → 29 | 69,540 → 69,420 | 8,830 → 3,912 |
| dict | 32 → 28 | 44,713 → 43,295 | 7,492 → 5,944 |
| record | 51 → 35 | 55,828 → 42,638 | 6,990 → 3,876 |
| units | 34 → 29 | 51,264 → 45,954 | 7,628 → 2,998 |

The matrix program's 956-byte peak increase is repeatable. Sharing the
built-in precedence table at `d50d73c` first raised the peak to 258,058
bytes. Later scratch changes reduced that by eight bytes. From the start
to the end of this phase, the syntax arena capacity measured immediately
after lowering grew from 92,900 to 97,118 bytes and
the program arena shrank from 5,550 to 2,312. They coexist during
optimization. Delaying allocation of the replacement table added two
allocator requests on eight workloads. Indexing it by binding reads alone
added two requests on nine workloads and increased the matrix peak to
265,044 bytes. The simpler eager per-PC table remains.

## Local copies, effects and calls

For `a + (b * c)`, the multiplication can leave `a` in its local slot if
its numeric mode excludes host calls. The read of `a` still checks
initialization and pays its tick before either inner operand. At `d940464`,
pending reads formed a chain through the unused `b` field. The current
analysis records each slot's defining PC in `defs` and uses `first` to
bound the slots eligible for forwarding. A block boundary, assignment,
tagged operator or possible callback discards the proof. A call, list
constructor or other contiguous window always gets private staging space,
even for one argument. A local
can refer to a mutable aggregate. Forwarding its slot gives no permission to
reuse a field, an element or an operation on that aggregate.

[Copy propagation](../src/language/registers.zig) replaces temporary
copies of locals with the original register at each safe use. The
[register tests](../src/language/tests/registers.zig) cover intervening
writes, joins and nested right operands. The [optimizer tests](../src/language/tests/optimizer/elision.zig)
check source locations after several rounds of constant propagation,
folding and dead-code elimination.

At `d940464`, complete fixed-parameter calls could already bind arguments
in a transferred window. The interpreter still entered the callee frame.
The following measurements isolate the earlier binding change.

In a four-build rotation with 28 execution samples per case, isolating
binding and operand decoding (`ae6a95b` to `de5b449`) changed recursive
Fibonacci from 198.412 to 187.606 ms and the polynomial call loop from
40.661 to 39.214 ms. Both retained their original steps and allocation
counts. The same comparison showed 33.560 to 33.947 ms on matrix
multiplication and 10.164 to 10.509 ms on record updates. Small differences
outside the changed path need matched repeats.

## Bounded function inlining

[Direct calls](../src/language/machine/InlineCall.zig) can now evaluate a
whole straight-line function in the caller. The expression can contain
up to eight body instructions plus a return. Each operand resolves to an
argument, a literal or a previous result. Copies become references to the
same immutable value. Sixteen f64 slots bound the combined input, literal
and result storage. Each interpreter invocation caches the expansion or
failed eligibility check for the last function ID it tried to inline.
A direct self-call proves the function contains a call, so it skips the
attempt and leaves the cache intact. Reentrant interpreters and workers
use independent storage. This adds no allocation to the program or VM heap.

Only verified programs with complete fixed arguments, float parameters,
a float result and checked register accesses qualify. The call still
checks depth. Each argument must have a finite f64 payload. The expression
uses the same scalar arithmetic in the original order, including separate
rounding and finite checks. The return still clears any transferred suffix.
If the next PC precedes the current scheduling boundary, the caller
rechecks its remaining budget up to that same boundary. At the boundary
it returns to regular dispatch.

A partial budget, conversion, unsupported instruction or arithmetic failure
leaves the caller unchanged and takes the [ordinary call path](vm-calls.md).
Only a complete success commits the body cost. The profiler reports every
absorbed PC with its own logical prefix. The [tests](../src/language/tests/machine/inlining.zig)
check frame elision directly and compare budget prefixes, diagnostics
and traces against a program forced through ordinary entry by an unused
invalid constant.

## Dispatch experiments

The profile of Mandelbrot before this pass counted 6,268,800 coalesced
local reads out of 16,030,473 dispatches. A separate scan of consecutive
local reads before each general dispatch slowed all 13 benchmarks in
21-sample comparisons. Mandelbrot went from 91.632 to 104.124 ms.
Decoding a second load only after a coalesced read was cheaper. Against
`de5b449`, 42 samples gave 93.375 to 90.614 ms on Mandelbrot and
186.762 to 183.027 ms on recursive Fibonacci, with 33.947 to 34.402 ms
on matrix multiplication. Restricting the second load to a coalesced
local reduced the observed benefit to about 1% on both target cases.
Neither speculative scanning scheme remains in the dispatch loop.

A numeric producer can instead request the existing binding continuation
for a matching fallthrough local store in the same block. The interpreter
checks the actual instruction, input register and mode before following.
The producer commits its temporary first. A store inside the budget and
task interval pays its own step and validates the binding at its own PC.
The [budget bound](vm-budget.md#checking-a-straight-line-prefix) includes
the scalar equality root. A following store outside that bound checks
its own remaining budget. The [prefix tests](../src/language/tests/machine/fusion.zig)
exercise both paths with and without hints, including a task offer between
the operations and a malformed store.

## Common expressions and loop invariants

Only successful immutable operations can be reused. An empty loop, an
untaken branch or an earlier failure may prevent the first evaluation.
Hoisting a division, power or local read before that edge could change the
first diagnostic or make a valid script fail. A global, an aggregate or a
host result can change even when the source expression repeats. The existing
fixed-point pass propagates proven constant loop invariants. Explicit read
checks and charges stay in place for dynamic operands. Multiplication and
addition retain separate rounding, overflow and finite checks. No FMA
contraction or reassociation is requested.

For a specialized real power the [scalar evaluator](../src/language/machine/scalars.zig)
can reuse the most recent successful result for the same two converted f64
bit patterns. The first execution stays at its original PC. Each subsequent
execution still reads and checks its operands, pays for the PC and commits
its result independently. A different pair computes and replaces the
entry. Quantity payloads, including dimensionless quantities, always use
the dimension-aware operation. Two keys and one optional result use
32 bytes on the tested target per invocation of the dispatch loop. A
recursive bytecode call in that loop can reuse a result solely by value.
Reentrant dispatch and worker tasks have their own storage. Nothing is
retained by a function, frame or shared program.

An experiment using four occurrences of `x^y` per iteration used 131,072
iterations, initial `x = 1.125` and `y = 3.0`. The changing version assigns
`x = (i % 8) + 1.0` at the start of every iteration. The control alternates
the two bases 1.125 and 2.0 on successive powers. It performs two powers
and one multiplication per iteration, so compare builds within each row.
Medians use 28 samples per build in rotation. Columns add one execution change at a time
after the call binding change. The prototype compiler in the last three
columns still used the discarded lazy allocation experiment.

| Execution, ms | Direct binding | + Forwarding | + Store fusion | + Power reuse |
| --- | ---: | ---: | ---: | ---: |
| Invariant power | 20.705 | 20.629 | 19.843 | 14.252 |
| Changing power | 25.607 | 25.684 | 24.971 | 21.261 |
| Alternating bases | 18.456 | 18.512 | 18.515 | 17.888 |
| Invariant product | 17.259 | 17.088 | 15.754 | 15.912 |
| rec | 183.498 | 185.422 | 178.388 | 178.125 |
| mandel | 89.717 | 89.913 | 88.869 | 89.510 |
| mat | 33.505 | 33.174 | 32.908 | 32.707 |
| pi | 24.044 | 24.125 | 24.321 | 24.777 |
| dict | 5.371 | 5.363 | 5.332 | 5.431 |

Among these probes only the two repeated-power inputs exercise the intended
cache hits. To check smaller effects, 12 further A/B/A rotations compared
the intermediate direct-binding build `de5b449` (A) with the prototype
in the last column (B). Against the mean of the controls per rotation,
`pi` slowed by 1.06% and `call` by 0.57%. The median absolute A/A differences
were 0.13% and 0.21% respectively. Both slowed down in 9 of 12 rotations.
`dict` changed by −0.08% with an A/A difference of 0.64%. These deltas
measure the incremental execution changes after direct binding. The whole
phase has a different baseline and compiler configuration.

## Whole pass

Alternating `4158b0e` with `d940464` for 21 samples per input kept each
result, logical step count and execution allocation peak unchanged. The
largest execution change was recursive Fibonacci, from 201.04 to 179.59 ms.
The polynomial call loop went from 40.06 to 38.55 ms and Mandelbrot from
90.32 to 89.14 ms. In a separate instrumented run the latter went from
16,030,473 to 13,802,863 visits to the main dispatch loop.

Six inputs took longer in the initial comparison. For each, we repeated
12 rotations with two copies of the baseline and one candidate, varying
the order and using the median of seven executions per process. The change
is the median relative to the mean of both baseline times in each rotation.
The control column is the median absolute relative difference between those
two baseline times. It measures local variation without providing a confidence
interval.

| Input | Execution time change | Control difference | Candidate slower than both controls |
| --- | ---: | ---: | ---: |
| pi | +1.22% | 0.28% | 10/12 |
| mat | +0.75% | 0.30% | 10/12 |
| fib | +1.01% | 0.80% | 7/12 |
| list | −1.20% | 1.02% | 1/12 |
| record | +0.21% | 1.07% | 4/12 |
| units | −0.25% | 0.66% | 1/12 |

Fewer dispatches alone do not guarantee a faster loop. The straight-line
store check is on the scalar path even where no store follows. On `pi`
one of six scalar operations per iteration takes the fused store. On
`mat` only 64 visits disappear over the full run. The earlier trials
show sensitivity to changes in dispatch and call handling. They do not
isolate a single cause for these small regressions.

## Ordered range reductions

[Reduction](../src/language/machine/Reduction.zig) starts only on entry
to a nonempty integer range. It traces the body to a single sum, rejects
carried dependencies other than that sum, and bounds every integer
intermediate by its affine endpoints. The 16 expressions and 16 slots
belong to this attempt alone. Invariants are computed once and identical
expressions share a node. Read-only real columns can have independent
strides. A host can explicitly authorize the shared real unary operations
for finite numbers. The native runtime checks the callback identity and
rejects calls after output transfer. A domain error anywhere in the range
returns control to the interpreter before any skipped store takes effect.
Eight terms are evaluated together with strict rounding. Each
lane is added in source order. Any unsupported operation, nonfinite
intermediate, insufficient budget or intervening scheduling boundary
keeps the original loop. The proof checks the final trip too. One ordinary trip then restores
all temporaries and takes the original exit. Worker roots keep their
per-store task checks and never batch a range. The profiler records absorbed
PCs separately from actual fetches and dispatches.
