//! Analytic arc semantics and the boundary to polynomial algorithms.
const std = @import("std");
const t = std.testing;
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const Arc = Path.Arc;

fn near(a: g.Point, b: g.Point) !void {
    try t.expectApproxEqAbs(a.x, b.x, 1e-12);
    try t.expectApproxEqAbs(a.y, b.y, 1e-12);
}

test "native circle has linear angular time, exact area, and oriented quadrants" {
    const center = g.Point{ .x = 43, .y = -77 };
    var disk = try Path.circle(t.allocator, center, 100);
    defer disk.deinit();
    try t.expectEqual(@as(usize, 4), disk.segmentCount());
    try t.expectApproxEqRel(@as(f64, 1e4 * std.math.pi), disk.signedArea(), 2e-15);
    const vertices = [_]g.Point{ .{ .x = 100, .y = 0 }, .{ .x = 0, .y = 100 }, .{ .x = -100, .y = 0 }, .{ .x = 0, .y = -100 }, .{ .x = 100, .y = 0 } };
    for (vertices, 0..) |p, i| try t.expectEqual(center.add(p), try disk.pointAt(@floatFromInt(i)));
    for (0..401) |i| {
        const time = @as(f64, @floatFromInt(i)) / 100;
        const phase = Arc.quarter * time;
        const selection = try disk.curveAt(time);
        const x = 100 * @cos(phase);
        const y = 100 * @sin(phase);
        const point = try disk.pointAt(time);
        try near(center.add(.{ .x = x, .y = y }), point);
        try near(.{ .x = -y * Arc.quarter, .y = x * Arc.quarter }, selection.derivative(selection.t));
        try t.expectApproxEqAbs(selection.t, selection.curve.arc.timeOf(point).?, 2e-15);
    }
    var reverse = try disk.reverse(t.allocator);
    defer reverse.deinit();
    try t.expectEqual(@as(i8, -1), reverse.circleInfo().?.orientation);
    try t.expectApproxEqRel(-disk.signedArea(), reverse.signedArea(), 2e-15);
    try near(try disk.pointAt(3.87), try reverse.pointAt(0.13));
}

test "transformed arcs keep the affine frame and exact extrema" {
    var circle = try Path.circle(t.allocator, .zero, 5);
    defer circle.deinit();
    const m: g.Transform = .{ .a = 3, .b = -1, .c = 4, .d = -3, .e = 18, .f = -42 };
    var ellipse = try circle.transformed(t.allocator, m);
    defer ellipse.deinit();
    try t.expect(ellipse.circleInfo() == null);
    try t.expect(ellipse.hasArcs());
    try t.expectApproxEqRel(-5 * circle.signedArea(), ellipse.signedArea(), 2e-15);
    const bounds = ellipse.bounds().?;
    try near(.{ .x = 18 - 25, .y = -42 - 5 * @sqrt(10.0) }, bounds.min);
    try near(.{ .x = 18 + 25, .y = -42 + 5 * @sqrt(10.0) }, bounds.max);
    try t.expectEqual(bounds, (try Path.paintedBounds(circle.segments.view(), m)).?);
    for (0..200) |i| {
        const u = @as(f64, @floatFromInt(i)) / 50;
        try near(m.apply(try circle.pointAt(u)), try ellipse.pointAt(u));
    }
    try circle.transform(g.Transform.rotation(0.23).then(.scaling(-2, 2)).then(.translation(100, 300)));
    const info = circle.circleInfo().?;
    try t.expectApproxEqAbs(@as(f64, 10), info.radius, 1e-13);
    try t.expectEqual(@as(i8, -1), info.orientation);
    var grown = try info.path(t.allocator, 12);
    defer grown.deinit();
    try t.expectEqual(@as(i8, 1), grown.circleInfo().?.orientation);
    try near(info.center.add(info.start.sub(info.center).scale(1.2)), try grown.pointAt(0));
    try circle.transform(.scaling(1, 0));
    try t.expect(circle.circleInfo() == null);
    try t.expectEqual(@as(f64, 0), circle.signedArea());
}

