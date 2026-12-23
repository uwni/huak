//! A retained path keeps its geometry and source clock independently of
//! its paint. Only the consumer needs a spatially painted footprint.
const std = @import("std");
const t = std.testing;
const DisplayList = @import("../../../DisplayList.zig");
const Gradient = DisplayList.Gradient;
const Color = DisplayList.Color;
const Path = @import("../../../path/Path.zig");
const Scene = @import("../../../Scene.zig");
const pen = @import("../../../pen/root.zig");
const mapping = @import("../../../transform/map.zig");
const outlines = @import("../../../outline.zig");
const transparency = @import("../../../transparency.zig");
const reference = @import("../../transparency/testing.zig");

const clock: Gradient = .{ .path = .{ .coordinate = .source, .scale = .{ .colors = &.{ .black, .white } } } };
const brush: DisplayList.Pen = .{ .paint = .{ .gradient = &clock }, .width = 2 };
const wash: Gradient = .{ .linear = .{ .start = .zero, .end = .{ .x = 8, .y = 0 }, .colors = &.{ .white, .black } } };

test "path gradient validates independently and binds only to the stroke component" {
    try clock.validate();
    try DisplayList.validateStyle(&.{ .pen = brush });
    const a = t.allocator;
    var path = try Path.rectangle(a, .zero, 8, 4);
    defer path.deinit();
    var picture = DisplayList.init(a);
    defer picture.deinit();
    try t.expectError(error.PathGradientRequiresStroke, picture.fill(path, brush.paint, .{}));
    try t.expectEqual(0, picture.commands.items.len);
    try picture.filldraw(path, .{ .gradient = &wash }, brush, .translation(2, 1));
    const draw = picture.commands.items[0].path;
    try t.expect(draw.style.gradientFor(.fill).?.eql(&wash));
    try t.expect(draw.style.gradientFor(.stroke).?.eql(&clock));
    try t.expect(path.segments.eql(try picture.range(draw.path)));
    try t.expectEqual(0, draw.path.annotation);
    try t.expect(draw.style.pen.?.resolvesStroke());
    var scene = try Scene.init(a);
    defer scene.deinit();
    const id = try scene.addPath(0, &path, draw.style, .{});
    try t.expectError(error.PathGradientRequiresStroke, scene.setStyle(id, &.{ .fill = brush.paint }));
    try t.expect((try scene.getNode(id)).path.style.pen.?.paint.eql(&brush.paint));
    var moving = brush;
    moving.motion = &.{ .tracks = &.{.{ .kind = .path_frame, .first = 0, .len = 0 }}, .keys = &.{} };
    try t.expectError(error.InvalidPen, DisplayList.validateStyle(&.{ .pen = moving }));
}

test "path gradient pool owns the scale and distinguishes coordinates, space and precision" {
    const a = t.allocator;
    var path = try Path.rectangle(a, .zero, 8, 4);
    defer path.deinit();
    var picture = DisplayList.init(a);
    defer picture.deinit();
    var colors = [_]Color{ .black, .white };
    var levels = [_]f64{ 4, 36 };
    var ink: Gradient = .{ .path = .{
        .coordinate = .{ .mapped_source = .{ .from = .{ 0, 4 }, .to = .{ 4, 36 } } },
        .scale = .{ .colors = &colors, .positions = &levels },
    } };
    const p: DisplayList.Pen = .{ .paint = .{ .gradient = &ink } };
    try picture.draw(path, p, .{});
    const first = picture.commands.items[0].path.style;
    try picture.draw(path, p, .{});
    try t.expect(first == picture.commands.items[1].path.style);
    const saved = first.gradientFor(.stroke).?;
    try t.expect(saved != &ink and saved.eql(&ink));
    try t.expectEqual(saved.hash(123), ink.hash(123));
    try t.expectEqual(@sizeOf(@TypeOf(colors)) + @sizeOf(@TypeOf(levels)), saved.dataSize());
    const domain = ink.path.coordinate;
    ink.path.coordinate.mapped_source.to = .{ 36, 4 };
    try picture.draw(path, p, .{});
    ink.path.coordinate = domain;
    ink.path.space = .oklab;
    try picture.draw(path, p, .{});
    ink.path.space = .rgb;
    ink.path.color_tolerance *= 0.5;
    try picture.draw(path, p, .{});
    for (picture.commands.items[2..]) |cmd| try t.expect(cmd.path.style != first);
    colors[1] = .black;
    levels[1] = 50;
    try t.expectEqual(Color.white, saved.palette()[1]);
    try t.expectEqual(36, saved.path.scale.positions[1]);
}

