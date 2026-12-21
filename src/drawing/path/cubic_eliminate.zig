//! Eliminate one parameter of A(t) = B(v), keeping the inverse map.
//! All coefficients are formed from the original binary64 controls.
const std = @import("std");
const g = @import("../geometry.zig");
const algebra = @import("../algebra.zig");
const equation = @import("equation.zig");
const Pair = @import("CubicPair.zig");
const Q = algebra.Rational;
const P = algebra.power.Polynomial(10);
const V = equation.Vector(Q);
const Value = algebra.RootValue;
const Root = algebra.sturm.Root;
const Proof = equation.Proof;
const Allocator = std.mem.Allocator;

/// A(t) = B(start + slope*t) as a polynomial identity. The two
/// parameter windows and the choice of a regular branch are separate
/// questions. Constant and line-supported maps have no unique such
/// polynomial correspondence in general.
pub const ParameterMap = struct { start: Q, slope: Q };

pub const Coefficients = [4]V;

pub fn correspondence(x: Coefficients, right: Coefficients) !?ParameterMap {
    var left = x;
    left[0] = try left[0].sub(right[0]);
    // Coincidence only requires a candidate affine map and a polynomial
    // identity. As in Comparing Bézier curves and surfaces for coincidence,
    // verify every coefficient after reparametrization. Do not construct
    // the degree-nine intersection polynomial to discover it vanishes.
    const inverse = try Inverse.init(left, right, null) orelse return null;
    const map = try inverse.parameterMap() orelse return null;
    if (map.slope.zero()) return null;
    inline for (.{ "x", "y" }) |axis| {
        // Horner's rule in Q[t], with the linear factor start+slope*t.
        var row: [right.len]Q = undefined;
        row[0] = @field(right[right.len - 1], axis);
        for (1..right.len) |k| {
            row[k] = try map.slope.mul(row[k - 1]);
            var i = k - 1;
            while (i > 0) : (i -= 1) row[i] = try (try map.start.mul(row[i])).add(try map.slope.mul(row[i - 1]));
            row[0] = try (try map.start.mul(row[0])).add(@field(right[right.len - 1 - k], axis));
        }
        for (row, x) |q, v| if (!q.equal(@field(v, axis))) return null;
    }
    return map;
}

pub fn coefficients(a: Allocator, curve: g.Cubic) !Coefficients {
    var c: Coefficients = undefined;
    inline for (.{ "x", "y" }) |axis| {
        var p: [4]Q = undefined;
        for (&p, [_]g.Point{ curve.p0, curve.p1, curve.p2, curve.p3 }) |*q, point|
            q.* = try Q.from(a, @field(point, axis));
        for (&c, try algebra.power.fromBernstein(3, p)) |*v, q| @field(v, axis) = q;
    }
    return c;
}

fn projection(p: [4]V, axis: V) !P {
    const result = try P.init(axis.x.arena(), 4, 1);
    for (p, result.c) |v, *q| q.* = try v.cross(axis);
    return result;
}

fn scale(p: P, k: Q) !P {
    return p.affine(k, try Q.from(k.arena(), 0));
}

