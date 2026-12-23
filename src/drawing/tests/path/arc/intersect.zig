//! Real source parameters and multiplicities of conic intersections.
const std = @import("std");
const Path = @import("../../../path/Path.zig");
const intersect = @import("../../../path/intersect.zig");

test "native arc line tangency, near misses and crossing times are geometric" {
    const t = std.testing;
    const crossings = @import("../../../path/crossings.zig");
    var disk = try Path.circle(t.allocator, .zero, 5);
    defer disk.deinit();
    var line = Path.init(t.allocator);
    defer line.deinit();
    try line.moveTo(.{ .x = -1, .y = 7 });
    try line.lineTo(.{ .x = 7, .y = 1 });
    const tangent = try intersect.intersectionDetails(disk, t.allocator, line, 1e-12);
    defer t.allocator.free(tangent);
    try t.expectEqual(@as(usize, 1), tangent.len);
    try t.expectApproxEqAbs(std.math.atan2(@as(f64, 4), 3) / Path.Arc.quarter, tangent[0].a, 1e-14);
    try t.expectApproxEqAbs(@as(f64, 0.5), tangent[0].b, 1e-14);
    try t.expectError(error.NonTransverseCrossing, crossings.find(t.allocator, &.{ disk, line }, .{}));
    try line.transform(.translation(0, 1e-5));
    const empty = try intersect.intersections(line, t.allocator, disk, 1e-10);
    defer t.allocator.free(empty);
    try t.expectEqual(@as(usize, 0), empty.len);
    try line.transform(.translation(0, -0.5));
    const events = try crossings.find(t.allocator, &.{ disk, line }, .{});
    defer t.allocator.free(events);
    try t.expectEqual(@as(usize, 2), events.len);
    for (events) |event| {
        try t.expectApproxEqAbs(@as(f64, 5), event.point.norm(), 1e-12);
        try t.expect(event.point.distance(try disk.pointAt(event.first.time)) <= 1e-12);
        try t.expect(event.point.distance(try line.pointAt(event.second.time)) <= 1e-12);
    }
}

test "native arc phase leaves tangent and one-ulp secant and miss distinct" {
    const t = std.testing;
    for ([_]f64{ 0.1, 0.7 }) |start| {
        var arc = try Path.arcs.arc(t.allocator, .zero, 5, start, Path.Arc.quarter);
        defer arc.deinit();
        for ([_]f64{ std.math.nextAfter(f64, 5, 6), 5, std.math.nextAfter(f64, 5, 4) }, 0..) |y, count| {
            var line = Path.init(t.allocator);
            defer line.deinit();
            try line.moveTo(.{ .x = -3, .y = y });
            try line.lineTo(.{ .x = 3, .y = y });
            const hits = try intersect.intersectionDetails(arc, t.allocator, line, 1e-12);
            defer t.allocator.free(hits);
            try t.expectEqual(count, hits.len);
            if (count == 1) try t.expectApproxEqAbs((Path.Arc.quarter - start) / Path.Arc.quarter, hits[0].a, 1e-14);
        }
    }
}

test "native arc circle contacts preserve coincident intervals and both closed seam times" {
    const t = std.testing;
    var a = try Path.circle(t.allocator, .zero, 5);
    defer a.deinit();
    var b = try Path.circle(t.allocator, .{ .x = 6, .y = 8 }, 5);
    defer b.deinit();
    const tangent = try intersect.intersections(a, t.allocator, b, 1e-12);
    defer t.allocator.free(tangent);
    try t.expectEqual(@as(usize, 1), tangent.len);
    try t.expect(tangent[0].distance(.{ .x = 3, .y = 4 }) < 1e-12);
    try b.transform(.translation(4, -8));
    const seam = try intersect.intersectionDetails(a, t.allocator, b, 1e-12);
    defer t.allocator.free(seam);
    try t.expectEqual(@as(usize, 2), seam.len);
    try t.expectEqual(@as(f64, 0), seam[0].a);
    try t.expectEqual(@as(f64, 4), seam[1].a);
    try t.expectEqual(@as(f64, 2), seam[0].b);
    try b.transform(.translation(-4, 0));
    const transverse = try intersect.intersections(a, t.allocator, b, 1e-12);
    defer t.allocator.free(transverse);
    try t.expectEqual(@as(usize, 2), transverse.len);
    for (transverse) |p| {
        try t.expectApproxEqAbs(@as(f64, 3), p.x, 1e-12);
        try t.expectApproxEqAbs(@as(f64, 4), @abs(p.y), 1e-12);
    }
    var part = try Path.arcs.arc(t.allocator, .zero, 5, 0.7, -0.25);
    defer part.deinit();
    try t.expectError(error.CoincidentCurves, intersect.intersectionDetails(a, t.allocator, part, 1e-10));
}

