//! Intersections with a finite segment. The implicit equation decides
//! multiplicity on the supporting line. A second coordinate, evaluated
//! before rounding the source parameter, clips to the segment.
const std = @import("std");
const algebra = @import("../algebra.zig");
const g = @import("../geometry.zig");
const cubic = @import("cubic_intersect.zig");
const equation = @import("equation.zig");
const Hit = cubic.Intersection;
const Point = g.Point;
const Cubic = g.Cubic;
const Q = algebra.Rational;
const Ball = algebra.Ball;
const Root = algebra.sturm.Root;
const Proof = equation.Proof;
const Allocator = std.mem.Allocator;

const Segment = struct {
    start: Point,
    end: Point,
    x: bool,

    fn init(a: Point, b: Point) Segment {
        return .{ .start = a, .end = b, .x = @abs(b.x - a.x) >= @abs(b.y - a.y) };
    }
    fn axis(s: Segment, p: Point) f64 {
        return if (s.x) p.x else p.y;
    }
    fn parameter(s: Segment, p: Point) f64 {
        const origin = s.axis(s.start);
        const d = s.axis(s.end) - origin;
        if (std.math.isFinite(d)) return (s.axis(p) - origin) / d;
        return @floatCast((@as(f128, s.axis(p)) - origin) / (@as(f128, s.axis(s.end)) - origin));
    }
    fn contains(s: Segment, p: Point) bool {
        const a = s.axis(s.start);
        const b = s.axis(s.end);
        return s.axis(p) >= @min(a, b) and s.axis(p) <= @max(a, b);
    }
};

fn valid(s: Segment, hit: Hit, limit: ?f64) bool {
    if (!hit.point.isFinite() or !(hit.a >= 0 and hit.a <= 1 and hit.b >= 0 and hit.b <= 1)) return false;
    return if (limit) |tol| hit.point.distance(s.start.lerp(s.end, hit.a)) <= tol else true;
}

fn contact(s: Segment, p: Point, t: f64, limit: ?f64) !Hit {
    const hit: Hit = .{ .point = p, .a = s.parameter(p), .b = t };
    if (!valid(s, hit, limit)) return error.ResolutionLimit;
    if ((hit.a == 0 and !p.eql(s.start)) or (hit.a == 1 and !p.eql(s.end))) return error.ResolutionLimit;
    return hit;
}

/// If a nonconstant polynomial on the support touches the interval
/// without entering it, all interior contacts have even multiplicity.
fn collinear(proof: *Proof, s: Segment, points: [4]Point, limit: ?f64, out: *[3]Hit) !usize {
    const low = @min(s.axis(s.start), s.axis(s.end));
    const high = @max(s.axis(s.start), s.axis(s.end));
    const x = s.axis(points[0]);
    if (x > low and x < high) return error.CoincidentCurves;
    const left = x <= low;
    const edge = if (left) low else high;
    var first = true;
    var crosses = false;
    for (points) |p| {
        if (s.axis(p) == edge) continue;
        if ((s.axis(p) > edge) == left) {
            if (first) return error.CoincidentCurves;
            crosses = true;
        }
        first = false;
    }
    var count: usize = 0;
    if (!crosses) {
        for ([_]usize{ 0, 3 }) |i| if (s.axis(points[i]) == edge) {
            out[count] = try contact(s, points[i], if (i == 0) 0 else 1, limit);
            count += 1;
        };
        return count;
    }
    const a = proof.arena.allocator();
    const q = try Q.from(a, edge);
    var p: [4]Q = undefined;
    for (&p, points) |*c, point| c.* = try (try Q.from(a, s.axis(point))).sub(q);
    var storage: [3]Root = undefined;
    const roots = try proof.roots(3, p, &storage) orelse return error.CoincidentCurves;
    for (roots) |root| {
        if (!(root.exact() and (root.low == 0 or root.low == 1)) and root.multiplicity.? % 2 != 0)
            return error.CoincidentCurves;
        const t = try equation.time(proof, root);
        out[count] = try contact(s, if (edge == s.axis(s.start)) s.start else s.end, t, limit);
        count += 1;
    }
    return count;
}

fn evaluate(p: []const Q, t: Q) !Q {
    var i = p.len - 1;
    var v = p[i];
    while (i > 0) {
        i -= 1;
        v = try (try v.mul(t)).add(p[i]);
    }
    return v;
}

fn interpolate(a: Allocator, start: f64, end: f64, u: Q) !f64 {
    const x = try Q.from(a, start);
    const d = try (try Q.from(a, end)).sub(x);
    return (try x.add(try d.mul(u))).float();
}

