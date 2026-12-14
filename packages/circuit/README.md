# Circuit for Huak

Circuit builds schematic symbols from [Nodegraph](../nodegraph/README.md)
nodes. Each complete device returns a `Node`. Its `anchors` list contains the
named ports and any construction points. Insert the node into a scene and
connect ports by name. Orange dots in the [catalog](examples/catalog.huak)
show the connection points. The examples add these dots explicitly.

![Circuit symbols and their ports](gallery/catalog.svg)

## Set the drawing scale

Symbol geometry is measured in the drawing unit, set by
`c.Style(unit_length: 0.5mm)`. The default is `c.default_unit_length`
of 0.25 mm. Body geometry, lead lengths, taps, arrowheads, gaps,
lettering, default pin pitch and named anchors all scale with the unit
length. The insertion point stays fixed.

Stroke width is independent, set by `c.Style(thickness: 0.5mm)`, with
the default `c.default_thickness` of 0.25 mm. Changing `thickness`
changes the line weight of the symbol and its internal artwork without
resizing the symbol. Apply the same style to connecting wires for a
matching stroke.

Pass both `thickness` and `unit_length` to scale a symbol and its line
weight together. Explicit lengths such as `pitch: 4mm` or a chord passed
to `winding` keep the specified length. The scene controls page margins
and distances between devices. The node's affine transform acts on the
finished device.

## Choose a drawing family

The default `c.Style(standard: "schematic")` uses a rectangular resistor,
rectangular logic gates and round line ends and joins. Its dimensions are
for layout. To draw the zigzag resistor, use
`us := c.Style(standard: "ansi")` and `c.resistor(style: us)`. Apply that
style to the other components and wires in the same schematic. Both
families use the same port names. Their coordinates can differ.

Compare the [schematic catalog](gallery/catalog.svg) with the
[ANSI-style catalog](gallery/ansi.svg). See the [symbol reference](STANDARDS.md)
for entries in the 2020-12 snapshot, spacing checks and unresolved dimensions.

The `"iec"` preset is tied to the **IEC 60617:2020-12 DS** snapshot
of 1 December 2020. `c.iec_edition` gives that edition. The
[IEC gallery](gallery/iec.svg) shows the entry ID and PDF page for each
supported construction. For example, `c.iec_grid_page("S00583")` returns
521. Entries without a supported construction return `none`.

Use `c.inductor(style: c.Style(standard: "iec"))` to select this preset.
This option supports only
`inductor`, `transformer`, `lamp`, `current_source` and `voltage_source`.
Other constructors report missing IEC proportions. The default module is
2.5 mm and the default line width is 0.25 mm. Use the same value for
`thickness` and `unit_length` when scaling an IEC symbol so M = 10w stays
proportional.

Use `c.kicad("Device:R")` for the rectangle from KiCad 10.0.6, or replace
the ID with `"Device:R_US"`, `"Device:C"` or `"Device:L"`. These
[four symbols](gallery/kicad.svg) preserve the library geometry and expose
pins 1 and 2 as `A` and `B` after a quarter turn. They accept an optional
position, `stroke` color and `thickness`. The base width for these symbols
is the original 0.1524 mm pin stroke. Explicit body weights scale with it.
KiCad is only needed for source comparison.

For the full **AutoCAD Electrical 2027** IEC 60617 library, import the
[optional Autodesk package](autodesk/README.md) and call
`ad.symbol("HRE1B")`. The local catalog has 3,538 DWG entries, including
single-line blocks, attribute templates and spacers. Use the original
connection tags, e.g. `r.port("X1TERM02")`. The CAD data is loaded only
when you import this package. The 2020 IEC preset stays independent.

## Connect two devices

For a project beside the repository's `packages/` directory, declare both
packages in `huak.zon`. Adjust the paths relative to your manifest.

```zig
.{
    .dependencies = .{
        .{ .name = "@uwni/circuit", .path = "packages/circuit" },
        .{ .name = "@uwni/nodegraph", .path = "packages/nodegraph" },
    },
}
```

