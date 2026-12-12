//! Animation targets, per-picture timelines, mixfix blocks and staged SMIL triggers.
const std = @import("std");
const t = std.testing;
const huak = @import("huak");
const typst = @import("libtypst");
const l = huak.language;
const options = @import("test_options");
const scene = @import("../support/scene.zig");
const harness = @import("harness.zig");
const execute = harness.execute;
const compile = harness.compile;

test "drawing returns typed instances and appended groups remain animation targets" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?l.compiler.Diagnostic = null;
        var program = try l.compiler.compile(t.allocator,
            \\import paint.*;import animating.*;import assertions.assert
            \\fn mark(dst:object, x:number) -> object
            \\    result := fill(circle((x,20),3))
            \\    drawing dst do
            \\        +result
            \\    end
            \\    return result
            \\end
            \\pic:=picture(100,80)
            \\curve:=circle((20,20),5)
            \\first:object:=object.append(pic, object.draw(curve))
            \\second:=object.append(pic, object.draw(curve))
            \\assert(first!=second)
            \\saved:=[first,second]
            \\group:=picture()
            \\object.append(pic, group)
            \\object.append(group, object.filldraw(curve, rgb(1,0,0), pen(rgb(0,0,0),1)))
            \\text_object:=object.append(group, object.label(typ[Native text], (10,30)))
            \\component:=picture()
            \\child:=mark(component,10)
            \\mark(component,30)
            \\left:=pic.append(copy(component))
            \\right:=pic.append(copy(component), translate((30,0)))
            \\assert(left!=right and left!=child)
            \\empty:=pic.append(copy(picture()))
            \\assert(str(first)=="<object>")
            \\assert(saved[0]==first and saved[1]==second)
            \\animating pic do
            \\    together pic do
            \\        +animate saved[0] opacity keys [[0,0],[1,1]] over 2
            \\        +animate group translate to (10,0) over 2
            \\        +animate left opacity keys [[0,1],[1,0]] over 2
            \\        +animate right opacity keys [[0,0],[1,1]] over 2
            \\        +animate empty opacity keys [[0,0],[1,1]] over 2
            \\    end
            \\end
        , "object-handles.huak", .{ .optimize = optimize, .source_parser = .init(&library) }, &diagnostic);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try execute(&machine);
        const pic = machine.getGlobal("pic").?;
        const owner = scene.owner(pic);
        const left = machine.getGlobal("left").?.object;
        const right = machine.getGlobal("right").?.object;
        const left_owner: *const l.Runtime.SceneOwner = @ptrCast(@alignCast(left.owner));
        const right_owner: *const l.Runtime.SceneOwner = @ptrCast(@alignCast(right.owner));
        try t.expect(left_owner != right_owner);
        try t.expect((try left_owner.scene.getNode(left.index)).* == .picture);
        try t.expect(!left_owner.scene.contains(left.index, right_owner.scene.object(right.index)));
        var selected = try owner.view(t.allocator, 0);
        defer selected.deinit();
        try t.expectEqual(@as(usize, 5), selected.tracks.items.len);
        var svg = try runtime.render(pic, .svg);
        defer svg.deinit();
        // Each of the five targets plays its track; equal keys share keyframes.
        try t.expectEqual(@as(usize, 5), std.mem.count(u8, svg.bytes(), " class=\"huak-a"));
        try t.expectEqual(@as(usize, 3), std.mem.count(u8, svg.bytes(), "@keyframes "));
    }
}

test "script animation uses one retained frame and continuous native object tracks" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import paint.{rgb, circle, fill, label, picture};import animating.*;pic:=picture(200,100)
        \\t:=typ[
        \\Move Ω
        \\]
        \\id:=object.append(pic, object.label(t, (10,30)))
        \\ball:=object.append(pic, object.fill(circle((20,20),5), rgb(0,0,1)))
        \\animating pic do
        \\    together pic do
        \\        +animate id translate keys [[0,(0,0)],[0.37,(50,20)],[1,(100,0)]] over 2.5
        \\        +animate ball fill to rgb(1,0,0) over 2.5
        \\        +animate ball opacity keys [[0,0.2],[1,1]] over 2.5
        \\    end
        \\end
    ;
    var program = try compile(&library, source);
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);
    try t.expectEqual(@as(usize, 1), runtime.frames.items.len);
    var svg = try runtime.render(machine.getGlobal("pic").?, .svg);
    defer svg.deinit();
    try t.expect(std.mem.find(u8, svg.bytes(), "37%{transform:translate(50px,20px)}") != null);
    try t.expect(std.mem.find(u8, svg.bytes(), "2.5s linear both") != null);
    try t.expect(std.mem.find(u8, svg.bytes(), "100%{fill:rgb(255,0,0)}") != null);
    try t.expect(std.mem.find(u8, svg.bytes(), "0%{opacity:0.2}") != null);
    try t.expectError(error.AnimationRequiresSvg, runtime.render(machine.getGlobal("pic").?, .pdf));
    // Encoding the same immutable scene again doesn't evaluate text again.
    var again = try runtime.render(machine.getGlobal("pic").?, .svg);
    defer again.deinit();
    try t.expectEqualSlices(u8, svg.bytes(), again.bytes());
    try t.expectEqual(@as(usize, 1), runtime.frames.items.len);
}

