//! End-to-end integration tests of list comprehensions with geometry, drawing blocks,
//! and native Typst blocks/modules (including commas and verified captured values).
const std = @import("std");
const t = std.testing;
const huak = @import("huak");
const typst = @import("libtypst");
const options = @import("test_options");
const harness = @import("harness.zig");
const l = huak.language;
const compileModulesOptimized = harness.compileModulesOptimized;
const execute = harness.execute;

test "list comprehensions work with geometry paths, drawing blocks, and verified Typst reads" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import math.{cos, sin}
        \\import paint.*
        \\r := 20mm
        \\points := [
        \\    (r * cos(t), r * sin(t))
        \\    for t in 0deg:90deg:270deg
        \\]
        \\ring := geometry.smooth(points, closed: true)
        \\expected_i := [1, 1, 2]
        \\expected_j := [1, 2, 2]
        \\k := 0
        \\// Verify exact captured loop variables inside both typ[...] (with commas) and typ.module[...].
        \\mods := [typ.module[#let tag = str(huak.i) + "," + str(huak.j)] for i in 1:2 for j in 1:2 if i <= j]
        \\labels := [
        \\    block
        \\        idx := k
        \\        k = k + 1
        \\        want_i := expected_i[idx]
        \\        want_j := expected_j[idx]
        \\        mod := mods[idx]
        \\        return typ[
        \\            #assert.eq(huak.i, huak.want_i)
        \\            #assert.eq(huak.j, huak.want_j)
        \\            #assert.eq(huak.mod.tag, str(huak.want_i) + "," + str(huak.want_j))
        \\            Item, #huak.i/#huak.j
        \\        ]
        \\    end
        \\    for i in 1:2
        \\    for j in 1:2
        \\    if i <= j
        \\]
        \\pic := drawing picture(120mm, 80mm) do
        \\    +draw ring
        \\    for idx in 0:len(labels) - 1 do
        \\        +label(labels[idx], (idx * 25mm, 10mm))
        \\    end
        \\end
        \\label_count := len(labels)
        \\point_count := len(points)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try compileModulesOptimized(&library, source, &.{}, optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try execute(&machine);
        try t.expectEqual(@as(i64, 3), machine.getGlobal("label_count").?.int);
        try t.expectEqual(@as(i64, 4), machine.getGlobal("point_count").?.int);
    }
}
