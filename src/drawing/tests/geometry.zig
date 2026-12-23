const std = @import("std");
const g = @import("../geometry.zig");
const Point = g.Point;
const BBox = g.BBox;
const Cubic = g.Cubic;
const Transform = g.Transform;
const tolerance = g.tolerance;

test "point arithmetic, finite values and mixed tolerance" {
    const a: Point = .{ .x = 3, .y = 4 };
    try std.testing.expectEqual(@as(f64, 5), a.norm());
    try std.testing.expectEqual(@as(f64, 25), a.dot(a));
    try std.testing.expectApproxEqAbs(@as(f64, 1), (try a.normalized()).norm(), 1e-14);
    for ([_]f64{ 1e-320, 1e308 }) |magnitude| {
        const unit = try (Point{ .x = magnitude, .y = magnitude }).normalized();
        try std.testing.expect(unit.isFinite());
        try std.testing.expectApproxEqAbs(@as(f64, 1), unit.norm(), 1e-14);
    }
    try std.testing.expectError(error.ZeroVector, Point.zero.normalized());
    try std.testing.expect(!tolerance.equal(std.math.inf(f64), std.math.inf(f64)));
    try std.testing.expect(tolerance.equal(1e8, 1e8 + 0.00001));
}

test "affine composition inversion and singular diagnostics" {
    const p: Point = .{ .x = 3, .y = -2 };
    const t = Transform.scaling(2, 3).then(Transform.rotation(std.math.pi / 2.0)).then(Transform.translation(5, 8));
    try std.testing.expect(tolerance.points(t.apply(p), .{ .x = 11, .y = 14 }));
    try std.testing.expect(tolerance.points((try t.inverse()).apply(t.apply(p)), p));
    try std.testing.expectError(error.SingularTransform, Transform.scaling(0, 1).inverse());
    try std.testing.expect(tolerance.points((try Transform.scaling(1e-10, 1e-10).inverse()).apply(.{ .x = 1e-10, .y = 1e-10 }), .{ .x = 1, .y = 1 }));
}

test "Bezier extrema, splitting and transformed tight bounds" {
    const curve: Cubic = .{ .p0 = .{ .x = 0, .y = 0 }, .p1 = .{ .x = 0, .y = 4 }, .p2 = .{ .x = 4, .y = 4 }, .p3 = .{ .x = 4, .y = 0 } };
    const b = curve.bounds();
    try std.testing.expectApproxEqAbs(@as(f64, 3), b.max.y, 1e-13);
    const halves = curve.split(0.4);
    try std.testing.expect(tolerance.points(curve.at(0.2), halves.left.at(0.5)));
    try std.testing.expect(tolerance.points(curve.at(0.7), halves.right.at(0.5)));
    const cut = try curve.trimmed(0.2, 0.8);
    try std.testing.expect(tolerance.points(cut.at(0.37), curve.at(0.2 + 0.6 * 0.37)));
    const rotated = curve.transformed(Transform.rotation(std.math.pi / 4.0));
    const tight = rotated.bounds();
    try std.testing.expect(tight.width() < b.transformed(Transform.rotation(std.math.pi / 4.0)).width());
    var i: usize = 0;
    while (i <= 1000) : (i += 1) try std.testing.expect(tight.expanded(1e-12).contains(rotated.at(@as(f64, @floatFromInt(i)) / 1000)));
}

test "near linear derivative and degenerate cubic bounds" {
    const line = Cubic.line(.{ .x = -4, .y = 6 }, .{ .x = 8, .y = 6 });
    try std.testing.expectEqual(@as(f64, 0), line.bounds().height());
    const point = Cubic.line(Point.zero, Point.zero);
    try std.testing.expectEqual(@as(f64, 0), point.bounds().width());
    try std.testing.expectError(error.InvalidParameter, line.trimmed(0.7, 0.3));
}

test "finite extreme-scale Bezier bounds contain their actual extrema" {
    for ([_]f64{ 1e-308, 1, 1e308 }) |scale| {
        const curve: Cubic = .{ .p0 = .zero, .p1 = .{ .x = 0, .y = scale }, .p2 = .{ .x = scale, .y = scale }, .p3 = .{ .x = scale, .y = 0 } };
        const box = curve.bounds();
        try std.testing.expect(box.min.isFinite() and box.max.isFinite());
        try std.testing.expect(box.contains(curve.at(0.5)));
        try std.testing.expectApproxEqRel(@as(f64, 0.75), box.max.y / scale, 1e-14);
        for (0..101) |i| try std.testing.expect(box.contains(curve.at(@as(f64, @floatFromInt(i)) / 100)));
    }
}

test "endpoint box is tight even when the internal controls are out of order" {
    const curve: Cubic = .{
        .p0 = .{ .x = 4, .y = -3 },
        .p1 = .{ .x = -1, .y = 6 },
        .p2 = .{ .x = 4, .y = -3 },
        .p3 = .{ .x = -1, .y = 6 },
    };
    const expected = BBox.fromPoints(curve.p0, curve.p3);
    try std.testing.expectEqual(expected, curve.bounds());
    try std.testing.expectEqual(expected, curve.reversed().bounds());
    // A single outside control must still trigger the extrema calculation.
    var outside = curve;
    outside.p1.x = 5;
    try std.testing.expect(outside.bounds().max.x > expected.max.x);
}

test "axis rotations preserve exact quadrant tangents without rounding nearby angles" {
    const quarter = std.math.pi / 2.0;
    var i: i8 = -4;
    while (i <= 4) : (i += 1) {
        const angle = @as(f64, @floatFromInt(i)) * quarter;
        const m = Transform.rotation(angle);
        try std.testing.expectEqual(@as(f64, 1), @abs(m.a) + @abs(m.b));
        try std.testing.expect(m.a == 0 or m.b == 0);
        try std.testing.expectApproxEqAbs(@sin(angle), m.b, 1e-15);
        if (i != 0) {
            const next = Transform.rotation(std.math.nextAfter(f64, angle, 0));
            try std.testing.expect(next.a != 0 and next.b != 0);
        }
    }
}