test "animation and group state belong to each explicit picture" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try compile(&library,
        \\import paint.{rgb, pen, translate, rectangle, circle, fill, filldraw, picture, append};import animating.*;animated:=picture(80,40); static:=picture(100,50)
        \\id:=object.append(animated, object.fill(circle((10,10),2), rgb(1,0,0)))
        \\group:=picture()
        \\object.transform(group, translate((10,5)))
        \\object.clip(group, rectangle((0,0),20,20))
        \\object.append(static, group)
        \\object.append(group, object.filldraw(rectangle((1,1),5,5), rgb(0,0,1), pen(rgb(0,0,0),1)))
        \\static.append(copy(animated))
        \\animating animated do +animate(id,"opacity",[[0,0],[1,1]],1.25,repeat:true) end
    );
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);
    var animated = try runtime.render(machine.getGlobal("animated").?, .svg);
    defer animated.deinit();
    var static = try runtime.render(machine.getGlobal("static").?, .svg);
    defer static.deinit();
    var pdf = try runtime.render(machine.getGlobal("static").?, .pdf);
    defer pdf.deinit();
    try t.expect(std.mem.find(u8, animated.bytes(), "@keyframes ") != null);
    try t.expect(std.mem.find(u8, animated.bytes(), " 1.25s ") != null);
    try t.expect(std.mem.find(u8, static.bytes(), "<style>") == null);
    try t.expect(std.mem.startsWith(u8, pdf.bytes(), "%PDF-"));
}

