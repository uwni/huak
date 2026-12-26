//! Runnable examples attached to native declarations. The leading paragraph
//! break separates each comparison from its signature's short hover text.
pub const sampling =
    \\
    \\
    \\The two segments have unequal lengths. The red dots above advance in
    \\equal time steps. The blue dots below advance in equal distances.
    \\
    \\```example
    \\import paint.*
    \\import colors as c
    \\g := (8,10)--(36,10)--(136,10)
    \\m := geometry.measure(g)
    \\default drawing picture(144,44) do
    \\    ink := pen(c.graphite, 0.6pt)
    \\    +draw g with ink
    \\    +shifted(draw(g, ink), (0,24))
    \\    for i in 0:8 do
    \\        a := geometry.point_at(g, i/4)
    \\        b := geometry.sample_at_fraction(m, i/8)
    \\        +fill(circle(a+(0pt,24pt), 2.6), c.cinnabar)
    \\        +fill(circle(b[1], 2.6), c.ultramarine)
    \\    end
    \\end
    \\```
;

pub const strokes =
    \\
    \\
    \\Compare butt, round and square ends paired with miter, round and
    \\bevel joins. The thin white line traces the same centerline in each.
    \\
    \\```example
    \\import paint.*
    \\import colors as c
    \\ends := ["butt", "round", "square"]
    \\corners := ["miter", "round", "bevel"]
    \\default drawing picture(156,52) do
    \\    for i in 0:2 do
    \\        x := 12 + 52*i
    \\        g := (x,10)--(x+14,38)--(x+28,10)
    \\        p := pen(c.azurite, 10pt, cap: ends[i],
    \\                 join: corners[i])
    \\        +draw g with p
    \\        +draw g with pen(c.white, 0.6pt)
    \\    end
    \\end
    \\```
;

// A 24 pt shift repeats the checkerboard, keeping corresponding points
// in each comparison over the same tile color.
const checkerboard =
    \\
    \\default drawing picture(264,104) do
    \\    +fill(rectangle((0,0),264,84), c.white)
    \\    tiles := [rectangle((x,y),12,12)
    \\              for y in 0:12:72 for x in (y%24):24:252]
    \\    +fill(geometry.compound(tiles), c.hex("bcbcbc"))
    \\
;

pub const mix =
    \\
    \\
    \\Both disks have alpha 0.5. In the overlap the top disk contributes
    \\50%, the lower disk 25% and the checkerboard 25%. Swapping the
    \\disks changes which color dominates. On the right, `mix` gives one
    \\color with alpha 0.5, so 50% of the checkerboard shows through.
    \\
    \\```example
    \\import paint.*
    \\import colors as c
    \\red := c.alpha(c.red, 0.5)
    \\blue := c.alpha(c.blue, 0.5)
    \\a := circle((34,42), 28)
    \\b := circle((62,42), 28)
++ checkerboard ++
    \\    +fill(a, red)
    \\    +fill(b, blue)
    \\    +fill(b, blue) shifted (96,0)
    \\    +fill(a, red) shifted (96,0)
    \\    +fill(circle((222,42),28), c.mix(red, blue, 0.5))
    \\    +typ[Blue last] at (27,90)
    \\    +typ[Red last] at (125,90)
    \\    +typ[mix] at (213,90)
    \\end
    \\```
;

pub const sample =
    \\
    \\
    \\Set `levels` to `[0, 100]` to sample by percentage. At 50%, averaging
    \\the RGB channels of blue and yellow gives neutral gray,
    \\`rgb(0.5, 0.5, 0.5)`. The Oklab midpoint is light blue.
    \\
    \\```example
    \\import paint.*
    \\import colors as c
    \\default drawing picture(192,66) do
    \\    +typ[0%] at (36,54)
    \\    +typ[50%] at (102,54)
    \\    +typ[100%] at (164,54)
    \\    for row in 0:1 do
    \\        mode:string := ["rgb", "oklab"][row]
    \\        y := 28 - 25*row
    \\        +typ[#huak.mode] at (1,y+6)
    \\        for i in 0:8 do
    \\            ink := c.sample([c.blue,c.yellow], 12.5*i,
    \\                levels: [0,100], space: mode)
    \\            +fill(rectangle((36+i*17,y),16,21), ink)
    \\        end
    \\    end
    \\end
    \\```
;

pub const gradient =
    \\
    \\
    \\Both strokes have two segments. White marks the midpoint of the total
    \\distance above and the joint between the segments below.
    \\
    \\```example
    \\import paint.*
    \\import colors as c
    \\inks := [c.ultramarine, c.white, c.cinnabar]
    \\g := (4,11)--(40,11)--(140,11)
    \\a := gradient.arclength(inks)
    \\b := gradient.source(inks, from: [0,2], to: [0,1])
    \\default drawing picture(144,44) do
    \\    +shifted(draw(g,pen(a,14)), (0,22))
    \\    +draw(g,pen(b,14))
    \\end
    \\```
;

pub const flatten =
    \\
    \\
    \\A single checkerboard sits behind both pairs. Each pair contains
    \\a red disk with alpha 0.5 and a blue bar whose alpha increases
    \\from 0 to 1. Only their overlap turns purple.
    \\
    \\On the left the checkerboard contributes `0.5 * (1 - t)` in the
    \\overlap at blue opacity `t`. Halfway across, the result is 50% blue,
    \\25% red and 25% background. On the right we flattened just the disk
    \\and bar on white. White takes the background's share, so the
    \\checkerboard disappears under both shapes.
    \\
    \\```example
    \\import paint.*
    \\import colors as c
    \\ink := gradient.linear((18,0), (126,0),
    \\    [c.alpha(c.blue, 0.0), c.blue])
    \\pair := drawing picture() do
    \\    +fill(circle((72,42),34), c.alpha(c.red, 0.5))
    \\    +fill(rectangle((18,23),108,38), ink)
    \\end
    \\fixed := object.flatten_transparency(pair)
++ checkerboard ++
    \\    +pair
    \\    +shifted(fixed, (120,0))
    \\    +typ[Live alpha] at (48,90)
    \\    +typ[Flat on white] at (161,90)
    \\end
    \\```
;

pub const opacity =
    \\
    \\
    \\On the left, blue covers red before the group blends with the
    \\checkerboard. The background contributes 40% throughout the pair.
    \\On the right, each disk has alpha 0.6. In the overlap you see
    \\60% blue, 24% red and just 16% of the checkerboard.
    \\
    \\```example
    \\import paint.*
    \\import colors as c
    \\pair := picture()
    \\a := circle((54,42), 32)
    \\b := circle((90,42), 32)
    \\append(pair, fill(a, c.cinnabar))
    \\append(pair, fill(b, c.ultramarine))
    \\object.opacity(pair, 0.6)
++ checkerboard ++
    \\    +pair
    \\    +fill(a,c.alpha(c.cinnabar,0.6)) shifted (120,0)
    \\    +fill(b,c.alpha(c.ultramarine,0.6)) shifted (120,0)
    \\    +typ[Group] at (58,90)
    \\    +typ[Per disk] at (174,90)
    \\end
    \\```
;
