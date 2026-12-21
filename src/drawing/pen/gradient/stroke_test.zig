const std = @import("std");
const t = std.testing;
const pens = @import("../root.zig");
const PathGradient = DisplayList.Gradient.PathGradient;
const Path = @import("../../path/Path.zig");
const DisplayList = @import("../../DisplayList.zig");
const Color = DisplayList.Color;
const patches = @import("../../patches.zig");
const colors = @import("../../color_patches.zig");
const source: PathGradient = .{ .coordinate = .source, .scale = .{ .colors = &.{ .black, .white } } };

fn materialize(ink: PathGradient, allocator: std.mem.Allocator, input: Path.Source, pen: DisplayList.Pen, options: pens.StrokeOptions) !DisplayList {
    const gradient: DisplayList.Gradient = .{ .path = ink };
    var brush = pen;
    brush.paint = .{ .gradient = &gradient };
    var result = DisplayList.init(allocator);
    errdefer result.deinit();
    var workspace = std.heap.ArenaAllocator.init(allocator);
    defer workspace.deinit();
    if (try pens.resolvePaint(&workspace, input, &brush, options)) |bound|
        try result.addPath(bound.path, bound.style, .{});
    return result;
}

fn meshOf(picture: DisplayList) DisplayList.Gradient.ColorPatches {
    return picture.commands.items[0].path.style.gradientFor(.fill).?.color_patches;
}

test "path gradient preserves source time on a straight nonuniform cubic" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.cubicTo(.zero, .zero, .{ .x = 8, .y = 0 });
    var picture = try materialize(source, t.allocator, .{ .path = path }, .{}, .{});
    defer picture.deinit();
    const mesh = meshOf(picture);
    try t.expectEqual(1, mesh.points.len);
    const p = patches.evaluate(&mesh.points[0], &@splat(0), 0.5, 0.5).point;
    try t.expectApproxEqAbs(1, p.x, 1e-12);
    try t.expectEqual(0.5, colors.bilinearColor(mesh.colors[0], 0.5, 0.5).r);
    var length = source;
    length.coordinate = .{ .arc_length = .path };
    var axial = try materialize(length, t.allocator, .{ .path = path }, .{}, .{});
    defer axial.deinit();
    const ramp = axial.commands.items[0].path.style.gradientFor(.stroke).?.linear;
    try t.expectEqual(8, ramp.end.x);
}

test "path gradient splits narrow and repeated stops in either direction" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 100, .y = 0 });
    var ink = source;
    ink.scale = .{
        .colors = &.{ .black, .black, .white, .white, .black, .black },
        .positions = &.{ 0, 0.3, 0.3, 0.30001, 0.30001, 1 },
    };
    for ([_]bool{ false, true }) |reverse| {
        if (reverse) ink.coordinate = .{ .mapped_source = .{ .from = .{ 0, 1 }, .to = .{ 1, 0 } } };
        var picture = try materialize(ink, t.allocator, .{ .path = path }, .{}, .{ .max_depth = 0 });
        defer picture.deinit();
        const mesh = meshOf(picture);
        try t.expectEqual(3, mesh.colors.len);
        for (mesh.colors, [_]Color{ .black, .white, .black }) |corners, expected| {
            for (corners) |c| try t.expectEqual(expected, c);
        }
        try t.expectApproxEqAbs(if (reverse) @as(f64, 69.999) else 30, mesh.points[1][0].x, 1e-12);
        try t.expectApproxEqAbs(0.001, mesh.points[1][12].x - mesh.points[1][0].x, 1e-12);
    }
}

