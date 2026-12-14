//! Reusable exclusions retain their selection across calls and drawing blocks.
const std = @import("std");
const t = std.testing;
const typst = @import("libtypst");
const options = @import("test_options");
const l = @import("huak").language;
const scene = @import("../support/scene.zig");
const harness = @import("harness.zig");

test "eraser binds a snapshot of the handles, accepts a local brush and leaves siblings visible" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compile(&library,
            \\import paint.*
            \\import drawing.eraser as select
            \\import geometry.region_intersection
            \\import object.region
            \\import assertions.assert
            \\fn ink(item:object, x:length) -> bool
            \\    return len(region_intersection(region(item), rectangle((x, 4pt), 0.25pt, 0.25pt))) > 0
            \\end
            \\fn stripe(apply:function, x:length)
            \\    apply((x, 0pt) -- (x, 10pt))
            \\end
            \\page := picture(48pt, 10pt)
            \\band := fill(rectangle((0pt, 0pt), 48pt, 10pt))
            \\grid := copy(band)
            \\layer := drawing picture() do +copy(band) end
            \\selection := [band, layer]
            \\rub := eraser(page, selection, pen(rgb(0,0,0,0), 4pt))
            \\selection[0] = grid
            \\selection += [grid]
            \\drawing page do
            \\    +band
            \\    +grid
            \\    +layer
            \\    stripe(rub, 6pt)
            \\    rub((16pt, 0pt) -- (16pt, 10pt), brush:pen(rgb(0,0,0), 8pt))
            \\end
            \\stripe(rub, 26pt)
            \\for x in [6pt, 16pt, 26pt] do
            \\    assert(not ink(band,x) and not ink(layer,x) and ink(grid,x))
            \\end
            \\assert(ink(layer,9pt) and not ink(layer,19pt) and ink(layer,29pt))
            \\punch := select(page, [band])
            \\punch(circle((39pt,4pt), 2pt))
            \\assert(not ink(band,39pt) and ink(layer,39pt) and ink(grid,39pt))
            \\assert(page.children == [band, grid, layer])
        , optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try harness.execute(&machine);
    }
}

test "eraser checks placement at use and fails before changing any target" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_]bool{ false, true }) |optimize| {
        for ([_]struct { call: []const u8, message: []const u8 }{
            .{ .call = "rub:=eraser(page,[a,b]);append(picture(),b);rub(area)", .message = "direct children" },
            .{ .call = "rub:=eraser(page,[a,1]);rub(area)", .message = "drawing object" },
            .{ .call = "rub:=eraser(page,[a]);rub((0pt,0pt)--(3pt,3pt))", .message = "closed area" },
        }) |fixture| {
            const source = try t.allocator.print(
                \\import paint.*
                \\page:=picture()
                \\area:=rectangle((0pt,0pt),10pt,10pt)
                \\a:=append(page,fill(area))
                \\b:=append(page,copy(a))
                \\{s}
            , .{fixture.call});
            defer t.allocator.free(source);
            var program = try harness.compile(&library, source, optimize);
            defer program.deinit();
            var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
            defer runtime.deinit();
            var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
            defer machine.deinit();
            try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
            try t.expect(std.mem.find(u8, machine.failure.?.native_message, fixture.message) != null);
            try t.expect(scene.object(machine.getGlobal("a").?).exclusionRef() == null);
        }
    }
}
