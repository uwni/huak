# Nodegraph for Huak

Independent Huak package for node-and-arrow diagrams. It is not part of the
huak standard library: huak neither embeds it nor registers it in `catalog`.

- entry: `nodegraph.huak`
- modules: `nodegraph/`
- examples: `examples/`
- acceptance: `zig run -OReleaseSafe tests/acceptance.zig -- ../../zig-out/bin/huak ../../libtypst/target/release/libtypst.dylib` from this directory
- [Executable examples and regression cases](tests/fixtures/)
- depending on it: list `.{ .name = "@uwni/nodegraph", .path = "<relative path to this directory>" }`
  under `.dependencies` in your `huak.zon`, then `import "@uwni/nodegraph"`. Nodegraph's
  own `huak.zon` declares the arrows package it draws with; the package's tests and
  examples import nodegraph by relative path.

The `drawing`-block entry is a `Scene` struct. Save this script under `examples/`
(the import path is relative to the script). `paint` exports its own `drawing`
block for pictures, so select the nodegraph names you use and spell the scene
block `nodegraph.drawing`:

```huak
import paint.*
import "../nodegraph.huak" as nodegraph
import "../nodegraph.huak".{Scene, grid}

d := Scene()
nodegraph.drawing d do
    a := +node typ[$A$] at grid(0, 0)
    b := +node typ[$B$] at grid(1, 0)
    +edge from a to b
end
default d.picture
```

The canvas covers every drawn object; the `margin` option (default `0pt`)
adds whitespace on every side. A `floating` node takes no grid cell, but a
visible one is still drawn in full and sizes the canvas. Hidden objects keep
their layout box; hidden floating items and the debug overlay never size the
canvas. Grid, `between` and absolute edge endpoints snap to the outline of the node they
reach; `relative`, orthogonal projection (`|-`, `-|`, `vh`, `hv`), and port
endpoints keep their exact positions.

Inside `drawing`, directional shifts (`p up d`, `down`, `left`, `right`) and
orthogonal projections (`a |- b` for `(a.x, b.y)`, `a -| b` for `(b.x, a.y)`)
compose deferred coordinates. `Node` supports anchor-pinned placement
(`anchor:` / `anchored`), two-point orientation (`orient: [from, to]`), and
upright external labels (`label`, `label_side`, `label_sep`, `label_offset`,
also available on `Enclosure`). `Edge.corner` (and `corner` mixfix) accepts
`"|-"`, `"-|"`, `"vertical"`, `"horizontal"`, or `"none"`; `turned` and
`mirrored` rotate or reflect a node or enclosure.

### Named anchors and ports

`Node` and `Enclosure` take one list of `anchors`. Each `Anchor(name, point)`
places a point relative to the component center, with positive y upward.
The point follows the component's affine transform. It can lie inside, on, or
outside the outline and has no effect on layout. Choose distinct, nonempty
names other than `center` and the built-in compass names.

Set `port: true` on an anchor to expose it for wiring. For example, a
guide and two connection points can share one list.

```huak
import "../nodegraph.huak" as ng
import "../nodegraph.huak".{Scene, Node, Anchor, grid, relative, port}

d := Scene(margin: 4pt)
ng.drawing d do
    box := +Node(
        typ[Stage],
        grid(0, 0),
        width: 52pt,
        height: 36pt,
        thickness: 1pt,
        anchors: [
            Anchor("guide", (4pt, 10pt)),
            Anchor("in", (-26pt, 6pt), port: true),
            Anchor("out", (10pt, -18pt), port: true),
        ],
    )
    p := box.port("out")
    +edge from p to relative(p, (0pt, -20pt))
end
default d.picture
```

`port(box, "out")` and `box.port("out")` give the same exact coordinate.
The target can be a handle, a named node or enclosure, or `named("stage")`.
`port` checks that the anchor is a port. Query a construction point with
`anchor_node(d, box, "guide")`. For an explicitly named node, use
`named("stage", "guide")` or `anchor(geometry, "stage", "guide")`.

`linear_anchors(["A", "B"], (-20pt, 8pt), (0pt, -16pt), port: true)`
generates a list from a starting point and a step vector. Set the node's
size or outline independently. The [Circuit package](../circuit/README.md)
combines rows with individual anchors for MUX, DEMUX and ALU symbols.
[Hairs](examples/hairs.huak) samples irregularly spaced roots on a circle.

### Component transforms

`Node` and `Enclosure` accept a single invertible planar `transform`,
defaulting to the identity. Use `transform: rotate(30deg)` in place of
the old `rotate: 30deg`. For example, this node scales about its center,
then turns 30 degrees, then moves to its grid position.

