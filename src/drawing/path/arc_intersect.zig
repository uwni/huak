//! Intersections involving affine circular spans. The common conic equation
//! in frame (u,v) is cross(p-c,v)^2 + cross(u,p-c)^2 = cross(u,v)^2.
//! Evaluate products in f128 before scaling to the shared Bernstein solver
//! so small unit systems and large translations do not change the equation.
const std = @import("std");
const g = @import("../geometry.zig");
const Path = @import("Path.zig");
const cubic = @import("cubic_intersect.zig");
const arc_roots = @import("arc_roots.zig");
const canonicalTime = @import("crossings/self_intersection.zig").canonicalTime;
const Arc = Path.Arc;
const Span = Path.Curve;
const Point = g.Point;
const Hit = cubic.Intersection;
const Allocator = std.mem.Allocator;

const Vec = [2]f128;
fn wide(p: Point) Vec {
    return .{ p.x, p.y };
}
fn narrow(p: Vec) Point {
    return .{ .x = @floatCast(p[0]), .y = @floatCast(p[1]) };
}
fn scale(v: Vec, s: f128) Vec {
    return .{ v[0] * s, v[1] * s };
}
fn addPoints(v: Vec, w: Vec) Vec {
    return .{ v[0] + w[0], v[1] + w[1] };
}
fn sub(v: Vec, w: Vec) Vec {
    return .{ v[0] - w[0], v[1] - w[1] };
}
fn dot(a: Vec, b: Vec) f128 {
    return a[0] * b[0] + a[1] * b[1];
}
fn cross(a: Vec, b: Vec) f128 {
    return a[0] * b[1] - a[1] * b[0];
}
fn determinant(a: Arc) f128 {
    return cross(wide(a.u), wide(a.v));
}

/// In a circular frame the angle only determines membership. Use the
/// same radius for every solver: recomputing r² from sin/cos components
/// at a different phase could turn a tangent into two roots or none.
const Equation = struct {
    arc: Arc,
    circular: bool,
    scale2: f128,

    fn init(a: Arc) Equation {
        const radius = a.radius();
        const size: f128 = if (radius) |r| r else determinant(a);
        return .{ .arc = a, .circular = radius != null, .scale2 = size * size };
    }

    fn map(self: Equation, p: Vec) Vec {
        if (self.circular) return p;
        return .{ cross(p, wide(self.arc.v)), cross(wide(self.arc.u), p) };
    }
};