test "native arc ellipse intersections keep angular time against conics and polynomial cubics" {
    const t = std.testing;
    var ellipse = try Path.circle(t.allocator, .zero, 1);
    defer ellipse.deinit();
    try ellipse.transform(.scaling(3, 2));
    var other = try Path.circle(t.allocator, .zero, 2.5);
    defer other.deinit();
    const hits = try intersect.intersectionDetails(ellipse, t.allocator, other, 1e-10);
    defer t.allocator.free(hits);
    try t.expectEqual(@as(usize, 4), hits.len);
    for (hits) |hit| {
        try t.expectApproxEqAbs(@as(f64, 2.5), hit.point.norm(), 1e-12);
        try t.expect(hit.point.distance(try ellipse.pointAt(hit.a)) < 1e-11);
        try t.expect(hit.point.distance(try other.pointAt(hit.b)) < 1e-11);
    }
    var partial = try Path.trim.trimmed(ellipse, t.allocator, 0.9, 0.1);
    defer partial.deinit();
    const clipped = try intersect.intersectionDetails(other, t.allocator, partial, 1e-10);
    defer t.allocator.free(clipped);
    try t.expectEqual(@as(usize, 1), clipped.len);
    try t.expectApproxEqAbs((0.9 - hits[0].a) / 0.8, clipped[0].b, 1e-13);
    try t.expectApproxEqAbs(hits[0].b, clipped[0].a, 1e-13);
    var cubic = Path.init(t.allocator);
    defer cubic.deinit();
    try cubic.moveTo(.{ .x = -5, .y = 1 });
    try cubic.cubicTo(.{ .x = -4, .y = 0 }, .{ .x = 4, .y = 3 }, .{ .x = 5, .y = 0 });
    const roots = try intersect.intersectionDetails(cubic, t.allocator, ellipse, 1e-10);
    defer t.allocator.free(roots);
    try t.expectEqual(@as(usize, 2), roots.len);
    for (roots) |hit| {
        try t.expect(hit.point.distance(try cubic.pointAt(hit.a)) < 1e-11);
        try t.expect(hit.point.distance(try ellipse.pointAt(hit.b)) < 1e-11);
    }
}

test "native arc intersection keeps all six branches of a cubic through a circle" {
    const t = std.testing;
    var circle = try Path.circle(t.allocator, .zero, 1);
    defer circle.deinit();
    var c = Path.init(t.allocator);
    defer c.deinit();
    // x=2 T₃(2t-1) sweeps across the unit disk three times, y grows strictly.
    try c.moveTo(.{ .x = -2, .y = 0.125 });
    try c.cubicTo(.{ .x = 10, .y = 0.375 }, .{ .x = -10, .y = 0.625 }, .{ .x = 2, .y = 0.875 });
    const hits = try intersect.intersectionDetails(c, t.allocator, circle, 1e-12);
    defer t.allocator.free(hits);
    try t.expectEqual(@as(usize, 6), hits.len);
    for (hits, 0..) |hit, i| {
        if (i > 0) try t.expect(hits[i - 1].a < hit.a);
        try t.expect(hit.point.distance(try c.pointAt(hit.a)) < 1e-12);
        try t.expect(hit.point.distance(try circle.pointAt(hit.b)) < 1e-12);
    }
}

test "native arc affine contacts preserve off-axis tangency and overlap after trimming" {
    const t = std.testing;
    var a = try Path.circle(t.allocator, .zero, 5);
    defer a.deinit();
    var b = try Path.circle(t.allocator, .{ .x = 6, .y = 8 }, 5);
    defer b.deinit();
    try a.transform(.scaling(3, 2));
    try b.transform(.scaling(3, 2));
    const hits = try intersect.intersectionDetails(a, t.allocator, b, 1e-12);
    defer t.allocator.free(hits);
    try t.expectEqual(@as(usize, 1), hits.len);
    try t.expect(hits[0].point.distance(.{ .x = 9, .y = 8 }) < 1e-12);
    try t.expectApproxEqAbs(std.math.atan2(@as(f64, 4), 3) / Path.Arc.quarter, hits[0].a, 1e-14);
    try t.expectApproxEqAbs(hits[0].a + 2, hits[0].b, 1e-14);
    var trimmed = try Path.trim.trimmed(a, t.allocator, 0.7, 0.2);
    defer trimmed.deinit();
    try t.expectError(error.CoincidentCurves, intersect.intersectionDetails(a, t.allocator, trimmed, 1e-12));
}

