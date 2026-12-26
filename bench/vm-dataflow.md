# Huak VM data flow before register lowering

This audit covers the stack machine at `9b36257`. Paths below are relative
to [src/language](../src/language/) unless specified. The layout and execution
counts are measurements. The register design is a proposal.

## Where the types go

`compiler.zig` parses a `ModuleGraph` and calls `compiler/lowering.zig` in
dependency order. `checkGraph` and `checkGraphExportTypes` share this lowering
with compilation and discard the temporary code. Only compilation optimizes,
publishes functions and plans tasks. Source text survives with the program.
The compiler releases the AST, lowering buffers and optimization scratch.

`compiler/expressions.zig` returns a `Type`. The compiler knows the effective
type of a read from `TypeEnv`, the operator result from `binaryType`, and
call signatures from declarations, builtin inference and template
specialization. Narrowing can end at a branch join, loop mutation, call or
import. A type-only probe can run without emitting code. `Context.emit`
records an opcode, two unsigned operands and a separate location. It tracks
stack depth, but discards expression types. The program retains constant
tags, global and local types, parameter and result types, records and the
function signature table.

**A static type need not determine a runtime tag.** Run the
[mixed numeric branches test](../src/language/tests/machine/interpreter.zig)
with optimization on and off. Given `x := if flag then 1 else 2.0 end`,
the true branch yields `"int"` for `typeof(if flag then 1 else 2.0 end)`
and `"number"` for `typeof(x)`. The false branch yields `"number"` twice.
`function_types.joinType` finds a common type. The store performs the
conversion. An early float conversion could also lose integer precision.
Other examples include a covariant function result, a list element of type
`any` and a dimensionless `Value.quantity` whose `valueType()` is `number`.

## Measured storage and a loop

The [VM benchmark](vm.md) compiled all 13 inputs with optimization on
using Zig 0.17.1 ReleaseFast for aarch64 macOS. `bench/vm.zig` reports
`@sizeOf` and `@alignOf` in bytes for each target.

| Type | Size | Alignment |
| --- | ---: | ---: |
| `Value` | 40 | 8 |
| `Instruction` | 12 | 4 |
| `Type` | 12 | 4 |
| `SourceMap.Entry` | 12 | 4 |
| `Location` for wide offsets | 24 | 8 |

Across the 13 programs, 956 instructions used 11,472 bytes of code and
11,472 bytes of compact source maps. These are slice lengths in bytes.
The benchmark reports allocator capacity and process peak RSS separately.

| Declared slots | Total | int | number | boolean | any | Other |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Globals | 47 | 25 | 10 | 0 | 0 | 12 |
| Locals including parameters and compiler temporaries | 126 | 90 | 12 | 0 | 16 | 8 |

Each function counts once. These totals exclude recursion depth and
temporary operand pressure. Run `huak disassemble bench/vm/pi.huak`
for a separate check. The five declared locals coexist with a peak operand
depth of five immediately after instruction 25 (`s`, `4.0`, `1.0`, `x`,
`x`). A full iteration executes addresses 9 through 37. Six of those
29 steps just reload the current value, stop and step for test and advance.
The last iteration skips 36 and 37. With nine setup and six exit steps,
the default run costs `29 × 200000 + 13 = 5800013` steps, as measured.

## Dependencies on the current encoding

| Consumer | Constraint on register lowering |
| --- | --- |
| `compiler/control.zig`, `compiler/operators.zig`, `compiler/blocks.zig` | Branch values, short circuits and `??` merge at a common destination. Early return, break and continue discard pending operands. Evaluate each operand once and preserve its value across later side effects. `duplicate` materializes a template once and shares the result. |
| `compiler/control.zig`, `machine/iteration.zig` | Each `for` loop and each `for` clause in a comprehension uses three private state slots independent of the user variable. Preserve initialization before an empty loop, inclusive bounds, descending and mixed ranges, overshoot termination, stalled-float errors and list length checks. Give test and advance explicit outputs or edges. |
| `optimizer.zig`, `optimizer/propagation/`, `optimizer/folding.zig` | Propagation merges stack and binding facts to a bounded fixed point. Folding inspects adjacent producers within a block, remaps jumps and origins, and fuses literal appends. Use explicit definitions and uses. Preserve exact immutable constants, coercion and effect barriers, reachable failures, and the shared pool remap including field and Typst references. Exhausted proof budgets permit conservative code. |
| `tasks/effects.zig`, `tasks/plan.zig`, `tasks/Executor.zig` | Empty-stack entry and one value before a store currently delimit isolated RHS code. Require a single-entry region with no incoming temporary dependencies or escaping writes except its explicit result. Retain the ownership, identity, global read and Typst proofs. Workers inherit a frozen snapshot. Publish in order, charge the coordinator store once, preserve successful prefixes and roll back for serial execution on insufficient budget. |
| `machine/typst_requests.zig` | Ordered name/value pairs, shows, whole-module use, module name and origin form the request. Batching scans following loads, module checks and text stores. Use explicit sources and dependencies. Stop at a read of a pending result, uninitialized input or effect. Charge each logical prefix and retain the failed request's location. |
| `symbolic/interpreter.zig`, `symbolic/blocks.zig`, `color/expressions.zig` | Interval splits save frames, polynomial analysis reads expressions and forward blocks merge stack rows and locals. Read registers symbolically, merge live definitions by predecessor and keep ordered comparisons and eager checks even on discarded values. Preserve unsupported cases, separate work and storage limits and source PCs. |
| [Tooling](../src/tooling/) and [disassembly](../cli/disassemble.zig) | LSP diagnostics check the graph, hover can request export types and `huak/outputs` compiles it. `outputs.defaultSource` currently proves a snapshot alias via adjacent global load/store, control flow and later writes. Follow the actual producer and reject uncertain aliases. Print the executed instructions with registers, descriptors and source positions. |

