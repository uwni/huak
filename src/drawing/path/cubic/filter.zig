//! A bounded proof on a partition of the parameter square. A single
//! unresolved rectangle invalidates the whole filter, including prior hits.
const std = @import("std");
const g = @import("../../geometry.zig");
const algebra = @import("../../algebra.zig");
const Ball = algebra.Ball;
const V = @import("../equation.zig").Vector(Ball);
const Pair = @import("Pair.zig");

const Span = struct {
    p: [4]V,
    lo: f64 = 0,
    hi: f64 = 1,

    fn init(c: g.Cubic) Span {
        var s: Span = .{ .p = undefined };
        for (&s.p, [_]g.Point{ c.p0, c.p1, c.p2, c.p3 }) |*q, p| q.* = .{ .x = .{ .value = p.x }, .y = .{ .value = p.y } };
        return s;
    }

    fn split(s: *const Span) [2]Span {
        const mid = (s.lo + s.hi) * 0.5;
        var left: Span = .{ .p = undefined, .lo = s.lo, .hi = mid };
        var right: Span = .{ .p = s.p, .lo = mid, .hi = s.hi };
        for (0..3) |i| {
            left.p[i] = right.p[0];
            for (0..3 - i) |j| {
                const p = right.p[j];
                const q = right.p[j + 1];
                right.p[j] = .{ .x = p.x.midpoint(q.x), .y = p.y.midpoint(q.y) };
            }
        }
        left.p[3] = right.p[0];
        return .{ left, right };
    }

    fn bounds(s: *const Span) ?g.BBox {
        var box: g.BBox = undefined;
        inline for (.{ "x", "y" }) |axis| {
            var lo = std.math.inf(f64);
            var hi = -std.math.inf(f64);
            for (s.p) |p| {
                const v = @field(p, axis);
                if (!std.math.isFinite(v.value) or !std.math.isFinite(v.radius)) return null;
                lo = @min(lo, if (v.radius == 0) v.value else algebra.Bounds.down(v.value - v.radius));
                hi = @max(hi, if (v.radius == 0) v.value else algebra.Bounds.up(v.value + v.radius));
            }
            @field(box.min, axis) = lo;
            @field(box.max, axis) = hi;
        }
        return box;
    }
};

fn sub(a: V, b: V) V {
    return a.sub(b) catch unreachable;
}

fn sign(a: V, b: V) ?std.math.Order {
    const s = (a.cross(b) catch unreachable).sign() orelse return null;
    return if (s == .eq) null else s;
}

// Project the difference onto the normal to the other chord. Opposite
// strict signs on each pair of faces imply existence by Poincaré–Miranda.
fn bracket(a: *const Span, b: *const Span) bool {
    const d = sub(b.p[3], b.p[0]);
    const first = sign(d, sub(a.p[0], b.p[0])) orelse return false;
    for (b.p[1..3]) |p| if (sign(d, sub(a.p[0], p)) != first) return false;
    for (b.p[0..3]) |p| if (sign(d, sub(a.p[3], p)) != first.invert()) return false;
    return true;
}

// Every secant is an integral of derivatives, hence a positive
// combination of the edge vectors. A strict common determinant sign
// rules out parallel secants and proves uniqueness and transversality.
fn regular(a: *const Span, b: *const Span) bool {
    var edge: [3]V = undefined;
    for (&edge, 0..) |*d, i| d.* = sub(b.p[i + 1], b.p[i]);
    const s = sign(sub(a.p[1], a.p[0]), edge[0]) orelse return false;
    for (0..3) |i| {
        const d = sub(a.p[i + 1], a.p[i]);
        for (edge) |v| if (sign(d, v) != s) return false;
    }
    return true;
}

