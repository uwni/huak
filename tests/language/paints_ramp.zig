//! A single scalar color law can be evaluated in different paint coordinates.
const std = @import("std");
const t = std.testing;
const huak = @import("huak");
const typst = @import("libtypst");
const l = huak.language;
const Color = huak.core.DisplayList.Color;
const options = @import("test_options");
const scene = @import("../support/scene.zig");
const harness = @import("harness.zig");

test "gradient functions use the unit interval for linear and radial paints and export as native ramps" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import paint.*
        \\fn ink(t:float) -> color
        \\    return color.rgb(t*t, 1-t, 0.2, 0.5+0.5*t*t)
        \\end
        \\g := gradient.linear((8pt,6pt),(53pt,6pt),ink,tolerance:0.0001)
        \\h := gradient.radial((30pt,20pt),18pt,ink,tolerance:0.0001)
        \\box := object.fill(rectangle((0pt,0pt),60pt,40pt),g)
        \\ring := object.draw(circle((30pt,20pt),12pt),pen(h,5pt))
        \\direct := color.sample(h,0.3125)
        \\arc := gradient.arclength(color.sample.with(g))
        \\copied := color.sample(arc,0.3125)
        \\export plate := picture(60pt,40pt)
        \\append(plate,box); append(plate,ring)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compileModulesOptimized(&library, source, &.{}, optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try harness.execute(&machine);
        const fill = (try scene.pathStyle(machine.getGlobal("box").?)).gradientFor(.fill).?.linear.scale();
        const stroke = (try scene.pathStyle(machine.getGlobal("ring").?)).gradientFor(.stroke).?.radial.scale();
        try t.expect(fill.eql(stroke));
        for (0..1025) |i| {
            const q = @as(f64, @floatFromInt(i)) / 1024;
            const exact: Color = .{ .r = q * q, .g = 1 - q, .b = 0.2, .a = 0.5 + 0.5 * q * q };
            try t.expect(exact.maxDiff(fill.sample(.{ .value = q }, .rgb)) <= 0.0001);
        }
        for ([_][]const u8{ "direct", "copied" }) |key| {
            const ink = runtime.colors.items[machine.getGlobal(key).?.handle.index];
            try t.expectEqual(fill.sample(.{ .value = 0.3125 }, .rgb), ink);
        }
        const plate = machine.getGlobal("plate").?;
        var svg = try runtime.render(plate, .svg);
        defer svg.deinit();
        try t.expect(std.mem.find(u8, svg.bytes(), "<linearGradient") != null);
        try t.expect(std.mem.find(u8, svg.bytes(), "<radialGradient") != null);
        try t.expect(std.mem.find(u8, svg.bytes(), "<image") == null);
        var pdf = try runtime.render(plate, .pdf);
        defer pdf.deinit();
        try t.expect(std.mem.startsWith(u8, pdf.bytes(), "%PDF-"));
    }
}

test "gradient functions require explicit opt-in to estimated interpolation" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\fn wave(q:float) -> color
        \\    v := math.sin(12.566370614359172*q)
        \\    return color.rgb(v*v,0,0)
        \\end
        \\line := gradient.linear((0,0),(1,0),wave,allow_estimates:true)
        \\disk := gradient.radial((0,0),2pt,wave,allow_estimates:true)
        \\arc := gradient.arclength(wave,allow_estimates:true)
        \\time := gradient.source(wave,allow_estimates:true)
        \\a := color.sample(line,0.125)
        \\b := color.sample(disk,0.125)
        \\c := color.sample(arc,0.125)
        \\d := color.sample(time,0.125)
    ;
    var program = try harness.compile(&library, source);
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try harness.execute(&machine);
    for ([_][]const u8{ "a", "b", "c", "d" }) |key| {
        const ink = runtime.colors.items[machine.getGlobal(key).?.handle.index];
        try t.expectApproxEqAbs(1.0, ink.r, Color.tolerance);
    }
}

test "gradient palettes preserve clipped spans, extended endpoints, jumps and OKLab interpolation" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import paint.*
        \\a := color.rgb(0.2,0.3,0.7)
        \\b := color.rgb(0.8,0.5,0.2)
        \\cs := [a,b,a,b]
        \\xs := [0,0.375,0.375,1]
        \\g := gradient.linear((0,0),(1,0),cs,offsets:xs,space:"oklab",tolerance:0.0002)
        \\palette := gradient.source(cs,levels:xs,space:"oklab")
        \\h := gradient.radial((0,0),2pt,color.sample.with(palette),tolerance:0.0002)
        \\box := object.fill(rectangle((0,0),2pt,2pt),g)
        \\disk := object.fill(circle((0,0),2pt),h)
        \\wide := gradient.linear((0,0),(1,0),color.sample.with([a,b],levels:[-1,2]))
        \\short := gradient.radial((0,0),2pt,color.sample.with([a,b],levels:[0.25,0.75]))
        \\solid := gradient.linear((0,0),(1,0),color.sample.with([b]))
        \\lo := color.sample(wide,0)
        \\hi := color.sample(wide,1)
        \\left := color.sample(short,0.125)
        \\right := color.sample(short,0.875)
        \\flat := color.sample(solid,0.5)
    ;
    var program = try harness.compile(&library, source);
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try harness.execute(&machine);
    const a: Color = .{ .r = 0.2, .g = 0.3, .b = 0.7 };
    const b: Color = .{ .r = 0.8, .g = 0.5, .b = 0.2 };
    const line = (try scene.pathStyle(machine.getGlobal("box").?)).gradientFor(.fill).?.linear.scale();
    const radial = (try scene.pathStyle(machine.getGlobal("disk").?)).gradientFor(.fill).?.radial.scale();
    for (0..1025) |i| {
        const q = @as(f64, @floatFromInt(i)) / 1024;
        const u = if (q < 0.375) q / 0.375 else (q - 0.375) / 0.625;
        const exact = try a.mix(b, u, .oklab);
        for ([_]@TypeOf(line){ line, radial }) |table|
            try t.expect(exact.maxDiff(table.sample(.{ .value = q }, .rgb)) <= 0.0002);
    }
    const expected = [_]Color{ a.lerp(b, 1.0 / 3.0), a.lerp(b, 2.0 / 3.0), a, b, b };
    for ([_][]const u8{ "lo", "hi", "left", "right", "flat" }, expected) |key, exact| {
        const ink = runtime.colors.items[machine.getGlobal(key).?.handle.index];
        try t.expect(exact.maxDiff(ink) <= 1e-14);
    }
}
