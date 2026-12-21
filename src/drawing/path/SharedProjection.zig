//! A pair with an identical injective scalar projection is a univariate
//! problem. No choice of coordinate frame or geometric epsilon is needed.
const std = @import("std");
const g = @import("../geometry.zig");
const algebra = @import("../algebra.zig");
const equation = @import("equation.zig");
const Hit = @import("cubic_intersect.zig").Intersection;
const Allocator = std.mem.Allocator;
const Pair = @This();

a: g.Cubic,
b: g.Cubic,
reverse: bool,
x: bool,

/// Every paired displacement is parallel to the same nonzero vector D.
/// Thus cross(D,A(t)) = cross(D,B(t)) identically. The Bernstein
/// derivative has a strict sign on (0,1) if all projected control
/// differences have one weak sign and at least one is nonzero.
fn init(a: g.Cubic, b: g.Cubic, reverse: bool) ?Pair {
    const v = if (reverse) b.reversed() else b;
    const p = [_]g.Point{ a.p0, a.p1, a.p2, a.p3 };
    const q = [_]g.Point{ v.p0, v.p1, v.p2, v.p3 };
    const k = for (p, q, 0..) |s, t, i| {
        if (!s.eql(t)) break i;
    } else return null;
    for (k + 1..4) |i| if (g.crossSign(p[k], q[k], p[i], q[i]) != .eq) return null;
    var direction: std.math.Order = .eq;
    for (0..3) |i| {
        const sign = g.crossSign(p[k], q[k], p[i], p[i + 1]);
        if (sign == .eq) continue;
        if (direction != .eq and direction != sign) return null;
        direction = sign;
    }
    if (direction == .eq) return null;
    return .{ .a = a, .b = b, .reverse = reverse, .x = p[k].x != q[k].x };
}

fn controls(pair: Pair, comptime T: type, a: Allocator) ![4]T {
    const b = if (pair.reverse) pair.b.reversed() else pair.b;
    var result: [4]T = undefined;
    for (&result, [_]g.Point{ pair.a.p0, pair.a.p1, pair.a.p2, pair.a.p3 }, [_]g.Point{ b.p0, b.p1, b.p2, b.p3 }) |*d, p, q| {
        const u = try T.from(a, if (pair.x) p.x else p.y);
        const v = try T.from(a, if (pair.x) q.x else q.y);
        d.* = try u.sub(v);
    }
    return result;
}

fn event(pair: Pair, t: f64, u: f64, order: u8, point: ?g.Point, tolerance: f64) !Hit {
    const p = pair.a.at(t);
    const q = pair.b.at(u);
    const image = point orelse p.lerp(q, 0.5);
    if (!p.isFinite() or !q.isFinite() or !image.isFinite() or p.distance(q) > tolerance or
        p.distance(image) > tolerance or q.distance(image) > tolerance) return error.ResolutionLimit;
    if (t > 0 and t < 1 and (u == 0 or u == 1)) return error.ResolutionLimit;
    return .{ .point = image, .a = t, .b = u, .multiplicity = if (t > 0 and t < 1) order else null };
}

pub fn intersections(allocator: Allocator, a: g.Cubic, b: g.Cubic, tolerance: f64) !?[]Hit {
    const pair = init(a, b, false) orelse init(a, b, true) orelse return null;
    var out: [3]Hit = undefined;
    const values = try pair.controls(algebra.Ball, allocator);
    var buffer: [3]algebra.filtered_roots.Estimate = undefined;
    if (algebra.filtered_roots.solve(3, values, &buffer)) |roots| {
        for (roots, 0..) |r, i| {
            out[i] = pair.event(r.t, if (pair.reverse) 1 - r.t else r.t, r.multiplicity, null, tolerance) catch break;
        } else return try allocator.dupe(Hit, out[0..roots.len]);
    }
    var proof: equation.Proof = undefined;
    proof.init(allocator);
    defer proof.deinit();
    const n = pair.exact(&proof, tolerance, &out) catch |err| return proof.failure(err);
    return try allocator.dupe(Hit, out[0..n]);
}

noinline fn exact(pair: Pair, proof: *equation.Proof, tolerance: f64, out: *[3]Hit) !usize {
    const a = proof.arena.allocator();
    const values = try pair.controls(algebra.Rational, a);
    var buffer: [3]algebra.sturm.Root = undefined;
    // The selected component differs at the defining pair of controls.
    const roots = (try proof.roots(3, values, &buffer)).?;
    for (roots, 0..) |r, i| {
        const value = try equation.sample(proof, r, pair.reverse);
        const t = try equation.narrow(value);
        const u = if (!pair.reverse) t else try equation.narrow(try (try algebra.Rational.from(a, 1)).sub(value));
        const image = if (r.local != null) try equation.position(.{ .cubic = pair.a }, value) else null;
        out[i] = try pair.event(t, u, @intCast(r.multiplicity.?), image, tolerance);
    }
    return roots.len;
}
