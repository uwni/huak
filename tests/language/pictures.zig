//! Explicit pictures: bounds, aliases, containment, removal and one container with independent timing.
const std = @import("std");
const t = std.testing;
const huak = @import("huak");
const typst = @import("libtypst");
const l = huak.language;
const options = @import("test_options");
const harness = @import("harness.zig");
const compile = harness.compile;
const execute = harness.execute;

test "explicit pictures preserve independent bounds aliases and copied composition" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try compile(&library,
        \\import paint.{rgb, translate, rectangle, bounds, fill, picture, append};import picture.canvas;import assertions.assert
        \\fn stamp(dst: object, at: vec2) -> void
        \\ object.append(dst, object.fill(rectangle(at,4,5), rgb(1,0,0)))
        \\end
        \\first:=picture(80,40); second:=picture(120,70); alias:=first
        \\alias.stamp((2,3))
        \\assert(first.bounds()[0]==(2pt,3pt)); assert(first.bounds()[1]==(6pt,8pt))
        \\second.append(copy(first), translate((20,10)))
        \\first.stamp((40,20))
        \\assert(second.bounds()[0]==(22pt,13pt)); assert(second.bounds()[1]==(26pt,18pt))
        \\assert(first.bounds()[1]==(44pt,25pt))
        \\alias.stamp((60,20)); first.canvas(90,45)
        \\assert(first.bounds()[1]==(64pt,25pt))
    );
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);
    const first = machine.getGlobal("first").?;
    var one = try runtime.render(first, .svg);
    defer one.deinit();
    var two = try runtime.render(machine.getGlobal("second").?, .svg);
    defer two.deinit();
    try t.expect(std.mem.find(u8, one.bytes(), "viewBox=\"0 0 90 45\"") != null);
    try t.expect(std.mem.find(u8, two.bytes(), "viewBox=\"0 0 120 70\"") != null);
    try t.expect(!std.mem.eql(u8, one.bytes(), two.bytes()));
}

test "object targets reject invalid containment and cross-owner reordering" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const failures = [_][]const u8{
        "a:=picture(); b:=picture(); x:=object.append(a, object.fill(geometry.circle((0,0),1))); y:=object.append(b, object.fill(geometry.circle((0,0),1))); object.before(x,y)",
        "import drawing.drawing;a:=picture(); x:=object.append(a, object.fill(geometry.circle((0,0),1))); drawing x do end",
        "picture(0,100)",
    };
    for (failures) |source| {
        var program = try compile(&library, source);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try t.expect(machine.failure != null);
    }
}

test "removing an object changes containment without invalidating aliases or descendants" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try compile(&library,
        \\parent := picture()
        \\child := object.append(parent, picture())
        \\item := object.append(child, object.fill(geometry.circle((0,0),1)))
        \\alias := item
        \\object.remove(child)
        \\object.show(alias, false)
        \\object.remove(parent)
        \\children := parent.children
        \\detached := child.parent
        \\visible := item.visible
        \\owner := item.parent
    );
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);
    try t.expectEqual(@as(usize, 0), l.types.sequence(machine.getGlobal("children").?).?.len());
    try t.expect(!machine.getGlobal("detached").?.boolean);
    try t.expect(!machine.getGlobal("visible").?.boolean);
    try t.expectEqual(machine.getGlobal("child").?.object, machine.getGlobal("owner").?.object);
    try t.expectEqual(machine.getGlobal("item").?.object, machine.getGlobal("alias").?.object);
}