// B = D + C v + K v² + H v³. In coordinates X=(A-D)×K,
// Y=H×(A-D), d=H×K, c=C×K, e=H×C we have
// X=d v³+c v, Y=d v²+e v. Hence L=dX+eY = (dY+dc+e²)v = Mv.
// M on B is exactly the quadratic of the two visits to its double point.
const Inverse = struct {
    l: P,
    m: P,
    node: ?[3]Q,

    fn init(p: [4]V, b: [4]V, eliminant: ?*P) !?Inverse {
        const h = b[3];
        const k = b[2];
        const c = b[1];
        const d = try h.cross(k);
        const e = try h.cross(c);
        const ck = try c.cross(k);
        if (d.zero()) {
            // A quadratic or a cubic graph. Projection perpendicular to
            // the common high-degree direction is linear and invertible.
            if (e.zero() and ck.zero()) return null;
            const w = if (!e.zero()) h else k;
            const u = try w.cross(c);
            const l = try scale(try projection(p, w), try Q.from(u.arena(), -1));
            if (eliminant) |f| {
                const x = try projection(p, c);
                const left = try scale(x, try (try u.square()).mul(u));
                const right = try (try l.mul(l)).mul(try l.affine(e.neg(), try ck.mul(u)));
                f.* = try left.add(right);
            }
            return .{ .l = l, .m = try P.scalar(u), .node = null };
        }
        const x = try projection(p, k);
        const negative_y = try projection(p, h);
        const y = try scale(negative_y, try Q.from(d.arena(), -1));
        const l = try (try scale(x, d)).add(try scale(y, e));
        const constant = try (try d.mul(ck)).add(try e.square());
        const m = try y.affine(d, constant);
        if (eliminant) |f| {
            const leading = try (try scale(l, d)).add(try scale(m, e));
            f.* = try (try l.mul(leading)).add(try (try m.mul(m)).mul(negative_y));
        }
        return .{ .l = l, .m = m, .node = .{ constant, try d.mul(e), try d.square() } };
    }

    fn ordinary(self: Inverse, pair: *Pair, t: *Value, sm: std.math.Order, delta: P) !void {
        const sl = try t.sign(self.l.c);
        if (sl != .eq and sl != sm) return;
        const end = try t.sign(delta.c);
        if (end == sm) return;
        const v: f64 = if (sl == .eq) 0 else if (end == .eq) 1 else blk: {
            const l = try t.approximate(self.l.c, sl);
            const m = try t.approximate(self.m.c, sm);
            const u: f64 = @floatCast(l / m);
            if (!(u > 0 and u < 1)) return error.ResolutionLimit;
            break :blk u;
        };
        try emit(pair, t, v, t.root.multiplicity.?);
    }

    // If F vanishes identically, L/M has no finite pole (B is polynomial
    // and nonconstant), and deg(A) <= 3 forces the inverse to be affine.
    // Without that premise the polynomial quotient is only a candidate.
    fn parameterMap(self: Inverse) !?ParameterMap {
        const k = self.m.c.len - 1;
        if (self.l.c.len != k + 2 or self.m.c[k].zero()) return null;
        const slope = try self.l.c[k + 1].div(self.m.c[k]);
        const q = if (k == 0) self.l.c[k] else try self.l.c[k].sub(try slope.mul(self.m.c[k - 1]));
        return .{ .start = try q.div(self.m.c[k]), .slope = slope };
    }

    // A positive overlap is infinite. Even disjoint intervals can still
    // meet via the two different visits to a node of the common support.
    fn common(self: Inverse, pair: *Pair, proof: *Proof) !void {
        const map = try self.parameterMap() orelse return error.ResolutionLimit;
        const start = map.start;
        const slope = map.slope;
        const end = try start.add(slope);
        const lo = if (slope.negative()) end else start;
        const hi = if (slope.negative()) start else end;
        if (!hi.negative() and lo.orderOne() != .gt) {
            if (!hi.zero() and !lo.one()) return error.CoincidentCurves;
            try pair.emit(if (start.zero() or start.one()) 0 else 1, if (hi.zero()) 0 else 1, 1, null);
        }
        if (self.node) |node| {
            var ma: [3]Root = undefined;
            const roots = (try proof.powerRoots(self.m.c, &ma)).?;
            const first = proof.isolation;
            if (roots.len == 0) return;
            var mb: [2]Root = undefined;
            const visits = (try proof.powerRoots(&node, &mb)).?;
            for (roots) |r| {
                var t = try Value.init(first, r);
                for (visits) |v| {
                    const u = try equation.time(proof, v);
                    if (pair.len > 0 and r.exact() and pair.hits[0].a == r.low and pair.hits[0].b == u) continue;
                    try emit(pair, &t, u, 1);
                }
            }
        }
    }

    fn run(self: Inverse, pair: *Pair, proof: *Proof, eliminant: P) !void {
        var buffer: [9]Root = undefined;
        const roots = try proof.powerRoots(eliminant.c, &buffer) orelse return self.common(pair, proof);
        if (roots.len == 0) return;
        const isolation = proof.isolation;
        const delta = try self.l.add(try scale(self.m, try Q.from(isolation.arena, -1)));
        var visits: ?Visits = null;
        for (roots) |r| {
            var t = try Value.init(isolation, r);
            const sm = try t.sign(self.m.c);
            if (sm != .eq) {
                try self.ordinary(pair, &t, sm, delta);
            } else {
                if (visits == null) visits = try Visits.init(proof, self.node.?);
                try visits.?.expand(pair, &t, self);
            }
        }
    }
};

