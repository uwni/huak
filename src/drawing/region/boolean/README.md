# Curve Boolean kernel

Pure Zig, binary64 port of Paper.js **v0.16.0**, under the adjacent MIT
license. No JavaScript runtime is involved in production. The source tag is
<https://github.com/paperjs/paper.js/tree/v0.16.0>.

| Upstream file | Git blob | Zig responsibility |
| --- | --- | --- |
| `src/util/Numerical.js` | `923768818e44165fb021ce4f060946f39f4dab78` | `numeric.zig` |
| `src/path/Curve.js` | `60ff9755eadefbb494c720b9082119acedba374c` | `curve.zig`, `intersections.zig` |
| `src/path/CurveLocation.js` | `85350d0b0f6438c0de45a0fddad8eacf84923aef` | paired locations in `intersections.zig` and `graph.zig` |
| `src/util/CollisionDetection.js` | `ecd8a9342415bc155bf06aef515718673721ae41` | `collisions.zig` |
| `src/path/PathItem.Boolean.js` | `c5516f2c8e13be30c396a78e5b06b88a2a0c7ffe` | `graph.zig`, `regions.zig` |

`path.zig` prepares closed contours using Paper's relative handles and
`Path.reduce` rules; the same reduction is applied to traced results.
`operation.zig` owns the arrangement arena and a separate construction workspace.
The workspace and intersection events are released before tracing. Tracing owns
its own temporary arena; all three arenas end before output reduction. Input
nodes use one precisely sized buffer, reused across both operands and freed
before construction. Only an independently owned Huak Path leaves the operation.
`types.zig` contains only shared curve and intersection records.
Curve-local geometry is the shared `geometry.Cubic` struct with named
`p0`..`p3` points, and bounds are the shared `geometry.BBox`; the kernel does
not define duplicate `Cubic`/`Bounds` records or numeric field adapters.
Explicit formulas use the named points directly, while homogeneous scans
(four controls, six control pairs, vertex fans) use small local arrays or
flat runtime arrays. Vertex fans are one flat `outgoing` slice with
per-vertex ranges instead of one allocation per vertex. SoA columns are
reserved for a batch kernel only after a contiguous scan is measured to win;
the fat-line, root-isolation and union-find kernels remain AoS because their
control flow, not field layout, is the cost.

Completed edges own the forward controls. A half-edge's index selects its edge
and direction. Only the next link and face are stored per direction. Sorting
each vertex fan links the incoming twins, and faces traverse these links.
Construction samples, cuts, candidate lists and sorting buffers never become
references in the completed arrangement.

The exact cubic bounds used to set resolution equal the endpoint box when
both interior controls lie inside it. Convexity certifies containment and the
endpoints attain every extreme. Otherwise the derivative roots still determine
the tight bounds. Candidate generation always uses the control boxes.

The sweep stably sorts intervals by their lower bound. For an earlier interval
`a`, the later intervals `b` that could have seen it in the active set form a
contiguous range ending at the first `b.low - epsilon > a.high`. Keeping the
subtraction on this operand and expanding the earlier transverse interval
preserves the original rounding at ties. One pass counts neighbors and the
next fills a flat index buffer using the row ends as backwards cursors. Each
row is sorted in source order. Curve rows include the diagonal and both
directions for snapping. Intersection discovery visits each pair once. Ray
rows reference only the opposite set. Curve sort storage ends before pairing.

When the outgoing direction intervals overlap, the graph orders the edges by
their first contact with a square centered at the vertex. Its half-width is
half the smallest of the outgoing curves' maximum coordinate displacements,
so each curve reaches its boundary. The earliest positive root across its
four walls gives one angular sort key per edge. This also handles branches
which initially share a tangent.

Each source has two endpoint cuts plus one cut per distinct event location.
The initial cut slices share one allocation. Snapping collects additional
splits in a reusable list and replaces just the affected slice before the
next source queries it. Source ends share their next start's sample.
Curve-local counts and event pairing share a buffer that is reused for
sorting the resulting samples. The sample-to-vertex mapping is refreshed
after each merge pass. The pending split stack stores parameter intervals.
Result reduction reserves scratch from each closed contour's known node count
and edits the owned output buffer, without a second complete output path.

Intersection events allocate the contour-length cache on first use and
measure each contour once. Pair overlap checks retain their four endpoint
membership results for the following endpoint stage, including the query
tolerance. Events cache the first point used by duplicate detection. Graph
construction evaluates a second point only when creating its cut and sorts
indices into the events. Exact duplicate parameters share one cut while
retaining every event pairing. Face propagation and boundary tracing share
a work list. Component bounds have one storage location and ray buffers use
the known component count.

For a pair with exactly one shared endpoint, touching control boxes can prove
the endpoint is the only intersection. Each curve must have nonzero extent
along an axis where its box abuts the other. The axes may differ at a corner.
Every Bernstein weight is positive in the interior, so each open curve stays
strictly outside the opposite box. This test compares stored extrema exactly.
Pairs without this proof continue through the general hull classifier.

