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

The `drawing`-block entry is a `scene` value. Save this script under `examples/`
(the import path is relative to the script). `paint` exports its own `drawing`
block for pictures, so select the nodegraph names you use and spell the scene
block `nodegraph.drawing`:

```huak
import paint.*
import "../nodegraph.huak" as nodegraph
import "../nodegraph.huak".{scene, place, link, grid}

d := scene()
nodegraph.drawing d do
    a := place typ[$A$] at grid(0, 0)
    b := place typ[$B$] at grid(1, 0)
    link a to b
end
default d.picture
```

The canvas covers every drawn object; the `margin` option (default `0pt`)
adds whitespace on every side. A `floating` node takes no grid cell, but a
visible one is still drawn in full and sizes the canvas. Hidden objects keep
their layout box; hidden floating items and the debug overlay never size the
canvas. Grid,
`between` and absolute edge endpoints snap to the outline of the node they
reach; `relative` endpoints and ports are exact anchors.

Device-style nodes declare port columns, for example
`{"ports": {"west": 4, "east": 4}, "port_pitch": 20pt}`, and edges attach with
`port(name, "west" or "east", index)`, where index 0 is the topmost port.
`bus_options(rule, font_size, color, label)` returns the edge options of a
circuit bus: a stroke 2.2 rules wide, a slash at the middle, a solid head and
a label on the left.

An edge's label leaves the edge whole. With `"label_cut": true` it clears its
box, the text padded by `label_padding` (default 2pt), from its edge and from
everything drawn beneath it, so the background shows through instead of being
painted over; `label_fill` paints the box instead.

Line crossings are controlled by two orthogonal edge options, evaluated in layer
order (lower `layer` first, then declaration order):

- `"crossing": true` cuts a transparent clearance band (`crossing_width`,
  default `5 * thickness`) from everything drawn beneath the edge.
- `"bridge": true` arches each strand of the edge over every visible lower edge
  it crosses transversely, using a semicircle of `bridge_radius` (default
  `5 * thickness`) and merging crossings closer than `2 * bridge_radius` into
  one flat-topped arch. `bridge_side` chooses the arch side: `"auto"` (default:
  upward for horizontal-ish edges, leftward for vertical-ish edges), `"left"`,
  `"right"`, `"up"`, or `"down"`.

Combining `"bridge": true` with `"crossing": true` clears along the arched path
so the arch keeps its own clearance over oblique, thick, or third underlying
strokes. `route(scene, edge)` and edge labels stay anchored to the unbridged
route.

Edges can reach into typeset content. Give an element a Typst label, such as
`#box[$a$] <a>`, and `part(node, "a")` addresses it, with a scene handle or
`named(name)` for the node. A part is an ordinary coordinate: `link` accepts it
as well as node handles, and `edge`, `between` and `relative` take it like any
other. An edge snaps to the element's box, padded by the node's `inset` and
widened by its `outset` as the node's own outline is; `"snap": false` on the
node keeps the exact aim point. Parts that start on one baseline, such as the
entries of a matrix row, share the mean height of their centers, so edges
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
import "../nodegraph.huak".{scene, place, link, grid, part}

parts := typ.module[#let mark(name, body) = [#box($body$)#label(name)]]
d := scene()
nodegraph.drawing d do
    m := place typ[$mat(delim: #none, column-gap: #4em, row-gap: #3em,
        huak.parts.mark("G", G), huak.parts.mark("im", "im"(f));
        huak.parts.mark("q", G / "ker"(f)), huak.parts.mark("H", H))$] at grid(0, 0)
    link part(m, "G") to part(m, "im") with {"label": typ[$f$]}
    link part(m, "q") to part(m, "H")
end
default d.picture
```

[examples/diagrams.huak](examples/diagrams.huak) draws a commutative square
this way.

Brace, bracket and paren nodes stretch a Typst glyph over the node. The
node's `fill` colors the glyph, and the `style` shape option takes a
`typ.module` whose `style` function is applied around it as `typ.show` would, so the
caller's text settings, such as
`set text(size: 14pt)`, give its stroke weight:
`{"shape": "brace", "shape_options": {"dir": "bottom", "style": theme}}`.
`stretched_glyph(kind, extent, side, fill, style)` typesets the same glyph
directly.

Edges and their marks are drawn by the [arrows](../arrows/README.md) package,
referenced by the relative path `../../arrows/arrows.huak` until packages can
name each other. Fletcher's mark names map onto arrows' marks where it has the
shape: `solid` is its triangle, `circle` and `dot` its disk, `parenthesis` its
barb, `cross` and the slashes its rays, and `stealth`, `straight`, `square`,
`diamond`, `bar`, `bracket` and `hooks` are its own. The other Fletcher shapes,
`head` and its doubles, `harpoon`, `latex`, `cone` and the crow's-foot marks,
are drawn here with arrows' mark protocol. An edge, its strands and every mark
in the edge's paint are one path filled once, so a translucent edge shows no
darker joins. A custom mark is any arrows mark, given as `draw`:
`mark("star", 1, false, {"draw": my_mark})`.

The shaft ends where arrows' one rule puts it, inside the mark's ink, and runs
on unbroken under a mark partway along the edge. With `extrude` each strand is
one of arrows' parallel strands and ends inside the head where it meets it.
tikz-cd draws a double line with the centres of its two lines 0.45ex apart
(TikZ's `double equal sign distance`); the gallery's double line does the
same with `ex := typ.metrics.x_height`, the x-height of the font its labels
are set in: `"extrude": [-0.225*ex, 0.225*ex]`. A mark that keeps its shape
cannot end strands beside the route, so on an extruded edge give such a mark
`"bend": true`. Repeated marks such as `->>`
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

Arrowheads bend along smooth routes by default; `transform.bent` places them.
Paths bend before stroking with the original pen, so bending does not stretch
the line width of open heads or harpoons. With
`mark("solid", 1, false, {"bend": false})` a head keeps its shape and lies
along the chord from where the shaft ends to the tip. Relationship symbols and
custom marks keep their shape unless `"bend": true` is requested.

A hook curls to the left of the edge with its apex at the end, as Fletcher
draws it, and leaves the line along a stem one width long. In `hook->` it sits
at the tail, reversed: arrows mirrors a mark at the start of an edge rather
than turning it, so the hook keeps that side and turns back outside the edge
as in ↪.

[examples/bending.huak](examples/bending.huak) compares six arrow styles with
and without bending. Export it with `--output=comparison.svg` or `.pdf`.