test "path gradient follows instantaneous frequency after mapping flattening and dashing a Gaussian chirplet" {
    const a = t.allocator;
    const Point = Path.Point;
    var parameter = Path.init(a);
    defer parameter.deinit();
    try parameter.moveTo(.{ .x = -0.5, .y = 0 });
    try parameter.lineTo(.{ .x = 0.5, .y = 0 });
    const Chirplet = struct {
        pub fn point(_: @This(), p: Point) !Point {
            const x = p.x;
            const phase = std.math.tau * (20 * x + 16 * x * x);
            return .{ .x = 100 * x, .y = 8 * @exp(-0.5 * x * x / (0.16 * 0.16)) * @cos(phase) };
        }
    };
    var mapped = try @import("../../transform/map.zig").withSource(a, .{ .path = parameter }, Chirplet{}, .{ .max_step = 1.0 / 512.0 });
    defer mapped.deinit();
    var flat = try Path.flattening.withSource(a, mapped.source(), .{ .tolerance = 0.005, .length_tolerance = 0.005, .max_segments = Path.max_segments, .max_depth = 24 });
    defer flat.deinit();
    const ink: PathGradient = .{
        .coordinate = .{ .mapped_source = .{ .from = .{ 0, 1 }, .to = .{ 4, 36 } } },
        .scale = .{ .colors = &.{ .{ .r = 1 }, .{ .b = 1 } }, .positions = &.{ 4, 36 } },
    };
    for ([_]Path.Source{ mapped.source(), flat.source() }) |input| {
        var picture = try materialize(ink, a, input, .{ .width = 0.6, .cap = .round, .dash = &.{ 3, 1 } }, .{});
        defer picture.deinit();
        try t.expectEqual(1, picture.commands.items.len);
        const mesh = meshOf(picture);
        var checked: usize = 0;
        for (mesh.points, mesh.colors) |*net, corners| {
            if (corners[0].b == corners[2].b) continue;
            const p = patches.evaluate(net, &@splat(0), 0.5, 0.5).point;
            const c = colors.bilinearColor(corners, 0.5, 0.5);
            const frequency = 20 + 32 * p.x / 100;
            try t.expectApproxEqAbs((frequency - 4) / 32, c.b, 1e-11);
            try t.expectApproxEqAbs((36 - frequency) / 32, c.r, 1e-11);
            checked += 1;
        }
        try t.expect(checked > 20);
    }
}

test "path gradient uses uncut distances and resets only at real contour boundaries" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    for ([_]f64{ 0, 10 }) |y| {
        try path.moveTo(.{ .x = 0, .y = y });
        try path.lineTo(.{ .x = 12, .y = y });
    }
    var ink = source;
    for ([_]DisplayList.Gradient.Coordinate.Scope{ .path, .contour }) |scope| {
        ink.coordinate = .{ .arc_length = scope };
        var picture = try materialize(ink, t.allocator, .{ .path = path }, .{ .dash = &.{ 3, 3 } }, .{});
        defer picture.deinit();
        const mesh = meshOf(picture);
        try t.expectEqual(4, mesh.colors.len);
        for (mesh.colors, 0..) |ends, i| {
            const start: f64 = @floatFromInt(if (scope == .path) i else i % 2);
            const count: f64 = if (scope == .path) 4 else 2;
            try t.expectApproxEqAbs(start / count, ends[0].r, 1e-12);
            try t.expectApproxEqAbs((start + 0.5) / count, ends[2].r, 1e-12);
        }
    }
}

test "path gradient preserves closed dash seam and native cap and join geometry" {
    const a = t.allocator;
    var square = try Path.rectangle(a, .zero, 10, 10);
    defer square.deinit();
    var ink = source;
    ink.scale.positions = &.{ 0, 4 };
    const pen: DisplayList.Pen = .{ .width = 2, .dash = &.{ 15, 10 }, .cap = .round, .join = .miter };
    var picture = try materialize(ink, a, .{ .path = square }, pen, .{});
    defer picture.deinit();
    var expected = try @import("../root.zig").footprint(a, square, &pen, null);
    defer expected.deinit();
    try t.expectEqual(1, picture.commands.items.len);
    try t.expect(expected.segments.eql(try picture.range(picture.commands.items[0].path.path)));
    const mesh = meshOf(picture);
    for (mesh.colors[0 .. mesh.colors.len - 1], mesh.colors[1..]) |before, after| {
        if (before[0].r < before[2].r and before[2].r == 1 and after[0].r == 0 and after[2].r > 0) return;
    }
    return error.MissingSeam;
}

