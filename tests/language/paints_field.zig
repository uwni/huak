//! End-to-end 2D color fields (`gradient.field`): smooth bilinear fields,
//! nonlinear palette composition, continuous creases, discontinuous jumps,
//! curved and holed regions, translucent fields, strokes, transparency
//! flattening, and SVG/PDF export.
const std = @import("std");
const t = std.testing;
const huak = @import("huak");
const typst = @import("libtypst");
const l = huak.language;
const options = @import("test_options");
const scene = @import("../support/scene.zig");
const harness = @import("harness.zig");
const compile = harness.compile;
const execute = harness.execute;

test "smooth 2D color field paints fills and strokes and exports to SVG raster, SVG triangles, and PDF" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import paint.*
        \\fn plane(x:float, y:float) -> color
        \\    return color.rgb(x, y, 0)
        \\end
        \\g := gradient.field((0pt, 0pt), (80pt, 60pt), plane)
        \\box := object.fill(rectangle((0pt, 0pt), 80pt, 60pt), g)
        \\ring := object.draw(circle((40pt, 30pt), 20pt), pen(g, 4pt))
        \\export raster_pic := picture(80pt, 60pt)
        \\append(raster_pic, box); append(raster_pic, ring)
        \\export tri_pic := picture(80pt, 60pt, mesh_rasterize: false)
        \\append(tri_pic, copy(box)); append(tri_pic, copy(ring))
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compileModulesOptimized(&library, source, &.{}, optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try execute(&machine);

        // Smooth fields lower directly to plain ColorPatches (1 patch, zero clip overhead).
        const fill_grad = (try scene.pathStyle(machine.getGlobal("box").?)).gradientFor(.fill).?;
        try t.expect(fill_grad.* == .color_patches);
        try t.expectEqual(@as(usize, 1), fill_grad.color_patches.points.len);
        const corners = fill_grad.color_patches.colors[0];
        try t.expectEqual(huak.core.DisplayList.Color{ .r = 0, .g = 0, .b = 0 }, corners[0]);
        try t.expectEqual(huak.core.DisplayList.Color{ .r = 0, .g = 1, .b = 0 }, corners[1]);
        try t.expectEqual(huak.core.DisplayList.Color{ .r = 1, .g = 1, .b = 0 }, corners[2]);
        try t.expectEqual(huak.core.DisplayList.Color{ .r = 1, .g = 0, .b = 0 }, corners[3]);
        const stroke_grad = (try scene.pathStyle(machine.getGlobal("ring").?)).gradientFor(.stroke).?;
        try t.expect(stroke_grad.* == .color_patches);

        var svg_raster = try runtime.render(machine.getGlobal("raster_pic").?, .svg);
        defer svg_raster.deinit();
        try t.expect(std.mem.find(u8, svg_raster.bytes(), "<image") != null);

        var svg_tri = try runtime.render(machine.getGlobal("tri_pic").?, .svg);
        defer svg_tri.deinit();
        try t.expect(std.mem.find(u8, svg_tri.bytes(), "<image") == null);
        try t.expect(std.mem.find(u8, svg_tri.bytes(), "<path") != null);

        var pdf = try runtime.render(machine.getGlobal("raster_pic").?, .pdf);
        defer pdf.deinit();
        try t.expect(std.mem.startsWith(u8, pdf.bytes(), "%PDF-"));
        try t.expect(std.mem.find(u8, pdf.bytes(), "/ShadingType 7") != null);
        try t.expect(std.mem.find(u8, pdf.bytes(), "/Function") == null);
    }
}

