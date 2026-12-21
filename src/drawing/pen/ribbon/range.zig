//! Enclose a native patch without tessellating its offset curves.
//! If the derivative box meets zero we keep the whole normal cone and
//! leave regularity undecided. A caller can subdivide in native time.
const std = @import("std");
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const B = @import("../../algebra.zig").Bounds;
const Fan = @import("../Ribbon.zig").Fan;
const unit: B = .{ .low = -1, .high = 1 };

pub const Vec = struct {
    x: B,
    y: B,
    pub fn point(p: g.Point) Vec {
        return .{ .x = B.point(p.x), .y = B.point(p.y) };
    }
    pub fn add(a: Vec, b: Vec) Vec {
        return .{ .x = a.x.add(b.x), .y = a.y.add(b.y) };
    }
    pub fn sub(a: Vec, b: Vec) Vec {
        return .{ .x = a.x.sub(b.x), .y = a.y.sub(b.y) };
    }
    pub fn scale(a: Vec, k: B) Vec {
        return .{ .x = a.x.mul(k), .y = a.y.mul(k) };
    }
    pub fn cross(a: Vec, b: Vec) B {
        return a.x.mul(b.y).sub(a.y.mul(b.x));
    }
    pub fn dot(a: Vec, b: Vec) B {
        return a.x.mul(b.x).add(a.y.mul(b.y));
    }
    pub fn right(a: Vec) Vec {
        return .{ .x = a.y, .y = a.x.neg() };
    }
    pub fn hull(a: Vec, b: Vec) Vec {
        return .{ .x = a.x.hull(b.x), .y = a.y.hull(b.y) };
    }
    fn mix(a: Vec, b: Vec, t: f64) Vec {
        if (t == 0) return a;
        if (t == 1) return b;
        return .{ .x = a.x.mix(b.x, t), .y = a.y.mix(b.y, t) };
    }
    pub fn norm(a: Vec) B {
        const q = a.x.square().add(a.y.square());
        return .{ .low = @max(0, B.down(@sqrt(@max(0, q.low)))), .high = B.up(@sqrt(q.high)) };
    }
};

// The de Casteljau forward error bound applies to blossoms too:
// at each level both weights are nonnegative and sum to one. Two
// FMAs per level give gamma_(2d) times the largest absolute ordinate.
// Each level propagates at most two subnormal rounding errors, with
// amplification bounded by 1+gamma_(2d). The upper pair of lanes is
// negated so every hull is a componentwise minimum.
const Lanes = @Vector(4, f64);
inline fn blend(a: Lanes, b: Lanes, t: f64) Lanes {
    const u: Lanes = @splat(t);
    return @mulAdd(Lanes, u, b, @mulAdd(Lanes, -u, a, a));
}

/// Blossom with n-1-i copies of lo and i copies of hi. The restricted
/// control polygon encloses the whole curve, including interior extrema.
fn controls(comptime n: usize, points: [n]Vec, t: B) Vec {
    @setFloatMode(.strict);
    if (n == 2) {
        const p = points[0].mix(points[1], t.low);
        return if (t.low == t.high) p else p.hull(points[0].mix(points[1], t.high));
    }
    var polygon: [n]Lanes = undefined;
    for (&polygon, points) |*p, v| p.* = .{ v.x.low, v.y.low, -v.x.high, -v.y.high };
    var extrema = polygon[0];
    for (polygon[1..]) |p| extrema = @min(extrema, p);
    if (t.low == 0 and t.high == 1)
        return .{ .x = .{ .low = extrema[0], .high = -extrema[2] }, .y = .{ .low = extrema[1], .high = -extrema[3] } };
    // Adjacent blossom values differ in just the final argument.
    // Share the entire de Casteljau triangle above that level.
    var result: Lanes = undefined;
    comptime var i = 0;
    hull: {
        inline while (i < n) : (i += 2) {
            var v = polygon;
            inline for (1..n - 1) |level| {
                const at = if (level <= i) t.high else t.low;
                inline for (0..n - level) |j| v[j] = blend(v[j], v[j + 1], at);
            }
            const low = blend(v[0], v[1], if (i == n - 1) t.high else t.low);
            result = if (i == 0) low else @min(result, low);
            if (t.low == t.high) break :hull;
            if (i + 1 < n) result = @min(result, blend(v[0], v[1], t.high));
        }
    }
    const unit_roundoff = std.math.floatEps(f64) / 2;
    const count: f64 = 2 * (n - 1);
    const gamma = comptime B.up(count * unit_roundoff / (1 - count * unit_roundoff));
    const floor = count * std.math.floatTrueMin(f64);
    const dx = B.up(@mulAdd(f64, gamma, -@min(extrema[0], extrema[2]), floor));
    const dy = B.up(@mulAdd(f64, gamma, -@min(extrema[1], extrema[3]), floor));
    return .{
        .x = (B{ .low = result[0], .high = -result[2] }).add(.{ .low = -dx, .high = dx }),
        .y = (B{ .low = result[1], .high = -result[3] }).add(.{ .low = -dy, .high = dy }),
    };
}