// The derivative of a degree-n Bernstein polynomial is bounded by
// n times the largest adjacent control difference. This gives a certified
// segment-coordinate enclosure even at stationary or repeated roots.
fn project(proof: *Proof, s: Segment, points: anytype, roots: []const Root, limit: ?f64, out: *[3]Hit) !usize {
    const n = points.len - 1;
    const a = proof.arena.allocator();
    const start = try Q.from(a, s.axis(s.start));
    const delta = try (try Q.from(a, s.axis(s.end))).sub(start);
    const length = if (delta.negative()) delta.neg() else delta;
    var positions: [n + 1]Q = undefined;
    var speed = try Q.from(a, 0);
    for (&positions, points, 0..) |*pos, p, i| {
        const d = try (try Q.from(a, s.axis(p))).sub(start);
        pos.* = if (delta.negative()) d.neg() else d;
        if (i > 0) {
            const step = try pos.sub(positions[i - 1]);
            const size = if (step.negative()) step.neg() else step;
            if (try speed.less(size)) speed = size;
        }
    }
    speed = try speed.mul(try Q.from(a, n));
    const polynomial = try algebra.power.fromBernstein(n, positions);
    var count: usize = 0;
    next: for (roots) |root| {
        var refined = root;
        var bracket: algebra.sturm.Local = if (try proof.isolation.rationalRoot(root)) |t|
            .{ .low = t, .high = t }
        else
            try proof.isolation.refine(root, if (root.local != null) 64 else 1);
        var checked = [_]bool{ false, false };
        while (true) {
            const mid = try (try bracket.low.add(bracket.high)).mul(try Q.from(a, 0.5));
            const radius = try (try bracket.high.sub(bracket.low)).mul(speed);
            const x = try evaluate(&polynomial, mid);
            const y = try length.sub(x);
            var u: ?Q = null;
            for ([_]Q{ x, y }, 0..) |side, i| {
                if ((try side.add(radius)).negative()) continue :next;
                if (try radius.less(side) or checked[i]) continue;
                checked[i] = true;
                var edge = polynomial;
                if (i == 1) edge[0] = try edge[0].sub(length);
                if (try proof.isolation.vanishes(root, &edge)) {
                    u = try Q.from(a, @floatFromInt(i));
                    break;
                }
            }
            if (u == null) {
                const nearest = if (try x.less(y)) x else y;
                if (!nearest.negative() and (radius.zero() or try radius.less(try nearest.mul(try Q.from(a, 0x1p-55))))) {
                    u = try x.div(length);
                } else {
                    refined.local = &bracket;
                    bracket = try proof.isolation.refine(refined, 64);
                    continue;
                }
            }
            const point: Point = .{ .x = try interpolate(a, s.start.x, s.end.x, u.?), .y = try interpolate(a, s.start.y, s.end.y, u.?) };
            const hit: Hit = .{ .point = point, .a = try equation.narrow(u.?), .b = try equation.narrow(mid), .multiplicity = @intCast(root.multiplicity.?) };
            if (!valid(s, hit, limit)) return error.ResolutionLimit;
            out[count] = hit;
            count += 1;
            break;
        }
    }
    return count;
}

fn ratio(values: [2]Ball) ?f64 {
    for (values) |v| if (v.radius > @abs(v.value) * (16 * std.math.floatEps(f64))) return null;
    const d = values[0].value - values[1].value;
    const t = values[0].value / d;
    if (!(t > 0 and t < 1)) return null;
    return t;
}

fn lines(allocator: Allocator, s: Segment, points: [2]Point, limit: ?f64, out: *[3]Hit) !?usize {
    const b = Segment.init(points[0], points[1]);
    const a0 = g.orientation(s.start, s.end, b.start);
    const a1 = g.orientation(s.start, s.end, b.end);
    if (a0 == a1) {
        if (a0 != .eq) return 0;
        const lo = @max(@min(s.axis(s.start), s.axis(s.end)), @min(s.axis(b.start), s.axis(b.end)));
        const hi = @min(@max(s.axis(s.start), s.axis(s.end)), @max(s.axis(b.start), s.axis(b.end)));
        if (lo < hi) return error.CoincidentCurves;
        if (lo > hi) return 0;
    }
    const b0 = g.orientation(b.start, b.end, s.start);
    const b1 = g.orientation(b.start, b.end, s.end);
    if (b0 == b1 and b0 != .eq) return 0;
    for (points, [_]std.math.Order{ a0, a1 }, 0..) |p, order, i| {
        if (order == .eq and s.contains(p)) {
            out[0] = try contact(s, p, @floatFromInt(i), limit);
            return 1;
        }
    }
    const ends = [_]Point{ s.start, s.end };
    for (ends, [_]std.math.Order{ b0, b1 }, 0..) |p, order, i| {
        if (order == .eq and b.contains(p)) {
            out[0] = try contact(b, p, @floatFromInt(i), limit);
            std.mem.swap(f64, &out[0].a, &out[0].b);
            return 1;
        }
    }
    const t = ratio(try equation.line(Ball, allocator, s.start, s.end, points)) orelse return null;
    const u = ratio(try equation.line(Ball, allocator, b.start, b.end, ends)) orelse return null;
    out[0] = .{ .point = b.start.lerp(b.end, t), .a = u, .b = t, .multiplicity = 1 };
    return if (valid(s, out[0], limit)) 1 else null;
}