test "nonlinear 2D Oklab palette composition certifies accuracy on custom reversed domain" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import paint.*
        \\palette := [rgb(0.9, 0.15, 0.1), rgb(0.1, 0.55, 0.95)]
        \\fn glow(x:float, y:float) -> color
        \\    t := (x * x + y * y) * 0.5
        \\    return color.sample(palette, t, space: "oklab")
        \\end
        \\g := gradient.field((10pt, 20pt), (90pt, 100pt), glow, x: [-1, 1], y: [1, -1], tolerance: 0.005)
        \\box := fill(rectangle((10pt, 20pt), 80pt, 80pt), g)
        \\export pic := picture(100pt, 120pt)
        \\append(pic, box)
    ;
    var program = try harness.compileModulesOptimized(&library, source, &.{}, true);
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);

    const grad = (try scene.pathStyle(machine.getGlobal("box").?)).gradientFor(.fill).?;
    try t.expect(grad.* == .color_patches);
    const cp = grad.color_patches;
    try t.expect(cp.points.len > 4);
    // Verify corner accuracy against the Oklab palette formula on the reversed y domain.
    const c0 = huak.core.DisplayList.Color{ .r = 0.9, .g = 0.15, .b = 0.1 };
    const c1 = huak.core.DisplayList.Color{ .r = 0.1, .g = 0.55, .b = 0.95 };
    for (cp.points, cp.colors) |*net, corners| {
        const indices = huak.core.color_patches.corner_index;
        for (indices, corners) |idx, got| {
            const p = net[idx];
            const x = -1.0 + 2.0 * (p.x - 10.0) / 80.0;
            const y = 1.0 - 2.0 * (p.y - 20.0) / 80.0;
            const want = try c0.mix(c1, (x * x + y * y) * 0.5, .oklab);
            try t.expect(want.maxDiff(got) <= 0.005 + 1e-9);
        }
    }
    var svg = try runtime.render(machine.getGlobal("pic").?, .svg);
    defer svg.deinit();
    try t.expect(std.mem.find(u8, svg.bytes(), "<image") != null);
    var pdf = try runtime.render(machine.getGlobal("pic").?, .pdf);
    defer pdf.deinit();
    try t.expect(std.mem.find(u8, pdf.bytes(), "/ShadingType 7") != null);
}

test "continuous diagonal crease builds 2 exact clipped pieces and renders to SVG and PDF" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import paint.*
        \\fn seam(x:float, y:float) -> color
        \\    if x < y then return color.rgb(x, 0, 0) else return color.rgb(y, 0, 0) end
        \\end
        \\g := gradient.field((0pt, 0pt), (60pt, 60pt), seam, tolerance: 0.005)
        \\plate := fill(rectangle((0pt, 0pt), 60pt, 60pt), g)
        \\stroke := draw(circle((30pt, 30pt), 20pt), pen(g, 3pt))
        \\export pic := picture(60pt, 60pt)
        \\append(pic, plate); append(pic, stroke)
        \\export tri := picture(60pt, 60pt, mesh_rasterize: false)
        \\append(tri, copy(plate))
    ;
    var program = try harness.compileModulesOptimized(&library, source, &.{}, true);
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);

    const grad = (try scene.pathStyle(machine.getGlobal("plate").?)).gradientFor(.fill).?;
    try t.expect(grad.* == .field);
    try t.expectEqual(@as(usize, 2), grad.field.pieces.len);
    try t.expectEqual(@as(usize, 2), grad.field.points.len);

    var svg = try runtime.render(machine.getGlobal("pic").?, .svg);
    defer svg.deinit();
    try t.expect(std.mem.find(u8, svg.bytes(), "<image") != null);
    var svg_tri = try runtime.render(machine.getGlobal("tri").?, .svg);
    defer svg_tri.deinit();
    try t.expect(std.mem.find(u8, svg_tri.bytes(), "<linearGradient") != null);
    var pdf = try runtime.render(machine.getGlobal("pic").?, .pdf);
    defer pdf.deinit();
    try t.expect(std.mem.find(u8, pdf.bytes(), "/ShadingType 7") != null);
}

