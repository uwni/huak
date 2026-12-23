//! Whole-path intersections: points, or details with segment times on both paths.
const std = @import("std");
const g = @import("../geometry.zig");
const Point = g.Point;
const Path = @import("Path.zig");
const cubic_intersect = @import("cubic/intersect.zig");
const CurveReader = @import("CurveReader.zig");
const Intersection = cubic_intersect.Intersection;
const arc_intersect = @import("arc/intersect.zig");

/// Keep the native tag until after dispatch. Authored cubic controls
/// remain polynomial even if they equal the rounded thirds of a line.
pub fn spans(allocator: std.mem.Allocator, a: Path.Curve, b: Path.Curve, tolerance: f64) ![]Intersection {
    if (a == .arc or b == .arc) return arc_intersect.intersections(allocator, a, b, tolerance);
    return polynomial(allocator, a, b, tolerance);
}

pub fn polynomial(allocator: std.mem.Allocator, a: Path.Curve, b: Path.Curve, tolerance: f64) ![]Intersection {
    const line = @import("line_intersect.zig");
    if (a == .line and !a.start().eql(a.end())) return line.intersect(allocator, a.start(), a.end(), b.toCubic(), b == .line, tolerance);
    if (b == .line and !b.start().eql(b.end())) {
        const hits = try line.intersect(allocator, b.start(), b.end(), a.toCubic(), a == .line, tolerance);
        for (hits) |*hit| std.mem.swap(f64, &hit.a, &hit.b);
        return hits;
    }
    return cubic_intersect.nonlinear(allocator, a.toCubic(), b.toCubic(), tolerance);
}

/// Distinct roots of one pair cannot be an ordinary duplicate from
/// adjacent spans. Check after adding whole-path offsets, which can
/// erase local bits or move an interior observation onto a node.
pub fn checkTimes(hits: []const Intersection, x: f64, y: f64) !void {
    for (hits, 0..) |hit, i| {
        const a = x + hit.a;
        const b = y + hit.b;
        if (hit.a > 0 and hit.a < 1 and (a == x or a == x + 1)) return error.ResolutionLimit;
        if (hit.b > 0 and hit.b < 1 and (b == y or b == y + 1)) return error.ResolutionLimit;
        for (hits[0..i]) |old| if (old.a + x == a and old.b + y == b) return error.ResolutionLimit;
    }
}

/// All distinct spatial intersections, visiting each self segment against
/// each other segment in traversal order; points are not globally sorted
/// by self's parameter. The caller owns the result. Residual checks and
/// coincident/unresolved curve diagnostics come from the span solvers;
/// points within tolerance are merged, including shared segment endpoints.
pub fn intersections(self: Path, allocator: std.mem.Allocator, other: Path, tolerance: f64) ![]Point {
    return collectIntersections(self, Point, allocator, other, tolerance);
}

/// Intersections ordered by each path's drawable-segment time, a then b.
/// MOVE and zero-length CLOSE consume no time; a nonzero CLOSE consumes
/// one segment. Closed start/end times remain distinct. Spatial tolerance
/// belongs only to the span solvers, never to parameter deduplication.
/// Only exactly equal parameter pairs and root points are merged, so
/// disconnected endpoints at the same integer time remain distinguishable.
/// The caller owns the result; point retains the underlying solver's value.
pub fn intersectionDetails(self: Path, allocator: std.mem.Allocator, other: Path, tolerance: f64) ![]Intersection {
    return collectIntersections(self, Intersection, allocator, other, tolerance);
}

fn collectIntersections(self: Path, comptime Result: type, allocator: std.mem.Allocator, other: Path, tolerance: f64) ![]Result {
    if (!std.math.isFinite(tolerance) or tolerance <= 0) return error.NonFinite;
    var result: std.ArrayList(Result) = .empty;
    errdefer result.deinit(allocator);
    const first_count = self.segmentCount();
    const second_count = other.segmentCount();
    var outer: CurveReader = .{ .segments = self.segments.view() };
    for (0..first_count) |i| {
        const first = (try outer.read(0)).curve;
        var inner: CurveReader = .{ .segments = other.segments.view() };
        for (0..second_count) |j| {
            const second = (try inner.read(0)).curve;
            const hits = try spans(allocator, first, second, tolerance);
            defer allocator.free(hits);
            if (Result == Intersection) try checkTimes(hits, @floatFromInt(i), @floatFromInt(j));
            for (hits) |hit| {
                var value: Result = if (Result == Point) hit.point else hit;
                if (Result == Intersection) {
                    value.a += @floatFromInt(i);
                    value.b += @floatFromInt(j);
                }
                var duplicate = false;
                for (result.items) |old| {
                    if (if (Result == Point) old.distance(value) <= tolerance else old.a == value.a and old.b == value.b and old.point.eql(value.point)) {
                        duplicate = true;
                        break;
                    }
                }
                if (!duplicate) try result.append(allocator, value);
            }
        }
    }
    if (Result == Intersection) std.mem.sort(Intersection, result.items, {}, struct {
        fn less(_: void, left: Intersection, right: Intersection) bool {
            return left.a < right.a or (left.a == right.a and left.b < right.b);
        }
    }.less);
    return result.toOwnedSlice(allocator);
}
