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
It enables the 194 constructions backed by a dot grid in the 2020-12 snapshot:
`inductor`, `transformer`, `lamp`, `current_source`, `voltage_source`, `diode`,
`led`, `photodiode`, and the photonics, optoelectronics, laser, coaxial, delay
line, antenna, waveguide, coupler, generator, converter, RF network and
grid-backed amplifier constructors listed in [STANDARDS_EM.md](STANDARDS_EM.md)
and [STANDARDS_EM2.md](STANDARDS_EM2.md). Other constructors (including
`resistor`, `capacitor`, `amplifier` and `op_amp`) report missing IEC
proportions. Newly added grid-backed constructors reuse the same M-grid
geometry in `"schematic"` and `"ansi"`, while keeping each family's line caps
and joins. Under `"iec"`, structural counts tied to the snapshot grid (turns,
ports, stubs) are enforced, while example labels and values (ratios, coupling,
frequencies, delays, modes, codes) can be overridden with optional `text?`
keyword parameters. The default module is 2.5 mm and the default line width is
0.25 mm.
Use the same value for `thickness` and `unit_length` when scaling an IEC symbol
so M = 10w stays proportional.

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
| `amplification_triangle(side, direction: 0deg)` | Equilateral S01457 triangle centered on its bounding box |
| `radiation_pair(length = none, spacing = none, direction: 45deg, coherent: false, bidirectional: false, ionizing: false)` | IEC 02-09 radiation arrow pairs (S00127–S00131) |
| `optical_fibre_mark(radius)` | Circle with enclosed +45° rays (S01318–S01321) |
| `filter_wave(width, amplitude, slashed: false)` | Single sine cycle with optional cancellation slash (S01246–S01250) |
| `maser_mark()` | Stimulated-emission bar-and-arrow qualifier (S01212–S01217) |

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
| `amplifier_triangle`, `amplifier_box` | `in`, `out` (S01239, S01240) |
| `amplifier` | Custom `inputs` (default `["in"]`), `outputs` (default `["out"]`), optional `function`, `gain`, `weights`, `output_gains`, `width`, `height`, `power: true` (S01781, `schematic`/`ansi`) |
| `amplification`, `radiation`, `coherent_radiation`, `ionizing_radiation`, `bidirectional_radiation`, `bidirectional_coherent_radiation`, `resonator`, `reflector`, `partial_reflector`, `mux_qualifier`, `demux_qualifier`, `muldex_qualifier`, `polarization_plane`, `polarization_circular`, `radiation_azimuth`, `radiation_azimuth_variable`, `radiation_elevation`, `radiation_elevation_variable`, `radiation_azimuth_elevation`, `direction_finder_mark`, `waveguide_transition`, `cavity_resonator`, `aperture_coupler` | None (qualifying symbols / outlines) |
| `photoresistor` | `A` top, `B` bottom |
| `photovoltaic_cell` | `-` top, `+` bottom |
| `phototransistor` | `E` top-right, `C` bottom-right (PNP) |
| `optocoupler`, `slot_optocoupler` | `A`, `K` left; `C`, `E` right |
| `optical_fibre`, `multimode_fibre`, `singlemode_fibre`, `graded_index_fibre`, `mode_scrambler`, `cladding_mode_stripper` | `A` left, `B` right |
| `optical_transmitter`, `coherent_transmitter` | `A`, `K` left; `out` right |
| `optical_receiver` | `in` left; `A`, `K` right |
| `optical_splitter(ways: 2)`, `optical_combiner(ways: 2)` | `in`, `out0..out(ways-1)` or `in0..in(ways-1)`, `out` |
| `optical_tap`, `directional_coupler` | `in`, `out`, `tap` |
| `fused_tap` | `in`, `out0`, `out1` |
| `star_coupler(inputs: 4, outputs: 4)` | `in0..in(inputs-1)`, `out0..out(outputs-1)` |
| `reflective_star_coupler(ports: 4)` | `P0..P(ports-1)` |
| `maser`, `maser_amplifier`, `laser` | `in`, `out` |
| `laser_generator`, `ruby_laser`, `xenon_ruby_laser` | `out` |
| `waveguide_rectangular`, `waveguide_mode`, `waveguide_circular`, `waveguide_ridged`, `waveguide_coaxial`, `stripline`, `stripline_three`, `waveguide_gas_filled`, `waveguide_flexible`, `waveguide_twisted`, `mode_suppressor` | `A` left, `B` right |
| `microwave_isolator`, `directional_phase_changer`, `gyrator`, `polarization_rotator`, `base_limiter`, `modulator` | `in`, `out` |
| `short_circuit_termination`, `sliding_short`, `matched_termination` | `A` |
| `three_port_junction`, `e_plane_tee`, `h_plane_tee` | `P1` left, `P2` right, `P3` top |
| `power_divider` | `in`, `out0`, `out1` |
| `four_port_junction`, `magic_tee`, `magic_tee_dot`, `four_port_coupler`, `waveguide_coupler`, `quadrature_hybrid`, `hybrid_ring`, `circulator_four`, `microwave_switch_2`, `microwave_switch_4` | `P1` through `P4` |
| `circulator_three`, `microwave_switch_3` | `P1`, `P2`, `P3` |
| `reversible_circulator` | `P1` through `P4`, coil `C1`, `C2` |
| `delay_line`, `attenuator`, `variable_attenuator`, `filter`, `high_pass_filter`, `low_pass_filter`, `band_pass_filter`, `band_stop_filter`, `phase_changer` | `A` left, `B` right |
| `mixer(inputs: 3)` | `in0..in(inputs-1)`, `out` |
| `balun` | `P1`, `P2` |
| `coaxial_pair`, `coaxial_screened`, `coaxial_connector`, `coaxial_choke`, `ferrite_bead`, `delay_line_coaxial`, `delay_line_coaxial_block`, `delay_line_mercury`, `delay_line_artificial`, `discontinuity`, `matching_device`, `slide_screw_tuner`, `eh_tuner`, `multi_stub_tuner(stubs: 3)`, `shunt_discontinuity`, `series_discontinuity`, `capacitive_discontinuity`, `series_resonant_discontinuity`, `parallel_resonant_discontinuity`, `circular_rectangular_transition`, `taper_transition`, `mode_filter`, `coupler`, `e_plane_aperture_coupler`, `artificial_line`, `chopper` | `A`, `B` |
| `coaxial_terminals` | `A`, `B`, `S` |
| `delay_line_magnetostrictive` | `P1a`, `P1b`, `P2a`, `P2b`, `P3a`, `P3b` |
| `delay_line_detached` | `in1`, `in2`, `out1a`, `out1b`, `out2a`, `out2b` |
| `delay_line_solid` | `A1`, `A2`, `B1`, `B2` |
| `delay_line_tapped` | `in`, `out0`, `out1` |
| `antenna`, `antenna_circular`, `antenna_azimuth_variable`, `antenna_azimuth_horizontal`, `antenna_elevation_variable`, `direction_finding_antenna`, `directional_antenna`, `radar_antenna`, `turnstile_antenna`, `folded_dipole_balun`, `slot_antenna`, `horn_antenna`, `cheese_antenna`, `parabolic_antenna`, `horn_reflector_antenna`, `terminal_discontinuity`, `cavity_coupler`, `loop_coupler`, `probe_coupler` | `A` |
| `loop_antenna`, `rhombic_antenna`, `ferrite_antenna`, `dipole`, `folded_dipole` | `A`, `B` |
| `gas_discharge_filter` | `A`, `B`, `ctrl` |
| `waveguide_feed_coupler`, `sliding_probe` | `A`, `B`, `C` or `P` |
| `junction_aperture_coupler` | `P1`, `P2`, `P3` |
| `signal_generator`, `sine_generator`, `sawtooth_generator`, `pulse_generator`, `variable_sine_generator` | `out` |
| `frequency_converter`, `frequency_multiplier`, `frequency_divider`, `pulse_inverter`, `code_converter`, `clock_code_converter`, `pulse_regenerator`, `pre_emphasis`, `de_emphasis`, `compressor`, `expander`, `distortion_corrector`, `attenuation_equalizer`, `phase_equalizer`, `delay_equalizer`, `amplitude_limiter`, `clipper`, `preset_base_limiter`, `positive_peak_clipper`, `negative_peak_clipper`, `dsb_modulator`, `pcm_modulator` | `in`, `out` |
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
