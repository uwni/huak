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

## Choose a drawing standard

The package separates semantic symbol definitions (`circuit.huak`) from
self-contained standard implementations (`circuit/iec.huak` for **IEC 60617:2020-12 DS**
and `circuit/ieee.huak` for **IEEE 315 / ANSI Y32.2**).

The default `c.Style(standard: "iec")` uses IEC 60617 symbols with round line
ends and joins, including both grid-backed M-modulus symbols and gridless
IEC 60617-12/13 functional blocks (`amplifier`, `op_amp`, `tapped_delay`).
To draw IEEE 315 / ANSI Y32.2 symbols (zigzag resistor, distinctive-shape logic
gates, butt/miter strokes), use `us := c.Style(standard: "ieee")` and
`c.resistor(style: us)`. Requesting a symbol not defined in the chosen standard
raises an explicit error.

After `import "@uwni/circuit" as c`, use `c.iec` for direct access to IEC
constructors such as `c.iec.optical_receiver()` and S-codes such as
`c.iec.S01327()`.
`c.iec_edition` gives the IEC snapshot edition and
`c.iec_grid_page("S00583")` returns 521 (or `none` for gridless blocks).

`c.positive_pulse()` (S00132) and `c.negative_pulse()` (S00133) are
3M × 2M waveform qualifiers without ports. To repeat a qualifier, use
`c.positive_pulse(count: 2)`. Adjacent pulses share one 1M baseline segment
as in the S01263 chopper. A positive integer `count` gives a total width
of `(2*count+1)M`. The train represents an idealized waveform.

Compare the [IEC catalog](gallery/catalog.svg), [IEEE catalog](gallery/ansi.svg),
and full [IEC 60617 gallery](gallery/iec.svg). See [STANDARDS.md](STANDARDS.md),
[STANDARDS_EM.md](STANDARDS_EM.md), [STANDARDS_EM2.md](STANDARDS_EM2.md) and [STANDARDS_RF.md](STANDARDS_RF.md) for
the full entry table. The default module is 2.5 mm and the default line width is
0.25 mm; pass the same value for `thickness` and `unit_length` when scaling an
IEC symbol so M = 10w stays proportional.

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

## Draw a switching network

The [switching example](examples/switching.huak) connects three devices by
their named ports. The first has four groups of 16 inlets and eight outlets
each. Supply these labels with `c.connecting_stage(inlets: typ[16], outlets: typ[8], groups: typ[4])`.
Omit `groups` for S00982 or all three labels for S00981. The labels describe
capacity and do not create extra ports.

![Connecting, marking and mixed switching stages](gallery/switching.svg)

Dots delimit a marking stage and semicircles delimit a switching stage.
Use `stages: 3` for the three-bar forms S00987 and S00990. On a mixed
stage, `out0`, `out1` and `out2` exit after one, two and three bars.
The [reference table](STANDARDS.md#交换网络iec-60617-9) lists the 12 presets
available as `c.iec.S00981()` through `c.iec.S00991()` and `c.iec.S00994()`.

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
See the IEEE [transistors](circuit/ieee/active.huak) and [ALU](circuit/ieee/blocks.huak).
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
| `positive_pulse(count: 1)`, `negative_pulse(count: 1)` | None (waveform qualifiers) |
| `connecting_stage`, `marking_stage`, `switching_stage`, `automatic_switching_equipment` | `in`, `out` |
| `branching_stage` | `in`, `out0`, `out1` (top to bottom) |
| `trunk_stage` | `both` left, `in` upper right, `out` lower right |
| `mixed_marking_stage`, `mixed_switching_stage` | `in`, `out0`, `out1`, `out2` (top to bottom) |
| `photoresistor` | `A` top, `B` bottom |
| `photovoltaic_cell` | `-` top, `+` bottom |
| `phototransistor` | `E` top-right, `C` bottom-right (PNP) |
| `optocoupler`, `slot_optocoupler` | `A`, `K` left; `C`, `E` right |
| `optical_fibre`, `multimode_fibre`, `singlemode_fibre`, `graded_index_fibre`, `mode_scrambler`, `cladding_mode_stripper` | `A` left, `B` right |
| `optical_transmitter`, `coherent_transmitter` | `A`, `K` left; `out` right |
| `optical_receiver` | `in` left; `A`, `K` right |
| `optical_splitter`, `optical_combiner` | `in`, `out0..out(ways-1)` or `in0..in(ways-1)`, `out`. Use `ways` for equal angular spacing (default 2), or pass local vectors from the centre to the targets in top-to-bottom order, e.g. `directions: [(3, 5), (3, 1), (3, -2)]`. Vectors point right for splitters and left for combiners. Only their direction affects the leads and ports. If supplied, `ways` must match the list length. |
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
checks references only. Drawing geometry is checked in [iec.huak](tests/iec.huak) and [switching.huak](tests/switching.huak).

Independently, append a path to `Device.kicad_sym` to check the four KiCad symbols
against the local library. The optional reader expects KiCad 10's
tab-indented symbol format. For a standard macOS install the path is
`/Applications/KiCad/KiCad.app/Contents/SharedSupport/symbols/Device.kicad_sym`.
