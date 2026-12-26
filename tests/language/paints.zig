//! Paints: colors and gradients for fills and strokes, built and checked in the gradient namespace and read back from pens and objects.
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

test "one gradient paints a fill and a stroke and reads back from pens and objects" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?l.compiler.Diagnostic = null;
        var program = l.compiler.compile(t.allocator,
            \\import paint.*;import pen.pencircle;import assertions.assert
            \\ramp:=gradient.linear((0pt,0pt),(40pt,0pt),[rgb(1,0,0),rgb(0,0,1)])
            \\glow:=gradient.radial((20pt,20pt),20pt,[rgb(1,1,1),rgb(0,0,0)],offsets:[0,1])
            \\shaft:=object.draw((0pt,0pt)--(30pt,0pt),pen(ramp,2pt))
            \\head:=object.fill((30pt,-4pt)--(40pt,0pt)--(30pt,4pt)--cycle,ramp)
            \\ring:=object.draw(geometry.circle((20pt,20pt),10pt),pencircle(3pt,glow))
            \\read:gradient:=pen(ramp,2pt).paint
            \\solid:color:=pen(rgb(0,0.5,0)).paint
            \\assert(solid.g==0.5)
            \\filled:gradient:=head.fill
            \\stroked:gradient:=object.draw((0pt,0pt)--(1pt,0pt),pen(filled)).pen.paint
            \\export plate:=picture(60pt,50pt)
            \\object.append(plate,shaft); object.append(plate,head); object.append(plate,ring)
        , "paints.huak", .{ .source_parser = .init(&library), .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |detail| std.debug.print("compiler: {s}\n", .{detail.text()});
            return err;
        };
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try execute(&machine);
        // The shaft's stroke and the head's fill share the ramp's line and
        // colors, so the colors meet at the joint.
        const shaft = (try scene.pathStyle(machine.getGlobal("shaft").?)).gradientFor(.stroke).?;
        const head = (try scene.pathStyle(machine.getGlobal("head").?)).gradientFor(.fill).?;
        try t.expectEqualDeep(shaft.linear, head.linear);
        try t.expectEqual(@as(f64, 40), shaft.linear.end.x);
        const ring = (try scene.pathStyle(machine.getGlobal("ring").?)).gradientFor(.stroke).?;
        try t.expectEqual(@as(f64, 40), ring.radial.end.x);
        var svg = try runtime.render(machine.getGlobal("plate").?, .svg);
        defer svg.deinit();
        try t.expect(std.mem.count(u8, svg.bytes(), "<linearGradient") >= 2);
        try t.expect(std.mem.find(u8, svg.bytes(), "<radialGradient") != null);
    }
}

test "path gradient preserves source time through DSL mapping, dash cuts and export" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import paint.*
        \\import transform.mapped
        \\fn stretch(p:vec2) -> vec2 return (2*p.x, p.y) end
        \\colors := [rgb(1,0,0), rgb(0,1,0), rgb(0,0,1)]
        \\levels := [4,12,36]
        \\ink := gradient.source(colors, from:[0,1], to:[4,36], levels:levels)
        \\colors[0] = rgb(1,1,1)
        \\levels[1] = 30
        \\p := pen(ink, 2pt, dash:[5pt,3pt])
        \\line := (0pt,6pt)--(32pt,6pt)
        \\wave := mapped(draw(line,p), stretch, max_step:1pt)
        \\arc := mapped(draw(line,pen(gradient.arclength(colors),2pt)), stretch, max_step:1pt)
        \\plain := mapped(draw(line), stretch, max_step:1pt)
        \\export pic := picture(64pt,12pt)
        \\append(pic,wave)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compileModulesOptimized(&library, source, &.{}, optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try execute(&machine);
        for ([_][]const u8{ "plain", "arc", "wave" }, 0..) |name, i| {
            var view = try scene.view(machine.getGlobal(name).?);
            defer view.deinit();
            try t.expectEqual(1, scene.count(&view, .path));
            for (view.picture.commands.items) |command| {
                if (command != .path) continue;
                const input = try view.picture.geometry().sourceView(t.allocator, command.path.path);
                try t.expect(input.path.segments.len > 2);
                const pen = &command.path.style.pen.?;
                if (i < 2) {
                    try t.expect(input.spans == null);
                    if (i == 1) try t.expectEqual(.path, pen.paint.pathGradient().?.coordinate.arc_length);
                    continue;
                }
                const spans = input.spans.?;
                try t.expectEqual(1.0, spans[spans.len - 1].end);
                var workspace = std.heap.ArenaAllocator.init(t.allocator);
                defer workspace.deinit();
                const bound = (try huak.core.pen.resolvePaint(&workspace, input, pen, .{})).?;
                const mesh = bound.style.gradientFor(.fill).?.color_patches;
                // The mapped line is 64 pt long. f = 4 + 32u reaches green
                // at x = 16 pt, even after the gaps skip part of the scale.
                var green = false;
                var after_gap = false;
                for (mesh.points, mesh.colors) |*net, corners| {
                    const x = net[0].x;
                    const red = @max(0, 1 - x / 16);
                    const blue = @max(0, (x - 16) / 48);
                    try t.expectApproxEqAbs(red, corners[0].r, 1e-10);
                    try t.expectApproxEqAbs(blue, corners[0].b, 1e-10);
                    try t.expectApproxEqAbs(1 - red - blue, corners[0].g, 1e-10);
                    green = green or @abs(x - 16) < 1e-10;
                    after_gap = after_gap or x > 48;
                }
                try t.expect(green and after_gap);
            }
        }
        const pic = machine.getGlobal("pic").?;
        var svg = try runtime.render(pic, .svg);
        defer svg.deinit();
        try t.expect(std.mem.find(u8, svg.bytes(), "<image") != null);
        var pdf = try runtime.render(pic, .pdf);
        defer pdf.deinit();
        try t.expect(std.mem.find(u8, pdf.bytes(), "/ShadingType 7") != null);
    }
}

