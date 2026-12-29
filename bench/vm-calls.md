# Calls in the register VM

## Direct calls

The compiler resolves each direct target to a function index. A call with
`dst=d` and `b=n` reads `r[d..d+n)` and writes its result to `r[d]`. This
applies even when `n=0`. [Register assignment](../src/language/registers.zig)
knows the height before the call on every incoming edge. All locals and
pending values other than the arguments occupy indices below `d`. After
coalescing, the allocator sets `transfer` if `frame_len - (d + 1) <= n`.
This bounds the work of clearing slots on return by the number of
arguments checked on entry. A larger suffix, for instance one needed by
a later list literal, stays in the caller and the callee receives its
own window. The flag fits in the 16-byte
[instruction](../src/language/Instruction.zig).

In a hand-built register program the default is to preserve all other
slots, including arguments used again after return. Setting `transfer`
explicitly gives up the temporary suffix starting at `d`. Disassembly
shows the additional registers made undefined. The VM checks the actual
input and result windows before granting the suffix. In particular the
destination cannot be a local or any part of a private iterator.

The [program check](../src/language/machine/validation.zig) walks the
immutable code and [declarations](../src/language/Function.zig) once.
It checks that parameters fit the local prefix and validates the positional count,
defaults and rest slot. This costs one scan per declaration even
when many call sites share a long parameter list. A malformed declaration
or native call disables the shortcut for this program. Its error still
requires reaching and paying for the call.

[Entry](../src/language/machine/function_calls.zig) checks the target,
depth, register window and frame bounds at the charged call site. With
verified declarations a complete fixed prefix needs only a count
comparison. Other counts still require checking the omitted parameters
or the variadic rule. Values, including supplied defaults, retain their
own conversion and validation points.
In a transfer, the first argument is already at local zero. The
[register file](../src/language/machine/RegisterFile.zig) keeps the
supplied prefix and clears all other initialization flags in the new
frame. Exact scalar arguments stay in place. The VM reuses a finite
input proof when available and checks untrusted inputs. Other values
go through ordinary materialization and coercion.
A variadic tail uses callee storage until its freshly owned list exists.
No tail element can initialize a temporary.

An [expanded block](../src/language/compiler/blocks.zig) runs in its
caller's frame. With a variadic declaration it prepares the tail in the
argument window, assigns the fixed prefix in declaration order and
converts the prepared elements before publishing the list. An explicit
result type requires a completed assignment. The compiler can reuse a
matching direct return or a nested block's checked result. A dynamic
result still needs a check at the invocation, including after resuming
from a call. See the [budget rules](vm-budget.md).

The return continuation records the old end of the caller in place of
the result index, since the callee base is the destination. A shorter
callee can shrink the live array and a nested call can grow it again.
On return the VM restores the caller length, clears all surrendered
status bytes beyond the result and writes the checked return value.
Clearing the suffix costs one byte per released slot, even if the
callee used only a small part of it. A later read in malformed code
fails at its own PC. It cannot observe a leftover value or iterator.

Calls through a function value, imports and native callbacks still take
separate windows. For a typed function value the compiler checks supplied
expressions against its visible signature. At execution, indirect calls
check module entry and bind values, names and partial arguments against
the actual target. For instance, when a function accepting `any` is used
as `fn(float) -> any`, it still receives an integer argument as an integer.
The visible return type is checked after the implementation returns.
A missing dynamic default
suspends the call with register indices and the original call cursor. Defaults run in order
before the callee enters the trace and can re-enter through a native
callback. The callback retains its own argument copy, and restores the
frame count, pending calls, register boundary and charged cursor on exit.
On failure the [trace](vm-budget.md) uses the saved continuation of each
suspended caller. A normal call no longer copies a cursor into the callee.

## Default availability

For a [specialized function](../src/language/compiler/specialize.zig),
an incompatible default on an unannotated positional parameter makes
that position and every earlier one required. Otherwise a caller could
omit an earlier argument only by also omitting a required one. Later
positional defaults and all named defaults retain their own contracts.
The compiler lowers defaults in declaration order with ordinary expression
semantics and publishes their functions once the prefix is known. This
preserves the first diagnostic and lets annotated defaults refer to
globals whose types are still being inferred. Discarded bodies and their
private constants and argument tables stay in compiler scratch, including
when optional optimization is disabled.
The runtime continues to reject external signatures with a gap.

## Native calls