test "native arc and exact polynomial tangency retain a single root, with two roots just inside" {
    const t = std.testing;
    var disk = try Path.circle(t.allocator, .zero, 1);
    defer disk.deinit();
    // x=1+3(4t-1)^2, y=3(4t-1), tangent at (1,0) and t=1/4.
    var parabola = Path.init(t.allocator);
    defer parabola.deinit();
    try parabola.moveTo(.{ .x = 4, .y = -3 });
    try parabola.cubicTo(.{ .x = -4, .y = 1 }, .{ .x = 4, .y = 5 }, .{ .x = 28, .y = 9 });
    const hits = try intersect.intersections(parabola, t.allocator, disk, 1e-12);
    defer t.allocator.free(hits);
    try t.expectEqual(@as(usize, 1), hits.len);
    try t.expect(hits[0].distance(.{ .x = 1, .y = 0 }) < 1e-12);
    try parabola.transform(.translation(-1e-12, 0));
    const nearby = try intersect.intersections(parabola, t.allocator, disk, 1e-12);
    defer t.allocator.free(nearby);
    try t.expectEqual(@as(usize, 2), nearby.len);
    try t.expect(nearby[0].y * nearby[1].y < 0);
}

test "native arc singular projection retains the two times through one intersection" {
    const t = std.testing;
    var arc = try Path.arcs.arc(t.allocator, .zero, 1, -0.7, 1.4);
    defer arc.deinit();
    try arc.transform(.scaling(3, 0));
    var line = Path.init(t.allocator);
    defer line.deinit();
    try line.moveTo(.{ .x = 2.95, .y = -1 });
    try line.lineTo(.{ .x = 2.95, .y = 1 });
    const hits = try intersect.intersectionDetails(arc, t.allocator, line, 1e-11);
    defer t.allocator.free(hits);
    try t.expectEqual(@as(usize, 2), hits.len);
    try t.expect(hits[0].a < 0.5 and hits[1].a > 0.5);
    for (hits) |hit| try t.expect(hit.point.distance(try arc.pointAt(hit.a)) < 1e-11);
    try t.expectError(error.CoincidentCurves, @import("../../../path/crossings.zig").find(t.allocator, &.{arc}, .{}));
}

fn exercise(allocator: std.mem.Allocator) !void {
    var ellipse = try Path.circle(allocator, .zero, 1);
    defer ellipse.deinit();
    try ellipse.transform(.scaling(3, 2));
    var other = try Path.circle(allocator, .zero, 2.5);
    defer other.deinit();
    const hits = try intersect.intersectionDetails(ellipse, allocator, other, 1e-9);
    defer allocator.free(hits);
    try std.testing.expectEqual(@as(usize, 4), hits.len);
}

test "native arc implicit intersections release all temporary allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exercise, .{});
}

test "native precision subtracts the center before deciding conic contact" {
    const t = std.testing;
    const r = 0x1p-60;
    var line = Path.init(t.allocator);
    defer line.deinit();
    try line.moveTo(.{ .x = -2 * r, .y = 1 });
    try line.lineTo(.{ .x = 2 * r, .y = 1 });
    for ([_]f64{ r * r * 0.5, 0, -r * r * 0.5 }, [_]usize{ 2, 1, 0 }) |y, n| {
        var arc = try Path.arcs.arc(t.allocator, .{ .x = 0, .y = y }, 1, 0.75, Path.Arc.quarter);
        defer arc.deinit();
        const hits = try intersect.intersectionDetails(line, t.allocator, arc, 1e-12);
        defer t.allocator.free(hits);
        try t.expectEqual(n, hits.len);
        if (n == 2) {
            try t.expectEqual(@as(f64, 0.25), hits[0].a);
            try t.expectEqual(@as(f64, 0.75), hits[1].a);
        }
    }
}

test "native precision maps sub-ulp segment roots onto opposite sides of a small circle" {
    const t = std.testing;
    const r = 0x1p-60;
    var arc = try Path.arcs.arc(t.allocator, .zero, r, -0.5, 2 * std.math.pi);
    defer arc.deinit();
    var line = Path.init(t.allocator);
    defer line.deinit();
    try line.moveTo(.{ .x = -1, .y = 0 });
    try line.lineTo(.{ .x = 2, .y = 0 });
    const hits = try intersect.intersectionDetails(arc, t.allocator, line, 1e-12);
    defer t.allocator.free(hits);
    try t.expectEqual(2, hits.len);
    try t.expectEqual(hits[0].b, hits[1].b);
    try t.expectApproxEqAbs(@as(f64, 2), hits[1].a - hits[0].a, 1e-14);
    try t.expectEqual(r, hits[0].point.x);
    try t.expectEqual(-r, hits[1].point.x);
}

test "native precision certifies a gap smaller than the wide circle distance error" {
    const t = std.testing;
    var a = try Path.circle(t.allocator, .zero, 1);
    defer a.deinit();
    var b = try Path.circle(t.allocator, .{ .x = 2, .y = 0x1p-60 }, 1);
    defer b.deinit();
    const hits = try intersect.intersectionDetails(a, t.allocator, b, 1e-10);
    defer t.allocator.free(hits);
    try t.expectEqual(0, hits.len);
}