// Smooth joins have parallel endpoint tangents. If the two hulls
// touch in just one projected coordinate and the far ends are strictly
// separated, positivity of the interior Bernstein weights proves that
// only the common knot can be shared. Contact order at a source knot
// belongs to its incident rays, not to this rectangle.
fn isolatedKnot(ab: g.BBox, bb: g.BBox, a: V, b: V) bool {
    inline for (.{ "x", "y" }, 0..) |axis, i| {
        const p = @field(a, axis);
        const q = @field(b, axis);
        if (ab.high(i) == bb.low(i)) {
            const c = Ball{ .value = ab.high(i) };
            if ((p.sub(c) catch unreachable).sign() == .lt and (q.sub(c) catch unreachable).sign() == .gt) return true;
        }
        if (ab.low(i) == bb.high(i)) {
            const c = Ball{ .value = ab.low(i) };
            if ((p.sub(c) catch unreachable).sign() == .gt and (q.sub(c) catch unreachable).sign() == .lt) return true;
        }
    }
    return false;
}

// Newton computes output coordinates only inside a proven singleton.
fn estimate(pair: *Pair, a: *const Span, b: *const Span) bool {
    var t = (a.lo + a.hi) * 0.5;
    var v = (b.lo + b.hi) * 0.5;
    for (0..16) |_| {
        const d = pair.a.at(t).sub(pair.b.at(v));
        const x = pair.a.derivative(t);
        const y = pair.b.derivative(v);
        const det = x.cross(y);
        if (det == 0) return false;
        const dt = d.cross(y) / det;
        const dv = d.cross(x) / det;
        t -= dt;
        v -= dv;
        if (!(t > a.lo and t < a.hi and v > b.lo and v < b.hi)) return false;
        if (@abs(dt) <= 8 * std.math.floatEps(f64) * t and @abs(dv) <= 8 * std.math.floatEps(f64) * v) {
            pair.emit(t, v, 1, null) catch return false;
            return true;
        }
    }
    return false;
}

fn visit(pair: *Pair, a: *const Span, b: *const Span, depth: usize, work: *usize) bool {
    if (!algebra.takeWork(work, 1)) return false;
    const ab = a.bounds() orelse return false;
    const bb = b.bounds() orelse return false;
    if (!ab.overlaps(bb, 0)) return true;
    for ([_]usize{ 0, 3 }) |i| for ([_]usize{ 0, 3 }) |j| {
        const p = sub(a.p[i], b.p[j]);
        if (p.x.sign() != .eq or p.y.sign() != .eq) continue;
        const t = if (i == 0) a.lo else a.hi;
        const v = if (j == 0) b.lo else b.hi;
        const knot = t == 0 or t == 1 or v == 0 or v == 1;
        if (!(knot and isolatedKnot(ab, bb, a.p[3 - i], b.p[3 - j])) and !regular(a, b)) break;
        // The right child owns the split point on each axis.
        if ((i == 3 and a.hi < 1) or (j == 3 and b.hi < 1)) return true;
        pair.emit(t, v, 1, null) catch return false;
        return true;
    };
    if (bracket(a, b) and bracket(b, a) and regular(a, b) and estimate(pair, a, b)) return true;
    if (depth == 0) return false;
    if (@max(ab.width(), ab.height()) >= @max(bb.width(), bb.height())) {
        const parts = a.split();
        return visit(pair, &parts[0], b, depth - 1, work) and visit(pair, &parts[1], b, depth - 1, work);
    }
    const parts = b.split();
    return visit(pair, a, &parts[0], depth - 1, work) and visit(pair, a, &parts[1], depth - 1, work);
}

pub fn certify(pair: *Pair) bool {
    const a = pair.a.controlBounds();
    const b = pair.b.controlBounds();
    // On an interior parameter every Bernstein weight is positive.
    // Nonconstant projections with touching hulls can meet only at knots.
    for (0..2) |axis| {
        if (a.low(axis) == a.high(axis) or b.low(axis) == b.high(axis)) continue;
        if (a.high(axis) != b.low(axis) and b.high(axis) != a.low(axis)) continue;
        for ([_]g.Point{ pair.a.p0, pair.a.p3 }, 0..) |p, i| for ([_]g.Point{ pair.b.p0, pair.b.p3 }, 0..) |q, j| {
            if (p.eql(q)) pair.emit(@floatFromInt(i), @floatFromInt(j), 1, p) catch return false;
        };
        return true;
    }
    var work: usize = 512;
    return visit(pair, &Span.init(pair.a), &Span.init(pair.b), 24, &work);
}