test "animating block with mixfix, together, eased and triggers emits staged SMIL anchors" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import paint.*
        \\import animating.*
        \\blue := rgb(0.16, 0.38, 0.75)
        \\red  := rgb(0.85, 0.20, 0.35)
        \\gray := rgb(0.55, 0.58, 0.65)
        \\p0 := (30mm, 30mm) ~~ (90mm, 45mm) ~~ (150mm, 30mm)
        \\p1 := (30mm, 30mm) ~~ (90mm, 85mm) ~~ (150mm, 30mm)
        \\p2 := (30mm, 30mm) ~~ (90mm, 15mm) ~~ (150mm, 75mm)
        \\pic := picture(180mm, 110mm)
        \\axes  := draw((20mm, 20mm) -- (165mm, 20mm), pen(gray, 0.8pt))
        \\curve := draw(p0, pen(blue, 1.6pt))
        \\ball  := circle((30mm, 30mm), 3.5mm) filled blue
        \\eq    := typ[$y = f(x, t)$] at (110mm, 92mm)
        \\drawing pic do
        \\    +axes; +curve; +ball; +eq
        \\end
        \\animating pic do
        \\    +animate axes opacity from 0 to 1 over 0.4
        \\    trigger()
        \\    together pic do
        \\        +animate ball  translate to (120mm, 0mm) over 0.8 eased ease_out
        \\        +animate ball  fill to red over 0.8 eased ease_out
        \\        +animate curve path to p1 over 0.8 eased ease_out
        \\    end
        \\    trigger()
        \\    together pic do
        \\        +animate ball  translate to (120mm, 45mm) over 0.7 eased ease_in_out
        \\        +animate curve path to p2 over 0.7 eased ease_in_out
        \\    end
        \\    +animate eq opacity from 0 to 1 over 0.4 eased ease_out
        \\end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?l.compiler.Diagnostic = null;
        var program = try l.compiler.compile(t.allocator, source, "staged-slide.huak", .{ .optimize = optimize, .source_parser = .init(&library) }, &diagnostic);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try execute(&machine);
        var svg = try runtime.render(machine.getGlobal("pic").?, .svg);
        defer svg.deinit();
        const bytes = svg.bytes();
        // Zero JS in SVG, two ordered W3C SMIL trigger anchors (implicit indefinite dur), no duplicate IDs.
        try t.expect(std.mem.find(u8, bytes, "<script") == null);
        try t.expect(std.mem.find(u8, bytes, "0.001s") == null);
        try t.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "begin=\"indefinite\"/>"));
        const needle = "<set id=\"";
        const s1_start = (std.mem.find(u8, bytes, needle) orelse return error.TestUnexpectedResult) + needle.len;
        const s1_end = std.mem.findScalarPos(u8, bytes, s1_start, '"').?;
        const s1 = bytes[s1_start..s1_end];
        const s2_start = (std.mem.findPos(u8, bytes, s1_end, needle) orelse return error.TestUnexpectedResult) + needle.len;
        const s2_end = std.mem.findScalarPos(u8, bytes, s2_start, '"').?;
        const s2 = bytes[s2_start..s2_end];
        var buf: [256]u8 = undefined;
        // Stage 1 parallel tracks sync to s1.begin with ease_out keySplines.
        try t.expect(std.mem.find(u8, bytes, try std.mem.print(&buf, "dur=\"0.8s\" begin=\"{s}.begin\" fill=\"freeze\" calcMode=\"spline\" keyTimes=\"0;1\" keySplines=\"0 0 0.58 1\"/>", .{s1})) != null);
        // Stage 2 parallel tracks sync to s2.begin and eq fades in sequentially at s2.begin+0.7s.
        try t.expect(std.mem.find(u8, bytes, try std.mem.print(&buf, "dur=\"0.7s\" begin=\"{s}.begin\" fill=\"freeze\" calcMode=\"spline\" keyTimes=\"0;1\" keySplines=\"0.42 0 0.58 1\"/>", .{s2})) != null);
        try t.expect(std.mem.find(u8, bytes, try std.mem.print(&buf, "<g opacity=\"0\"><animate attributeName=\"opacity\" values=\"0;1\" dur=\"0.4s\" begin=\"{s}.begin+0.7s\" fill=\"freeze\" calcMode=\"spline\" keyTimes=\"0;1\" keySplines=\"0 0 0.58 1\"/>", .{s2})) != null);
        // Stage 0 axes fades in automatically (no trigger dependency) using CSS.
        try t.expect(std.mem.find(u8, bytes, "0%{opacity:0}100%{opacity:1}") != null);
        try t.expect(std.mem.find(u8, bytes, "0.4s linear both") != null);
        // Single-track opaque color change elides constant fill-opacity animation.
        try t.expect(std.mem.find(u8, bytes, "attributeName=\"fill-opacity\"") == null);
    }
}

