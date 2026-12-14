//! Probe production offsets against the source curve, without using the
//! generated outline to decide either the normal or the expected distance.
const std = @import("std");
const t = std.testing;
const core = @import("drawing");
const Path = core.Path;
const region = core.region;
const g = core.geometry;
const contourCount = @import("harness.zig").contourCount;

fn expectInk(shape: Path, point: g.Point, expected: bool) !void {
    errdefer std.debug.print("probe at ({d}, {d}), expected ink={}\n", .{ point.x, point.y, expected });
    try t.expectEqual(expected, try region.windingAt(shape, point) != 0);
}

// These convex, counterclockwise test contours have minimum curvature
// radius greater than the inward distances used below.
fn checkNormals(source: Path, result: Path, distance: f64, tolerance: f64) !void {
    try t.expectEqual(@as(usize, 1), contourCount(result));
    for (0..source.segmentCount()) |index| {
        const curve = try source.curveAt(@floatFromInt(index));
        for (0..64) |i| {
            const u = @as(f64, @floatFromInt(i)) / 64;
            const tangent = try curve.derivative(u).normalized();
            const normal = g.Point{ .x = tangent.y, .y = -tangent.x };
            const p = curve.at(u);
            try expectInk(result, p.add(normal.scale(distance - tolerance)), true);
            try expectInk(result, p.add(normal.scale(distance + tolerance)), false);
        }
    }
}

test "round offsets follow the normals of the actual cubic, including between the axes" {
    var shape = try Path.cubicCircle(t.allocator, .zero, 20);
    defer shape.deinit();
    // Scaling the four cubics outwards by 8 produces over 0.002 units
    // of error near the radial extrema even though it agrees at 45 degrees.
    var expanded = try region.offset(t.allocator, shape, 8, .{ .join = .round });
    defer expanded.deinit();
    try checkNormals(shape, expanded, 8, g.curve_tolerance);

    try shape.transform(g.Transform.scaling(2, 1).then(.rotation(0.37)).then(.translation(-34, 17)));
    for ([_]f64{ -3, 2 }) |distance| {
        const options = region.Options{ .join = .round, .tolerance = 1e-4 };
        var result = try region.offset(t.allocator, shape, distance, options);
        defer result.deinit();
        try checkNormals(shape, result, distance, options.tolerance);
    }
}

test "round stroke covers the folded inner offset of a parabola" {
    // y = x^2 on [-2,2], degree-elevated to a cubic. Along the y axis the
    // squared distance is min_x x^2 + (x^2-y)^2. Near the upper edge this
    // minimum occurs at x^2 = y-1/2, so a unit disk reaches y = 1.25.
    var arc = Path.init(t.allocator);
    defer arc.deinit();
    try arc.moveTo(.{ .x = -2, .y = 4 });
    try arc.cubicTo(.{ .x = -2.0 / 3.0, .y = -4.0 / 3.0 }, .{ .x = 2.0 / 3.0, .y = -4.0 / 3.0 }, .{ .x = 2, .y = 4 });
    var swept = try region.stroke(t.allocator, arc, 2, .{ .cap = .round, .join = .round });
    defer swept.deinit();
    try t.expectEqual(@as(usize, 1), contourCount(swept));
    var axis = Path.init(t.allocator);
    defer axis.deinit();
    try axis.moveTo(.{ .x = 0, .y = -4 });
    try axis.lineTo(.{ .x = 0, .y = 4 });
    const hits = try Path.intersect.intersections(axis, t.allocator, swept, 1e-7);
    defer t.allocator.free(hits);
    try t.expectEqual(@as(usize, 2), hits.len);
    try t.expectApproxEqAbs(@as(f64, -1), @min(hits[0].y, hits[1].y), g.curve_tolerance);
    try t.expectApproxEqAbs(@as(f64, 1.25), @max(hits[0].y, hits[1].y), g.curve_tolerance);
}

fn markerMask(shape: Path) !Path {
    var picture = core.DisplayList.init(t.allocator);
    defer picture.deinit();
    try picture.filldraw(shape, .black, .{ .width = 0.7 }, .{});
    var ink = try region.coverage.extract(t.allocator, &picture, .{});
    defer ink.deinit();
    var mask = try region.offset(t.allocator, ink, 1, .{ .join = .round });
    errdefer mask.deinit();
    try checkNormals(shape, mask, 1.35, 2 * g.curve_tolerance);
    return mask;
}

test "offset of an already stroked small disk resolves the tangent at the construction seam" {
    var disk = try Path.circle(t.allocator, .zero, 1);
    defer disk.deinit();
    var mask = try markerMask(disk);
    defer mask.deinit();
}