```huak
import "@uwni/circuit" as c
import "@uwni/nodegraph" as ng

d := ng.Scene(margin: 6pt)
ng.drawing d do
    m := +c.mux(8, grid(0, 0))
    fan := +c.demux(4, grid(1, 0))
    +c.wire(m.port("Y"), fan.port("D"))
    p := m.port("D7")
    +c.wire(relative(p, (-18pt, 0pt)), p)
end
default d.picture
```

An omitted position defaults to `grid(0, 0)`. Set the node's `transform`
before insertion to scale, reflect, shear, rotate or translate the symbol
and every port together. A `wire` returns a plain arrowless `Edge`. Use
`via: [point, ...]` for bends and a shared Nodegraph `junction` for a branch.
The [RC filter](examples/filter.huak) rotates a capacitor and connects it to
two junctions. These are drawing primitives with no electrical simulation.

![RC low-pass filter](gallery/filter.svg)

## Generate pin groups

`mux(n, at)` accepts any integer `n >= 2`. It puts `D0` at the top and
`D(n-1)` at the bottom. `demux(n, at)` puts the numbered outputs on the
right. Both expose the whole select bus as `S` at the midpoint of the lower
edge, horizontal in the default style and sloped in ANSI. In
[the comparison](examples/components.huak), at the default unit length, 2, 4
and 8 inputs give heights of 44, 60 and 116 pt.

![Two, four and eight inputs at the same pitch](gallery/multiplexers.svg)

The layout step is `u = (127/90) × unit_length`, preserving the original
footprint at the default unit length. The default pitch is `14u`. The
MUX height is `max(44u, (n-1)*pitch + 18u)`. Additional space is split
equally above and below the pins. The width, slope, lettering and stroke
stay fixed. Use `c.mux(8, pitch: 10pt)` for a denser bank.

`c.ic` combines independently named groups. Left and right run downwards,
top and bottom run left to right. Each group is centered. The longer of
each opposing pair and the measured title determine the block size.

```huak
chip := c.ic(
    typ[*FIFO*],
    ng.grid(0, 0),
    left: c.numbered("D", 8),
    right: c.numbered("Q", 4),
    top: ["CLK", "RST"],
    bottom: ["RD", "WR"],
    pitch: 12pt,
)
```

`numbered("D", 3, start: 1)` returns `["D1", "D2", "D3"]`.
For an irregular symbol, define `ng.Anchor(name, local_point, port: true)`
directly, or combine individual anchors with `ng.linear_anchors`.
See the [transistors](circuit/active.huak) and [ALU](circuit/blocks.huak).
Names must be distinct within one node and follow Nodegraph's anchor rules.

## Compose devices from reusable parts

![Windings, diodes and plate pairs at the same scale](gallery/parts.svg)

The [examples](examples/parts.huak) use the same [parts](circuit/parts.huak)
as the KiCad and Autodesk libraries. A part has local geometry. Its parent
adds the leads, named ports and final transform.

```huak
coil := c.winding(8pt, turns: 5, sagitta: 3pt)
emission := c.light_rays(12pt, direction: 45deg)
reception := c.light_rays(12pt, direction: -45deg)
choke := c.inductor(turns: 7)
tx := c.transformer(
    primary_turns: 6, secondary_turns: 3,
    primary_taps: {"CT": 3}, secondary_taps: {"Sx": 1},
)
```

Each turn adds one arc of the given chord. The default sagitta is half
the chord, giving a semicircle. The winding spans `turns*chord` and is
centered on the local x axis. Complete devices default to four turns.
The inductor preserves the lead length as its body grows. Transformer
windings are centered independently and the longer one sets the core height.
Tap names are ordinary ports, e.g. `tx.port("CT")` after naming or inserting
the device. A tap number counts complete turns from the top, strictly
between zero and the winding's turn count. The fixed IEC 2020 constructions
retain four turns per winding and no taps.

