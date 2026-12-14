# AutoCAD Electrical blocks for Huak

This optional [Circuit](../README.md) package reads a local catalog generated
from AutoCAD Electrical 2027's `iec-60617.zip`. It returns ordinary Nodegraph
nodes. AutoCAD is only needed to export drawings. The catalog, DXF files and
previews stay under `autodesk/target/`, outside version control and the Zig
source package. The base Circuit package works without them.

## Draw a circuit

Declare these dependencies relative to your project's `huak.zon`.

```zig
.{
    .dependencies = .{
        .{ .name = "@uwni/autodesk", .path = "packages/circuit/autodesk" },
        .{ .name = "@uwni/circuit", .path = "packages/circuit" },
        .{ .name = "@uwni/nodegraph", .path = "packages/nodegraph" },
    },
}
```

```huak
import "@uwni/autodesk" as ad
import "@uwni/circuit" as c
import "@uwni/nodegraph" as ng

d := ng.Scene(margin: 6pt)
ng.drawing d do
    r := +ad.symbol("HRE1B", grid(0, 0), attributes: {"TAG1": typ[$R_1$]})
    k := +ad.symbol("HCA1", grid(1, 0), attributes: {"TAG1": typ[$C_1$]})
    +c.wire(r.port("X1TERM02"), k.port("X4TERM01"))
end
default d.picture
```

Use the exact ID from `target/index.tsv`, including case and subdirectories
such as `1-/HXF1T1_1-`. The table lists entity counts, visible field counts and
all port names. The 89-page `target/catalog.pdf` follows the same order.
Huak renders every page from the imported blocks. The catalog adds
orange port markers and fits each device to its own cell.

| Call | Result |
| --- | --- |
| `ad.ids()` | All 3,538 DWG paths without the extension. |
| `ad.kind(id)` | `"drawing"` (3,247), `"attributes"` (281) or `"spacer"` (10). |
| `ad.fields(id)` | Visible attribute tags and default text. |
| `ad.metadata(id)` | Hidden attribute tags and their original values. |
| `ad.symbol(id, at)` | A node positioned at the DWG insertion point. The position defaults to `grid(0, 0)`. |

