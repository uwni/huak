//! Signed crossing declarations must drive both drawing and spatial queries.
const std = @import("std");
const t = std.testing;
const typst = @import("libtypst");
const options = @import("test_options");
const l = @import("huak").language;
const harness = @import("harness.zig");

test "lift honors defaults, one-sided declarations, units and native self-crossings" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compile(&library,
            \\import paint.*
            \\import weave.{lift, weave}
            \\import assertions.assert
            \\import geometry.bezier
            \\a := path((0pt, 5pt), (10pt, 5pt))
            \\b := path((5pt, 0pt), (5pt, 10pt))
            \\samples := [[0,0,0.5], [1,0,0.5]]
            \\d := lift([a,b], samples)
            \\assert(d[1].z - d[0].z == 1pt)
            \\r := lift([a,b], samples, crossings: [[1],[]], height: 4pt)
            \\assert(r[0].z == 2pt and r[1].z == -2pt)
            \\assert(r[0].x == 5pt and r[0].y == 5pt)
            \\curve := bezier((0pt,0pt),(-13pt,-16pt),(-26pt,-16pt),(9pt,0pt))
            \\s := lift([curve], [[0,0,0.75],[0,0,0.25]], crossings: [[1,-1]], height: 2pt)
            \\assert(s[0].x == s[1].x and s[0].y == s[1].y and s[1].z - s[0].z == 2pt)
            \\flat := lift([a], [[0,0,0], [0,0,1]])
            \\assert(flat[0].z == 0pt and flat[1].x == 10pt)
            \\p := pen(rgb(1,0,0), 1pt)
            \\woven := weave() do
            \\    +draw a with p crossings [1]
            \\    +draw b with p
            \\end
            \\assert(len(woven.children) == 2)
        , optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try harness.execute(&machine);
    }
}

test "lift closed native arcs follow signed visits on both contours" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try harness.compile(&library,
        \\import geometry.{circle, path_crossings}
        \\import weave.lift
        \\import assertions.assert
        \\import math.abs
        \\curves := [circle((40pt, 50pt), 25pt),circle((60pt, 50pt), 25pt)]
        \\rows := path_crossings(curves, tolerance: 0.001pt)
        \\assert(len(rows) == 2)
        \\points := [[0,0,0], [0,0,4]]
        \\for r in rows do
        \\    points += [[r[1],r[2],r[3]], [r[4],r[5],r[6]]]
        \\end
        \\s := lift(curves, points, crossings: [[1,-2], []], height: 1mm)
        \\assert(s[0] == s[1])
        \\assert(abs((s[2].z - s[3].z) / 1mm - 1) < 1e-10)
        \\assert(abs((s[5].z - s[4].z) / 1mm - 1) < 1e-10)
        \\assert(s == lift(curves, points, crossings: [[], [-1,2]], height: 1mm))
    , true);
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try harness.execute(&machine);
}

test "lift signed traversal and explicit pairs agree across pen lifts and unvisited paths" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try harness.compile(&library,
        \\import paint.*
        \\import geometry.{compound, path_crossings, lift_samples}
        \\import weave.lift
        \\import assertions.assert
        \\a := compound([path((-4pt,0pt),(4pt,0pt)), path((-4pt,6pt),(4pt,6pt))])
        \\b := path((8pt,4pt),(9pt,4pt))
        \\c := path((0pt,8pt),(0pt,-2pt))
        \\curves := [a,b,c]
        \\rows := path_crossings(curves, tolerance: 0.001pt)
        \\assert(len(rows) == 2)
        \\points := []
        \\for r in rows do
        \\    points += [[r[1],r[2],r[3]], [r[4],r[5],r[6]]]
        \\end
        \\pairs := [[points[0],points[1]],[points[3],points[2]]]
        \\expected := lift_samples(curves, pairs, points, 1pt, tolerance: 0.001pt)
        \\for declarations in [[[1,-2],[],[2,-1]], [[1,-2],[],[]], [[],[],[2,-1]]] do
        \\    s := lift(curves, points, crossings: declarations)
        \\    for i in 0:3 do assert(s[i].z == expected[i].z) end
        \\end
    , true);
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try harness.execute(&machine);
}

test "lift rejects contradictory orders, bad indices, wrong units and invalid distances" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_]struct { args: []const u8, error_text: []const u8 }{
        .{ .args = "[], crossings: [[1],[1]]", .error_text = "one over passage" },
        .{ .args = "[], crossings: [[]]", .error_text = "one crossing list" },
        .{ .args = "[], crossings: [[2],[]]", .error_text = "expected crossing" },
        .{ .args = "[], height: 0pt", .error_text = "height must be positive" },
        .{ .args = "[[-1,0,0]]", .error_text = "InvalidParameter" },
        .{ .args = "[[0,0,1pt]]", .error_text = "TypeMismatch" },
        .{ .args = "[[0,0,0], [0,0,2]]", .error_text = "InvalidParameter" },
    }) |fixture| {
        const source = try t.allocator.print(
            \\import weave.lift
            \\a := path((0pt, 5pt), (10pt, 5pt))
            \\b := path((5pt, 0pt), (5pt, 10pt))
            \\s := lift([a,b],{s})
        , .{fixture.args});
        defer t.allocator.free(source);
        var program = try harness.compile(&library, source, true);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
        const failure = machine.failure.?;
        if (std.mem.find(u8, failure.native_message, fixture.error_text) == null and std.mem.find(u8, failure.text(), fixture.error_text) == null) {
            std.debug.print("{s} got {s} {s}\n", .{ fixture.args, failure.text(), failure.native_message });
            return error.WrongDiagnostic;
        }
    }
}

test "visibility depth envelopes expose one vector mask per native source" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compile(&library,
            \\import paint.*
            \\import weave.{visible, weave}
            \\import assertions.assert
            \\import math.abs
            \\import geometry.signed_area
            \\a := path((-5pt,0pt),(5pt,0pt))
            \\b := path((0pt,-5pt),(0pt,5pt))
            \\p := pen(rgb(1,0,0), 2pt)
            \\v := visible([a,b], [p,p], crossings: [[1],[]])
            \\assert(len(v) == 2)
            \\assert(abs(abs(signed_area(v[0]))-20) < 1e-8)
            \\assert(abs(abs(signed_area(v[1]))-12) < 1e-8)
            \\strict := visible([a,b], [p,p], crossings: [[-1],[]], certified: true)
            \\assert(abs(abs(signed_area(strict[0]))-12) < 0.02)
            \\assert(abs(abs(signed_area(strict[1]))-20) < 0.02)
            \\r := visible([a,b], [p,p], crossings: [[-1],[]], grants: [[0,1]])
            \\assert(abs(abs(signed_area(r[0]))-16) < 1e-8)
            \\l := visible([a,b], [p,p], layers: true, grants: [])
            \\assert(abs(abs(signed_area(l[0]))-20) < 1e-8)
            \\assert(abs(abs(signed_area(l[1]))-20) < 1e-8)
            \\pic := weave(depth: true) do
            \\    +draw a with p crossings [1]
            \\    +draw b with p
            \\end
            \\assert(len(pic.children) == 2)
            \\native := weave(certified: true) do
            \\    +draw a with p crossings [-1]
            \\    +draw b with p
            \\end
            \\assert(len(native.children) == 2)
        , optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try harness.execute(&machine);
    }
}