test "discontinuous jumps, curved disks, holes, and quadrants emit pure vector solids without patches" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import paint.*
        \\fn step_fn(x:float, y:float) -> color
        \\    if x < 0.5 then return rgb(1, 0, 0) else return rgb(0, 0, 1) end
        \\end
        \\fn disk_fn(x:float, y:float) -> color
        \\    if x*x + y*y <= 0.49 then return rgb(0.9, 0.2, 0.1) else return rgb(0.1, 0.2, 0.8) end
        \\end
        \\fn quads_fn(x:float, y:float) -> color
        \\    if x < 0 then
        \\        if y < 0 then return rgb(1, 0, 0) else return rgb(0, 1, 0) end
        \\    else
        \\        if y < 0 then return rgb(0, 0, 1) else return rgb(1, 1, 0) end
        \\    end
        \\end
        \\g_step := gradient.field((0pt, 0pt), (40pt, 40pt), step_fn)
        \\g_disk := gradient.field((0pt, 0pt), (40pt, 40pt), disk_fn, x: [-1, 1], y: [-1, 1], boundary_tolerance: 0.002)
        \\g_quads := gradient.field((0pt, 0pt), (40pt, 40pt), quads_fn, x: [-1, 1], y: [-1, 1])
        \\o_step := fill(rectangle((0pt, 0pt), 40pt, 40pt), g_step)
        \\o_disk := fill(rectangle((0pt, 0pt), 40pt, 40pt), g_disk)
        \\o_quads := fill(rectangle((0pt, 0pt), 40pt, 40pt), g_quads)
        \\export pic := picture(120pt, 40pt)
        \\append(pic, o_step)
        \\append(pic, o_disk, translate((40pt, 0pt)))
        \\append(pic, o_quads, translate((80pt, 0pt)))
    ;
    var program = try harness.compileModulesOptimized(&library, source, &.{}, true);
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);

    const step_g = (try scene.pathStyle(machine.getGlobal("o_step").?)).gradientFor(.fill).?;
    const disk_g = (try scene.pathStyle(machine.getGlobal("o_disk").?)).gradientFor(.fill).?;
    const quads_g = (try scene.pathStyle(machine.getGlobal("o_quads").?)).gradientFor(.fill).?;
    try t.expectEqual(@as(usize, 0), step_g.field.points.len);
    try t.expectEqual(@as(usize, 2), step_g.field.pieces.len);
    try t.expectEqual(@as(usize, 0), disk_g.field.points.len);
    try t.expectEqual(@as(usize, 2), disk_g.field.pieces.len);
    try t.expect(disk_g.field.clips.contains(.cubic));
    try t.expectEqual(@as(usize, 0), quads_g.field.points.len);
    try t.expectEqual(@as(usize, 4), quads_g.field.pieces.len);

    // Pure vector pieces emit zero bitmaps in SVG and zero Type 7 meshes in PDF.
    var svg = try runtime.render(machine.getGlobal("pic").?, .svg);
    defer svg.deinit();
    try t.expect(std.mem.find(u8, svg.bytes(), "<image") == null);
    try t.expect(std.mem.find(u8, svg.bytes(), "<path") != null);
    var pdf = try runtime.render(machine.getGlobal("pic").?, .pdf);
    defer pdf.deinit();
    try t.expect(std.mem.startsWith(u8, pdf.bytes(), "%PDF-"));
    try t.expect(std.mem.find(u8, pdf.bytes(), "/ShadingType 7") == null);
}

test "translucent 2D color fields export alpha to SVG/PDF and flatten cleanly" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import paint.*
        \\fn const_alpha(x:float, y:float) -> color
        \\    return color.rgb(x, y, 0.5, 0.5)
        \\end
        \\fn var_alpha(x:float, y:float) -> color
        \\    return color.rgb(x, y, 0.25, 1 - 0.5 * x * y)
        \\end
        \\fn mixed_piecewise(x:float, y:float) -> color
        \\    if x < 0.5 then return color.rgb(1, 0, 0, 0.5) else return color.rgb(0, y, 1, 1 - 0.5 * y) end
        \\end
        \\g_const := gradient.field((0pt, 0pt), (40pt, 40pt), const_alpha)
        \\g_var := gradient.field((0pt, 0pt), (40pt, 40pt), var_alpha, tolerance: 0.005)
        \\g_mix := gradient.field((0pt, 0pt), (40pt, 40pt), mixed_piecewise, tolerance: 0.005)
        \\export pic_const := picture(40pt, 40pt)
        \\append(pic_const, fill(rectangle((0pt, 0pt), 40pt, 40pt), g_const))
        \\export pic_var := picture(40pt, 40pt)
        \\append(pic_var, fill(rectangle((0pt, 0pt), 40pt, 40pt), g_var))
        \\export pic_mix := picture(40pt, 40pt)
        \\append(pic_mix, fill(rectangle((0pt, 0pt), 40pt, 40pt), g_mix))
        \\export flat_mix := object.flatten_transparency(pic_mix, paper: rgb(1, 1, 1))
    ;
    var program = try harness.compileModulesOptimized(&library, source, &.{}, true);
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);

    var pdf_const = try runtime.render(machine.getGlobal("pic_const").?, .pdf);
    defer pdf_const.deinit();
    try t.expect(std.mem.find(u8, pdf_const.bytes(), "/ShadingType 7") != null);
    try t.expect(std.mem.find(u8, pdf_const.bytes(), "/Function") == null);

    var svg_var = try runtime.render(machine.getGlobal("pic_var").?, .svg);
    defer svg_var.deinit();
    try t.expect(std.mem.find(u8, svg_var.bytes(), "<image") != null);
    var pdf_var = try runtime.render(machine.getGlobal("pic_var").?, .pdf);
    defer pdf_var.deinit();
    try t.expect(std.mem.find(u8, pdf_var.bytes(), "/ShadingType 7") != null);
    try t.expect(std.mem.find(u8, pdf_var.bytes(), "/Luminosity") != null);
    try t.expect(std.mem.find(u8, pdf_var.bytes(), "/Function") == null);

    var pdf_mix = try runtime.render(machine.getGlobal("pic_mix").?, .pdf);
    defer pdf_mix.deinit();
    try t.expect(std.mem.find(u8, pdf_mix.bytes(), "/ShadingType 7") != null);

    // Flattened piecewise field is completely opaque.
    var flat_view = try scene.view(machine.getGlobal("flat_mix").?);
    defer flat_view.deinit();
    for (flat_view.picture.commands.items) |cmd| {
        if (cmd == .path) if (cmd.path.style.fill) |fill| try t.expect(fill.isOpaque());
    }
    var pdf_flat = try runtime.render(machine.getGlobal("flat_mix").?, .pdf);
    defer pdf_flat.deinit();
    try t.expect(std.mem.find(u8, pdf_flat.bytes(), "/SMask") == null);
}

