//! Bernstein substitution on native spans. Instantiate the same expression
//! with error balls or exact rationals, always from the source coordinates.
const std = @import("std");
const algebra = @import("../algebra.zig");
const g = @import("../geometry.zig");
const Path = @import("Path.zig");
const Allocator = std.mem.Allocator;
const Q = algebra.Rational;
const sturm = algebra.sturm;

pub const Proof = struct {
    budget: algebra.Budget,
    arena: std.heap.ArenaAllocator,
    work: usize = 200000,
    isolation: sturm.Isolation = undefined,

    // One temporary arena per unresolved pair, including all refinements.
    // No rational, allocator pointer or local bracket escapes that pair.
    pub fn init(self: *Proof, allocator: Allocator) void {
        self.* = .{ .budget = .{ .child = allocator, .remaining = 8 * 1024 * 1024 }, .arena = undefined };
        self.arena = .init(self.budget.allocator());
    }

    pub fn deinit(self: *Proof) void {
        self.arena.deinit();
    }

    pub fn failure(self: *const Proof, err: anyerror) error{ OutOfMemory, ResolutionLimit } {
        if (err == error.OutOfMemory and !self.budget.exhausted) return error.OutOfMemory;
        return error.ResolutionLimit;
    }

    /// Null denotes the zero equation. Callers distinguish an interval
    /// overlap from a collapsed span and a single spatial point.
    pub fn roots(self: *Proof, comptime degree: usize, controls: [degree + 1]Q, out: *[degree]sturm.Root) !?[]const sturm.Root {
        return self.powerRoots(&try algebra.power.fromBernstein(degree, controls), out);
    }

    pub fn powerRoots(self: *Proof, p: []const Q, out: []sturm.Root) !?[]const sturm.Root {
        var n = p.len;
        while (n > 0 and p[n - 1].zero()) n -= 1;
        if (n == 0) return null;
        const a = self.arena.allocator();
        self.isolation = try .init(a, self.budget.allocator(), try a.dupe(Q, p[0..n]), &self.work);
        return try self.isolation.roots(0, 1, .multiplicities, out);
    }
};

pub fn Vector(comptime T: type) type {
    return struct {
        const V = @This();
        x: T,
        y: T,

        pub fn from(a: Allocator, p: g.Point) !V {
            return .{ .x = try T.from(a, p.x), .y = try T.from(a, p.y) };
        }

        pub fn sub(p: V, q: V) !V {
            return .{ .x = try p.x.sub(q.x), .y = try p.y.sub(q.y) };
        }

        pub fn add(p: V, q: V) !V {
            return .{ .x = try p.x.add(q.x), .y = try p.y.add(q.y) };
        }

        pub fn cross(p: V, q: V) !T {
            return (try p.x.mul(q.y)).sub(try p.y.mul(q.x));
        }

        pub fn dot(p: V, q: V) !T {
            return (try p.x.mul(q.x)).add(try p.y.mul(q.y));
        }
    };
}

pub fn line(comptime T: type, a: Allocator, start: g.Point, end: g.Point, controls: anytype) ![controls.len]T {
    var result: [controls.len]T = undefined;
    // A constant nonzero direction factor cancels from all roots
    // and from line/line parameter ratios. Avoid its exponent entirely.
    inline for (.{ "x", "y" }) |axis| {
        if (@field(start, axis) == @field(end, axis)) {
            const origin = try T.from(a, @field(start, axis));
            for (&result, controls) |*v, p| v.* = try (try T.from(a, @field(p, axis))).sub(origin);
            return result;
        }
    }
    const V = Vector(T);
    const origin = try V.from(a, start);
    const dir = try (try V.from(a, end)).sub(origin);
    for (&result, controls) |*c, p| c.* = try dir.cross(try (try V.from(a, p)).sub(origin));
    return result;
}

fn factorial(n: usize) f64 {
    var v: f64 = 1;
    for (1..n + 1) |i| v *= @floatFromInt(i);
    return v;
}

/// (m+n)! times a Bernstein product weight. All factors are small
/// integers, so the filtered and exact equations use the same scale.
fn product(comptime m: usize, i: usize, comptime n: usize, j: usize) f64 {
    const basis = algebra.bernstein.Basis(m + n);
    return basis.binomial(m, i) * basis.binomial(n, j) * factorial(i + j) * factorial(m + n - i - j);
}