const Query = struct {
    allocator: Allocator,
    tolerance: f64,
    hits: std.ArrayList(Hit) = .empty,

    fn add(self: *Query, a: Arc, b: Span, ta: f64, tb: f64) !void {
        const x = canonicalTime(ta);
        const y = canonicalTime(tb);
        if (x < 0 or x > 1 or y < 0 or y > 1) return;
        const p = a.at(x);
        const q = b.at(y);
        if (!p.isFinite() or !q.isFinite() or p.distance(q) > self.tolerance) return error.ResolutionLimit;
        for (self.hits.items) |hit| if (hit.a == x and hit.b == y) return;
        // The same shared endpoint must carry bit-identical coordinates
        // on adjacent spans, including at the start/end of a closed path.
        const point = if (x == 0 or x == 1) p else if (y == 0 or y == 1) q else p.lerp(q, 0.5);
        try self.hits.append(self.allocator, .{ .a = x, .b = y, .point = point });
    }

    fn onArc(self: *Query, a: Arc, b: Span, t: f64) !void {
        const u = canonicalTime(t);
        if (u < 0 or u > 1) return;
        const point = b.at(u);
        const time = a.timeOf(point) orelse return;
        try self.add(a, b, time, u);
    }

    /// Complete the square in the conic's unit frame. Use the cross
    /// product to measure distance to the line even near a tangent.
    fn line(self: *Query, a: Arc, b: Span) !void {
        const start = wide(b.line[0]);
        const equation = Equation.init(a);
        const origin = equation.map(sub(start, wide(a.center)));
        const axis = equation.map(sub(wide(b.line[1]), start));
        const len2 = dot(axis, axis);
        if (len2 == 0) {
            if (dot(origin, origin) == equation.scale2) try self.onArc(a, b, 0);
            return;
        }
        const normal = cross(origin, axis);
        const discriminant = equation.scale2 * len2 - normal * normal;
        if (discriminant < 0) return;
        const projection = -dot(origin, axis);
        const half = @sqrt(discriminant);
        try self.onArc(a, b, @floatCast((projection - half) / len2));
        if (half > 0) try self.onArc(a, b, @floatCast((projection + half) / len2));
    }

    fn circles(self: *Query, a: Arc, b: Span, ra: f128, rb: f128) !void {
        const other = b.arc;
        const d = sub(wide(other.center), wide(a.center));
        const distance2 = dot(d, d);
        if (distance2 == 0) {
            if (ra == rb) try self.coaxial(a, b);
            return;
        }
        const outside = (ra + rb) * (ra + rb) - distance2;
        const inside = distance2 - (ra - rb) * (ra - rb);
        if (outside < 0 or inside < 0) return;
        const foot = addPoints(wide(a.center), scale(d, (distance2 + (ra - rb) * (ra + rb)) / (2 * distance2)));
        const delta = scale(.{ -d[1], d[0] }, @sqrt(outside * inside) / (2 * distance2));
        for ([_]Vec{ sub(foot, delta), addPoints(foot, delta) }) |position| {
            const p = narrow(position);
            const ta = a.timeOf(p) orelse continue;
            const tb = other.timeOf(p) orelse continue;
            try self.add(a, b, ta, tb);
        }
    }

    /// On identical ellipses an interval overlap contains an endpoint
    /// inside the other span, or both spans have the same two ends.
    fn coaxial(self: *Query, a: Arc, b: Span) !void {
        const other = b.arc;
        for ([_]f64{ 0, 1 }) |t| {
            if (a.timeOf(other.at(t))) |u| {
                const x = canonicalTime(u);
                if (x > 0 and x < 1) return error.CoincidentCurves;
                try self.add(a, b, x, t);
            }
            if (other.timeOf(a.at(t))) |u| {
                const y = canonicalTime(u);
                if (y > 0 and y < 1) return error.CoincidentCurves;
                try self.add(a, b, t, y);
            }
        }
        if (self.hits.items.len > 1) return error.CoincidentCurves;
    }

    fn regular(self: *Query, a: Arc, b: Span) !void {
        if (b == .arc) {
            const other = b.arc;
            if (a.radius()) |ra| {
                if (other.radius()) |rb| return self.circles(a, b, ra, rb);
            } else if (sameEllipse(a, other)) return self.coaxial(a, b);
            // The signed quarter in this frame is rational in t=tan(|θ|/2).
            // Use the entire quarter, then filter by the source sweep. Its
            // homogeneous controls and weights need no trigonometric
            // rounding, which would split or erase double roots.
            const center = sub(wide(other.center), wide(a.center));
            const v = scale(wide(other.v), if (other.sweep > 0) 1 else -1);
            const start = addPoints(center, wide(other.u));
            return self.implicit(a, b, 2, .{ start, addPoints(start, v), scale(addPoints(center, v), 2) }, .{ 1, 1, 2 });
        }
        if (b == .line) return self.line(a, b);
        const c = wide(a.center);
        return self.implicit(a, b, 3, .{ sub(wide(b.cubic.p0), c), sub(wide(b.cubic.p1), c), sub(wide(b.cubic.p2), c), sub(wide(b.cubic.p3), c) }, .{ 1, 1, 1, 1 });
    }

    /// Substitute a homogeneous degree-n Bernstein span into the implicit
    /// equation, yielding a quartic (arc) or sextic (polynomial cubic).
    fn implicit(self: *Query, a: Arc, b: Span, comptime n: usize, points: [n + 1]Vec, weights: [n + 1]f128) !void {
        const factors = if (n == 2) [_]f128{ 1, 2, 1 } else [_]f128{ 1, 3, 3, 1 };
        const divisor = if (n == 2) [_]f128{ 1, 4, 6, 4, 1 } else [_]f128{ 1, 6, 15, 20, 15, 6, 1 };
        const equation = Equation.init(a);
        var controls: [n + 1]Vec = undefined;
        for (&controls, points) |*out, p| out.* = equation.map(p);
        var coefficients: [2 * n + 1]f128 = @splat(0);
        for (controls, 0..) |p, i| {
            for (controls, 0..) |q, j| {
                coefficients[i + j] += factors[i] * factors[j] * (dot(p, q) - equation.scale2 * weights[i] * weights[j]);
            }
        }
        var max: f128 = 0;
        for (&coefficients, divisor) |*value, d| {
            value.* /= d;
            max = @max(max, @abs(value.*));
        }
        if (max == 0) {
            if (b == .arc) return self.coaxial(a, b);
            // A constant cubic can be a single point on the ellipse.
            return self.onArc(a, b, 0);
        }
        var roots: std.ArrayList(f64) = .empty;
        defer roots.deinit(self.allocator);
        try arc_roots.solve(self.allocator, &coefficients, &roots);
        for (roots.items) |t| {
            const time = if (b == .arc) 2 * std.math.atan(t) / @abs(b.arc.sweep) else t;
            try self.onArc(a, b, time);
        }
    }
};