fn filtered(allocator: Allocator, s: Segment, c: Cubic, points: [4]Point, limit: ?f64, out: *[3]Hit) !?usize {
    var values = try equation.line(Ball, allocator, s.start, s.end, points);
    var magnitude: f64 = 0;
    for (&values, points) |*v, p| {
        if (v.sign() == null and g.orientation(s.start, s.end, p) == .eq) v.* = .{ .value = 0 };
        magnitude = @max(magnitude, @abs(s.axis(p)));
    }
    var buffer: [3]algebra.filtered_roots.Estimate = undefined;
    const roots = algebra.filtered_roots.solve(3, values, &buffer) orelse return null;
    var count: usize = 0;
    for (roots) |r| {
        const point = c.at(r.t);
        if (r.t == 0 or r.t == 1) {
            if (!s.contains(point)) continue;
        } else {
            // |C'| <= 3 max |P[i+1]-P[i]| <= 6 max |P| per axis.
            // Also cover rounding in the three convex interpolation steps.
            const radius = (8 * r.radius + 32 * std.math.floatEps(f64)) * magnitude + 32 * std.math.floatMin(f64);
            const x = s.axis(point);
            const lo = @min(s.axis(s.start), s.axis(s.end));
            const hi = @max(s.axis(s.start), s.axis(s.end));
            if (x < lo - radius or x > hi + radius) continue;
            if (!(x > lo + radius and x < hi - radius)) return null;
        }
        const hit: Hit = .{ .point = point, .a = s.parameter(point), .b = r.t, .multiplicity = r.multiplicity };
        if (!valid(s, hit, limit) or (hit.a == 0 and !point.eql(s.start)) or (hit.a == 1 and !point.eql(s.end))) return null;
        out[count] = hit;
        count += 1;
    }
    return count;
}

noinline fn exact(proof: *Proof, s: Segment, points: anytype, limit: ?f64, out: *[3]Hit) !usize {
    const n = points.len - 1;
    const controls = try equation.line(Q, proof.arena.allocator(), s.start, s.end, points);
    var buffer: [n]Root = undefined;
    const roots = try proof.roots(n, controls, &buffer) orelse {
        if (n == 1) return error.CoincidentCurves;
        return collinear(proof, s, points, limit, out);
    };
    if (roots.len == 0) return 0;
    return project(proof, s, points, roots, limit, out);
}

pub fn intersect(allocator: Allocator, start: Point, end: Point, curve: Cubic, linear: bool, limit: ?f64) ![]Hit {
    if (!start.isFinite() or !end.isFinite() or !curve.isFinite()) return error.NonFinite;
    if (start.eql(end)) return error.DegenerateLine;
    const s = Segment.init(start, end);
    if (cubic.pointCurve(curve)) {
        const p = curve.p0;
        if (!s.contains(p) or g.orientation(start, end, p) != .eq) return allocator.alloc(Hit, 0);
        return allocator.dupe(Hit, &.{try contact(s, p, 0, limit)});
    }
    const ends = [_]Point{ curve.p0, curve.p3 };
    const points = [_]Point{ curve.p0, curve.p1, curve.p2, curve.p3 };
    var out: [3]Hit = undefined;
    const fast = if (linear) try lines(allocator, s, ends, limit, &out) else try filtered(allocator, s, curve, points, limit, &out);
    const count = fast orelse blk: {
        var proof: Proof = undefined;
        proof.init(allocator);
        defer proof.deinit();
        const solved = if (linear) exact(&proof, s, ends, limit, &out) else exact(&proof, s, points, limit, &out);
        break :blk solved catch |err| switch (err) {
            error.CoincidentCurves => return error.CoincidentCurves,
            else => return proof.failure(err),
        };
    };
    for (out[0..count]) |*v| if (v.a == 0 or v.a == 1 or v.b == 0 or v.b == 1) {
        v.multiplicity = null;
    };
    if (limit) |tol| for (out[0..count]) |hit| {
        const target = start.lerp(end, hit.a);
        const point = if (linear) curve.p0.lerp(curve.p3, hit.b) else curve.at(hit.b);
        if (point.isFinite() and point.distance(hit.point) <= tol and point.distance(target) <= tol) continue;
        return error.ResolutionLimit;
    };
    return allocator.dupe(Hit, out[0..count]);
}