test "trim, reverse, rectangular clip and contour edits keep angular parameters" {
    var circle = try Path.circle(t.allocator, .zero, 10);
    defer circle.deinit();
    var part = try Path.trim.trimmed(circle, t.allocator, 0.25, 2.75);
    defer part.deinit();
    try t.expectEqual(@as(usize, 3), part.segmentCount());
    try near(try circle.pointAt(0.25 + 0.75 * 0.7), try part.pointAt(0.7));
    var backwards = try part.reverse(t.allocator);
    defer backwards.deinit();
    try near(try circle.pointAt(2.75 - 0.75 * 0.7), try backwards.pointAt(0.7));
    var upper = try Path.trim.clippedToRect(circle, t.allocator, .{ .min = .{ .x = -12, .y = 5 }, .max = .{ .x = 12, .y = 12 } });
    defer upper.deinit();
    try t.expect(upper.hasArcs());
    try t.expectEqual(@as(usize, 2), upper.segmentCount());
    try near(try circle.pointAt(1.0 / 3.0), try upper.pointAt(0));
    try near(try circle.pointAt(5.0 / 3.0), try upper.pointAt(2));
    try near(try circle.pointAt(0.5), try upper.pointAt(0.25));
    try part.append(upper);
    const split = try Path.contours.subpaths(part, t.allocator);
    defer {
        for (split) |*each| each.deinit();
        t.allocator.free(split);
    }
    try t.expect(upper.segments.eql(split[1].segments.view()));
}

test "polynomial lowering adapts to tolerance and keeps the exact source" {
    var disk = try Path.circle(t.allocator, .zero, 100);
    defer disk.deinit();
    var coarse = try disk.toCubics(t.allocator, 1);
    defer coarse.deinit();
    var kappa = try Path.cubicCircle(t.allocator, .zero, 100);
    defer kappa.deinit();
    try t.expect(kappa.segments.eql(coarse.segments.view()));
    try t.expect(kappa.circleInfo() == null);
    var previous: usize = 4;
    for ([_]f64{ 1e-3, 1e-5, 1e-7 }) |budget| {
        var poly = try disk.toCubics(t.allocator, budget);
        defer poly.deinit();
        try t.expect(!poly.hasArcs());
        try t.expect(poly.segmentCount() > previous);
        previous = poly.segmentCount();
        for (0..previous) |i| {
            const c = (try poly.curveAt(@floatFromInt(i))).curve;
            for (0..101) |sample| try t.expectApproxEqAbs(@as(f64, 100), c.at(@as(f64, @floatFromInt(sample)) / 100).norm(), budget);
        }
    }
    try t.expect(disk.hasArcs());
    try t.expectEqual(@as(usize, 4), disk.segmentCount());
    try t.expectError(error.InvalidTolerance, disk.toCubics(t.allocator, 0));
    try t.expectError(error.GeometryWorkLimit, disk.toCubics(t.allocator, 1e-90));
}

test "angular inversion is independent of squared coordinate range" {
    for ([_]f64{ 1e-200, 1e200 }) |r| {
        var disk = try Path.circle(t.allocator, .zero, r);
        defer disk.deinit();
        const a = disk.segments.get(1).arc;
        try t.expectApproxEqAbs(@as(f64, 0.371), a.timeOf(a.at(0.371)).?, 2e-15);
    }
}

test "phase and slicing preserve the constructor radius and its tangent" {
    var path = try Path.arcs.arc(t.allocator, .zero, 5, 0.1, Arc.quarter);
    defer path.deinit();
    const a = path.segments.get(1).arc;
    try t.expectEqual(@as(f64, 5), a.radius().?);
    try t.expectEqual(@as(f64, 5), a.bounds().max.y);
    var times: [2]f64 = undefined;
    try t.expectEqual(@as(usize, 1), a.axisTimes("y", 5, &times));
    try t.expectEqual(@as(usize, 1), a.transformed(.scaling(1, -1)).axisTimes("y", -5, &times));
    const piece = a.subsegment(0.2, 0.8).reversed();
    try t.expectEqual(@as(f64, 5), piece.radius().?);
    try t.expectEqual(@as(f64, 15), piece.transformed(.scaling(-3, 3)).radius().?);
    try t.expect(piece.transformed(.scaling(-3, 2)).radius() == null);
    try t.expectEqual(@as(f64, 0), piece.transformed(.scaling(-3, 2)).circle_radius);
}

test "raw arc commands require a matching start and a valid interval" {
    var disk = try Path.circle(t.allocator, .zero, 20);
    defer disk.deinit();
    var command = disk.segments.get(1);
    command.arc.start.x += 1;
    disk.segments.set(1, command);
    try t.expectError(error.InvalidPath, Path.validateSegments(disk.segments.slice(0, 2), false));
    command.arc.start = disk.segments.get(0).move;
    command.arc.sweep = std.math.pi;
    disk.segments.set(1, command);
    try t.expectError(error.InvalidPath, Path.validateSegments(disk.segments.slice(0, 2), false));
    command.arc.sweep = 0;
    disk.segments.set(1, command);
    try t.expectError(error.InvalidPath, Path.validateSegments(disk.segments.slice(0, 2), false));
}