test "triggered instant set preserves initial state and switches cross-topology paths" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try compile(&library,
        \\import paint.*;import animating.*
        \\pic := picture(100, 100)
        \\dot := circle((50, 50), 10) filled rgb(0, 0, 1)
        \\tri := (10, 10) -- (40, 10) -- (25, 35) -- cycle
        \\drawing pic do +dot end
        \\animating pic do
        \\    trigger()
        \\    +set dot opacity 0
        \\    +set dot path tri
        \\end
    );
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try execute(&machine);
    var svg = try runtime.render(machine.getGlobal("pic").?, .svg);
    defer svg.deinit();
    const bytes = svg.bytes();
    const needle = "<set id=\"";
    const s1_start = (std.mem.find(u8, bytes, needle) orelse return error.TestUnexpectedResult) + needle.len;
    const s1_end = std.mem.findScalarPos(u8, bytes, s1_start, '"').?;
    const s1 = bytes[s1_start..s1_end];
    var buf: [256]u8 = undefined;
    try t.expect(std.mem.find(u8, bytes, try std.mem.print(&buf, "<g opacity=\"1\"><set attributeName=\"opacity\" to=\"0\" begin=\"{s}.begin\"/>", .{s1})) != null);
    try t.expect(std.mem.find(u8, bytes, try std.mem.print(&buf, "<set attributeName=\"d\" to=\"M 10 10 L 40 10 L 25 35 Z \" begin=\"{s}.begin\"/>", .{s1})) != null);

    // Delayed stage-0 cross-topology path set switches cleanly in snapshots and CSS.
    var delayed = try compile(&library,
        \\import paint.*;import animating.*
        \\pic := picture(100, 100)
        \\dot := circle((50, 50), 10) filled rgb(0, 0, 1)
        \\tri := (10, 10) -- (40, 10) -- (25, 35) -- cycle
        \\drawing pic do +dot end
        \\animating pic do
        \\    +animate dot opacity to 0.5 over 1
        \\    +set dot path tri
        \\end
        \\before := snapshot(pic, 0.5)
        \\after := snapshot(pic, 1)
        \\expected_before := picture(100, 100)
        \\drawing expected_before do +circle((50, 50), 10) filled rgb(0, 0, 1, 0.75) end
        \\expected_after := picture(100, 100)
        \\drawing expected_after do +tri filled rgb(0, 0, 1, 0.5) end
    );
    defer delayed.deinit();
    var delayed_rt = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer delayed_rt.deinit();
    var delayed_vm = try l.Machine.init(t.allocator, &delayed, delayed_rt.host(), .{});
    defer delayed_vm.deinit();
    try execute(&delayed_vm);
    var delayed_svg = try delayed_rt.render(delayed_vm.getGlobal("pic").?, .svg);
    defer delayed_svg.deinit();
    try t.expect(std.mem.find(u8, delayed_svg.bytes(), "0%,100%{d:path(\"M 10 10 L 40 10 L 25 35 Z \")}") != null);
    try t.expect(std.mem.find(u8, delayed_svg.bytes(), "0s linear forwards") != null);
    var before_svg = try delayed_rt.render(delayed_vm.getGlobal("before").?, .svg);
    defer before_svg.deinit();
    var expected_before = try delayed_rt.render(delayed_vm.getGlobal("expected_before").?, .svg);
    defer expected_before.deinit();
    try t.expectEqualSlices(u8, expected_before.bytes(), before_svg.bytes());
    var after_svg = try delayed_rt.render(delayed_vm.getGlobal("after").?, .svg);
    defer after_svg.deinit();
    var expected_after = try delayed_rt.render(delayed_vm.getGlobal("expected_after").?, .svg);
    defer expected_after.deinit();
    try t.expectEqualSlices(u8, expected_after.bytes(), after_svg.bytes());
}

test "trigger inside together fails explicitly" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try compile(&library,
        \\import paint.*;import animating.*
        \\pic := picture(100, 100)
        \\animating pic do
        \\    together pic do
        \\        trigger()
        \\    end
        \\end
    );
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
    try t.expect(std.mem.find(u8, machine.failure.?.text(), "TriggerInsideTogether") != null);
}

test "zero-duration set rejects invalid timing, easing, ranges, keys and omitted duration" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const preamble =
        \\import paint.*;import animating.*
        \\pic := picture(100, 100)
        \\dot := circle((50, 50), 10) filled rgb(0, 0, 1)
        \\drawing pic do +dot end
        \\
    ;
    const cases = [_]struct { tail: []const u8, err: []const u8 }{
        .{ .tail = "animating pic do +set dot opacity 0 end", .err = "InvalidTiming" },
        .{ .tail = "animating pic do trigger(); +animate dot translate to (10, 0) over 0 end", .err = "InvalidTiming" },
        .{ .tail = "animating pic do trigger(); +motion dot along path((0, 0), (10, 0)) over 0 end", .err = "InvalidTiming" },
        .{ .tail = "animating pic do trigger(); +set dot opacity [[0, 1], [1, 0]] end", .err = "InvalidArguments" },
        .{ .tail = "animating pic do trigger(); +animate dot opacity from 1 to 0 over 0 end", .err = "InvalidArguments" },
        .{ .tail = "animating pic do trigger(); +(set dot opacity 0) eased ease_in end", .err = "InvalidEasing" },
        .{ .tail = "animating pic do trigger(); +animate(dot, \"opacity\", 0, 0, easing: \"discrete\") end", .err = "InvalidEasing" },
    };
    for (cases) |case| {
        const source = try std.mem.concat(t.allocator, u8, &.{ preamble, case.tail });
        defer t.allocator.free(source);
        var program = try compile(&library, source);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try t.expect(std.mem.find(u8, machine.failure.?.text(), case.err) != null);
    }
    var diagnostic: ?l.compiler.Diagnostic = null;
    try t.expectError(error.LanguageError, l.compiler.compile(t.allocator, preamble ++ "c := animate(dot, \"opacity\", 0)", "missing-duration.huak", .{ .source_parser = .init(&library) }, &diagnostic));
    try t.expect(diagnostic != null);
}