Direct calls contain the registry ID. The instruction walk checks this
ID and the encoded argument count before dispatch can reuse them. The VM
checks the register window and its contents on every call. A function
value or host callback must always resolve to a valid ID and meet its
actual arity, even after successful program validation. The
[adapter table](../src/language/machine/builtin_calls.zig) is generated
by Zig from [the signatures](../src/language/builtin.zig) and shared by
all machines. A fixed signature with a single required `any` parameter
uses `unaryAny`, which validates the input and passes the original slice
without a conversion buffer. For a fixed, nonempty parameter list of
required scalars and a scalar result, the adapter uses a fixed-size
argument buffer. The registry specifies the permitted conversion for
each integer or number input. Even a dimensionless quantity carries
dimension information for type checking and conversion. The general path
borrows the original argument slice until it needs a converted copy.
Omitted optional operands keep their distinct tag. A host callback
checks arity and sends its validated inputs directly to `adapt`.

All three adapters try the language primitives first and delegate other
calls to `Host.vtable.callBuiltin`. They preserve the host's error message,
result type checks, finite payload checks and external graph validation.
The production [math implementation](../src/language/runtime/math.zig)
remains in the runtime. The pure VM has no direct dependency on it.

## Measurements

The initial experiment recorded on 2026-12-27 in `52da3d7` compares
`0e4dab8` to the first build with window transfer and scalar adapters.
It predates the changes to specialized defaults, borrowed argument
slices, the cost bound for window transfer and program validation. Each time
is the median of 21 interleaved ReleaseFast samples on aarch64 macOS
using Zig 0.17.1 and the [VM benchmark](vm.md). Result values, code
sizes, logical steps, compiler peak bytes, retained program capacity
and execution allocation counts agreed for each pair.

| Input | Before ms | Calls ms | Ratio | Compile µs before | Compile µs calls | Execution peak bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| call | 53.115 | 50.505 | 1.052 | 14.85 | 15.11 | 1188 |
| trig | 56.136 | 41.574 | 1.350 | 12.04 | 11.60 | 1188 |
| rec | 327.871 | 268.511 | 1.221 | 11.04 | 11.36 | 7425 → 4265 |
| pi | 31.156 | 31.436 | 0.991 | 12.80 | 12.94 | 1229 |
| mat | 44.595 | 44.504 | 1.002 | 48.28 | 47.19 | 125452 |
| list | 16.325 | 16.327 | 1.000 | 19.34 | 20.33 | 1333361 |

The last three inputs serve as controls. The pi median was 0.9% slower
and the list compile median rose by 0.99 µs. This sample alone cannot
separate such changes from run-to-run variation.

The [recursive Fibonacci input](vm/rec.huak) returns 832040 in
26,925,370 logical steps with both layouts. Its first recursive call
starts at r1. The second starts at r2, keeping the first result in r1.
The script declares one slot and `fib` declares three. A Debug probe on aarch64
macOS with Zig 0.17.1 read the retained array capacities after return.
Their sum matches peak live execution bytes from the ReleaseFast
[benchmark](vm.md). These counts exclude compiler scratch and process RSS.

| Component | Before transfer | With transfer |
| --- | ---: | ---: |
| VM arena and header | 128 | 128 |
| 42 call frames of 64 bytes | 2688 | 2688 |
| Status capacity | 129 | 129 |
| Value slots at 40 bytes each | 112 × 40 | 33 × 40 |
| Pending defaults | 0 | 0 |
| Total bytes | 7425 | 4265 |

These capacities describe the two builds in this experiment. The later
[cursor change](vm-budget.md) reduced the same input's peak to 2,897 bytes.

## Inlining and tail calls

Inlining has to preserve the call and return charges, argument and result
conversion sites, the depth limit and source frames. Eliminating a tail
call also has to restore every pending return conversion in order and
retain enough information for failures in each caller. This change
shares storage while retaining logical frames and PCs. The
[polynomial pair](vm.md) measured short-call overhead in that experiment.
With [ordered reductions](vm-optimizer.md), the polynomial loop can batch
its terms. The call variant expands the callee separately, so the difference
includes the benefit of batching.

See the [window and host tests](../src/language/tests/machine/transfer.zig),
[callback checks](../src/language/tests/machine/callbacks.zig),
[malformed programs](../src/language/tests/machine/registers.zig)
and [specialization tests](../src/language/tests/compiler/specialized_defaults.zig).
