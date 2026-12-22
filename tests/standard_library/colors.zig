const std = @import("std");
const t = std.testing;
const l = @import("huak").language;
const typst = @import("libtypst");
const options = @import("test_options");
const harness = @import("harness.zig");

test "colors, sampled palettes and theme roles compose with native gradients and Typst" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compile(&library,
            \\import assertions.assert
            \\import colors as color
            \\import colors.{alpha, lighten, darken, mix}
            \\import palette
            \\import std.theme
            \\import std.palette.pick
            \\import brush
            \\ink := color.blue.alpha(0.4)
            \\assert(ink.lighten(0.5).r == 0.5 and ink.darken(0.25).b == 0.75)
            \\assert(ink.lighten(0.5).a == ink.a and ink.darken(0.5).a == ink.a)
            \\assert(ink.mix(color.red, 0.5).a == 0.7)
            \\assert(color.hsl(120deg, 1, 0.5).g == 1 and color.hsv(0deg, 1, 0.4).r == 0.4)
            \\assert(math.abs(color.oklab(0.5, 0, 0).r - 0.388573) < 0.000001)
            \\assert(color.oklch(0, 0, 1rad, 0.2).a == 0.2)
            \\assert(color.hex("#F008").a == 136/255)
            \\assert(color.transparent.a == 0)
            \\ramp := [color.blue, color.white, color.red]
            \\delta := palette.sample.with(ramp, levels: [-2, 0, 8])
            \\assert(delta(-3).b == 1 and delta(-1).g == 0.5 and delta(0).g == 1)
            \\assert(delta(4).b == 0.5 and delta(10).b == 0)
            \\assert(palette.sample([color.red], 0.8).r == 1)
            \\assert(palette.sample(ramp, -3).b == 1 and palette.sample(ramp, 2).b == 0)
            \\assert(palette.sample([color.black, color.white], 0, levels: [-1e308, 1e308]).r == 0.5)
            \\jump := palette.sample.with(gradient.source([color.black, color.white], levels: [0, 0]))
            \\assert(jump(-1).r == 0 and jump(0).r == 1 and jump(1).r == 1)
            \\assert(palette.steps(ramp, 1)[0].g == 1)
            \\assert(palette.steps(ramp, 5)[3].g == 0.5)
            \\assert(palette.steps(palette.grayscale(), 3, space: "oklab")[1].r < 0.4)
            \\alternating := []
            \\for i in 0:49 do alternating += pick([color.red,color.blue], i) end
            \\for i in 0:49 do
            \\    c := palette.sample(alternating, i/49, space:"oklab")
            \\    assert(c.r == alternating[i].r and c.g == alternating[i].g and c.b == alternating[i].b)
            \\end
            \\gray := palette.grayscale()
            \\assert(gray[0] == color.black and gray[1] == color.white)
            \\rainbow := palette.rainbow()
            \\assert(rainbow[0] == color.red and rainbow[1] == color.yellow and rainbow[2] == color.lime)
            \\assert(rainbow[3] == color.cyan and rainbow[4] == color.blue and rainbow[5] == color.magenta)
            \\assert(pick(ramp, 5).r == 1 and pick(ramp, 6).r == 0)
            \\reverse := palette.reversed(ramp)
            \\assert(reverse[0].r == 1 and ramp[0].r == 0)
            \\assert(len(palette.reversed([])) == 0)
            \\assert(len(palette.tableau10()) == 10 and len(palette.okabe_ito()) == 8)
            \\assert(len(palette.pastel()) == 9 and len(palette.set1()) == 9 and len(palette.rd_bu()) == 11)
            \\for colors in [palette.viridis(), palette.magma(), palette.inferno(), palette.plasma(), palette.cividis(), palette.turbo(), palette.twilight(), palette.coolwarm()] do
            \\    assert(len(colors) == 33)
            \\    for stop in colors do assert(stop.a == 1) end
            \\end
            \\colors := palette.viridis()
            \\colors[0] = color.black
            \\assert(palette.viridis()[0].r == 68/255)
            \\t := theme.light()
            \\t.series[0] = color.white
            \\assert(theme.light().series[0] == color.ultramarine)
            \\mono := theme.monochrome()
            \\for stop in mono.series do assert(stop.r == stop.g and stop.g == stop.b) end
            \\pic := picture(90mm, 30mm)
            \\wash := gradient.linear((0mm, 0mm), (90mm, 0mm), colors)
            \\object.append(pic, object.fill(geometry.rectangle((0mm, 0mm), 90mm, 15mm), wash))
            \\object.append(pic, brush.spectrum((10mm, 16mm)--(80mm, 16mm), 1mm, ramp))
            \\object.append(pic, brush.spectrum((10mm, 18mm)~~(45mm, 25mm)~~(80mm, 18mm), 1mm, ramp))
            \\object.append(pic, object.label(typ[#text(fill: huak.ink)[Color]], (20mm, 20mm)))
        , optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try harness.execute(&machine);
        var svg = try runtime.render(machine.getGlobal("pic").?, .svg);
        defer svg.deinit();
        try t.expect(std.mem.find(u8, svg.bytes(), "linearGradient") != null);
        var pdf = try runtime.render(machine.getGlobal("pic").?, .pdf);
        defer pdf.deinit();
        try t.expect(std.mem.find(u8, pdf.bytes(), "/ToUnicode") != null);
    }
}

test "Huak series and heatmaps share mineral colors and opaque tints" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compile(&library,
            \\import assertions.assert
            \\import std.{theme, palette}
            \\light := theme.Theme()
            \\dark := theme.dark()
            \\import colors
            \\assert(light.paper == colors.chalk and light.ink == colors.graphite)
            \\assert(light.primary == colors.ultramarine and light.accent == colors.cinnabar)
            \\assert(light.secondary == colors.malachite)
            \\assert(dark.paper == colors.graphite and dark.ink == colors.chalk)
            \\for t in [light, dark] do
            \\    assert(len(t.series) == 6)
            \\    assert(t.series[0] == t.primary and t.series[1] == t.accent and t.series[2] == t.secondary)
            \\end
            \\for i in 0:5 do
            \\    a := light.series[i]
            \\    b := dark.series[i]
            \\    assert(a.a == 1 and b.a == 1)
            \\    assert(b.r > a.r and b.g > a.g and b.b > a.b)
            \\end
            \\diverging := palette.diverging()
            \\assert(diverging[0] == light.primary and diverging[1] == colors.chalk and diverging[2] == light.accent)
            \\assert(palette.sample(diverging, 0.5).g == colors.chalk.g)
            \\fn luma(c:color) -> float
            \\    return 0.2126*c.r + 0.7152*c.g + 0.0722*c.b
            \\end
            \\ramp := palette.steps(palette.sequential(), 32)
            \\for i in 1:len(ramp)-1 do
            \\    assert(luma(ramp[i]) > luma(ramp[i-1]) and ramp[i].a == 1)
            \\end
            \\assert(palette.huak()[0] == light.primary)
        , optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try harness.execute(&machine);
    }
}

test "bad colors and invalid palettes fail before drawing" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_][]const u8{
        "color.hex(\"gggggg\")",                                 "color.rgb(1,0,0,2)",                 "color.hsl(0deg,1.1,1)",
        "color.oklch(0.5,-1,0deg)",                              "color.mix(a,b,-1)",                  "color.mix(a,b,0.3,space:\"bad\")",
        "palette.pick([],0)",                                    "palette.pick([a],-1)",               "palette.steps([a,b],0)",
        "palette.sample([],0)",                                  "palette.sample([a,b],0,levels:[0])", "palette.sample([a,b],0,levels:[1,0])",
        "palette.sample([a,b],0,levels:[0,0])",                  "palette.sample([[1,0,0],b],0.1)",    "color.sample([a,b,a,b],0,levels:[-2,1,1,3])",
        "s:=palette.sample.with([a,b,a],levels:[-2,1,1])\ns(1)",
    }) |call| {
        const source = try std.mem.concat(t.allocator, u8, &.{ "import palette\na:=color.rgb(0,0,0)\nb:=color.rgb(1,1,1)\n", call });
        defer t.allocator.free(source);
        var program = try harness.compile(&library, source, true);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
    }
}