pub const Projection = struct { xy: g.BBox, jacobian: ?B };

fn project(origin: Vec, ray: Vec, u: B, jacobian: ?B) !Projection {
    const xy = origin.add(ray.scale(u));
    if (!xy.x.finite() or !xy.y.finite()) return error.ResolutionLimit;
    return .{
        .xy = .{ .min = .{ .x = xy.x.low, .y = xy.y.low }, .max = .{ .x = xy.x.high, .y = xy.y.high } },
        .jacobian = if (jacobian) |j| if (j.finite()) j else null else null,
    };
}

fn component(value: B, length: B) B {
    const v = value.divPositive(length);
    return .{ .low = @max(-1, v.low), .high = @min(1, v.high) };
}

fn normal(d: Vec, speed: B) Vec {
    if (speed.low <= 0 or !speed.finite()) return .{ .x = unit, .y = unit };
    return .{ .x = component(d.y.neg(), speed), .y = component(d.x, speed) };
}

pub fn constantNormal(turn: B) bool {
    return turn.low == 0 and turn.high == 0;
}

/// The normal equation and the offset map use the same velocity cone.
pub const Frame = struct {
    origin: Vec,
    ray: Vec,
    speed: B,
    turn: ?B,

    pub fn jacobian(self: Frame, u: B) ?B {
        const turn = self.turn orelse return null;
        if (constantNormal(turn)) return self.speed;
        return self.speed.sub(u.mul(turn));
    }

    pub fn projection(self: Frame, u: B) !Projection {
        return project(self.origin, self.ray, u, self.jacobian(u));
    }

    pub fn signedRadius(self: Frame) ?B {
        const turn = self.turn orelse return null;
        if (!turn.finite() or turn.contains(0) or self.speed.low <= 0) return null;
        const radius = self.speed.divPositive(if (turn.low > 0) turn else turn.neg());
        if (radius.low <= 0 or !radius.finite()) return null;
        return if (turn.low > 0) radius else radius.neg();
    }

    /// Multiplying independent velocity and acceleration boxes loses
    /// their correlation near a reversal. W = C'×C'' is quadratic for
    /// a cubic. Its centered Taylor expansion has no remainder.
    pub fn refineTurn(self: *Frame, c: g.Cubic, t: B) void {
        const prior = self.turn orelse return;
        const mid = B.point((t.low + t.high) * 0.5);
        const j = cubic(c, mid, Jet);
        const h = t.sub(mid);
        const w = j.d.cross(j.dd).add(h.mul(j.d.cross(j.ddd))).add(h.square().mul(B.point(0.5)).mul(j.dd.cross(j.ddd)));
        const next = w.divPositive(self.speed.square());
        if (!next.finite()) return;
        self.turn = .{ .low = @max(prior.low, next.low), .high = @min(prior.high, next.high) };
    }
};

