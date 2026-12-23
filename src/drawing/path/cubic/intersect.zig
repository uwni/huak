//! Line/cubic and cubic/cubic intersection with parameters on both curves; no path involved.
const std = @import("std");
const g = @import("../../geometry.zig");
const Point = g.Point;
const Cubic = g.Cubic;

pub const Intersection = struct {
    point: Point,
    a: f64,
    b: f64,
    /// Order of a certified interior contact. At nodes the incident
    /// branches, including adjacent segments, determine transversality.
    multiplicity: ?u8 = null,
};

/// Intersections with a finite line segment. a is line parameter; b is cubic
/// parameter. A line-point is rejected explicitly. Collinear overlap is an
/// explicit error, since it has infinitely many intersections.
pub fn intersectLineCubic(allocator: std.mem.Allocator, start: Point, end: Point, curve: Cubic) ![]Intersection {
    return intersectLineCubicTolerance(allocator, start, end, curve, null);
}

fn intersectLineCubicTolerance(allocator: std.mem.Allocator, start: Point, end: Point, curve: Cubic, tolerance: ?f64) ![]Intersection {
    return @import("../line_intersect.zig").intersect(allocator, start, end, curve, linearCurve(curve), tolerance);
}

fn sameCurve(a: Cubic, b: Cubic) bool {
    return a.p0.eql(b.p0) and a.p1.eql(b.p1) and a.p2.eql(b.p2) and a.p3.eql(b.p3);
}

pub fn pointCurve(curve: Cubic) bool {
    return curve.p0.eql(curve.p1) and curve.p0.eql(curve.p2) and curve.p0.eql(curve.p3);
}

fn linearCurve(curve: Cubic) bool {
    const line = Cubic.line(curve.p0, curve.p3);
    return curve.p1.eql(line.p1) and curve.p2.eql(line.p2);
}

/// Raw Cubic.line constructors represent finite lines. Native paths
/// dispatch by their original span tags. Tolerance limits the output
/// residual, never the number of distinct parameter pairs.
pub fn intersectCubics(allocator: std.mem.Allocator, a: Cubic, b: Cubic, tolerance: f64) ![]Intersection {
    if (!a.isFinite() or !b.isFinite() or !std.math.isFinite(tolerance) or tolerance <= 0) return error.NonFinite;
    if (linearCurve(a) and a.p0.distance(a.p3) != 0) return intersectLineCubicTolerance(allocator, a.p0, a.p3, b, tolerance);
    if (linearCurve(b) and b.p0.distance(b.p3) != 0) {
        const hits = try intersectLineCubicTolerance(allocator, b.p0, b.p3, a, tolerance);
        for (hits) |*hit| std.mem.swap(f64, &hit.a, &hit.b);
        return hits;
    }
    return nonlinear(allocator, a, b, tolerance);
}

pub fn nonlinear(allocator: std.mem.Allocator, a: Cubic, b: Cubic, tolerance: f64) ![]Intersection {
    if (pointCurve(a) and pointCurve(b)) {
        if (!a.p0.eql(b.p0)) return allocator.alloc(Intersection, 0);
        return allocator.dupe(Intersection, &.{.{ .point = a.p0, .a = 0, .b = 0 }});
    }
    if (sameCurve(a, b) or sameCurve(a, b.reversed())) return error.CoincidentCurves;
    if (try @import("../SharedProjection.zig").intersections(allocator, a, b, tolerance)) |hits| return hits;
    return @import("Pair.zig").solve(allocator, a, b, tolerance);
}