fn emit(pair: *Pair, t: *Value, v: f64, order: usize) !void {
    if (t.root.local != null) try t.refine(64) else try t.refine(1);
    const q = try t.sample();
    try pair.emit(try equation.narrow(q), v, order, try equation.position(.{ .cubic = pair.a }, q));
}

const Visits = struct {
    const Visit = struct { time: f64, side: std.math.Order };
    data: [2]Visit = undefined,
    len: usize = 0,

    fn init(proof: *Proof, node: [3]Q) !Visits {
        var output: Visits = .{};
        var buffer: [2]Root = undefined;
        const roots = (try proof.powerRoots(&node, &buffer)).?;
        const derivative = try algebra.sturm.derivative(proof.isolation.arena, &node);
        for (roots) |r| {
            var v = try Value.init(proof.isolation, r);
            output.data[output.len] = .{ .time = try equation.time(proof, r), .side = try v.sign(derivative) };
            output.len += 1;
        }
        return output;
    }

    // At M=L=0, F=d(L-v1 M)(L-v2 M)-M³/d. For two distinct
    // tangents each branch contributes at least k=min(ord L,ord M).
    // Only the branch parallel to the leading jet can contribute more.
    // Identify it by the sign of N'(L_k/M_k), even if the other visit
    // lies outside [0,1]. A cusp has only one branch.
    fn expand(self: Visits, pair: *Pair, t: *Value, inverse: Inverse) !void {
        if (self.len == 0) return; // isolated real point, or both visits outside
        const total = t.root.multiplicity.?;
        if (self.data[0].side == .eq) return emit(pair, t, self.data[0].time, total);
        const a = t.isolation.arena;
        var l: []const Q = inverse.l.c;
        var m: []const Q = inverse.m.c;
        var k: usize = 0;
        var special: std.math.Order = .eq;
        while (k < 3) {
            l = try algebra.sturm.derivative(a, l);
            m = try algebra.sturm.derivative(a, m);
            k += 1;
            const sm = try t.sign(m);
            if (sm == .eq and try t.sign(l) == .eq) continue;
            if (total > 2 * k) {
                if (sm == .eq) return error.ResolutionLimit;
                const n = inverse.node.?;
                const two = try n[2].add(n[2]);
                const derivative = try a.alloc(Q, @max(l.len, m.len));
                const zero = try Q.from(a, 0);
                for (derivative, 0..) |*q, i| {
                    const x = if (i < l.len) l[i] else zero;
                    const y = if (i < m.len) m[i] else zero;
                    q.* = try (try two.mul(x)).add(try n[1].mul(y));
                }
                const sign = try t.sign(derivative);
                if (sign == .eq) return error.ResolutionLimit;
                special = if (sign == sm) .gt else .lt;
            }
            break;
        }
        if (total < 2 * k) return error.ResolutionLimit;
        for (self.data[0..self.len]) |v| try emit(pair, t, v.time, if (v.side == special) total - k else k);
    }
};

pub fn solve(pair: *Pair, proof: *Proof) !void {
    const a = proof.arena.allocator();
    var left = try coefficients(a, pair.a);
    var right = try coefficients(a, pair.b);
    const degenerate = @import("cubic_degenerate.zig");
    if (@import("cubic_intersect.zig").pointCurve(pair.a)) return degenerate.point(pair, proof, left[0], right, true);
    if (@import("cubic_intersect.zig").pointCurve(pair.b)) return degenerate.point(pair, proof, right[0], left, false);
    const origin = try left[0].sub(right[0]);
    left[0] = origin;
    var eliminant: P = undefined;
    if (try Inverse.init(left, right, &eliminant)) |inverse| return inverse.run(pair, proof, eliminant);
    right[0] = try right[0].sub(try V.from(a, pair.a.p0));
    if (try Inverse.init(right, left, &eliminant)) |inverse| {
        std.mem.swap(g.Cubic, &pair.a, &pair.b);
        try inverse.run(pair, proof, eliminant);
        for (pair.hits[0..pair.len]) |*hit| std.mem.swap(f64, &hit.a, &hit.b);
        return;
    }
    return degenerate.lines(pair, proof);
}
