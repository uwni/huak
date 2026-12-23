//! Tests for constrained Bernstein bounds (Lagrangian certificates and
//! Projected Polyhedron box contraction).
const std = @import("std");
const t = std.testing;
const bernstein = @import("../../../algebra/bernstein/root.zig");
const constrained = @import("../../../algebra/bernstein/constrained.zig");

const P2 = bernstein.Polynomial(2, 6);
const G2 = constrained.Guard(2, 6);
const C2 = constrained.Constrained(2, 6);

fn diff(a: P2, b: P2) !P2 {
    var out = a;
    try out.combine(.subtract, &b);
    return out;
}

test "Lagrangian certificate proves guarded channel validity y - x >= 0 under x < y" {
    const u = P2.variable(0, 0, 1);
    const v = P2.variable(1, 0, 1);
    const y_minus_x = try diff(v, u);
    const guard: G2 = .{ .poly = try diff(u, v), .strict = true };

    const ext = C2.extremes(&y_minus_x, &.{guard});
    try t.expect(!ext.empty);
    // Soundness includes polynomial combination rounding uncertainty (~1e-15).
    try t.expect(ext.lo >= -1e-12 and ext.lo <= 0);
    try t.expect(ext.hi >= 1 and ext.hi <= 1 + 1e-12);
}

test "Lagrangian certificate tightens min(x,y) residual to exact h/4 with one split" {
    const h = 0.25;
    const u = P2.variable(0, 0, h);
    const v = P2.variable(1, 0, h);
    // Bilinear fit to min(x, y) on [0, h]^2 has corners (0, 0, h, 0).
    const res = try u.residual(.{ 0, 0, h, 0 });
    const guard: G2 = .{ .poly = try diff(u, v), .strict = true };

    // Unconstrained bound is h; single-box Lagrangian halves it to h/2;
    // one split certifies the exact theoretical maximum h/4.
    try t.expect(res.absoluteBound() >= h);
    const single = C2.extremes(&res, &.{guard});
    try t.expect(!single.empty);
    try t.expect(single.hi <= h * 0.5 + 1e-12);
    const refined = C2.maxAbs(&res, &.{guard}, h * 0.25 + 1e-12);
    try t.expect(refined >= h * 0.25 and refined <= h * 0.25 + 1e-12);
}

test "strict vs non-strict guards distinguish boundary-touching infeasibility" {
    // Exact zero-uncertainty bilinear model of x - y on [0.5, 1] x [0, 0.5]:
    // corners (00, 01, 11, 10) = (0.5, 0, 0.5, 1), touching 0 at (0.5, 0.5).
    var exact: P2 = .{ .uncertainty = 0 };
    exact.net.setCorners(.{ 0.5, 0, 0.5, 1 });

    // x < y is strictly impossible on the closed box (even at the touching corner).
    const strict_guard: G2 = .{ .poly = exact, .strict = true };
    try t.expect(C2.isEmpty(&.{strict_guard}));

    // x <= y is still feasible at the corner (0.5, 0.5).
    const non_strict: G2 = .{ .poly = exact, .strict = false };
    try t.expect(!C2.isEmpty(&.{non_strict}));

    // With nonzero rounding uncertainty, soundness refuses to declare x < y empty.
    const u = P2.variable(0, 0.5, 1);
    const v = P2.variable(1, 0, 0.5);
    const noisy: G2 = .{ .poly = try diff(u, v), .strict = true };
    try t.expect(!C2.isEmpty(&.{noisy}));
}

test "Projected Polyhedron box contraction tightens nonlinear guard x^2 + y^2 <= 0.25" {
    const x = P2.variable(0, 0, 1);
    const y = P2.variable(1, 0, 1);
    var g = try x.mul(&x);
    const y2 = try y.mul(&y);
    try g.combine(.add, &y2);
    try g.combine(.subtract, &try P2.constant(0.25));
    const guard: G2 = .{ .poly = g, .strict = false };

    // On [0,1]^2 under x^2 + y^2 <= 0.25, x <= 0.5 and y <= 0.5.
    // Projected polyhedron contracts the box along both axes.
    var sub: [2][2]f64 = @splat(.{ 0, 1 });
    try t.expect(C2.contractBox(&.{guard}, &sub));
    try t.expect(sub[0][1] < 0.75);
    try t.expect(sub[1][1] < 0.75);

    const ext = C2.extremes(&x, &.{guard});
    try t.expect(!ext.empty);
    try t.expect(ext.lo >= -1e-12);
    // Must stay strictly sound (>= true max 0.5) and beat the unconstrained 1.0.
    try t.expect(ext.hi >= 0.5 and ext.hi < 0.8);
}

test "multiple guards cooperate via coordinate descent and stay sound over samples" {
    const x = P2.variable(0, 0, 1);
    const y = P2.variable(1, 0, 1);
    // Feasible triangle: x <= 0.6 and y <= x.
    const g1: G2 = .{ .poly = try diff(x, try P2.constant(0.6)), .strict = false };
    const g2: G2 = .{ .poly = try diff(y, x), .strict = false };
    const guards = [_]G2{ g1, g2 };

    // Function: x + y on feasible set has true range [0, 1.2].
    var f = x;
    try f.combine(.add, &y);
    const ext = C2.extremes(&f, &guards);
    try t.expect(!ext.empty);
    try t.expect(ext.lo <= 0 and ext.hi >= 1.2 and ext.hi <= 1.2 + 1e-10);

    // Soundness sweep on a dense grid.
    for (0..33) |i| for (0..33) |j| {
        const u = @as(f64, @floatFromInt(i)) / 32.0;
        const v = @as(f64, @floatFromInt(j)) / 32.0;
        if (u <= 0.6 and v <= u) {
            const val = u + v;
            try t.expect(ext.lo <= val and val <= ext.hi);
        }
    };
}