test "painted contours can be offset together for a series of 50 rotated elliptical markers" {
    var ellipse = try Path.circle(t.allocator, .zero, 4);
    defer ellipse.deinit();
    try ellipse.transform(g.Transform.scaling(1.5, 1).then(.rotation(0.37)));
    var mask = try markerMask(ellipse);
    defer mask.deinit();
    var holes = Path.init(t.allocator);
    defer holes.deinit();
    for (0..50) |i| {
        var placed = try mask.transformed(t.allocator, .translation(@as(f64, @floatFromInt(i)) * 16, 0));
        defer placed.deinit();
        try holes.append(placed);
    }
    var line = try Path.rectangle(t.allocator, .{ .x = -8, .y = -0.5 }, 800, 1);
    defer line.deinit();
    var clipped = try region.combine(t.allocator, line, holes, .difference, .{});
    defer clipped.deinit();
    try t.expectEqual(@as(usize, 51), contourCount(clipped));
}

test "analytic disk offsets and concentric holes preserve angular segments and fill winding" {
    const a = t.allocator;
    const center = g.Point{ .x = 17, .y = -11 };
    var disk = try Path.circle(a, center, 100);
    defer disk.deinit();
    var reversed = try disk.reverse(a);
    defer reversed.deinit();
    const options = region.Options{ .max_depth = 0, .tolerance = 1e-9 };
    for ([_]f64{ -10, 0, 27 }) |d| {
        var resized = try region.offset(a, reversed, d, options);
        defer resized.deinit();
        const info = resized.circleInfo() orelse return error.ExpectedCircle;
        try t.expectEqual(@as(i8, 1), info.orientation);
        try t.expectEqual(100 + d, info.radius);
        try t.expectEqual(center, info.center);
        try t.expectApproxEqAbs(100 + d, (try resized.pointAt(0.2)).distance(center), 1e-12);
    }
    for ([_]f64{ -100, -120 }) |d| {
        var vanished = try region.offset(a, disk, d, options);
        defer vanished.deinit();
        try t.expectEqual(@as(usize, 0), vanished.segmentCount());
    }
    var ring = try region.profileStroke(a, disk, &.{ 0, 1 }, &.{ 4, 4 }, options);
    defer ring.deinit();
    try t.expectEqual(@as(usize, 8), ring.segmentCount());
    try t.expectApproxEqAbs(@as(f64, 800 * std.math.pi), ring.signedArea(), 1e-9);
    try expectInk(ring, center, false);
    var inset = try region.offset(a, ring, -1, options);
    defer inset.deinit();
    try t.expect(inset.hasArcs());
    try t.expectApproxEqAbs(@as(f64, 400 * std.math.pi), inset.signedArea(), 1e-9);
    var erased = try region.offset(a, ring, -2, options);
    defer erased.deinit();
    try t.expectEqual(@as(usize, 0), erased.segmentCount());
    var core_disk = try Path.circle(a, center, 94);
    defer core_disk.deinit();
    try core_disk.append(ring);
    var merged = try region.offset(a, core_disk, 2, options);
    defer merged.deinit();
    try t.expectEqual(@as(f64, 104), merged.circleInfo().?.radius);
    var separate = try region.offset(a, core_disk, 1, options);
    defer separate.deinit();
    try t.expectEqual(@as(usize, 12), separate.segmentCount());
    try expectInk(separate, center.add(.{ .x = 96, .y = 0 }), false);
    var united = try region.combine(a, disk, ring, .unite, options);
    defer united.deinit();
    try t.expectEqual(@as(f64, 102), united.circleInfo().?.radius);
    var inner = try region.combine(a, disk, ring, .difference, options);
    defer inner.deinit();
    try t.expectEqual(@as(f64, 98), inner.circleInfo().?.radius);
    var positive = try region.offset(a, reversed, 1, .{ .fill_rule = .positive });
    defer positive.deinit();
    try t.expectEqual(@as(usize, 0), positive.segmentCount());
    try t.expectError(error.GeometryWorkLimit, region.offset(a, disk, 1, .{ .max_segments = 3 }));
    try t.expectError(error.GeometryWorkLimit, region.stroke(a, disk, 4, .{ .max_vertices = 3 }));
    var distant = try Path.circle(a, .{ .x = 1e16, .y = 0 }, 100);
    defer distant.deinit();
    try t.expectError(error.PrecisionRange, region.offset(a, distant, 1, .{}));
}

fn circularAllocationExercise(a: std.mem.Allocator) !void {
    var disk = try Path.circle(a, .zero, 10);
    defer disk.deinit();
    var ring = try region.stroke(a, disk, 4, .{});
    defer ring.deinit();
    var band = try region.offset(a, ring, 1, .{});
    defer band.deinit();
    try t.expectEqual(@as(usize, 8), band.segmentCount());
    var box = try Path.rectangle(a, .{ .x = 0, .y = -20 }, 20, 40);
    defer box.deinit();
    var cut = try region.combine(a, band, box, .intersect, .{});
    defer cut.deinit();
    try expectInk(cut, .{ .x = 10, .y = 0 }, true);
    try expectInk(cut, .{ .x = 5, .y = 0 }, false);
}

test "allocation failures release concentric events and mixed polynomial boundaries" {
    var moving = std.testing.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    try t.checkAllAllocationFailures(moving.allocator(), circularAllocationExercise, .{});
}