/// For Q = C'·C' and W = C'×C'', the signed radius is Q^(3/2)/W.
/// Its derivative vanishes at the roots of 3 Q' W - 2 Q W' away
/// from stops and inflections. Overall positive factors cancel.
pub fn radiusDerivative(comptime T: type, a: Allocator, curve: g.Cubic) ![6]T {
    const V = Vector(T);
    const points = [_]g.Point{ curve.p0, curve.p1, curve.p2, curve.p3 };
    var d: [3]V = undefined;
    var prev = try V.from(a, points[0]);
    for (&d, points[1..]) |*v, point| {
        const next = try V.from(a, point);
        v.* = try next.sub(prev);
        prev = next;
    }
    // Quartic Q and quadratic W in the Bernstein basis. The leading
    // cubic term of the cross product cancels identically.
    const three = try T.from(a, 3);
    const two = try T.from(a, 2);
    const q = [_]T{
        try (try d[0].dot(d[0])).mul(three),
        try (try d[0].dot(d[1])).mul(three),
        try (try d[0].dot(d[2])).add(try (try d[1].dot(d[1])).mul(two)),
        try (try d[1].dot(d[2])).mul(three),
        try (try d[2].dot(d[2])).mul(three),
    };
    const w = [_]T{ try (try d[0].cross(d[1])).mul(two), try d[0].cross(d[2]), try (try d[1].cross(d[2])).mul(two) };
    // Divide by four, leaving 3 ΔQ W - Q ΔW.
    var out: [6]T = @splat(try T.from(a, 0));
    for (0..4) |i| {
        const diff = try q[i + 1].sub(q[i]);
        for (w, 0..) |v, j| {
            const k = try T.from(a, 3 * product(3, i, 2, j));
            out[i + j] = try out[i + j].add(try (try diff.mul(v)).mul(k));
        }
    }
    for (0..2) |j| {
        const diff = try w[j + 1].sub(w[j]);
        for (q, 0..) |v, i| {
            const k = try T.from(a, product(4, i, 1, j));
            out[i + j] = try out[i + j].sub(try (try diff.mul(v)).mul(k));
        }
    }
    return out;
}

/// Homogeneous Bernstein coordinates relative to the first center.
/// The second arc uses t = tan(|theta|/2) over a signed quarter.
fn relative(comptime T: type, a: Allocator, arc: Path.Arc, span: Path.Curve, comptime n: usize) ![n + 1]Vector(T) {
    const V = Vector(T);
    const center = try V.from(a, arc.center);
    var points: [n + 1]V = undefined;
    if (n == 2) {
        const b = span.arc;
        const d = try (try V.from(a, b.center)).sub(center);
        const v = try V.from(a, if (b.sweep > 0) b.v else b.v.scale(-1));
        points[0] = try d.add(try V.from(a, b.u));
        points[1] = try points[0].add(v);
        const last = try d.add(v);
        points[2] = try last.add(last);
    } else {
        const source = if (n == 1) span.line else [_]g.Point{ span.cubic.p0, span.cubic.p1, span.cubic.p2, span.cubic.p3 };
        for (&points, source) |*p, q| p.* = try (try V.from(a, q)).sub(center);
    }
    return points;
}

pub fn frame(comptime T: type, a: Allocator, arc: Path.Arc, points: []Vector(T)) !T {
    const V = Vector(T);
    const u = try V.from(a, arc.u);
    const v = try V.from(a, arc.v);
    for (points) |*p| {
        const q = p.*;
        p.* = .{ .x = try q.cross(v), .y = try u.cross(q) };
    }
    return u.cross(v);
}

/// (cross(p,v)² + cross(u,p)²) - cross(u,v)² w². Retain frame
/// coordinates for the inverse angle. For circles the stored radius
/// defines incidence independently of the phase of the two axes.
pub fn conic(comptime T: type, a: Allocator, arc: Path.Arc, span: Path.Curve, comptime n: usize, points: *[n + 1]Vector(T)) ![2 * n + 1]T {
    points.* = try relative(T, a, arc, span, n);
    const radius = arc.radius();
    const scale = if (radius) |r| try T.from(a, r) else try frame(T, a, arc, points);
    const scale2 = try scale.mul(scale);
    var result: [2 * n + 1]T = @splat(try T.from(a, 0));
    // Multiply every ordinate by (2n)! so Bernstein product weights
    // are exact small integers. Off-diagonal terms occur twice.
    for (points, 0..) |p, i| {
        for (points[i..], i..) |q, j| {
            const k = i + j;
            const coefficient = product(n, i, n, j) * (if (i == j) @as(f64, 1) else 2);
            const w: f64 = if (n == 2 and j == 2) (if (i == 2) @as(f64, 4) else 2) else 1;
            const term = try (try p.dot(q)).sub(if (w == 1) scale2 else try scale2.mul(try T.from(a, w)));
            result[k] = try result[k].add(try term.mul(try T.from(a, coefficient)));
        }
    }
    if (radius != null) _ = try frame(T, a, arc, points);
    return result;
}

