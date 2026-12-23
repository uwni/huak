//! Rank-zero images and line-supported cubics. The original parameters
//! matter even if a curve traces its supporting line more than once.
const std = @import("std");
const g = @import("../../geometry.zig");
const algebra = @import("../../algebra.zig");
const equation = @import("../equation.zig");
const Pair = @import("Pair.zig");
const Q = algebra.Rational;
const Root = algebra.sturm.Root;
const Proof = equation.Proof;
const V = equation.Vector(Q);

pub fn point(pair: *Pair, proof: *Proof, p: V, c: [4]V, first: bool) !void {
    var x: [4]Q = undefined;
    var y: [4]Q = undefined;
    for (c, 0..) |v, i| {
        x[i] = v.x;
        y[i] = v.y;
    }
    x[0] = try x[0].sub(p.x);
    y[0] = try y[0].sub(p.y);
    if (x[1].zero() and x[2].zero() and x[3].zero()) std.mem.swap([4]Q, &x, &y);
    var buffer: [3]Root = undefined;
    const roots = try proof.powerRoots(&x, &buffer) orelse return error.ResolutionLimit;
    for (roots) |r| {
        var t = try algebra.RootValue.init(proof.isolation, r);
        if (try t.sign(&y) != .eq) continue;
        const u = try equation.time(proof, r);
        try pair.emit(if (first) 0 else u, if (first) u else 0, 1, null);
    }
}

const Line = struct {
    p: [4]g.Point,
    end: g.Point,

    fn init(c: g.Cubic) Line {
        return .{ .p = .{ c.p0, c.p1, c.p2, c.p3 }, .end = if (!c.p0.eql(c.p1)) c.p1 else if (!c.p0.eql(c.p2)) c.p2 else c.p3 };
    }

    fn cuts(l: Line, other: Line, proof: *Proof, out: *[3]Cut) ![]const Cut {
        const values = try equation.line(Q, proof.arena.allocator(), other.p[0], other.end, l.p);
        var buffer: [3]Root = undefined;
        const roots = (try proof.roots(3, values, &buffer)).?;
        for (roots, 0..) |r, i| out[i] = .{ .t = try equation.time(proof, r), .order = r.multiplicity.? };
        return out[0..roots.len];
    }
};

const Cut = struct { t: f64, order: usize };

pub fn lines(pair: *Pair, proof: *Proof) !void {
    const a = Line.init(pair.a);
    const b = Line.init(pair.b);
    if (g.crossSign(a.p[0], a.end, b.p[0], b.end) != .eq) {
        var x: [3]Cut = undefined;
        var y: [3]Cut = undefined;
        const first = try a.cuts(b, proof, &x);
        if (first.len == 0) return;
        const second = try b.cuts(a, proof, &y);
        for (first) |t| for (second) |v| try pair.emit(t.t, v.t, t.order * v.order, null);
        return;
    }
    if (g.orientation(a.p[0], a.end, b.p[0]) != .eq) return;
    const use_x = a.p[0].x != a.end.x;
    const x = try Range.init(a, use_x, proof);
    const y = try Range.init(b, use_x, proof);
    if (try separated(pair, x, y, false) or try separated(pair, y, x, true)) return;
    return error.CoincidentCurves;
}

// A maximum candidate has form base + sqrt(rad), a minimum candidate
// base - sqrt(rad). Only compare opposite kinds. Once the gap is
// nonnegative we can square twice, retaining equality at a tangency.
const Extreme = struct {
    t: f64,
    base: Q,
    rad: Q,

    fn compare(max: Extreme, min: Extreme) !std.math.Order {
        const gap = try min.base.sub(max.base);
        if (gap.negative()) return .gt;
        const d = try (try (try gap.square()).sub(max.rad)).sub(min.rad);
        if (d.negative()) return .gt;
        const lhs = try (try max.rad.mul(min.rad)).mul(try Q.from(gap.arena(), 4));
        const rhs = try d.square();
        return if (lhs.equal(rhs)) .eq else if (try lhs.less(rhs)) .lt else .gt;
    }
};

const Range = struct {
    ends: [2]Extreme,
    max: ?Extreme = null,
    min: ?Extreme = null,

    fn init(line: Line, x: bool, proof: *Proof) !Range {
        const arena = proof.arena.allocator();
        var values: [4]Q = undefined;
        for (line.p, &values) |p, *q| q.* = try Q.from(arena, if (x) p.x else p.y);
        const zero = try Q.from(arena, 0);
        var out: Range = .{ .ends = .{ .{ .t = 0, .base = values[0], .rad = zero }, .{ .t = 1, .base = values[3], .rad = zero } } };
        const p = try algebra.power.fromBernstein(3, values);
        const derivative = try algebra.sturm.derivative(arena, &p);
        var buffer: [2]Root = undefined;
        const roots = (try proof.powerRoots(derivative, &buffer)).?;
        const second = try algebra.sturm.derivative(arena, derivative);
        for (roots) |r| {
            if (r.multiplicity.? != 1 or (r.exact() and (r.low == 0 or r.low == 1))) continue;
            var v = try algebra.RootValue.init(proof.isolation, r);
            const maximum = try v.sign(second) == .lt;
            const a = p[3];
            const b = p[2];
            const c = p[1];
            var base: Q = undefined;
            var rad = zero;
            if (a.zero()) {
                base = try p[0].sub(try (try c.square()).div(try b.mul(try Q.from(arena, 4))));
            } else {
                // Depress the cubic at -b/(3a). Its two stationary
                // values differ from the center by 2 sqrt(D³)/(27a²).
                const three = try a.mul(try Q.from(arena, 3));
                const d = try (try b.square()).sub(try three.mul(c));
                const z = try b.neg().div(three);
                base = a;
                for ([_]Q{ b, c, p[0] }) |q| base = try (try base.mul(z)).add(q);
                const factor = try (try d.add(d)).div(try (try a.square()).mul(try Q.from(arena, 27)));
                rad = try (try factor.square()).mul(d);
            }
            const e: Extreme = .{ .t = try equation.time(proof, r), .base = base, .rad = rad };
            if (maximum) out.max = e else out.min = e;
        }
        return out;
    }
};

fn separated(pair: *Pair, x: Range, y: Range, swap: bool) !bool {
    const maxima = [_]?Extreme{ x.ends[0], x.ends[1], x.max };
    const minima = [_]?Extreme{ y.ends[0], y.ends[1], y.min };
    var touch: [9][2]f64 = undefined;
    var n: usize = 0;
    for (maxima) |first| for (minima) |second| {
        const a = first orelse continue;
        const b = second orelse continue;
        switch (try a.compare(b)) {
            .gt => return false,
            .eq => {
                touch[n] = if (swap) .{ b.t, a.t } else .{ a.t, b.t };
                n += 1;
            },
            .lt => {},
        }
    };
    for (touch[0..n]) |v| try pair.emit(v[0], v[1], 2, null);
    return true;
}