## Calls and checks that remain observable

- `compiler/calls.zig` evaluates arguments in source order. Ordinary
  positional calls pass the actual count. Named arguments and variadic
  functions with named parameters require binding before dispatch.
  Use register lists in parameter order for resolved calls.
  `arguments.zig` binds explicit arguments and
  describes missing slots for dynamic, named and partial calls.
  `machine/function_calls.zig` evaluates defaults and creates fresh rest lists.
  Keep omitted builtin slots distinct from `unit` and `none`.
- `Machine.invokeFunction` can re-enter from a default or a native mapping
  or projection callback. Use frame-relative indices and an explicit return
  destination. Under `machine/Host.zig`, borrowed arguments expire on
  re-entry. The host copies any values it still needs before calling back.
  Reacquire VM storage by index after a callback that may grow it. Restore
  caller frame state and cursor on return or failure. Share globals,
  execution budget, call depth and trace.
- Module graph order resolves names. `import_module` executes an initializer
  once, rejects cycles and marks completion on return. A function value can
  call into an entered module. `check_module` requires completion. Preserve
  re-export checks and initialization of imported Typst files.
- Check hand-built programs as well as compiler output. Validate operand
  ranges within the frame, jumps, descriptor sizes and indices, argument
  permutations, default metadata, register classes and definition before
  use. Never trust a typed opcode alone. Keep diagnostics on the executed
  path, including earlier writes and failures. Current `callFromStack` and
  Typst capture checks compare against total stack length, so copying those
  checks alone would miss a caller-frame boundary.
- Preserve runtime checks for parameter overrides, read-only and initialized
  bindings, dynamic calls, signatures, fields, indices and borrowed mutations.
  Keep `machine/validation.zig` and `machine/templates.zig` responsible for coercion and
  ownership. External graphs require validation even with a matching owner.
  Preserve cycles and aliases. Reuse `numeric.zig` for checked arithmetic,
  exact mixed comparisons, dimensions and rounding. A known tag cannot
  prove an arithmetic result finite.

## Proposed representation and migration

1. Carry the language type and proven representation separately while
   lowering. Use explicit register inputs and destinations, branch targets
   and a shared description of reads, writes, effects and successors.
   Uncertain joins keep tagged values. Preserve the point of a snapshot,
   conversion or failure when removing moves. A read in `x + f()` must
   still observe the value before `f` can rebind `x`.
2. Start with frame-relative storage for proven `i64` and `f64` values
   and tagged slots for dynamic or aggregate values. A proven numeric
   slot needs eight bytes of payload compared with 40 for a `Value`.
   Reuse dead temporaries within a storage class. Keep the existing ABI
   for globals, collections and host calls.
   Measure peak frame storage and call staging separately before splitting
   more classes. No speedup follows from the static counts alone.
3. Publish one immutable typed instruction stream. A full-width opcode
   word and three 32-bit operands would cost 16 bytes, up from 12 at
   equal instruction count. Keep variable-arity operands in indexed slices
   and origins in a cold column. Measure all columns before narrowing
   indices, and retain a checked representation for large functions.
   Give analyses a common view of each operation and its register operands.
   Keep register classes in the function layout and derive liveness, symbolic
   values and worker provenance in temporary pass storage. If migration
   initially consumes stack code, discard it before publishing the program.
   Run ordinary code, callbacks and task regions through one dispatch loop.
   Retire stack effects once the compiler emits registers directly. Use
   the baseline executable for differential tests.
4. Keep the charged location independent of the next PC. Map any removed
   steps to ordered source locations, including wide spans, cross-module
   expansions and the literal RHS of append. Batch a run of charges only
   where no intermediate failure or write is possible. On exhaustion
   identify the first unpaid step before applying its effect. Preserve
   additional equality and slice work, call-site traces and native messages.
   Check every budget prefix in [ranges.zig](../src/language/tests/machine/ranges.zig),
   then compare optimized and unoptimized execution against their respective
   baselines, including malformed programs, callbacks, worker failures,
   Typst batches and symbolic limits.