/// One extra cut decides rounding within an adjacent-float bracket.
/// Retain a further significand for projection or reversing a parameter.
pub fn sample(proof: *Proof, root: sturm.Root, reverse: bool) !Q {
    if (try proof.isolation.rationalRoot(root)) |q| return q;
    const b = try proof.isolation.refine(root, if (root.local != null or reverse) 64 else 1);
    return (try b.low.add(b.high)).mul(try Q.from(proof.arena.allocator(), 0.5));
}

pub fn narrow(x: Q) !f64 {
    const t = x.float();
    if ((t == 0 and !x.zero()) or (t == 1 and !x.one())) return error.ResolutionLimit;
    return t;
}

pub fn time(proof: *Proof, root: sturm.Root) !f64 {
    if (root.exact()) return root.low;
    return narrow(try sample(proof, root, false));
}

/// For C(t)=At³+Bt²+Ct+D, remove the diagonal u=v. Cramer's
/// rule gives u+v=s/d and u²+uv+v²=h/d. Keep the equation homogeneous
/// to avoid dividing by an uncertain determinant.
pub fn loop(comptime T: type, allocator: Allocator, curve: g.Cubic) ![3]T {
    const V = Vector(T);
    const p0 = try V.from(allocator, curve.p0);
    const p1 = try V.from(allocator, curve.p1);
    const p2 = try V.from(allocator, curve.p2);
    const p3 = try V.from(allocator, curve.p3);
    const first = try p1.sub(p0);
    const mid = try p2.sub(p1);
    const second = try mid.sub(first);
    const a = try (try (try p3.sub(p2)).sub(mid)).sub(second);
    // Divide all three minors by 3 before forming products, since
    // B = 3*second and C = 3*first.
    const d = try a.cross(second);
    const s = try first.cross(a);
    const h = try (try second.cross(first)).mul(try T.from(allocator, 3));
    // d=0 with s!=0 yields a nonzero constant. If d=s=0,
    // h!=0 also excludes any off-diagonal solution.
    if (if (T == Q) d.zero() else d.sign() == .eq) {
        if (if (T == Q) !h.zero() else h.sign() != .eq) return @splat(h);
    }
    const z = try (try s.mul(s)).sub(try h.mul(d));
    const linear = try s.mul(d);
    const middle = try z.sub(try linear.mul(try T.from(allocator, 0.5)));
    return .{ z, middle, try (try z.sub(linear)).add(try d.mul(d)) };
}

/// Re-evaluate the native position before narrowing a clustered parameter.
/// The extra bits are for output only. Membership in the algebraic root set
/// and the number of roots have already been decided by isolation.
pub fn position(b: Path.Curve, t: Q) !g.Point {
    const a = t.arena();
    const one = try Q.from(a, 1);
    var result: g.Point = undefined;
    if (b == .arc) {
        const square = try t.square();
        const weights = [_]Q{ try one.sub(square), if (b.arc.sweep > 0) try t.add(t) else (try t.add(t)).neg() };
        const w = try one.add(square);
        inline for (.{ "x", "y" }) |axis| {
            const u = try weights[0].mul(try Q.from(a, @field(b.arc.u, axis)));
            const v = try weights[1].mul(try Q.from(a, @field(b.arc.v, axis)));
            const center = try Q.from(a, @field(b.arc.center, axis));
            @field(result, axis) = (try center.add(try (try u.add(v)).div(w))).float();
        }
    } else {
        const s = try one.sub(t);
        inline for (.{ "x", "y" }) |axis| {
            var values: [4]Q = undefined;
            const points: []const g.Point = if (b == .line) &b.line else &[_]g.Point{ b.cubic.p0, b.cubic.p1, b.cubic.p2, b.cubic.p3 };
            for (points, 0..) |p, i| values[i] = try Q.from(a, @field(p, axis));
            var n = points.len - 1;
            while (n > 0) : (n -= 1) {
                for (0..n) |i| values[i] = try (try s.mul(values[i])).add(try t.mul(values[i + 1]));
            }
            @field(result, axis) = values[0].float();
        }
    }
    return result;
}