test "gradient.field rejects invalid domains, zero-measure branches, and uncertified singularities" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const failures = [_]struct { []const u8, []const u8 }{
        .{ "fn f(x:float,y:float)->color return color.rgb(x,y,0) end\ngradient.field((0pt,0pt),(0pt,10pt),f)", "InvalidStyle" },
        .{ "fn f(x:float,y:float)->color return color.rgb(x,y,0) end\ngradient.field((0pt,0pt),(10pt,10pt),f,x:[1,1])", "InvalidGradientDomain" },
        .{ "fn f(x:float,y:float)->color return color.rgb(x,y,0) end\ngradient.field((0pt,0pt),(10pt,10pt),f,y:[0])", "InvalidGradientDomain" },
        .{ "fn f(x:float,y:float)->color return color.rgb(x,y,0) end\ngradient.field((0pt,0pt),(10pt,10pt),f,tolerance:0)", "InvalidTolerance" },
        .{ "fn f(x:float,y:float)->color return color.rgb(x,y,0) end\ngradient.field((0pt,0pt),(10pt,10pt),f,boundary_tolerance:0)", "InvalidTolerance" },
        .{ "fn f(x:float,y:float)->color return color.rgb(x+1,y,0) end\ngradient.field((0pt,0pt),(10pt,10pt),f)", "InvalidColor" },
        .{ "fn f(x:float,y:float)->color if x == y then return color.rgb(1,0,0) else return color.rgb(0,0,1) end end\ngradient.field((0pt,0pt),(10pt,10pt),f)", "UnrepresentablePoint" },
        .{ "fn f(x:float,y:float)->color if x*x - y*y <= 0 then return color.rgb(1,0,0) else return color.rgb(0,0,1) end end\ngradient.field((0pt,0pt),(10pt,10pt),f,x:[-1,1],y:[-1,1])", "UncertifiedBoundary" },
    };
    for (failures) |failure| {
        var program = try compile(&library, failure[0]);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try t.expect(std.mem.find(u8, machine.failure.?.text(), failure[1]) != null);
    }

    // Explicitly opting into `allow_estimates: true` succeeds on the saddle singularity.
    const estimated =
        \\fn saddle(x:float, y:float) -> color
        \\    if x*x - y*y <= 0 then return color.rgb(1, 0, 0) else return color.rgb(0, 0, 1) end
        \\end
        \\g := gradient.field((0pt, 0pt), (20pt, 20pt), saddle, x: [-1, 1], y: [-1, 1], allow_estimates: true)
    ;
    var ok_program = try compile(&library, estimated);
    defer ok_program.deinit();
    var ok_runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer ok_runtime.deinit();
    var ok_machine = try l.Machine.init(t.allocator, &ok_program, ok_runtime.host(), .{});
    defer ok_machine.deinit();
    try execute(&ok_machine);
}