```huak
import "../nodegraph.huak" as ng
import "../nodegraph.huak".{Scene, Node, Anchor, grid, relative, port}
import transform.{compose, rotate, scale}

d := Scene(margin: 4pt)
ng.drawing d do
    chip := +Node(
        typ[Q],
        grid(0, 0),
        width: 40pt,
        height: 24pt,
        thickness: 1pt,
        anchors: [Anchor("out", (20pt, 0pt), port: true)],
        transform: compose(scale(1.5, 1), rotate(30deg)),
    )
    p := chip.port("out")
    +edge from p to relative(p, (36pt, 0pt))
end
default d.picture
```

The outline, stroke, text, `part` boxes, anchors and optional `content`
share one placement. Supply a picture or drawing object in `content` for
internal artwork in local coordinates. Each instance draws its own copy.
Set `width`, `height`, `radius` or `outline` to define the local geometry.
Use `transform` to resize the whole component. External wires and their
labels stay in diagram coordinates. Compass names such as `east` still
select the corresponding side in the diagram.

Grid cells use the transformed spans. A translation in the matrix shifts
the node relative to its cell. An enclosure fits around its existing
members in its local axes and then applies any translation to the frame.
The members retain their own placements.

Use `text_center(content, body, point)` to center text in local artwork.
The `affine` export in [components.huak](../circuit/examples/components.huak)
shows a transistor under nonuniform scale, reflection, and shear with rotation.

### Wires and crossings

`Node`, `Enclosure` and `Edge` accept the same `cap` and `join` settings
as a Huak pen. Line ends default to `"butt"`. Joins default to `"miter"`
on outlines and `"round"` on edges.

`bus_edge(first, last, rule, font_size, color, label)` returns an `Edge` for a
circuit bus: a stroke 2.2 rules wide, a slash at the middle, a solid head and
a label on the left.

An edge's label leaves the edge whole. With `Edge(a, b, label_cut: true)` it clears its
box, the text padded by `label_padding` (default 2pt), from its edge and from
everything drawn beneath it, so the background shows through instead of being
painted over; `label_fill` paints the box instead.

Line crossings are controlled by two orthogonal `Edge` fields, evaluated in layer
order (lower `layer` first, then declaration order):

- `crossing: true` cuts a transparent clearance band (`crossing_width`,
  default `5 * thickness`) from everything drawn beneath the edge.
- `bridge: true` arches each strand of the edge over every visible lower edge
  it crosses transversely, using a semicircle of `bridge_radius` (default
  `5 * thickness`) and merging crossings closer than `2 * bridge_radius` into
  one flat-topped arch. `bridge_side` chooses the arch side: `"auto"` (default:
  upward for horizontal-ish edges, leftward for vertical-ish edges), `"left"`,
  `"right"`, `"up"`, or `"down"`.

Combining `bridge: true` with `crossing: true` clears along the arched path
so the arch keeps its own clearance over oblique, thick, or third underlying
strokes. `route(objects, name)`, `route_edge(scene, edge)`, and edge labels stay anchored to the unbridged
route.

Use `junction at …` for a filled dot where wires connect. Give each wire
the same endpoint handle. In this T junction, `marked []` omits the default
arrowheads.

```huak
import "../nodegraph.huak" as nodegraph
import "../nodegraph.huak".{Scene, grid}

d := Scene()
nodegraph.drawing d do
    j := +junction at grid(1, 0)
    +edge from grid(0, 0) to j marked []
    +edge from j to grid(2, 0) marked []
    +edge from j to grid(1, 1) marked []
end
default d.picture
```

`junction(position; name, radius, color, layer)` returns a floating circular
`Node`. It keeps the grid spacing unchanged. The route ends at the rim.
The default dot is black with a radius of `2pt` on layer `1`, above the
clearance cut by layer-`0` wires. For a list passed to `diagram`, give it
a name as in `junction(grid(1, 0), name: "tap", radius: 3pt, color: rgb(0, 0.5, 1))`.
The `junctions` export in [diagrams.huak](examples/diagrams.huak) shows a
three-way and a four-way connection with a bridge between them.

When a solid line with a flat cap snaps to a visible node, its unmarked end
follows the local ink boundary across the width of the stroke. The same
trim and extend operation as `paint.connect` preserves the route, labels
and arrowheads. Exact anchors, deliberate gaps, dashed lines and
round or square caps keep their original ends. If the outline folds back
or cannot span the stroke, the original end is preserved.

Edges can reach into typeset content. Give an element a Typst label, such as
`#box[$a$] <a>`, and `part(node, "a")` addresses it, with a node, handle or
`named(name)`. A part is an ordinary coordinate: `Edge`, `between` and `relative`
take it like any other. An edge snaps to the element's box, padded by the node's
`inset` and widened by its `outset` as the node's own outline is; `snap: false`
on the node keeps the exact aim point. Parts that start on one baseline, such as
the entries of a matrix row, share the mean height of their centers, so edges
along a row stay level however tall each entry is.