fn tracedCopy(a: std.mem.Allocator) !void {
    var copy = owned: {
        var path = Path.init(a);
        defer path.deinit();
        try path.moveTo(.zero);
        try path.lineTo(.{ .x = 8, .y = 0 });
        var scene = try Scene.init(a);
        defer scene.deinit();
        var spans = [_]Path.Source.Span{
            .{ .contour = 0, .begin = 0, .end = 0 },
            .{ .contour = 0, .begin = 0, .end = 0.25 },
        };
        const input: Path.Source = .{ .path = path, .spans = &spans };
        const first = try scene.addSource(0, input, &.{ .pen = .{} }, .{});
        try scene.setStyle(first, &.{ .pen = brush });
        spans[1].end = 0.75;
        _ = try scene.addSource(0, input, &.{ .pen = brush }, .translation(0, 2));
        _ = try scene.addPath(0, &path, &.{ .pen = brush }, .translation(0, 4));
        var snap = try Scene.snapshots.snapshot(&scene, a, 0, null);
        defer snap.deinit();
        break :owned try snap.picture.copy(a);
    };
    defer copy.deinit();
    const commands = copy.commands.items[1..4];
    for (commands, [_]f64{ 0.25, 0.75, 1 }) |cmd, end| {
        try t.expect(commands[0].path.style == cmd.path.style);
        try t.expectEqual(commands[0].path.path.first, cmd.path.path.first);
        const input = try copy.geometry().sourceView(a, cmd.path.path);
        if (end == 1) try t.expect(input.spans == null);
        var workspace = std.heap.ArenaAllocator.init(a);
        defer workspace.deinit();
        const bound = (try pen.resolvePaint(&workspace, input, &cmd.path.style.pen.?, .{})).?;
        try t.expectEqual(end, bound.style.gradientFor(.fill).?.color_patches.colors[0][2].r);
    }
}

test "path gradient independent clocks on one shared centerline survive restyling and snapshot copy" {
    try t.checkAllAllocationFailures(t.allocator, tracedCopy, .{});
}

test "path gradient carries the original clock through picture mapping and editable outlines" {
    const a = t.allocator;
    var path = Path.init(a);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 8, .y = 0 });
    var picture = DisplayList.init(a);
    defer picture.deinit();
    try picture.draw(path, brush, .{});
    var length = clock;
    length.path.coordinate = .{ .arc_length = .path };
    try picture.draw(path, .{ .paint = .{ .gradient = &length } }, .{});
    try picture.draw(path, .{}, .{});
    const Warp = struct {
        pub fn point(_: @This(), p: Path.Point) !Path.Point {
            return .{ .x = p.x, .y = p.x * p.x / 8 };
        }
    };
    var warped = try mapping.picture(a, &picture, Warp{}, .{ .max_step = 1 });
    defer warped.deinit();
    var editable = try outlines.extract(a, .{ .picture = &warped }, null);
    defer editable.deinit();
    for (editable.commands.items, 0..) |cmd, i| {
        const input = try editable.geometry().sourceView(a, cmd.path.path);
        try t.expect(input.path.segments.len > 2);
        if (i > 0) {
            try t.expect(input.spans == null);
            continue;
        }
        for (input.spans.?[1..], 1..) |span, j| {
            try t.expectApproxEqAbs(input.path.segments.get(j).cubic.end.x / 8, span.end, 1e-12);
        }
    }
}

test "path gradient composites on its footprint over the independent fill" {
    const a = t.allocator;
    var path = try Path.rectangle(a, .zero, 8, 4);
    defer path.deinit();
    var stroke = clock;
    stroke.path.scale = .{ .colors = &.{ .{ .a = 0.5 }, .{ .b = 1, .a = 0.5 } }, .positions = &.{ 0, 4 } };
    const p: DisplayList.Pen = .{ .width = 2, .paint = .{ .gradient = &stroke } };
    const base: DisplayList.Paint = .{ .color = .{ .r = 1 } };
    const transform = @import("../../../geometry.zig").Transform.translation(2, 2);
    var picture = DisplayList.init(a);
    defer picture.deinit();
    try picture.filldraw(path, base, p, transform);
    var result = try transparency.flatten(a, &picture, .{}, null);
    defer result.deinit();
    try reference.expectOpaque(&result);
    var expected = DisplayList.init(a);
    defer expected.deinit();
    try expected.fill(path, base, transform);
    var workspace = std.heap.ArenaAllocator.init(a);
    defer workspace.deinit();
    const bound = (try pen.resolvePaint(&workspace, .{ .path = path }, &p, .{})).?;
    try expected.addPath(bound.path, bound.style, transform);
    try reference.expectSameColors(&expected, &result, .white, .{ .min = .zero, .max = .{ .x = 12, .y = 8 } }, 11);
}

test "path gradient and solved knots share one annotated path through replacement and cloning" {
    const a = t.allocator;
    var curve = try @import("../../../path/construct.zig").construct(a, &.{ .zero, .{ .x = 4, .y = 7 }, .{ .x = 9, .y = 2 } }, &.{ .smooth, .smooth }, .{});
    defer curve.deinit();
    var trace = try (Path.Source{ .path = curve }).cloneTrace(a);
    defer trace.deinit();
    var scene = try Scene.init(a);
    defer scene.deinit();
    const id = try scene.addPath(0, &curve, &.{ .pen = brush }, .{});
    const before = (try scene.getNode(id)).path;
    try t.expectError(error.InvalidPath, scene.setSource(id, .{ .path = curve, .spans = &.{} }));
    try t.expectEqual(before.path, (try scene.getNode(id)).path.path);
    try scene.setSource(id, trace.source());
    const traced = (try scene.getNode(id)).path;
    try t.expectEqual(before.path.first, traced.path.first);
    var clone = try scene.copy(a, null, id);
    defer clone.deinit();
    var snap = try Scene.snapshots.snapshot(&clone, a, 0, null);
    defer snap.deinit();
    const draw = snap.picture.commands.items[0].path;
    const source = try snap.picture.geometry().sourceView(a, draw.path);
    try t.expect(source.path.knots.?.eql(curve.knotRecords()));
    try t.expectEqualSlices(Path.Source.Span, trace.spans, source.spans.?);
    try scene.setPath(id, &curve);
    const replaced = try scene.storage.asGeometry().sourceView(a, (try scene.getNode(id)).path.path);
    try t.expect(replaced.spans == null);
}