test "one picture container supports automatic extent nested export copies and independent timing" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try compile(&library,
        \\import paint.*
        \\import assertions.assert
        \\fn make(target:picture)->object
        \\    item := fill(rectangle((0pt,0pt),30pt,15pt))
        \\    drawing target do
        \\        +item
        \\    end
        \\    return item
        \\end
        \\export page := picture()
        \\default page
        \\drawing page do
        \\    child := picture()
        \\    object.transform(child, translate((-20pt,-10pt)))
        \\    +child
        \\    drawing child do
        \\        shape := make(child)
        \\    end
        \\end
        \\child:=page.children[0]; shape:=child.children[0]; assert(page.width==30pt and page.height==15pt)
        \\assert(child.parent==page and child.kind=="picture")
        \\assert(child.width==30pt and child.height==15pt)
        \\fixed := picture(100pt,80pt)
        \\object.clip(fixed,rectangle((-50pt,-50pt),200pt,200pt))
        \\object.append(fixed,copy(child))
        \\copied := copy(fixed)
        \\export inner := copied.children[0]
        \\assert(copied.width==100pt and copied.height==80pt)
        \\assert(copied.children[0].kind=="picture" and copied.children[0]!=child)
        \\export child, fixed, copied
        \\animation.append(page, animation.animate(child,"translate",[[0,(0pt,0pt)],[1,(5pt,0pt)]],3,repeat:true))
        \\animation.append(child, animation.animate(shape,"opacity",[[0,0],[1,1]],2))
    );
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);
    const page = machine.getGlobal("page").?;
    const child = machine.getGlobal("child").?;
    const fixed = machine.getGlobal("fixed").?;
    const copied = machine.getGlobal("copied").?;
    const inner = machine.getGlobal("inner").?;
    try t.expectEqual(copied.object.owner, inner.object.owner);
    try t.expect(copied.object.index != inner.object.index);
    var direct = try runtime.render(child, .svg);
    defer direct.deinit();
    var batch = try runtime.takeOutputs(&.{ page, child, child, fixed, copied, inner });
    defer batch.deinit();
    var diagnostic: ?typst.Buffer = null;
    defer if (diagnostic) |*buffer| buffer.deinit();
    var whole = try batch.render(t.allocator, 0, .svg, .serial, &diagnostic);
    defer whole.deinit();
    var nested = try batch.render(t.allocator, 1, .svg, .serial, &diagnostic);
    defer nested.deinit();
    try t.expectEqualSlices(u8, direct.bytes(), nested.bytes());
    try t.expect(std.mem.find(u8, whole.bytes(), "viewBox=\"0 0 30 15\"") != null);
    try t.expect(std.mem.find(u8, whole.bytes(), " 3s ") != null);
    try t.expect(std.mem.find(u8, nested.bytes(), " 2s ") != null);
    try t.expect(std.mem.find(u8, nested.bytes(), " infinite") == null);
    var plain = try batch.render(t.allocator, 3, .svg, .serial, &diagnostic);
    defer plain.deinit();
    var duplicate = try batch.render(t.allocator, 4, .svg, .serial, &diagnostic);
    defer duplicate.deinit();
    try t.expectEqualSlices(u8, plain.bytes(), duplicate.bytes());
    try t.expect(std.mem.find(u8, plain.bytes(), "viewBox=\"0 0 100 80\"") != null);
    var cropped = try batch.render(t.allocator, 5, .svg, .serial, &diagnostic);
    defer cropped.deinit();
    try t.expect(std.mem.find(u8, cropped.bytes(), "viewBox=\"0 0 30 15\"") != null);
}