Matrices are laid out by Typst: put the whole matrix in one node and link its
entries, so brackets stretch and rows align on their baselines. Math has no
label syntax, so a helper boxes and labels an entry: a function in a
`typ.module`, which Typst code calls as `huak.parts.mark`. Call it without `#`: a `;`
written right after a `#` expression ends that expression instead of the
row. Leave room between linked entries; when their padded boxes touch, the
connector is fully enclosed and reported as an error.

```huak
import paint.*
import "../nodegraph.huak" as nodegraph
import "../nodegraph.huak".{Scene, grid, part}

parts := typ.module[#let mark(name, body) = [#box($body$)#label(name)]]
d := Scene()
nodegraph.drawing d do
    m := +node typ[$mat(delim: #none, column-gap: #4em, row-gap: #3em,
        huak.parts.mark("G", G), huak.parts.mark("im", "im"(f));
        huak.parts.mark("q", G / "ker"(f)), huak.parts.mark("H", H))$] at grid(0, 0)
    +edge from part(m, "G") to part(m, "im") labeled typ[$f$]
    +edge from part(m, "q") to part(m, "H")
end
default d.picture
```

[examples/diagrams.huak](examples/diagrams.huak) draws a commutative square
this way.

`Brace`, `Bracket` and `Paren` shapes stretch a Typst glyph over the node. The
node's `fill` colors the glyph, and the shape's `style` field takes a
`typ.module` whose `style` function is applied around it as `typ.show` would, so the
caller's text settings, such as
`set text(size: 14pt)`, give its stroke weight:
`Node(body, pos, shape: Brace(dir: "bottom", style: theme))`.
`stretched_glyph(kind, extent, side, fill, style)` typesets the same glyph
directly.

Edges and their marks are drawn by the [arrows](../arrows/README.md) package,
declared in `huak.zon` and imported as `"@uwni/arrows"`. Fletcher's mark names map onto arrows' marks where it has the
shape: `solid` is its triangle, `circle` and `dot` its disk, `parenthesis` its
barb, `cross` and the slashes its rays, and `stealth`, `straight`, `square`,
`diamond`, `bar`, `bracket` and `hooks` are its own. The other Fletcher shapes,
`head` and its doubles, `harpoon`, `latex`, `cone` and the crow's-foot marks,
are drawn here with arrows' mark protocol. An edge, its strands and every mark
in the edge's paint are one path filled once, so a translucent edge shows no
darker joins. A custom mark is any arrows mark, given as `draw`:
`Mark("star", draw: my_mark)`.

The shaft ends where arrows' one rule puts it, inside the mark's ink, and runs
on unbroken under a mark partway along the edge. With `extrude` each strand is
one of arrows' parallel strands and ends inside the head where it meets it.
tikz-cd draws a double line with the centres of its two lines 0.45ex apart
(TikZ's `double equal sign distance`); the gallery's double line does the
same with `ex := typ.metrics.x_height`, the x-height of the font its labels
are set in: `Edge(a, b, extrude: [-0.225*ex, 0.225*ex])`. A mark that keeps its shape
cannot end strands beside the route, so on an extruded edge give such a mark
`Mark("circle", bend: true)`. Repeated marks such as `->>`
and `||` carry the line on through to the front copy, as Fletcher draws them.
A decoration (wave, zigzag, coil) styles only the shaft between the end
marks, which stand on the undecorated route. Its default size and its ends
follow tikz-cd's squiggly arrows, in widths of the edge's line: amplitude
1.9, period 9.25 (`amplitude` and `wavelength` set others), and a straight
lead of 6 at either end, whatever the edge's length, never running under a
mark. A coil, whose loops run ahead of it, takes the period at which its last
loop stays inside those bounds. Each strand of an extruded edge is decorated on its
own, as Fletcher decorates each extruded stroke, and at a sharp corner the
strands meet on the corner's bisector. The shaft keeps the pen's dash pattern
as the pen draws the whole route.

Arrowheads bend along smooth routes by default using `transform.bent`.
Paths bend before stroking with the original pen, so bending does not stretch
the line width of open heads or harpoons. With
`Mark("solid", bend: false)` the head keeps its shape and its base midpoint
lies on the route. A rigid harpoon uses the midpoint of its stem, on either
side of the line. Relationship symbols and custom marks keep their shape
unless `bend: true` is requested. A custom `draw` function can set `axis` on
the returned `arrows.Mark` to place a second local point on the route.
Omitting it aligns the mark with the tangent at its tip.

A hook curls to the left of the edge with its apex at the end, as Fletcher
draws it, and leaves the line along a stem one width long. In `hook->` it sits
at the tail, reversed: arrows mirrors a mark at the start of an edge rather
than turning it, so the hook keeps that side and turns back outside the edge
as in ↪.

[examples/bending.huak](examples/bending.huak) compares six arrow styles with
and without bending. Export it with `--output=comparison.svg` or `.pdf`.
