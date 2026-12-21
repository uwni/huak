const std = @import("std");
const testing = std.testing;
const b = @import("bernstein.zig");

test "an affine certificate keeps residuals that rounded first differences lose" {
    const u = std.math.floatTrueMin(f64);
    try testing.expect(b.isAffine(&.{0}));
    try testing.expect(b.isAffine(&.{ -u, 0, u, 2 * u }));
    try testing.expect(!b.isAffine(&.{ -1, u, 1 }));
    try testing.expect(!b.isAffine(&.{ 0, 1, 2, std.math.nextAfter(f64, 3, 4) }));
    try testing.expect(!b.isAffine(&.{ -std.math.floatMax(f64), std.math.floatMax(f64) }));
    try testing.expect(!b.isAffine(&.{ 0, 0, std.math.nan(f64) }));
}

test "cubic values and derivatives agree with independent de Casteljau evaluations" {
    for (0..33) |i| {
        const u = @as(f64, @floatFromInt(i)) / 32;
        var c = [4]f64{ -5, 2, 0, -1 };
        var d = [3]f64{ 21, -6, -3 };
        var value: f64 = 0;
        var slope: f64 = 0;
        for (c, b.cubicWeights(u), b.cubicDerivatives(u)) |p, w, dw| {
            value += p * w;
            slope += p * dw;
        }
        try testing.expectEqual(b.evaluateInPlace(f64, &c, u), value);
        try testing.expectEqual(b.evaluateInPlace(f64, &d, u), slope);
    }
}

test "product weights partition unity for every output index" {
    const basis = b.Basis(12);
    try testing.expectEqual(@as(f64, 924), basis.binomial(12, 6));
    try testing.expectEqual(@as(f64, 0.6), basis.weight(2, 1, 3, 1));
    for (0..13) |m| for (0..13 - m) |n| for (0..m + n + 1) |k| {
        var sum: f64 = 0;
        for (k -| n..@min(m, k) + 1) |i| {
            const w = basis.weight(m, i, n, k - i);
            try testing.expect(w > 0);
            try testing.expectEqual(w, basis.weight(n, k - i, m, i));
            sum += w;
        }
        try testing.expectApproxEqAbs(1, sum, 4 * std.math.floatEps(f64));
    };
}

test "elevation, sum, product and constant quotient enclose independent point values" {
    const P = b.Polynomial(12);
    const t = P.identity();
    var one_minus_t = try P.constant(1);
    try one_minus_t.combine(.subtract, t);
    var p = try t.mul(&one_minus_t);
    try testing.expectEqualSlices(f64, &.{ 0, 0.5, 0 }, p.coeff[0..3]);
    try p.elevate(6);
    var q = try p.mul(&p);
    try q.combine(.add, t);
    try q.divideByConstant(&try P.constant(3));
    try testing.expectEqual(12, q.degree);
    for (0..65) |i| {
        const u = @as(f128, @floatFromInt(i)) / 64;
        const f = u * (1 - u);
        const expected = (f * f + u) / 3;
        var coeff: [13]f128 = undefined;
        for (&coeff, q.coeff) |*v, c| v.* = c;
        try testing.expect(@abs(b.evaluateInPlace(f128, &coeff, u) - expected) <= q.uncertainty);
    }
}

test "polynomial degree, nonfinite and ill-conditioned divisors are rejected" {
    const P = b.Polynomial(2);
    var p = P.identity();
    const q = try p.mul(&p);
    try testing.expectError(error.DegreeLimit, q.mul(&p));
    try testing.expectError(error.DegreeLimit, p.elevate(3));
    try testing.expectError(error.NonFinite, P.constant(std.math.nan(f64)));
    try testing.expectError(error.NonConstantDivisor, p.divideByConstant(&q));
    try testing.expectError(error.DivisionByZero, p.divideByConstant(&try P.constant(-0.0)));
    var uncertain = try P.constant(1);
    uncertain.uncertainty = 1;
    try testing.expectError(error.PrecisionRange, p.divideByConstant(&uncertain));
}