fn sameEllipse(a: Arc, b: Arc) bool {
    if (!a.center.eql(b.center)) return false;
    // Rotating or reversing the phase of an ellipse leaves A*A^T unchanged.
    const rows = struct {
        fn matrix(span: Arc) [3]f128 {
            const x = Vec{ span.u.x, span.v.x };
            const y = Vec{ span.u.y, span.v.y };
            return .{ dot(x, x), dot(x, y), dot(y, y) };
        }
    }.matrix;
    const x = rows(a);
    const y = rows(b);
    if (std.meta.eql(x, y)) return true;
    // Subdivision rotates the frame with sin/cos and two products per
    // component. Only allow that roundoff when the phase actually changed.
    // Compare each row product at its own scale, independently of translation
    // and of the caller's spatial tolerance.
    if (cross(wide(a.u), wide(b.u)) == 0 or cross(wide(a.u), wide(b.v)) == 0) return false;
    const roundoff = 8 * std.math.floatEps(f64);
    const xx = @max(x[0], y[0]);
    const yy = @max(x[2], y[2]);
    return @abs(x[0] - y[0]) <= roundoff * xx and
        @abs(x[2] - y[2]) <= roundoff * yy and
        @abs(x[1] - y[1]) <= roundoff * @sqrt(xx * yy);
}

/// A non-singular quarter is injective. A rank-one projection retraces
/// an interval exactly when its tangent reverses along the support line.
pub fn retraces(a: Arc) bool {
    return determinant(a) == 0 and dot(wide(a.derivative(0)), wide(a.derivative(1))) < 0;
}

fn collapsed(span: Span) Span {
    if (span != .arc) return span;
    const a = span.arc;
    if (determinant(a) != 0 and a.sweep != 0) return span;
    var box = a.bounds();
    const axis = if (a.u.norm() > a.v.norm()) a.u else a.v;
    if ((axis.x < 0) != (axis.y < 0)) std.mem.swap(f64, &box.min.y, &box.max.y);
    return .{ .line = .{ box.min, box.max } };
}

fn times(input: Span, support: Span, t: f64, point: Point, result: *[2]f64) []const f64 {
    if (input != .arc or support == .arc) {
        result[0] = t;
        return result[0..1];
    }
    const arc = input.arc;
    const size = support.line[1].sub(support.line[0]);
    if (size.eql(.zero)) {
        result[0] = 0;
        return result[0..1];
    }
    const count = if (@abs(size.x) >= @abs(size.y)) arc.axisTimes("x", point.x, result) else arc.axisTimes("y", point.y, result);
    return result[0..count];
}

pub fn intersections(allocator: Allocator, first: Span, second: Span, tolerance: f64) ![]Hit {
    const a = collapsed(first);
    const b = collapsed(second);
    const box_a = if (a == .arc) a.arc.bounds() else a.toCubic().controlBounds();
    const box_b = if (b == .arc) b.arc.bounds() else b.toCubic().controlBounds();
    if (!box_a.overlaps(box_b, tolerance)) return allocator.alloc(Hit, 0);
    var query: Query = .{ .allocator = allocator, .tolerance = tolerance };
    defer query.hits.deinit(allocator);
    // For a circle against an ellipse, put the known radius on the
    // implicit side regardless of the order of the two paths.
    if (b == .arc and (a != .arc or (a.arc.radius() == null and b.arc.radius() != null))) {
        try query.regular(b.arc, a);
        for (query.hits.items) |*hit| std.mem.swap(f64, &hit.a, &hit.b);
    } else if (a == .arc) {
        try query.regular(a.arc, b);
    } else {
        const hits = try cubic.intersectCubics(allocator, a.toCubic(), b.toCubic(), tolerance);
        defer allocator.free(hits);
        try query.hits.appendSlice(allocator, hits);
    }
    if ((first == .arc and a != .arc) or (second == .arc and b != .arc)) {
        var mapped: std.ArrayList(Hit) = .empty;
        defer mapped.deinit(allocator);
        for (query.hits.items) |hit| {
            var first_times: [2]f64 = undefined;
            var second_times: [2]f64 = undefined;
            for (times(first, a, hit.a, hit.point, &first_times)) |x| {
                for (times(second, b, hit.b, hit.point, &second_times)) |y| {
                    if (first.at(x).distance(second.at(y)) > tolerance) return error.ResolutionLimit;
                    try mapped.append(allocator, .{ .a = x, .b = y, .point = hit.point });
                }
            }
        }
        std.mem.swap(std.ArrayList(Hit), &mapped, &query.hits);
    }
    return query.hits.toOwnedSlice(allocator);
}