test "source gradient evaluates a color function on its declared domain before tracing the stroke" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import paint.*
        \\import transform.mapped
        \\fn ink(t:float) -> color
        \\    u := (3-t)/4
        \\    return color.rgb(0.75-0.5*u,0.25+u*u/2,0.25+0.5*u)
        \\end
        \\fn stretch(p:vec2) -> vec2 return (2*p.x,p.y) end
        \\g := gradient.source(ink, domain:[-1,3], tolerance:0.0001)
        \\p := pen(g, 2pt, dash:[5pt,3pt])
        \\ts := [3,2,-1]
        \\line := draw(path([(0pt,6pt),(8pt,6pt),(32pt,6pt)]),p,parameters:ts)
        \\ts[1] = 100
        \\traced := mapped(line,stretch,max_step:1pt)
        \\remapped := gradient.source(ink,from:[0,1],to:[3,-1],tolerance:0.0001)
        \\arc := gradient.arclength(ink)
        \\direct := color.sample(g,2)
        \\indirect := color.sample(remapped,0.25)
        \\flag := p.uses_source and not pen(arc).uses_source
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compileModulesOptimized(&library, source, &.{}, optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try execute(&machine);
        const direct = runtime.colors.items[machine.getGlobal("direct").?.handle.index];
        const indirect = runtime.colors.items[machine.getGlobal("indirect").?.handle.index];
        try t.expectEqual(direct, indirect);
        try t.expectApproxEqAbs(0.625, direct.r, 1e-12);
        try t.expectApproxEqAbs(0.28125, direct.g, 0.0001);
        try t.expect(machine.getGlobal("flag").?.boolean);
        var view = try scene.view(machine.getGlobal("traced").?);
        defer view.deinit();
        try t.expectEqual(1, scene.count(&view, .path));
        for (view.picture.commands.items) |command| {
            if (command != .path) continue;
            const input = try view.picture.geometry().sourceView(t.allocator, command.path.path);
            try t.expect(input.spans.?.len > 3);
            for (input.spans.?, 0..) |span, i| {
                const x = input.path.segments.endPoint(i).?.x;
                try t.expectApproxEqAbs(3 - x / 16, span.end, 1e-12);
            }
            var workspace = std.heap.ArenaAllocator.init(t.allocator);
            defer workspace.deinit();
            const bound = (try huak.core.pen.resolvePaint(&workspace, input, &command.path.style.pen.?, .{})).?;
            const mesh = bound.style.gradientFor(.fill).?.color_patches;
            try t.expect(mesh.points.len > 8);
            for (mesh.points, mesh.colors) |*net, corners| {
                const u = net[0].x / 64;
                try t.expectApproxEqAbs(0.75 - 0.5 * u, corners[0].r, 1e-10);
                try t.expectApproxEqAbs(0.25 + u * u / 2, corners[0].g, 0.0001);
                try t.expectApproxEqAbs(0.25 + 0.5 * u, corners[0].b, 1e-10);
            }
        }
    }
}

