//! Recover angular time directly from the homogeneous direction at
//! a conic root. Never reconstruct a direction from a rounded world point.
const std = @import("std");
const algebra = @import("../../algebra.zig");
const g = @import("../../geometry.zig");
const equation = @import("../equation.zig");
const Arc = @import("Arc.zig");
const Ball = algebra.Ball;
const Q = algebra.Rational;
const Value = algebra.RootValue;
const Estimate = algebra.filtered_roots.Estimate;

pub fn Frame(comptime T: type, comptime n: usize) type {
    return struct {
        x: [n + 1]T,
        y: [n + 1]T,

        pub fn init(arc: Arc, points: *const [n + 1]equation.Vector(T)) !@This() {
            const reverse = g.crossSign(.zero, arc.u, .zero, arc.v) == .lt;
            var result: @This() = undefined;
            for (points, 0..) |p, i| {
                result.x[i] = if (reverse) p.x.neg() else p.x;
                result.y[i] = if (reverse != (arc.sweep < 0)) p.y.neg() else p.y;
            }
            if (T == Q) {
                result.x = try algebra.power.fromBernstein(n, result.x);
                result.y = try algebra.power.fromBernstein(n, result.y);
            }
            return result;
        }

        pub fn filtered(self: *const @This(), arc: Arc, r: Estimate) !?f64 {
            const t = Ball{ .value = r.t, .radius = r.radius };
            const x = algebra.filtered_roots.evaluate(n, self.x, t);
            const y = algebra.filtered_roots.evaluate(n, self.y, t);
            if (x.sign() == .lt or y.sign() == .lt) return null;
            if (x.sign() == null or y.sign() == null) return error.ResolutionLimit;
            if (x.sign() == .eq and y.sign() == .eq) return error.ResolutionLimit;
            if (y.sign() == .eq) return 0;
            if (x.sign() == .eq) return if (@abs(arc.sweep) == Arc.quarter) 1 else null;
            // Guard the inverse against cancellation and a cut near
            // the terminal ray. These are escalation tests only.
            if (x.radius > 0x1p-40 * x.value or y.radius > 0x1p-40 * y.value) return error.ResolutionLimit;
            const u = std.math.atan2(y.value, x.value) / @abs(arc.sweep);
            if (!(u > 0) or @abs(u - 1) < 0x1p-36 or @abs(arc.sweep) < std.math.floatMin(f64)) return error.ResolutionLimit;
            return if (u < 1) u else null;
        }

        pub fn exact(self: *const @This(), arc: Arc, t: *Value) !?f64 {
            const sx = try t.sign(&self.x);
            if (sx == .lt) return null;
            const sy = try t.sign(&self.y);
            if (sy == .lt) return null;
            if (sx == .eq and sy == .eq) return error.ResolutionLimit;
            if (sy == .eq) return 0;
            if (sx == .eq) return if (@abs(arc.sweep) == Arc.quarter) 1 else null;
            const x = try t.approximate(&self.x, sx);
            const y = try t.approximate(&self.y, sy);
            const u = arc.direction(x, y) orelse return error.ResolutionLimit;
            return interior(arc, t, &self.x, &self.y, u, false);
        }
    };
}

pub fn halfFiltered(arc: Arc, r: Estimate) !?f64 {
    if (r.t == 0) return 0;
    if (r.t == 1) return if (@abs(arc.sweep) == Arc.quarter) 1 else null;
    const u = 2 * std.math.atan(r.t) / @abs(arc.sweep);
    const error_bound = (2 * r.radius) / @abs(arc.sweep) + 16 * std.math.floatEps(f64);
    if (!(u > 0) or @abs(u - 1) <= error_bound or @abs(arc.sweep) < std.math.floatMin(f64)) return error.ResolutionLimit;
    return if (u < 1) u else null;
}

pub fn halfExact(arc: Arc, t: *Value) !?f64 {
    if (t.root.exact() and t.root.low == 0) return 0;
    if (t.root.exact() and t.root.low == 1) return if (@abs(arc.sweep) == Arc.quarter) 1 else null;
    const a = t.isolation.arena;
    const one = try Q.from(a, 1);
    const p = [_]Q{ try Q.from(a, 0), one };
    const z = try t.approximate(&p, .gt);
    return interior(arc, t, &.{one}, &p, arc.halfTime(z), true);
}

fn interior(arc: Arc, t: *Value, x: []const Q, y: []const Q, u: f128, half: bool) !?f64 {
    if (@abs(arc.sweep) != Arc.quarter) {
        if (@abs(u - 1) < 0x1p-56) {
            const a = t.isolation.arena;
            const s = try Q.from(a, @abs(arc.sweep));
            if (!try beforeEnd(t, x, y, if (half) try s.mul(try Q.from(a, 0.5)) else s)) return null;
        } else if (u > 1) return null;
    }
    const time: f64 = @floatCast(u);
    if (!(time > 0 and time < 1)) return error.ResolutionLimit;
    return time;
}

// Near a non-quadrant end compare x sin(s) - y cos(s) at the
// algebraic root. Successive Taylor sums on [0,pi/2] alternate above
// and below each function. A precision budget is never a sign.
fn beforeEnd(t: *Value, x: []const Q, y: []const Q, s: Q) !bool {
    const a = t.isolation.arena;
    const square = (try s.square()).neg();
    var ds = s;
    var dc = try Q.from(a, 1);
    var sin = s;
    var cos = dc;
    const p = try a.alloc(Q, @max(x.len, y.len));
    const zero = try Q.from(a, 0);
    var i: usize = 2;
    while (algebra.takeWork(t.isolation.remaining, 1)) : (i += 2) {
        ds = try (try ds.mul(square)).div(try Q.from(a, @floatFromInt(i * (i + 1))));
        dc = try (try dc.mul(square)).div(try Q.from(a, @floatFromInt(i * (i - 1))));
        const next_sin = try sin.add(ds);
        const next_cos = try cos.add(dc);
        for ([_]bool{ true, false }) |lower| {
            const f = if (lower == ds.negative()) next_sin else sin;
            const h = if (lower == dc.negative()) cos else next_cos;
            for (p, 0..) |*v, j| {
                const lhs = if (j < x.len) try x[j].mul(f) else zero;
                const rhs = if (j < y.len) try y[j].mul(h) else zero;
                v.* = try lhs.sub(rhs);
            }
            const sign = try t.sign(p);
            if (lower and sign != .lt) return true;
            if (!lower and sign != .gt) return false;
        }
        sin = next_sin;
        cos = next_cos;
    }
    return error.WorkLimit;
}
