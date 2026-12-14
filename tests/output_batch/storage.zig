//! Exercise page sharing, rollover and isolation through the public language.
const std = @import("std");
const t = std.testing;
const huak = @import("huak");
const typst = @import("libtypst");
const options = @import("test_options");
const language = huak.language;
const Path = huak.core.Path;

test "object storage rolls over before growth and isolates oversized geometry" {
    const page_bytes = 64 * 1024;
    const points_per_page = comptime page_bytes / Path.Segments.bytesFor(1, Path.Tag.line.scalarCount());
    const prefix = points_per_page * 3 / 4;
    // Two short paths fit together. A partly full page must roll over for
    // the smooth path and its knot records. The last polyline alone exceeds
    // a page, even before any style or node storage is charged.
    const source = std.fmt.comptimePrint(
        \\points := []
        \\for i in 1:{d} do points += (i,0) end
        \\plain := object.draw(path(points))
        \\curve := geometry.circle((0,0), 5)
        \\neighbor := object.fill(curve)
        \\knots := []
        \\for i in 0:256 do knots += (i,i%7) end
        \\framed := object.draw(geometry.smooth(knots))
        \\for i in 1:500 do item := object.fill(curve) end
        \\for i in {d}:{d} do points += (i,0) end
        \\large := object.draw(path(points))
        \\small := object.fill(curve)
    , .{ prefix, prefix + 1, points_per_page + 1 });
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var diagnostic: ?language.compiler.Diagnostic = null;
    var program = try language.compiler.compile(t.allocator, source, "storage-budget.huak", .{}, &diagnostic);
    defer program.deinit();
    var runtime = try language.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try language.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
    const plain = machine.getGlobal("plain").?.object.owner;
    const large = machine.getGlobal("large").?.object.owner;
    try t.expect(plain == machine.getGlobal("neighbor").?.object.owner);
    try t.expect(plain != machine.getGlobal("framed").?.object.owner);
    try t.expect(large != machine.getGlobal("small").?.object.owner);
    for (runtime.scene_values.items) |owner| {
        if (@as(*const anyopaque, owner) == large) {
            try t.expect(owner.scene.storage.segments.byteSize() > page_bytes);
            try t.expectEqual(@as(usize, 1), owner.scene.nodes.items.len);
        } else try t.expect(owner.scene.allocatedBytes() <= page_bytes);
    }
}