test "path gradient paints zero length round dashes at their source times" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 10, .y = 0 });
    var picture = try materialize(source, t.allocator, .{ .path = path }, .{ .dash = &.{ 0, 4 }, .cap = .round }, .{});
    defer picture.deinit();
    const mesh = meshOf(picture);
    try t.expectEqual(3, mesh.colors.len);
    for (mesh.colors, [_]f64{ 0, 0.4, 0.8 }) |corners, gray| {
        for (corners) |color| try t.expectApproxEqAbs(gray, color.r, 1e-12);
    }
}

test "path gradient uses angle time on native circular arcs" {
    var path = try Path.arcs.arc(t.allocator, .zero, 80, 0, Path.Arc.quarter);
    defer path.deinit();
    var picture = try materialize(source, t.allocator, .{ .path = path }, .{}, .{ .tolerance = 1e-4 });
    defer picture.deinit();
    const mesh = meshOf(picture);
    try t.expect(mesh.points.len > 1);
    for (mesh.points, mesh.colors) |*net, corners| {
        const u = 0.25;
        const p = patches.evaluate(net, &@splat(0), u, 0.5).point;
        const time = colors.bilinearColor(corners, u, 0.5).r;
        try t.expect(p.distance(path.segments.get(1).arc.at(time)) < 1e-4);
    }
}

test "path gradient bounds RGB interpolation against the length metric on an uneven curve" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.cubicTo(.zero, .zero, .{ .x = 10, .y = 0 });
    try path.lineTo(.{ .x = 10, .y = 10 });
    const ink: PathGradient = .{
        .coordinate = .{ .arc_length = .path },
        .scale = .{ .colors = &.{ .black, .white, .black }, .positions = &.{ 0, 0.25, 1 } },
        .color_tolerance = 1e-4,
    };
    var picture = try materialize(ink, t.allocator, .{ .path = path }, .{}, .{ .tolerance = 1e-5 });
    defer picture.deinit();
    const mesh = meshOf(picture);
    var stop = false;
    for (mesh.points, mesh.colors) |*net, corners| {
        if (corners[0].r == corners[2].r) continue;
        if (corners[2].r == 1) stop = true;
        for (0..9) |i| {
            const u = @as(f64, @floatFromInt(i)) / 8;
            const p = patches.evaluate(net, &@splat(0), u, 0.5).point;
            const expected = ink.scale.sample(.{ .value = (p.x + p.y) / 20 }, .rgb);
            try t.expect(expected.maxDiff(colors.bilinearColor(corners, u, 0.5)) <= ink.color_tolerance + 1e-6);
        }
    }
    try t.expect(stop);
}

test "path gradient OKLab refinement and alpha leave the footprint unchanged" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 20, .y = 0 });
    var ink = source;
    ink.space = .oklab;
    ink.scale.colors = &.{ .{ .r = 1, .a = 0.2 }, .{ .b = 1, .a = 0.8 } };
    var fine = try materialize(ink, t.allocator, .{ .path = path }, .{}, .{ .tolerance = 0.5 });
    defer fine.deinit();
    const field = fine.commands.items[0].path.style.gradientFor(.fill).?.patches;
    try t.expect(field.points.len > 4);
    for (field.points, field.values) |*net, *values| {
        for ([_]f64{ 0, 0.25, 0.5, 0.75, 1 }) |u| {
            const sample = patches.evaluate(net, values, u, 0.5);
            const expected = ink.scale.sample(.{ .value = sample.point.x / 20 }, .oklab);
            try t.expect(expected.maxDiff(field.stops.at(sample.value)) <= ink.color_tolerance);
        }
    }
    ink.color_tolerance = 1;
    var coarse = try materialize(ink, t.allocator, .{ .path = path }, .{}, .{ .tolerance = 0.5 });
    defer coarse.deinit();
    try t.expectEqual(1, coarse.commands.items[0].path.style.gradientFor(.fill).?.patches.points.len);
    try t.expect((try fine.range(fine.commands.items[0].path.path)).eql(try coarse.range(coarse.commands.items[0].path.path)));
}