test "picture mesh_rasterize and mesh_dpi control SVG mesh fills only and survive flatten_transparency" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try compile(&library,
        \\import paint.{rgb, rectangle, fill, draw, pen, picture, append}
        \\import gradient.{patches, linear}
        \\import object.flatten_transparency
        \\pts := []
        \\vals := []
        \\for i in 0:3 do
        \\    for j in 0:3 do
        \\        pts += [(i*20pt, j*20pt)]
        \\        vals += [i/3.0]
        \\    end
        \\end
        \\mesh := patches(pts, vals, [rgb(0,0,0), rgb(1,0,0)], [0, 1], 0.01)
        \\box := rectangle((0pt, 0pt), 60pt, 60pt)
        \\ramp := linear((0pt, 0pt), (60pt, 0pt), [rgb(0,0,1), rgb(0,1,0)])
        \\
        \\low := picture(mesh_dpi: 72)
        \\append(low, fill(box, mesh))
        \\append(low, draw(rectangle((5pt, 5pt), 50pt, 50pt), pen(rgb(0,0,0), 1pt)))
        \\append(low, fill(rectangle((10pt, 10pt), 10pt, 10pt), ramp))
        \\
        \\high := picture(mesh_dpi: 300)
        \\append(high, fill(box, mesh))
        \\
        \\vec := picture(mesh_rasterize: false)
        \\append(vec, fill(box, mesh))
        \\vec_flat := flatten_transparency(vec, paper: rgb(1,1,1))
        \\
        \\plain := picture()
        \\append(plain, fill(box, ramp))
    );
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);

    var low = try runtime.render(machine.getGlobal("low").?, .svg);
    defer low.deinit();
    var high = try runtime.render(machine.getGlobal("high").?, .svg);
    defer high.deinit();
    var vec = try runtime.render(machine.getGlobal("vec_flat").?, .svg);
    defer vec.deinit();
    var plain = try runtime.render(machine.getGlobal("plain").?, .svg);
    defer plain.deinit();

    // Only the mesh fill becomes an image; strokes and linear gradients stay vector.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, low.bytes(), "<image"));
    try t.expect(std.mem.find(u8, low.bytes(), "data:image/png;base64,") != null);
    try t.expect(std.mem.find(u8, low.bytes(), "<linearGradient") != null);
    try t.expect(std.mem.find(u8, low.bytes(), "stroke-width=\"1\"") != null);
    try t.expect(std.mem.find(u8, low.bytes(), "shape-rendering:crispEdges") == null);

    // Higher DPI produces a larger embedded PNG.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, high.bytes(), "<image"));
    try t.expect(high.bytes().len > low.bytes().len);

    // mesh_rasterize: false survives flatten_transparency and emits vector triangles.
    try t.expect(std.mem.find(u8, vec.bytes(), "<image") == null);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, vec.bytes(), " data-typst-label=\"huak-mesh\""));
    try t.expect(std.mem.find(u8, vec.bytes(), "shape-rendering:crispEdges") != null);

    // Pictures without meshes never emit <image>.
    try t.expect(std.mem.find(u8, plain.bytes(), "<image") == null);
    try t.expect(std.mem.find(u8, plain.bytes(), "<linearGradient") != null);

    // Non-positive mesh_dpi is rejected at runtime.
    for ([_][]const u8{ "picture(mesh_dpi: 0)", "picture(mesh_dpi: -72)" }) |bad| {
        var bad_prog = try compile(&library, bad);
        defer bad_prog.deinit();
        var bad_rt = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer bad_rt.deinit();
        var bad_vm = try l.Machine.init(t.allocator, &bad_prog, bad_rt.host(), .{});
        defer bad_vm.deinit();
        try t.expectError(error.RuntimeFailed, bad_vm.execute(&.{}));
    }
}

test "flatten_transparency reports bounded interpolation without failing either output" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try compile(&library,
        \\import paint.*
        \\import colors.alpha
        \\import object.flatten_transparency
        \\s := picture()
        \\ink := rgb(1,0,0)
        \\box := rectangle((0pt,0pt), 80pt, 20pt)
        \\append(s, fill(box, gradient.linear((0pt,0pt), (80pt,0pt), [ink.alpha(0), ink.alpha(0.5)])))
        \\append(s, fill(box, gradient.linear((60pt,0pt), (20pt,0pt), [ink.alpha(0.5), ink.alpha(0)])))
        \\result := flatten_transparency(s)
    );
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);
    try t.expect(runtime.diagnostics.contains(.flatten_gradient_approximation));
    try t.expect(!runtime.diagnostics.contains(.flatten_mesh_approximation));
    const result = machine.getGlobal("result").?;
    var svg = try runtime.render(result, .svg);
    defer svg.deinit();
    try t.expect(std.mem.find(u8, svg.bytes(), "linearGradient") != null);
    try t.expect(std.mem.find(u8, svg.bytes(), "<image") == null);
    var pdf = try runtime.render(result, .pdf);
    defer pdf.deinit();
    try t.expect(std.mem.startsWith(u8, pdf.bytes(), "%PDF-"));
}