inline fn regular(origin: Vec, d: Vec, cross: B) Frame {
    const speed = d.norm();
    const square = speed.square();
    return .{ .origin = origin, .ray = normal(d, speed), .speed = speed, .turn = if (square.low > 0 and square.finite()) cross.divPositive(square) else null };
}

const Tangent = struct { p: Vec, d: Vec };
const Jet = struct { p: Vec, d: Vec, dd: Vec, ddd: Vec };

inline fn cubic(c: g.Cubic, t: B, comptime Output: type) Output {
    const p = [4]Vec{ Vec.point(c.p0), Vec.point(c.p1), Vec.point(c.p2), Vec.point(c.p3) };
    var velocity: [3]Vec = undefined;
    for (&velocity, 0..) |*v, i| v.* = p[i + 1].sub(p[i]).scale(B.point(3));
    const d = controls(3, velocity, t);
    const position = controls(4, p, t);
    if (Output == Tangent) return .{ .p = position, .d = d };
    const v = velocity[1].sub(velocity[0]);
    const w = velocity[2].sub(velocity[1]);
    const dd = controls(2, .{ v, w }, t).scale(B.point(2));
    return .{ .p = position, .d = d, .dd = dd, .ddd = w.sub(v).scale(B.point(2)) };
}

fn coefficient(comptime degree: usize) f64 {
    return comptime blk: {
        var denom: comptime_int = 1;
        for (1..degree + 1) |i| denom *= i;
        break :blk (if (degree % 4 >= 2) -1.0 else 1.0) / @as(comptime_float, denom);
    };
}

// Outward forward error propagation for Horner with one rounding per
// FMA (Higham, Accuracy and Stability, ch. 5). At each stage the exact
// alternating tail is bounded by its first term. A coefficient and an
// FMA contribute at most one ulp each. The compile-time majorant covers
// all half angles, including the outward rounding of their squares.
const max_square = 2.5;
fn tailError(comptime parity: usize) f64 {
    @setEvalBranchQuota(10000);
    var k: usize = 22 + parity;
    var err: f64 = 0;
    while (k >= 2) : (k -= 2) {
        const c = @abs(coefficient(k));
        err = B.up(B.up(max_square * err) + (B.up(c) - c));
        const bound = B.up(B.up(c) + err);
        err = B.up(err + (B.up(bound) - bound));
    }
    return err;
}

/// P = 1 + q T(q), where T starts at degree 2 or 3. T is increasing:
/// the terms of T' alternate with ratio <= 2q/(5*6) < 1. Evaluate
/// the endpoints in parallel and enclose the last step dynamically.
inline fn series(q: B, comptime parity: usize) B {
    @setFloatMode(.strict);
    std.debug.assert(q.low >= 0 and q.high <= max_square);
    const V = @Vector(2, f64);
    const x = V{ q.low, q.high };
    var value: V = @splat(coefficient(22 + parity));
    comptime var k = 20 + parity;
    inline while (k >= 2) : (k -= 2) {
        value = @mulAdd(V, x, value, @as(V, @splat(coefficient(k))));
    }
    const error_bound = comptime tailError(parity);
    const tail = B{ .low = value[0], .high = value[1] };
    return tail.add(.{ .low = -error_bound, .high = error_bound }).horner(q, B.point(1));
}

// Bound sin/cos at an endpoint without assuming correctly rounded libm.
// The absolute angle is at most pi. At half-angle x < 1.58, Taylor
// through degrees 22/23 has remainder <= 1.58^23/23! < 2^-56.
// Recover both functions by doubling. Every coefficient is bracketed.
fn trigAt(theta: B) Vec {
    const x = theta.mul(B.point(0.5));
    const square = x.square();
    const remainder: B = .{ .low = -0x1p-56, .high = 0x1p-56 };
    const c = series(square, 0).add(remainder);
    const s = series(square, 1).mul(x).add(remainder);
    return .{ .x = c.square().sub(s.square()), .y = c.mul(s).mul(B.point(2)) };
}

