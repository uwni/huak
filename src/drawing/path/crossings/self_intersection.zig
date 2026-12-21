//! Certify off-diagonal roots of a single cubic before constructing a crossing.
const std = @import("std");
const g = @import("../../geometry.zig");
const Path = @import("../Path.zig");

const algebra = @import("../../algebra.zig");
const equation = @import("../equation.zig");
const Allocator = std.mem.Allocator;
const Hit = Path.cubic_intersect.Intersection;

/// A nonconstant monotone control coordinate has a strictly signed
/// derivative throughout the open interval by Bernstein positivity.
fn monotone(c: g.Cubic, comptime axis: []const u8) bool {
    const a = @field(c.p0, axis);
    const b = @field(c.p1, axis);
    const d = @field(c.p2, axis);
    const e = @field(c.p3, axis);
    return a != e and ((a <= b and b <= d and d <= e) or (a >= b and b >= d and d >= e));
}

fn makeHit(curve: g.Cubic, tolerance: f64, u: f64, v: f64) !Hit {
    const one = curve.at(u);
    const two = curve.at(v);
    if (!one.isFinite() or !two.isFinite() or one.distance(two) > tolerance) return error.ResolutionLimit;
    var event: Hit = .{ .point = one.lerp(two, 0.5), .a = u, .b = v };
    if (event.a == event.b) return error.ResolutionLimit;
    // Off the diagonal C'(u) x C'(v) = (v-u)^3 (A x B).
    // Two isolated roots prove both factors nonzero. At a node the
    // incident segment on the other side must still be consulted.
    if (event.a > 0 and event.b < 1) event.multiplicity = 1;
    return event;
}

pub fn selfIntersection(allocator: Allocator, curve: g.Cubic, tolerance: f64) !?Hit {
    if (monotone(curve, "x") or monotone(curve, "y") or Path.cubic_intersect.pointCurve(curve)) return null;
    var buffer: [2]algebra.filtered_roots.Estimate = undefined;
    const controls = try equation.loop(algebra.Ball, allocator, curve);
    if (algebra.filtered_roots.solve(2, controls, &buffer)) |roots| {
        if (roots.len == 1 and roots[0].multiplicity == 2) return error.NonTransverseCrossing;
        if (roots.len < 2) return null;
        if (makeHit(curve, tolerance, roots[0].t, roots[1].t)) |event| return event else |_| {}
    }
    var proof: equation.Proof = undefined;
    proof.init(allocator);
    defer proof.deinit();
    return exact(&proof, curve, tolerance) catch |err| switch (err) {
        error.CoincidentCurves, error.NonTransverseCrossing => return err,
        else => return proof.failure(err),
    };
}

noinline fn exact(proof: *equation.Proof, curve: g.Cubic, tolerance: f64) !?Hit {
    const Q = algebra.Rational;
    const a = proof.arena.allocator();
    const controls = try equation.loop(Q, a, curve);
    var buffer: [2]algebra.sturm.Root = undefined;
    const roots = try proof.roots(2, controls, &buffer) orelse {
        // All coefficient vectors are parallel. A collinear polynomial
        // retraces an interval iff its derivative changes sign inside.
        const box = curve.controlBounds();
        const x = box.width() >= box.height();
        var slope: [3]Q = undefined;
        var last = try Q.from(a, if (x) curve.p0.x else curve.p0.y);
        for (&slope, [_]g.Point{ curve.p1, curve.p2, curve.p3 }) |*d, p| {
            const next = try Q.from(a, if (x) p.x else p.y);
            d.* = try next.sub(last);
            last = next;
        }
        const critical = try proof.roots(2, slope, &buffer) orelse return null;
        for (critical) |r| {
            if (r.exact() and (r.low == 0 or r.low == 1)) continue;
            if (r.multiplicity.? % 2 != 0) return error.CoincidentCurves;
        }
        return null;
    };
    if (roots.len == 1 and roots[0].multiplicity == 2) return error.NonTransverseCrossing;
    if (roots.len < 2) return null;
    return try makeHit(curve, tolerance, try equation.time(proof, roots[0]), try equation.time(proof, roots[1]));
}
