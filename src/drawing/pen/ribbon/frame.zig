//! Differential of a ruled projection. For a left normal body the
//! determinant is speed - u * d(angle)/dt. A fan has fixed origin.
const std = @import("std");
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const Direction = @import("../../path/Direction.zig");
const Fan = @import("../Ribbon.zig").Fan;
pub const right = @import("../envelope/parallel.zig").right;
const Point = g.Point;

pub const Frame = struct {
    origin: Point,
    ray: Point,
    speed: f64,
    turn: f64,
};

const Motion = struct { tangent: Point, speed: f64, turn: f64 };

/// Endpoints dominate construction work. Reuse the native limiting
/// directions without evaluating a position, speed or angular rate.
pub fn direction(curve: Path.Curve, t: f64) !Point {
    return switch (curve) {
        .line => |l| l[1].sub(l[0]).normalized(),
        .cubic => |c| if (t == 0 or t == 1) endpoint(c, t) else (try motion(curve, t)).tangent,
        .arc => |arc| arc.derivative(t).normalized(),
    };
}

fn motion(curve: Path.Curve, t: f64) !Motion {
    const d = curve.derivative(t);
    const speed = d.norm();
    if (curve == .cubic) {
        const c = curve.cubic;
        const a = c.p1.sub(c.p0);
        const b = c.p2.sub(c.p1);
        const e = c.p3.sub(c.p2);
        const scale = @max(@abs(a.x), @abs(a.y), @abs(b.x), @abs(b.y), @abs(e.x), @abs(e.y));
        // Subtraction of the Bernstein terms loses useful digits near a
        // stop. Re-evaluate there and include the one-sided endpoint jets.
        if (speed <= @sqrt(std.math.floatEps(f64)) * scale or !std.math.isFinite(speed)) {
            const refined = try Direction.refine(c, t);
            return .{ .tangent = refined.tangent, .speed = refined.speed, .turn = refined.turn };
        }
        const tangent = if (t == 0 or t == 1) try endpoint(c, t) else try d.normalized();
        const second = c.secondDerivative(t);
        return .{ .tangent = tangent, .speed = speed, .turn = tangent.cross(second) / speed };
    }
    if (speed == 0) return error.UndefinedPathFrame;
    const tangent = try d.normalized();
    if (curve == .line) return .{ .tangent = tangent, .speed = speed, .turn = 0 };
    const a = curve.arc;
    if (a.radius()) |r| {
        const travel = @abs(a.sweep);
        return .{ .tangent = tangent, .speed = r * travel, .turn = if (a.circleCCW()) travel else -travel };
    }
    // d(angle)/dt = sweep * cross(U,V) / |V cos - U sin|².
    const q = @abs(a.sweep) / speed;
    return .{ .tangent = tangent, .speed = speed, .turn = a.sweep * a.u.scale(q).cross(a.v.scale(q)) };
}

fn endpoint(c: g.Cubic, t: f64) !Point {
    return (if (t == 0) c.startTangent() else c.endTangent()).normalized();
}

pub fn body(curve: Path.Curve, t: f64) !Frame {
    const m = try motion(curve, t);
    const origin = curve.at(t);
    if (!origin.isFinite() or !std.math.isFinite(m.speed) or !std.math.isFinite(m.turn)) return error.ResolutionLimit;
    return .{ .origin = origin, .ray = right(m.tangent).scale(-1), .speed = m.speed, .turn = m.turn };
}

pub fn chord(curve: Path.Curve, t: f64, d: *const @import("../Ribbon.zig").Chord) Frame {
    const ray = d.ray();
    return .{ .origin = curve.at(t).add(d.offset()), .ray = ray, .speed = curve.derivative(t).cross(ray), .turn = 0 };
}

pub fn fan(f: Fan, radius: f64, center: Point, t: f64) Frame {
    const from, const to = f.directions(radius);
    const ray = if (t == 0) from else if (t == 1) to else if (f.sweep == 0)
        from.lerp(to, t)
    else
        g.Transform.rotation(t * f.sweep).apply(from);
    return .{ .origin = center.add(f.offset), .ray = ray, .speed = 0, .turn = if (f.sweep == 0) from.cross(to) else f.sweep };
}