| Part | Result and uses |
| --- | --- |
| `winding(chord, turns: 4, sagitta: none)` | One path for inductors and transformer windings |
| `zigzag(width, height, bends: 6, first_up: true)` | One path with half steps for attaching resistor leads |
| `diode_body(width, height, cathode: none)` | Junction and replaceable cathode bar for diodes, LEDs and photodiodes |
| `light_rays(length = none, direction: -45deg)` | Two parallel light arrows of default length `12 × unit_length`, centered between their head bases |
| `plates(gap, height, second: none)` | Two plates with optional unequal heights for capacitors and cells |
| `polarity(size, positive: true)` | Plus or minus mark for polarized devices, sources and amplifier inputs |
| `ground_bars(step, count: 3)` | Decreasing bars with the first connection at the origin |

The last five return pictures and accept `style:`. The two paths can be
joined directly to leads before stroking, keeping the joins continuous.

`light_rays()` uses the size and direction of AutoCAD Electrical's
`Q020901`. The length runs from tail to tip. The head and shaft each
take half that length, and the two axes are also half a length apart.
The head width is one third of the length. Rotation moves both arrows
as a unit. The [CAD references](STANDARDS.md) determine the size and
position of the pair on `led()` and `photodiode()` independently.

## Port reference

The constructors below accept
`style: c.Style(stroke: ink, thickness: 0.25mm, unit_length: 0.25mm, fill: paper)`.
The defaults are black ink, a 0.25 mm stroke, a 0.25 mm drawing unit
length and transparent fill. Fill applies to closed bodies. Pass a style at construction so it also reaches internal
paths. Typst controls the lettering.

| Constructor | Port names |
| --- | --- |
| `resistor`, `capacitor`, `inductor`, `fuse`, `lamp`, `switch(closed: false)` | `A` left, `B` right |
| `potentiometer` | `A`, `B`, `W` wiper |
| `transformer` | `P1`, `P2` primary and `S1`, `S2` secondary, top to bottom |
| `spdt(switched: false)` | `COM`, `NC`, `NO` |
| `battery`, `polarized_capacitor` | `+` left, `-` right |
| `voltage_source`, `current_source` | `+` top and `-` bottom, or `in` bottom and `out` top |
| `ground` | `GND` |
| `diode`, `zener`, `led`, `photodiode` | `A` anode, `K` cathode |
| `npn`, `pnp` | `B`, `C`, `E`. Use `ng.anchor_node` to query the additional construction point `bar`. |
| `nmos`, `pmos` | `G`, `D`, `S` |
| `op_amp` | `+`, `-`, `out`. Use `power: true` to add `V+` and `V-`. |
| `buffer`, `inverter` | `A`, `Y` |
| `and_gate`, `nand_gate`, `or_gate`, `nor_gate`, `xor_gate`, `xnor_gate` | `A0` through `A(n-1)`, `Y`. Call as `and_gate(n, at)` with at least two inputs, default 2. |
| `d_flip_flop` | `D`, `CLK`, `Q`, `Qbar` |
| `mux(n, at)` | `D0` through `D(n-1)`, `Y`, `S` |
| `demux(n, at)` | `D`, `Y0` through `Y(n-1)`, `S` |
| `alu` | `A`, `B`, `F`, `op`, `Cin`, `Cout` |
| `ic(body, at)` | Names supplied on each side |

## Verification

Run from this directory with a matching Huak binary and libtypst.

```sh
zig run -OReleaseSafe tests/acceptance.zig -- ../../zig-out/bin/huak ../../libtypst/target/release/libtypst.dylib
```

Append the path to the 1,971-page IEC 60617:2020-12 DS PDF to verify
the edition and the symbol and application note numbers on the cited
pages of [STANDARDS.md](STANDARDS.md). The test uses `pdftotext` and
checks references only. Drawing geometry is checked in [iec.huak](tests/iec.huak).

Independently, append a path to `Device.kicad_sym` to check the four KiCad symbols
against the local library. The optional reader expects KiCad 10's
tab-indented symbol format. For a standard macOS install the path is
`/Applications/KiCad/KiCad.app/Contents/SharedSupport/symbols/Device.kicad_sym`.