test "gradients are checked where they are built and where a paint is used" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const failures = [_]struct { []const u8, []const u8 }{
        .{ "gradient.linear((0,0),(0,0),[color.rgb(1,0,0),color.rgb(0,0,1)])", "InvalidStyle" },
        .{ "gradient.linear((0,0),(1,0),[color.rgb(1,0,0)])", "InvalidStyle" },
        .{ "gradient.linear((0,0),(1,0),[color.rgb(1,0,0),color.rgb(0,0,1)],offsets:[0,0.5])", "InvalidStyle" },
        .{ "gradient.radial((0,0),0pt,[color.rgb(1,0,0),color.rgb(0,0,1)])", "InvalidRadius" },
        .{ "gradient.linear((0,0),(1,0),[color.rgb(1,0,0),color.rgb(0,0,1)],space:\"oklab\",offsets:[0,0.5])", "InvalidStyle" },
        .{ "gradient.linear((0,0),(1,0),[color.rgb(1,0,0),color.rgb(0,0,1)],tolerance:0)", "InvalidTolerance" },
        .{ "fn f(t:float)->color return color.rgb(t,0,0) end\ngradient.linear((0,0),(1,0),f,offsets:[0,1])", "InvalidStyle" },
        .{ "fn f(t:float)->color return color.rgb(t,0,0) end\ngradient.radial((0,0),1pt,f,space:\"rgb\")", "InvalidStyle" },
        .{ "fn f(t:float)->color v:=math.sin(12.566370614359172*t); return color.rgb(v*v,0,0) end\ngradient.linear((0,0),(1,0),f)", "Uncertified" },
        .{ "gradient.arclength([])", "InvalidStyle" },
        .{ "fn f(t:float)->color v:=math.sin(12.566370614359172*t); return color.rgb(v*v,0,0) end\ngradient.source(f)", "Uncertified" },
        .{ "object.draw(path([(0,0),(1,0)]),parameters:[1])", "InvalidParameterCount" },
        .{ "gradient.source([color.rgb(1,0,0)],domain:[0,1])", "InvalidGradientDomain" },
        .{ "fn f(t:float)->color return color.rgb(t,0,0) end\ngradient.source(f,space:\"oklab\")", "InvalidStyle" },
        .{ "fn f(t:float)->color return color.rgb(t,0,0) end\ngradient.source(f,from:[0,1],to:[0,1],domain:[0,1])", "InvalidGradientDomain" },
        .{ "gradient.arclength([color.rgb(1,0,0)],scope:\"segment\")", "InvalidGradientScope" },
        .{ "gradient.source([color.rgb(1,0,0)],space:\"lab\")", "InvalidColorSpace" },
        .{ "gradient.source([color.rgb(1,0,0)],levels:[])", "InvalidStyle" },
        .{ "gradient.source([color.rgb(1,0,0),color.rgb(0,0,1)],levels:[1,0])", "InvalidStyle" },
        .{ "gradient.source([color.rgb(1,0,0)],from:[0,1])", "InvalidGradientDomain" },
        .{ "gradient.source([color.rgb(1,0,0)],to:[4,36])", "InvalidGradientDomain" },
        .{ "gradient.source([color.rgb(1,0,0)],from:[1],to:[4,36])", "InvalidGradientDomain" },
        .{ "gradient.source([color.rgb(1,0,0)],from:[1,1],to:[4,36])", "InvalidParameter" },
        .{ "object.fill(geometry.circle((0,0),1),gradient.source([color.rgb(1,0,0)]))", "PathGradientRequiresStroke" },
        .{ "object(geometry.circle((0,0),1),fill:gradient.arclength([color.rgb(1,0,0)]))", "PathGradientRequiresStroke" },
        .{ "pen(gradient.source([color.rgb(1,0,0),color.rgb(0,0,1)]),motion:[[\"scale\",[[0,1],[1,2]]]])", "InvalidPen" },
        .{ "gradient.fan((0,0),[(1,0),(0,1)],[0,1,2],[color.rgb(1,0,0),color.rgb(0,0,1)],[0,1],0.01)", "InvalidStyle" },
        .{ "gradient.patches([(0,0)],[0],[color.rgb(1,0,0)],[0],0.01)", "InvalidStyle" },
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
}

test "a paint parameter takes a color or a gradient and names both" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "object.fill(geometry.circle((0,0),1),3)", "expected color | gradient, found int" },
        .{ "pen(geometry.circle((0,0),1))", "expected color | gradient, found path" },
        .{ "gradient.linear((0,0),(1,0),1)", "expected list | function, found int" },
        .{ "gradient.arclength(color.rgb(1,0,0))", "expected list | function, found color" },
        .{ "gradient.arclength([],from:[0,1])", "unknown argument 'from' for 'arclength'" },
        .{ "gradient.source([],scope:\"path\")", "unknown argument 'scope' for 'source'" },
        // A parameter that takes only a color refuses a gradient.
        .{ "object.flatten_transparency(picture(),paper:gradient.linear((0,0),(1,0),[color.rgb(1,1,1),color.rgb(0,0,0)]))", "expected color, found gradient" },
    }) |case| {
        var diagnostic: ?l.compiler.Diagnostic = null;
        try t.expectError(error.LanguageError, l.compiler.compile(t.allocator, case[0], "invalid-paint.huak", .{}, &diagnostic));
        try t.expectEqualStrings(case[1], diagnostic.?.text());
    }
}