Before a curve pair enters the fat-line recursion, a conservative control-hull
relation rejects hulls separated by more than the accepted tolerance. When the
two curves share exactly one endpoint, a line through that endpoint with the
two control sets on opposite sides proves that no other point is shared: each
curve lies in its closed half-plane by the convex-hull property, its Bernstein
basis is strictly one-signed in the interior, and the other endpoints are not
shared. The exact shared endpoint is therefore the complete intersection and
is emitted directly; no fixture name, curve type, join smoothness or input
size participates in the decision. Event-level rounding may change the last
bits of a shared-endpoint tangency, but the intersection set and covered
region are unchanged.

The structural-zero guard compares the two coordinate/normal pairs together,
so the normal's zero mask can be reused across controls. The dot product and
its error bound keep their scalar expressions. Candidate curves use ordinary
iteration rather than forcing two copies of the complete hull classifier.

Graph construction sorts each source's eligible vertices along its wider
coordinate axis. Each snapped piece queries the inclusive interval of its own
control box. Projecting the four controls onto the chord normal gives a strip
containing the entire Bézier. Vertices outside that strip by more than the
tolerance and rounding margin can be discarded before nearest-point queries.
The surviving vertices are probed in their original ID order, preserving the
choice of the first accepted split when several vertices qualify.

Short-span merges compare the vertex chord
with the length threshold before integrating, zero-length length queries
return zero, a start location reuses the contour offset, cut and vertex-fan
capacities are reserved from known counts, a line-distance evaluation shares
one baseline denominator, and the implicit-root list is reused per operation.

The following adaptations are intentional and apply to every input:

- Translate both operands around their common bounds midpoint, and use a power
  of two derived from the requested spatial tolerance as the coordinate unit.
  Restore binary64 coordinates with the existing representability check.
- Retain the upstream diagonal-based geometric resolution and floating-point
  magnitude floor. Cap the geometric term at one eighth of the requested
  spatial tolerance. Spans shorter than four epsilon can be contracted between
  ordinary degree-two vertices. The diagonal of the merged cluster must also
  stay below four epsilon, so a chain cannot erase a larger feature. Junctions
  retain the cyclic order of their incident edges.
- Preserve the association between both locations of each intersection when
  constructing graph vertices. Independently rounded evaluations need not be
  rediscovered as the same event by coordinate distance. A projected cut must
  lie strictly inside its interval after mapping back to source parameters,
  so each subdivision advances in binary64.
- Carry the source parameter interval and restricted cubic together during
  fat-line clipping. The search also converges when the joint bounding box
  of both sets of control points has a diagonal within the vertex resolution.
  The convex hull property bounds the distance between any two points in
  these spans, even if one curve no longer changes in floating point while
  its parameter interval is still wide. The original curves still have to
  pass the usual spatial check at the reported parameters.
- Accept an intersection only where the two curves' points at its two
  locations lie within the graph resolution of each other, since the graph
  makes both one vertex. Two upstream paths can otherwise pair distant
  points: the cubic classification, whose coefficients come from absolute
  coordinates and are rounding noise for a straight cubic far from the
  origin; and fat-line clipping, which keeps narrowing one curve against the
  other once that has shrunk to a point, even a point that only lay on the
  first curve's fat line. A point's zero chord makes its fat line vertical.
- Test curve coincidence with the existing tolerance-aware `Curve.getTimeOf`.
  Nearest-point projection uses a different parameter stopping tolerance and
  cannot establish this membership predicate. Coincident edges with distinct
  endpoint vertices take their relative winding direction from those vertices.
  Interior samples can map to the same endpoint within the snapping tolerance.
- Sort numerical roots numerically. JavaScript's default lexicographic array
  sort can reverse roots written in ordinary and scientific notation.
- Apply nonzero, evenodd, positive and negative rules directly to the signed
  face windings. Raw overlapping contours are not independently reoriented.
- Report exhausted curve-intersection recursion as `GeometryWorkLimit`, rather
  than silently returning incomplete intersections. Public input/output and
  allocator-failure contracts remain those of `region.Options`.
- Always pass the graph resolution as the tolerance of the intersection
  stage, as upstream's Boolean operations pass theirs. Upstream's defaults
  for calls without a tolerance serve only `Curve#getIntersections` and are
  not ported.

Tolerances keep upstream's names from `Numerical.js` (`EPSILON`,
`MACHINE_EPSILON`, `CURVETIME_EPSILON`, `GEOMETRIC_EPSILON`) where upstream
uses them, and fat-line clipping keeps its local `fatLineEpsilon`, call and
depth limits and stalled-clip share as named constants. The margin of the
hull certificates is this port's own.

There is no polygon flattening, root-polishing fallback, per-fixture tolerance
or alternate backend. The original region fixtures and stroke-section tests
exercise the public API. Isolated upstream differential tests and measurements
are recorded in `docs/verification.md`.
