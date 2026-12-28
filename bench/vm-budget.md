# Logical work and diagnostics in the register VM

An ordinary PC pays for its first event on entry. A direct
instruction can cover a left read, a right read, the operation and a
local binding or conditional branch. It pays for each event before
its checks and effects. Equality comparisons pay for each visited pair,
including the root. A slice pays for each selected item. The [iterator
edges](vm-registers.md#iteration-and-branches) account for multiple
logical operations sharing an origin. A followed store pays
at its own PC. These rules describe one compiled program. Constant
folding can still change how much work a different compilation executes.

An expanded block with a variadic parameter uses one `bind_parameters`
PC. Its fetch pays for preparing the list. A nonempty fixed prefix costs
one reorder step. Each fixed parameter and the final list pay one store
step apiece. All these effects share the invocation site. The
[declaration](../src/language/bytecode.zig) supplies the fixed count.

The `finish_result` PC completes an already paid expression. Its
conversion has a source location and can fail even when that expression
used the last step. It costs zero and cannot be a function entry, a task
entry or a backward jump target. A profiler records the paid prefix
before every dispatch, including a completion.

## Checking a straight-line prefix

Let `p` be the first PC, `e` the exclusive end of the code or the next
scheduling boundary and `r` the remaining budget. [Dispatch](../src/language/machine/interpreter.zig)
uses `p + min(e - p, r)` as its fetch bound. Clipping the distance first
also works with a full u64 budget on 32-bit targets. A taken jump starts
at its actual target, even in hand-built code. On fallthrough, a
standalone conditional jump keeps its bound. A comparison with a
branch pays for both events and refreshes the bound on either edge.
There is no length hint, preliminary code scan or per-PC allocation.

At the budget bound a pending completion can still execute. It refreshes
the bound for its successor, including another completion. The VM never
reserves steps beyond the current PC. A numeric operation that pays
only its fetch step can dispatch a matching local store inside the same
bound. The store increments the count again at its own PC. Direct
addressing and dynamic charges recompute the bound from the next PC and
the updated count. The scheduling boundary and register view remain valid
on a straight-line path. Internal charges can share one check
only between observable effects at a common origin. Exhaustion in a
segment reports the first unpaid event, including its offset inside a
combined PC. At a fetch outside the function or worker range, the
structural error takes precedence.

A [Typst batch](../src/language/machine/typst_requests.zig) plans only
whole assignments that fit. It accounts for the initial producer once
and updates the paid positions again on return from the host. Validated
loads and the next producer can share one range charge. Conversion and
the final store remain separate failure points. When a fatal batch
identifies a later request without returning earlier results, dispatch
accounts for the intervening PCs and applies paid register loads. Only
requests with a returned result can publish an assignment.

## Calls and tasks

At failure, the VM records the cursor and frame depth before allocating
the trace. This identifies the event, including a literal within an
append, even if the trace allocation fails. Each suspended caller retains
the address just past the call. [Trace capture](../src/language/machine/failures.zig)
maps the preceding PC for that frame, including imports. Native re-entry
pins this continuation and restores the caller's cursor on return. Read
the error position from `failure.diagnostic` when present. For example,
a batch can resume at a Typst request whose callback failed inside a
different expression. A pending default saves the original cursor
separately so it can resume a call with no enclosing script frame.

In a scheduled frame, [dispatch](../src/language/machine/interpreter.zig)
asks the [scheduler](../src/language/machine/scheduling.zig) for a boundary
on entry, on reaching that boundary and after a taken jump or host call.
Frame changes and re-entry require a fresh register view. A worker
uses the same VM with a private frame
and instruction counter. Its outer depth includes the coordinator's
ancestors. The [executor](../src/language/tasks/Executor.zig) installs
only a structurally consistent plan for the canonical runtime. It checks
the linked lower bound for the entire region by summing base charges
including terminal stores. Locations and charges can differ. It relies
on compiler proofs of transitive effects for immutable linked programs.
Hand-built programs leave the plan empty. Successful publication moves
the coordinator past the last charged store. On a budget fallback the
coordinator has applied no region writes and retains its starting count.
On a script failure it preserves the successful prefix, the worker trace
and enclosing module call sites.

See the [prefix and re-entry tests](../src/language/tests/machine/budget.zig),
[planner tests](../src/language/tasks/plan.zig) and
[worker tests](../tests/workers/host_effects.zig).

## Dispatch experiment

Three development builds used the same [VM inputs](vm.md) and Zig 0.17.1
ReleaseFast on aarch64 macOS. The control inlined each charge and moved
failure formatting out of line. Both segmented builds also compacted
call frames. One calculated the count from the segment's initial count
plus the PC distance. The selected version increments the count directly
and sets the cursor's function once per frame dispatch. This comparison
measures those combinations, with 42 timed samples per input and build,
in six rotating groups of seven. It precedes the final task plan checks.

| Input | Inline ms | PC distance ms | Increment ms | Execution peak bytes, inline → increment | Process peak RSS bytes, inline → increment |
| --- | ---: | ---: | ---: | ---: | ---: |
| call | 41.751 | 41.127 | 40.047 | 1188 → 1156 | 7159808 → 7217152 |
| rec | 209.772 | 215.415 | 199.497 | 4265 → 2897 | 7110656 → 7102464 |
| pi | 24.826 | 24.654 | 24.428 | 1229 → 1197 | 6963200 → 7053312 |
| fib | 9.707 | 9.669 | 9.482 | 1557 → 1525 | 7045120 → 7036928 |
| poly | 31.997 | 31.924 | 31.743 | 1188 → 1156 | 6995968 → 7045120 |
| mandel | 94.053 | 93.204 | 90.078 | 198873 → 198841 | 7585792 → 7684096 |
| mat | 33.953 | 33.687 | 33.115 | 125452 → 125420 | 7462912 → 7438336 |
| list | 10.177 | 10.401 | 10.275 | 1217625 → 1217593 | 8568832 → 8536064 |

Times are medians. The selected version took 0.098 ms longer than the
inline control for `list`. Compiler timing also varied. The median for
`poly` rose from 10.95 to 12.67 µs. These runs do not establish the
repeatability of small timing or RSS differences.

Results, logical steps, code size, compilation peak, retained program
capacity and execution allocation counts agreed for each input. The
two segmented builds had identical allocation peaks. The recursive
input executed 26,925,370 steps and returned 832040. Removing the
per-frame cursor changed the [frame allocation](vm-calls.md#measurements)
from 42 × 64 to 33 × 40 bytes on this target. The 1,368-byte difference
accounts for its execution peak change. This input never suspends a call
for a default expression. Each such pending call now stores its own
cursor. Frame size alone cannot predict the peak for nested defaults.
Allocator capacity excludes the native stack, and process RSS also
includes library residency.