test "positive and negative turns split equally even one ulp past a quadrant" {
    const q = Arc.quarter;
    const angles = [_]f64{
        1e-30,                             std.math.nextAfter(f64, q, 0),     q,            std.math.nextAfter(f64, q, 2),
        std.math.nextAfter(f64, 2 * q, 4), std.math.nextAfter(f64, 3 * q, 5), std.math.tau,
    };
    for ([_]f64{ -1, 1 }) |sign| {
        for (angles, [_]usize{ 1, 1, 1, 2, 3, 4, 4 }) |angle, n| {
            const sweep = angle * sign;
            var path = try Path.arcs.arc(t.allocator, .zero, 5, 0, sweep);
            defer path.deinit();
            try t.expectEqual(n, path.segmentCount());
            var p = path.segments.get(0).move;
            for (1..path.segments.len) |index| {
                const segment = path.segments.get(index);
                const a = segment.arc;
                try t.expectEqual(p, a.start);
                try t.expectEqual(@as(f64, 5), a.radius().?);
                try t.expectEqual(sweep / @as(f64, @floatFromInt(n)), a.sweep);
                try t.expect(@abs(a.sweep) <= q);
                try t.expect(!a.end.eql(a.start));
                p = a.end;
            }
            try t.expectEqual(p, path.current.?);
            try near(.{ .x = 5 * @cos(sweep), .y = 5 * @sin(sweep) }, p);
            if (angle == 1e-30) try t.expectEqual(5 * sweep, p.y);
        }
    }
}

test "fillet and angle constructors use the same spans and retain both tangent points" {
    for ([_]f64{ -1, 1 }) |sign| {
        for ([_]f64{ -1e-10, 1e-10 }) |delta| {
            const angle = sign * (Arc.quarter + delta);
            const tip: g.Point = .{ .x = 10 * @cos(angle), .y = 10 * @sin(angle) };
            const out = try tip.normalized();
            const sweep = std.math.atan2(out.y, out.x);
            const distance = @tan(@abs(sweep) / 2);
            const start = g.Point{ .x = -distance, .y = 0 };
            const finish = out.scale(distance);
            const center = g.Point{ .x = -distance, .y = sign };
            var polygon = Path.init(t.allocator);
            defer polygon.deinit();
            try polygon.moveTo(.{ .x = -10, .y = 0 });
            try polygon.lineTo(.zero);
            try polygon.lineTo(tip);
            try polygon.close();
            var rounded = (try @import("../../path/fillet.zig").fillet(t.allocator, polygon, &.{ 0, 1, 0 })).?;
            defer rounded.deinit();
            var arc = try Path.arcs.arc(t.allocator, center, 1, -sign * Arc.quarter, sweep);
            defer arc.deinit();
            const n = arc.segmentCount();
            try t.expectEqual(@as(usize, if (delta > 0) 2 else 1), n);
            const spans = rounded.segments.slice(2, 2 + n);
            try t.expectEqual(start, spans.get(0).arc.start);
            try t.expectEqual(finish, spans.get(n - 1).arc.end);
            for (0..n) |i| {
                const actual = spans.get(i);
                const reference = arc.segments.get(i + 1);
                try t.expectEqual(reference.arc.u, actual.arc.u);
                try t.expectEqual(reference.arc.v, actual.arc.v);
                try t.expectEqual(reference.arc.sweep, actual.arc.sweep);
                try t.expectEqual(reference.arc.start, actual.arc.start);
                try near(reference.arc.end, actual.arc.end);
            }
            try Path.validateSegments(rounded.segments.view(), true);
        }
    }
}

test "fillets distinguish a tiny signed bend from exact unequal oblique rays" {
    for ([_]f64{ 0, -1e-24, 1e-24 }) |angle| {
        var polygon = Path.init(t.allocator);
        defer polygon.deinit();
        if (angle == 0) {
            try polygon.moveTo(.{ .x = -3, .y = -7 });
            try polygon.lineTo(.zero);
            try polygon.lineTo(.{ .x = 33, .y = 77 });
        } else {
            try polygon.moveTo(.{ .x = -10, .y = 0 });
            try polygon.lineTo(.zero);
            try polygon.lineTo(.{ .x = 10, .y = 10 * angle });
        }
        try polygon.lineTo(.{ .x = -10, .y = 10 });
        try polygon.close();
        var rounded = (try @import("../../path/fillet.zig").fillet(t.allocator, polygon, &.{ 0, 1, 0, 0 })).?;
        defer rounded.deinit();
        try t.expectEqual(angle != 0, rounded.hasArcs());
        if (angle != 0) {
            const a = rounded.segments.get(2).arc;
            try t.expectApproxEqRel(angle, a.sweep, 1e-15);
            try t.expect(!a.start.eql(a.end));
        }
    }
}