fn trig(t: B, sweep: f64) Vec {
    // Arc.extent defines a stored quarter turn as exactly pi/2.
    const angle = B{ .low = @abs(sweep), .high = if (@abs(sweep) == Path.Arc.quarter) B.up(Path.Arc.quarter) else @abs(sweep) };
    const lo = angle.mul(B.point(t.low));
    const hi = angle.mul(B.point(t.high));
    const first = if (t.low == 0) Vec.point(.{ .x = 1, .y = 0 }) else trigAt(lo);
    var result = if (t.low == t.high) first else first.hull(trigAt(hi));
    if (lo.low <= B.up(Path.Arc.quarter) and hi.high >= Path.Arc.quarter) {
        result.y.high = 1;
        result.x = result.x.hull(B.point(0));
    }
    if (sweep < 0) result.y = result.y.neg();
    return result;
}

inline fn orbit(a: Path.Arc, t: B) struct { p: Vec, radial: Vec, tangent: Vec } {
    const rot = trig(t, a.sweep);
    const x = Vec.point(a.u);
    const y = Vec.point(a.v);
    const radial = x.scale(rot.x).add(y.scale(rot.y));
    var p = Vec.point(a.center).add(radial);
    if (t.low == 0) p = p.hull(Vec.point(a.start));
    if (t.high == 1) p = p.hull(Vec.point(a.end));
    return .{ .p = p, .radial = radial, .tangent = y.scale(rot.x).sub(x.scale(rot.y)) };
}

/// Point queries consume only these two fields. In particular the
/// midpoint contraction does not need a second derivative or turn.
pub const Ruling = struct { origin: Vec, ray: Vec };

/// A single evaluation supplies the normal frame and the derivative
/// used by fixed rulings. Neither normalization nor a second traversal
/// of the control polygon is needed to reconstruct velocity.
pub const Sample = struct {
    frame: Frame,
    velocity: Vec,

    inline fn select(s: Sample, comptime Output: type) Output {
        if (Output == Ruling) return .{ .origin = s.frame.origin, .ray = s.frame.ray };
        if (Output == Frame) return s.frame;
        return s;
    }
};

// The normal-only consumer does not need a second, unnormalized
// tangent. Keep the angular enclosure out of the per-chart loops.
fn arc(a: Path.Arc, t: B, comptime Output: type) Output {
    const x = Vec.point(a.u);
    const y = Vec.point(a.v);
    const rotation = orbit(a, t);
    const p = rotation.p;
    const tangent = rotation.tangent;
    const sweep = B.point(a.sweep);
    if (Output == Tangent) return .{ .p = p, .d = tangent.scale(sweep) };
    const basis: Frame = if (a.radius()) |r| blk: {
        const signed = if (a.sweep > 0) tangent else tangent.scale(B.point(-1));
        const turn = B.point(if (a.circleCCW()) @abs(a.sweep) else -@abs(a.sweep));
        const length = x.norm().hull(B.point(r));
        break :blk .{ .origin = p, .ray = normal(signed, length), .speed = length.mul(B.point(@abs(a.sweep))), .turn = turn };
    } else regular(p, tangent.scale(sweep), x.cross(y).mul(sweep.square()).mul(sweep));
    return (Sample{ .frame = basis, .velocity = tangent.scale(sweep) }).select(Output);
}

// Specialize by the requested differential data, not by call site.
// Forcing this dispatch into every consumer duplicates the interval
// evaluation of all native curve types (even within a single loop).
fn evaluate(curve: Path.Curve, t: B, comptime Output: type) Output {
    const result: Sample = switch (curve) {
        .line => |l| blk: {
            const p = Vec.point(l[0]);
            const q = Vec.point(l[1]);
            const d = q.sub(p);
            const position = controls(2, .{ p, q }, t);
            if (Output == Tangent) return .{ .p = position, .d = d };
            const speed = d.norm();
            break :blk .{ .frame = .{ .origin = position, .ray = normal(d, speed), .speed = speed, .turn = B.point(0) }, .velocity = d };
        },
        .cubic => |c| blk: {
            const j = cubic(c, t, if (Output == Tangent or Output == Ruling) Tangent else Jet);
            if (Output == Tangent) return j;
            if (Output == Ruling) return .{ .origin = j.p, .ray = normal(j.d, j.d.norm()) };
            break :blk .{ .frame = regular(j.p, j.d, j.d.cross(j.dd)), .velocity = j.d };
        },
        .arc => |a| return arc(a, t, Output),
    };
    return result.select(Output);
}