The [connection attributes](https://help.autodesk.com/cloudhelp/2023/ENU/AutoCAD-Electrical/files/GUID-5BA6E982-4715-4F4B-ACCA-38FCB5776359.htm)
become named anchors with `port: true`. This includes `X0TERM`,
`X1TERM`, `X2TERM`, `X4TERM` and `X8TERM` with numbered or template
suffixes. Other directional attributes such as `X2LINK` remain ordinary
anchors. Repeated tags keep their original order and acquire `#2`, `#3`, etc.
For example, `HXF1` has six ports including taps `X4TERM03` and `X1TERM04`.
Some DWGs only supply fields or spacing. They gain no invented artwork.

## Drawing options

- `defaults: true` displays nonempty visible attribute defaults. Supply
  `attributes: {"TAG1": typ[$R_1$], "RATING1": typ[$10 thin "k" Omega$]}` to replace specific values.
  Override values are Typst text frames. They retain their own fonts, color
  and math layout. Their size at the default stroke is the supplied size.
  CAD text is passed to Typst as literal data.
  With `defaults: false` only overrides and fixed lettering are shown.
- `thickness` sets the base stroke width `w`, defaulting to 0.25 mm. Each
  drawing unit is `4w`, preserving the original 1 mm mapping at that width.
  All coordinates, explicit CAD lineweights, polyline widths, text and
  ports use this scale. The insertion point stays fixed. The independent
  `unit` argument has been removed.
- `stroke` selects one ink color.
  Huak uses round caps and joins for strokes and Typst lettering at the
  stored positions. Fonts, plot styles, exact dash phases and ink gaps can
  differ from AutoCAD. The IEC database preset is documented [separately](../STANDARDS.md).
- The importer handles the entity types present in this release, including
  arcs, bulged and tapered polylines, solid and patterned hatches, nested
  inserts and cubic B-splines. OCCT splits the splines into Bézier spans.
  Dynamic AutoCAD Electrical project behaviour is outside this drawing API.

## Shared circuit artwork

The [importer](importer/parts.zig) recognizes complete assemblies by their
coordinates and connectivity. The [renderer](drawing.huak) calls Circuit's
[shared parts](../circuit/parts.huak) with the dimensions of each match.
`HRT1` and both windings of `HXF1` share one four-turn definition.
`HXF1CT` uses two turns. Lead lengths, taps, field text and terminal anchors
stay with their parent block. Diode bodies, zigzags, plate pairs, crosses
and ground bars follow the same rule. Unmatched geometry is retained.

`Q020901` supplies the independent `light_rays` mark. The importer checks
both head corners, shaft endpoints and the displacement between parallel
axes before grouping a pair. This preserves the block's orientation and
placement, including the insertion offset in `Q020901` itself. In this
catalog 191 blocks contain 283 such pairs. Opposed arrows, such as those
in `HAN1B8`, remain separate.

When a source arc ends at an arrow tip, the importer uses the original
base segment to identify the matching head. It stores the full arc and
head dimensions together. `arrows.line` rotates the rigid triangle about
its tip until the midpoint of its base lies on the arc. This preserves
the tip, radius, head length and width. The two base corners rotate with
the head. This applies to 38 arrows in 34 beacon and selector blocks.

In 28 blocks the source draws θ using eleven overlaid ovals, a crossbar
and two serifs. The [letter recognizer](importer/lettering.zig) matches
the whole construction. Typst places a searchable italic Greek θ inside
its original extent. Hiding attribute defaults leaves this letter visible.
The reactive current ammeters `HAM1` and `VAM1` show A above the Typst
formula `$I sin phi$`, as in IEC 60617 S00914. The diagonal stroke before
sin represents the italic capital I for current. The power-factor meters
`HIN1PFM` and `VIN1PFM` use `$cos phi$`. Each formula uses a single math
frame scaled uniformly to fit the original CAD annotation.

The catalog stores geometry once in `elements`. Ordered placements in
`blocks` provide position, rotation and optional scaling for solid marks
and lettering. Arrowheads use
`@uwni/arrows`. Pattern fills use `engraving.hatch` with the source phase,
direction and perpendicular spacing. Simple outlines use native circles,
arcs and rectangles. An elliptical polyline is converted only when every
vertex agrees with the same uniform angular construction within OCCT's
model tolerance. Regular polygons remain polygons.

Rebuild Huak with the current standard library for the hatch `origin:`
option. Regenerate older local catalogs with the command below.

## Rebuild the catalog

The source is the English Win64 AutoCAD Electrical 2027 content archive,
`x64/acadecontent-ca/PF/Root/Acade/LibZips/iec-60617.zip`.
Its SHA-256 is `952a270affef0dd747f680e33f3511658f74bdfc6cc944f47a8b41d919b9f255`.
Keep the original DWGs and generated files local.

For individual exports, unpack the library and use AutoCAD's `DXFOUT`
(ASCII, precision 16) for each DWG, preserving its relative path under a
second directory. From the Huak repository root run the following command.

```sh
zig build circuit-import -p /tmp/huak-cad -Doptimize=ReleaseSafe -- \
    /path/to/iec-60617 /path/to/dxf packages/circuit/autodesk/target
```

The local `autodesk/target/dxf.zip` also provides a faster rebuild using
the 18 batch exports and 130 individual exports from this import. Batch
definitions use `HUAK_` followed by the original ID with `@` for `/`.
Each block is read in its own coordinate system. The importer requires
individual exports for nested blocks and named non-continuous line types
to avoid sharing definitions across drawings. Individual files take priority.
The DWG tree determines the mandatory set of IDs. Missing IDs, unexpected
drawings and unsupported entities stop conversion.

```sh
data=packages/circuit/autodesk/target
scratch=$(mktemp -d)
unzip -q "$data/dxf.zip" -d "$scratch"
zig build circuit-import -p "$scratch/bin" -Doptimize=ReleaseSafe -- \
    /path/to/iec-60617 "$scratch/isolated" "$data" "$scratch/work"
```

## Verify

The [Circuit acceptance suite](../README.md#verification) runs
[full-library checks](../tests/autodesk.huak) automatically when the JSON
file exists. It constructs every block, applies an affine transform and
checks 8,953 named port instances in 3,201 blocks. It also checks source
coordinates, hidden metadata, attribute overrides and wiring. Render
`autodesk/catalog.huak` with `--param page=0` for selected blocks, or
`--param page=1` through `--param page=89` for the full index.
