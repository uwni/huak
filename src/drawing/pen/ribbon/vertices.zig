//! Vertices of a regular plane curve, in native segment time. The normal
//! map changes fold order where the signed radius is stationary.
const std = @import("std");
const algebra = @import("../../algebra.zig");
const equation = @import("../../path/equation.zig");
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const range = @import("range.zig");
const B = algebra.Bounds;
const Q = algebra.Rational;

/// An isolating enclosure, never a rounded replacement for the root.
/// Order zero is a regular subdivision or physical endpoint. Otherwise
/// order is the multiplicity of the zero of the radius derivative.
pub const Cut = struct {
    t: B,
    order: u8 = 0,
    /// A trim intersects the isolating bracket. The cut is the root
    /// clamped to this slab, not evidence of contact inside the slab.
    clipped: bool = false,

    pub fn at(t: f64) Cut {
        return .{ .t = B.point(t) };
    }
};

pub const List = struct {
    cuts: [5]Cut = undefined,
    count: usize = 0,

    fn append(self: *List, t: B, order: usize) void {
        self.cuts[self.count] = .{ .t = t, .order = @intCast(order) };
        self.count += 1;
    }
};

fn filtered(a: std.mem.Allocator, c: g.Cubic) !?List {
    const controls = try equation.radiusDerivative(algebra.Ball, a, c);
    var roots: [5]algebra.filtered_roots.Estimate = undefined;
    var out: List = .{};
    for (algebra.filtered_roots.solve(5, controls, &roots) orelse return null) |root| {
        const t = if (root.radius == 0) B.point(root.t) else B.point(root.t).add(.{ .low = -root.radius, .high = root.radius });
        if (!t.finite() or t.low < 0 or t.high > 1) return null;
        if (out.count > 0 and out.cuts[out.count - 1].t.high >= t.low) return null;
        out.append(t, root.multiplicity);
    }
    return out;
}

noinline fn isolate(proof: *equation.Proof, c: g.Cubic) !List {
    const controls = try equation.radiusDerivative(Q, proof.arena.allocator(), c);
    var roots: [5]algebra.sturm.Root = undefined;
    var out: List = .{};
    for (try proof.roots(5, controls, &roots) orelse return out) |root| {
        // The proof arena also owns any extra dyadic digits. Do not
        // silently merge distinct vertices when exporting a binary64 cut.
        if (root.local != null) return error.ResolutionLimit;
        out.append(.{ .low = root.low, .high = root.high }, root.multiplicity.?);
    }
    return out;
}

pub fn cubic(a: std.mem.Allocator, c: g.Cubic, remaining: *usize) !List {
    if (!algebra.takeWork(remaining, 1)) return error.GeometryWorkLimit;
    if (try filtered(a, c)) |list| return list;
    var proof: equation.Proof = undefined;
    proof.init(a);
    defer proof.deinit();
    proof.work = @min(proof.work, remaining.*);
    const initial = proof.work;
    defer remaining.* -= initial - proof.work;
    return isolate(&proof, c) catch |err| {
        if (err == error.WorkLimit) return error.GeometryWorkLimit;
        return proof.failure(err);
    };
}

/// The dot product of the rotating axes is A cos(2θ) + B sin(2θ).
/// A noncircle has exactly one zero in an open quarter turn unless
/// the axes start perpendicular, in which case both ends are zeros.
/// Bisect the full quarter so that no rounded atan2 decides whether
/// a vertex is just inside a trim. A partial sweep only rescales time.
pub fn ellipse(a: Path.Arc, remaining: *usize) !List {
    var out: List = .{};
    const rotated: g.Point = .{ .x = -a.v.y, .y = a.v.x };
    const initial = g.crossSign(.zero, a.u, .zero, rotated);
    const quarter = Path.Arc.quarter;
    if (initial == .eq) {
        out.append(B.point(0), 1);
        if (@abs(a.sweep) == quarter) out.append(B.point(1), 1);
        return out;
    }
    // Factor both coefficients before forming the dot products. Near
    // a circle one of these two vectors is tiny. Subtracting squared
    // norms after rotation would lose the entire angular signal.
    const u = range.Vec.point(a.u);
    const v = range.Vec.point(rotated);
    const p = u.sub(v);
    const q = u.add(v);
    const axis: range.Vec = .{ .x = p.cross(q), .y = if (a.sweep > 0) p.dot(q).neg() else p.dot(q) };
    var bracket: B = .{ .low = 0, .high = 1 };
    while (true) {
        const mid = (bracket.low + bracket.high) * 0.5;
        if (mid == bracket.low or mid == bracket.high) break;
        const old = bracket;
        for ([_]f64{ mid, (old.low + mid) * 0.5, (mid + old.high) * 0.5 }) |t| {
            if (!algebra.takeWork(remaining, 1)) return error.GeometryWorkLimit;
            const value = axis.dot(range.halfTurn(t));
            if (!value.finite()) return error.ResolutionLimit;
            if (value.contains(0)) continue;
            if ((value.low > 0) == (initial == .gt)) bracket.low = t else bracket.high = t;
            if (t == mid) break;
        }
        if (old.low == bracket.low and old.high == bracket.high) break;
    }
    if (@abs(a.sweep) != quarter) {
        bracket = bracket.mul(.{ .low = quarter, .high = B.up(quarter) }).divPositive(B.point(@abs(a.sweep)));
    }
    if (bracket.low <= 1) out.append(bracket, 1);
    return out;
}