pub fn ruling(curve: Path.Curve, t: B) Ruling {
    return evaluate(curve, t, Ruling);
}

pub fn sample(curve: Path.Curve, t: B) Sample {
    return evaluate(curve, t, Sample);
}

pub fn frame(curve: Path.Curve, t: B) Frame {
    return evaluate(curve, t, Frame);
}

pub fn derivative(curve: Path.Curve, t: B) Vec {
    return evaluate(curve, t, Tangent).d;
}

pub fn directed(curve: Path.Curve, t: B, d: *const @import("../Ribbon.zig").Chord) Frame {
    const j = evaluate(curve, t, Tangent);
    const ray = d.direction();
    return .{ .origin = j.p.add(d.base()), .ray = ray, .speed = j.d.cross(ray), .turn = B.point(0) };
}

/// F=(p-C)·C' has the same zeros as the unit tangent equation
/// wherever speed is positive. Avoid division near a fold.
pub const Normal = struct { f: B, dt: B, dtt: B, gradient: Vec, dt_gradient: Vec };

pub fn normalEquation(curve: Path.Curve, t: B, p: Vec) ?Normal {
    const j: Jet = switch (curve) {
        .line => return null,
        .cubic => |c| cubic(c, t, Jet),
        .arc => |a| blk: {
            const o = orbit(a, t);
            const d = o.tangent.scale(B.point(a.sweep));
            const k = B.point(a.sweep).square().neg();
            break :blk .{ .p = o.p, .d = d, .dd = o.radial.scale(k), .ddd = d.scale(k) };
        },
    };
    const delta = p.sub(j.p);
    const out = Normal{
        .f = delta.dot(j.d),
        .dt = delta.dot(j.dd).sub(j.d.dot(j.d)),
        .dtt = delta.dot(j.ddd).sub(j.d.dot(j.dd).mul(B.point(3))),
        .gradient = j.d,
        .dt_gradient = j.dd,
    };
    if (!out.f.finite() or !out.dt.finite() or !out.dtt.finite()) return null;
    return out;
}

/// Unit direction at a fraction of an exact half turn.
pub fn halfTurn(t: f64) Vec {
    const pi: B = .{ .low = std.math.pi, .high = B.up(std.math.pi) };
    return trigAt(pi.mul(B.point(t)));
}

pub fn body(curve: Path.Curve, t: B, u: B) !Projection {
    return frame(curve, t).projection(u);
}

pub fn directions(f: Fan, radius: f64) [2]Vec {
    const x = Vec.point(f.from);
    const y = Vec.point(f.to);
    if (radius == 1 and f.offset.eql(.zero)) return .{ x, y };
    const offset = Vec.point(f.offset);
    const k = B.point(1).divPositive(.point(radius));
    return .{ x.sub(offset).scale(k), y.sub(offset).scale(k) };
}

pub fn fan(f: Fan, radius: f64, center: g.Point, t: B, u: B) !Projection {
    const x, const y = directions(f, radius);
    if (f.sweep == 0) return project(Vec.point(center).add(.point(f.offset)), controls(2, .{ x, y }, t), u, u.neg().mul(x.cross(y)));
    const rot = trig(t, f.sweep);
    // The metric coordinate is independent of the rounding of a
    // stored direction. Include the rounded endpoint samples as well.
    const axis = normal(x.right(), x.norm()).hull(x);
    const left: Vec = .{ .x = axis.y.neg(), .y = axis.x };
    var ray = axis.scale(rot.x).add(left.scale(rot.y));
    if (t.high == 1) ray = ray.hull(normal(y.right(), y.norm())).hull(y);
    return project(Vec.point(center), ray, u, u.neg().mul(B.point(f.sweep)));
}
