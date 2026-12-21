//! One affine ruling between two fixed support vertices. Rounded
//! frames serve evaluation. Interval and exact queries refer to the
//! original vertices, including for non-representable transverse units.
//! See Attene, Indirect predicates for geometric constructions.
const std = @import("std");
const g = @import("../../geometry.zig");
const algebra = @import("../../algebra.zig");
const Bounds = algebra.Bounds;
const Q = algebra.Rational;
const ranges = @import("range.zig");
const Vec = ranges.Vec;
const Exact = @import("../../path/equation.zig").Vector(Q);
const Width = @import("../Ribbon.zig").Width;
const Chord = @This();

width: Width,
slab: Bounds,
ends: [2]g.Point,

pub fn init(p: g.Point, q: g.Point, width: Width) Chord {
    return .{
        .ends = .{ p, q },
        .width = width,
        .slab = undefined,
    };
}

pub fn shift(d: *const Chord, u: f64) Vec {
    if (u == -d.width.radius) return .point(d.ends[0]);
    if (u == d.width.radius) return .point(d.ends[1]);
    return d.base().add(d.direction().scale(.point(u)));
}

/// D(u) = ((r-u)P + (r+u)Q)/(2r). At either endpoint the other
/// coefficient is exactly zero, so no division is needed.
pub fn exact(d: *const Chord, a: std.mem.Allocator, u: f64) !Exact {
    if (u == -d.width.radius) return Exact.from(a, d.ends[0]);
    if (u == d.width.radius) return Exact.from(a, d.ends[1]);
    const r = try Q.from(a, d.width.radius);
    const t = try Q.from(a, u);
    const v = try (try r.add(t)).div(try r.add(r));
    const p = try Exact.from(a, d.ends[0]);
    const delta = try (try Exact.from(a, d.ends[1])).sub(p);
    return p.add(.{ .x = try delta.x.mul(v), .y = try delta.y.mul(v) });
}
/// Project one transverse unit onto the current normal. The
/// physical half width is r*p. In normalized material units the
/// outer line therefore lies at r + gap/p. A rank-one nib has
/// zero minimum width and retains its finite chord as its reach.
pub fn reach(d: *const Chord, tangent: g.Point) f64 {
    const p = @max(1, tangent.cross(d.ray()));
    return d.width.radius + (d.width.outer - d.width.radius) / p;
}

pub const Scale = struct { value: Bounds, rate: Bounds };

/// Convert the signed coordinate to the reference outer radius
/// before applying the common clearance law. Differentiate p=N·D
/// with N' = -turn T. The normal cone covers the entire slab.
pub fn scale(d: *const Chord, curve: @import("../../path/Path.zig").Curve, t: Bounds) Scale {
    return d.scaleAt(ranges.frame(curve, t), d.direction());
}

pub fn scaleAt(d: *const Chord, f: ranges.Frame, axis: Vec) Scale {
    const r = Bounds.point(d.width.radius);
    const outer = Bounds.point(d.width.outer);
    const gap = outer.sub(r);
    const rho = f.ray.dot(axis);
    if (rho.high <= 1 or d.width.radius == d.width.outer)
        return .{ .value = .point(1), .rate = .point(0) };
    const p = Bounds{ .low = @max(1, rho.low), .high = rho.high };
    const den = p.mul(r).add(gap);
    const value = outer.divPositive(r.add(gap.divPositive(p)));
    const turn = f.turn orelse return .{ .value = value, .rate = .{ .low = -std.math.inf(f64), .high = std.math.inf(f64) } };
    const dp = f.ray.right().dot(axis).mul(turn).neg();
    const rate = dp.mul(outer).mul(gap).divPositive(den.square());
    return .{ .value = value, .rate = if (rho.low <= 1) rate.hull(.point(0)) else rate };
}

pub inline fn offset(d: *const Chord) g.Point {
    return d.ends[0].lerp(d.ends[1], 0.5);
}
pub inline fn halfSpan(d: *const Chord) g.Point {
    return d.ends[1].sub(d.ends[0]).scale(0.5);
}
pub inline fn ray(d: *const Chord) g.Point {
    return d.halfSpan().scale(1 / d.width.radius);
}
pub inline fn base(d: *const Chord) Vec {
    return Vec.point(d.ends[0]).add(.point(d.ends[1])).scale(.point(0.5));
}
pub inline fn direction(d: *const Chord) Vec {
    return Vec.point(d.ends[1]).sub(.point(d.ends[0])).scale(Bounds.point(0.5).divPositive(.point(d.width.radius)));
}