test "path gradient rejects invalid inputs and exhausted budgets" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 5, .y = 0 });
    const input: Path.Source = .{ .path = path };
    var ink = source;
    ink.color_tolerance = 0;
    try t.expectError(error.InvalidTolerance, materialize(ink, t.allocator, input, .{}, .{}));
    ink = source;
    ink.coordinate = .{ .mapped_source = .{ .from = .{ 1, 1 }, .to = .{ 2, 3 } } };
    try t.expectError(error.InvalidParameter, materialize(ink, t.allocator, input, .{}, .{}));
    try t.expectError(error.InvalidPath, materialize(source, t.allocator, .{ .path = path, .spans = &.{} }, .{}, .{}));
    ink = source;
    ink.space = .oklab;
    try t.expectError(error.StrokeWorkLimit, materialize(ink, t.allocator, input, .{}, .{ .max_depth = 0 }));
    try t.expectError(error.GeometryWorkLimit, materialize(ink, t.allocator, input, .{}, .{ .max_vertices = 16 }));
}

fn allocationCase(allocator: std.mem.Allocator) !void {
    var path = Path.init(allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 5, .y = 0 });
    try path.lineTo(.{ .x = 5, .y = 4 });
    var ink = source;
    ink.coordinate = .{ .arc_length = .contour };
    ink.scale.colors = &.{ .{ .a = 0.25 }, .white };
    var picture = try materialize(ink, allocator, .{ .path = path }, .{ .cap = .round, .dash = &.{ 2, 1 } }, .{});
    defer picture.deinit();
    try t.expectEqual(1, picture.commands.items.len);
}

test "path gradient releases the measurement trace mesh and picture on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, allocationCase, .{});
}

test "path gradient shares translucent stops across strips and skips jumps in either direction" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    for (1..129) |i| try path.lineTo(.{ .x = @floatFromInt(i), .y = 0 });
    var ink = source;
    ink.scale = .{
        .colors = &.{ .{ .a = 0.1 }, .{ .r = 1, .a = 0.4 }, .{ .b = 1, .a = 0.7 }, .white },
        .positions = &.{ 2, 5, 5, 10 },
    };
    for ([_]bool{ false, true }) |reverse| {
        const to: [2]f64 = if (reverse) .{ 10, 2 } else .{ 2, 10 };
        ink.coordinate = .{ .mapped_source = .{ .from = .{ 0, 128 }, .to = to } };
        var picture = try materialize(ink, t.allocator, .{ .path = path }, .{}, .{});
        defer picture.deinit();
        const field = picture.commands.items[0].path.style.gradientFor(.fill).?.patches;
        try t.expectEqual(128, field.points.len);
        try t.expectEqualSlices(Color, ink.scale.colors, field.stops.colors);
        for (field.points, field.values) |*net, *values| {
            try t.expect(@abs(values[0] - values[15]) < 1);
            const center = patches.evaluate(net, values, 0.5, 0.5);
            const level = std.math.lerp(to[0], to[1], center.point.x / 128);
            const expected = ink.scale.sample(.{ .value = level }, .rgb);
            try t.expect(expected.maxDiff(field.stops.at(center.value)) < 1e-12);
        }
    }
}

test "path gradient covers a translated nib at its real endpoints" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 10, .y = 0 });
    const pen: DisplayList.Pen = .{ .nib = .{ .ellipse = .{ .e = 3 } } };
    var picture = try materialize(source, t.allocator, .{ .path = path }, pen, .{});
    defer picture.deinit();
    const mesh = meshOf(picture);
    for (mesh.points, mesh.colors) |points, corners| {
        if (points[15].x >= 13 and corners[0].r == 1 and corners[2].r == 1) return;
    }
    return error.MissingCap;
}

test "path gradient skips empty or transparent ink and keeps a single color as a stroke" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    var empty = try materialize(source, t.allocator, .{ .path = path }, .{}, .{});
    defer empty.deinit();
    try t.expectEqual(0, empty.commands.items.len);
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 10, .y = 0 });
    var ink = source;
    ink.scale.colors = &.{ .{ .a = 0 }, .{ .a = 0 } };
    var clear = try materialize(ink, t.allocator, .{ .path = path }, .{}, .{});
    defer clear.deinit();
    try t.expectEqual(0, clear.commands.items.len);
    ink.scale.colors = &.{.white};
    var solid = try materialize(ink, t.allocator, .{ .path = path }, .{}, .{});
    defer solid.deinit();
    try t.expectEqual(Color.white, solid.commands.items[0].path.style.pen.?.paint.color);
}
