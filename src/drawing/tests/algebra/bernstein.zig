const std = @import("std");
const testing = std.testing;
const b = @import("../../algebra/bernstein/root.zig");

test "Bernstein subdivision tightens a residual without changing its chord" {
    const P = b.Polynomial(1, 6);
    const x = P.variable(0, 0, 1);
    var y = try x.mul(&x);
    y.uncertainty += 1e-9;
    const d = try y.residual(.{ 0, 1 });
    try testing.expect(d.absoluteBound() > 0.5);
    for (try d.split(0, 0.5)) |half| {
        try testing.expect(half.absoluteBound() >= 0.25 + 1e-9);
        try testing.expect(half.absoluteBound() < 0.25 + 1.001e-9);
    }
    const parts = try d.split(0, 0.3);
    for (parts, 0..) |part, i| {
        for (0..33) |k| {
            const u = @as(f64, @floatFromInt(k)) / 32;
            const t = if (i == 0) u * 0.3 else 0.3 + u * 0.7;
            var c = part.net.coeff;
            try testing.expectApproxEqAbs(t * t - t, b.evaluateInPlace(f64, c[0 .. part.net.degree[0] + 1], u), part.uncertainty);
        }
    }
    try testing.expectError(error.PrecisionRange, d.split(0, -0.1));
}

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
    const Basis = b.Basis(12);
    try testing.expectEqual(@as(f64, 924), Basis.binomial(12, 6));
    try testing.expectEqual(@as(f64, 0.6), Basis.weight(2, 1, 3, 1));
    for (0..13) |m| for (0..13 - m) |n| for (0..m + n + 1) |k| {
        var sum: f64 = 0;
        for (k -| n..@min(m, k) + 1) |i| {
            const w = Basis.weight(m, i, n, k - i);
            try testing.expect(w > 0);
            try testing.expectEqual(w, Basis.weight(n, k - i, m, i));
            sum += w;
        }
        try testing.expectApproxEqAbs(1, sum, 4 * std.math.floatEps(f64));
    };
}

test "elevation, sum, product and constant quotient enclose independent point values" {
    const P = b.Polynomial(1, 12);
    const t = P.variable(0, 0, 1);
    var one_minus_t = try P.constant(1);
    try one_minus_t.combine(.subtract, &t);
    var p = try t.mul(&one_minus_t);
    try testing.expectEqualSlices(f64, &.{ 0, 0.5, 0 }, p.net.coeff[0..3]);
    try p.elevate(0, 6);
    var q = try p.mul(&p);
    try q.combine(.add, &t);
    try q.divideByConstant(&try P.constant(3));
    try testing.expectEqual(12, q.net.degree[0]);
    for (0..65) |i| {
        const u = @as(f128, @floatFromInt(i)) / 64;
        const f = u * (1 - u);
        const expected = (f * f + u) / 3;
        var coeff: [13]f128 = undefined;
        for (&coeff, q.net.coeff) |*v, c| v.* = c;
        try testing.expect(@abs(b.evaluateInPlace(f128, &coeff, u) - expected) <= q.uncertainty);
    }
}

test "polynomial degree, nonfinite and ill-conditioned divisors are rejected" {
    const P = b.Polynomial(1, 2);
    var p = P.variable(0, 0, 1);
    const q = try p.mul(&p);
    try testing.expectError(error.DegreeLimit, q.mul(&p));
    try testing.expectError(error.DegreeLimit, p.elevate(0, 3));
    try testing.expectError(error.NonFinite, P.constant(std.math.nan(f64)));
    try testing.expectError(error.NonConstantDivisor, p.divideByConstant(&q));
    try testing.expectError(error.DivisionByZero, p.divideByConstant(&try P.constant(-0.0)));
    var uncertain = try P.constant(1);
    uncertain.uncertainty = 1;
    try testing.expectError(error.PrecisionRange, p.divideByConstant(&uncertain));
}

test "one axis has no tensor padding and agrees with both constant extensions" {
    const P = b.Polynomial(1, 6);
    const Q = b.Polynomial(2, 6);
    try testing.expectEqual(@sizeOf(struct { degree: usize, coeff: [7]f64, uncertainty: f64 }), @sizeOf(P));
    const x = P.variable(0, -2, 3);
    const p = try x.mul(&x);
    const cut = try p.restrict(0, 0.25, 0.75, 0);
    inline for (0..2) |axis| {
        const y = Q.variable(axis, -2, 3);
        const q = try y.mul(&y);
        try testing.expectEqual(0, q.net.degree[1 - axis]);
        try testing.expectEqual(p.net.curvature(0), q.net.curvature(axis));
        try testing.expectEqual(0, q.net.curvature(1 - axis));
        try testing.expectEqual(p.net.interpolationError(), q.net.interpolationError());
        const part = try q.restrict(axis, 0.25, 0.75, 0);
        for (0..17) |i| {
            const t = @as(f128, @floatFromInt(i)) / 16;
            var at: [2]f128 = .{ 0.5625, 0.375 };
            at[axis] = t;
            try testing.expectEqual(cut.net.evaluate(f128, .{t}), part.net.evaluate(f128, at));
        }
    }
}

test "Bernstein tensor arithmetic and restriction enclose independent high precision values" {
    const Q = b.Polynomial(2, 6);
    const u = Q.variable(0, 0, 1);
    const v = Q.variable(1, 0, 1);
    const uv = try u.mul(&v);
    try testing.expectEqual([4]f64{ 0, 0, 1, 0 }, uv.net.corners());
    try testing.expectEqual(0, uv.net.interpolationError());
    var f = try uv.mul(&u);
    try f.combine(.subtract, &try v.mul(&v));
    try f.combine(.add, &u);
    try f.divideByConstant(&try Q.constant(7));
    try f.elevate(0, 6);
    try f.elevate(1, 4);
    try testing.expectError(error.DegreeLimit, f.mul(&u));
    try testing.expectError(error.NonConstantDivisor, f.divideByConstant(&v));
    try testing.expectError(error.PrecisionRange, f.restrict(1, 0.6, 0.2, 0));
    const x = try f.restrict(0, 0.125, 0.625, 0);
    const y = try x.restrict(1, 0.25, 1, 0);
    const residual = try y.residual(.{ 0, 1, -1, 0.5 });
    for (0..17) |i| for (0..17) |j| {
        const s = @as(f128, @floatFromInt(i)) / 16;
        const t = @as(f128, @floatFromInt(j)) / 16;
        const a = 0.125 + 0.5 * s;
        const c = 0.25 + 0.75 * t;
        const expected = (a * a * c - c * c + a) / 7;
        const line = (1 - s) * t - s * t + s * (1 - t) * 0.5;
        try testing.expect(@abs(y.net.evaluate(f128, .{ s, t }) - expected) <= y.uncertainty);
        try testing.expect(@abs(residual.net.evaluate(f128, .{ s, t }) - (expected - line)) <= residual.uncertainty);
        try testing.expect(@abs(expected - line) <= residual.absoluteBound());
    };
}

test "active net reads ignore unused ordinates during degree elevation" {
    const Grid = b.Net(2, 6);
    var p: Grid = .{ .coeff = @splat(std.math.nan(f64)) };
    p.setAxis(1, -1, 3);
    p.raiseOnce(0);
    p.raiseOnce(1);
    try testing.expectEqual([2]f64{ -1, 3 }, p.hull());
    try testing.expectEqual(2, p.evaluate(f64, .{ 0.37, 0.75 }));
    try testing.expectEqual(0, p.curvature(1));
}

test "Bernstein hull aligns each axis and encloses every input including its remainder" {
    var rng = std.Random.DefaultPrng.init(847);
    const random = rng.random();
    inline for (.{ 1, 2 }) |dim| {
        const P = b.Polynomial(dim, 6);
        const degrees = if (dim == 1) [3][dim]usize{ .{0}, .{3}, .{6} } else [3][dim]usize{ .{ 0, 5 }, .{ 6, 0 }, .{ 3, 2 } };
        const degree = if (dim == 1) [dim]usize{6} else [dim]usize{ 6, 5 };
        for (0..16) |_| {
            var terms: [3]P = undefined;
            for (&terms, degrees) |*p, d| {
                p.* = .{ .net = .{ .degree = d, .coeff = @splat(std.math.nan(f64)) }, .uncertainty = random.float(f64) / 8 };
                for (0..p.net.rows()) |i| for (p.net.rowMut(i)) |*x| {
                    x.* = 2 * random.float(f64) - 1;
                };
            }
            var hull = try P.Hull.init(degree, &terms[0]);
            try hull.include(&terms[1]);
            try hull.include(&terms[2]);
            const result = hull.finish();
            try testing.expectEqual(degree, result.net.degree);
            try testing.expect(result.uncertainty < 1.126);
            for (0..25) |k| {
                const u = @as(f128, @floatFromInt(k % 5)) / 4;
                const v = @as(f128, @floatFromInt(k / 5)) / 4;
                const at = if (dim == 1) [dim]f128{u} else [dim]f128{ u, v };
                const center = result.net.evaluate(f128, at);
                for (&terms) |*p| {
                    const delta = @abs(p.net.evaluate(f128, at) - center);
                    try testing.expect(delta + p.uncertainty <= result.uncertainty);
                }
            }
        }
    }
}

test "Bernstein hull rejects unsupported degrees and unbounded coefficient intervals" {
    const P = b.Polynomial(2, 2);
    var p = P.variable(0, 0, 1);
    try testing.expectError(error.DegreeLimit, P.Hull.init(.{ 3, 1 }, &p));
    try testing.expectError(error.DegreeLimit, P.Hull.init(.{ 0, 1 }, &p));
    var hull = try P.Hull.init(.{ 1, 0 }, &p);
    p.uncertainty = std.math.floatMax(f64);
    try testing.expectError(error.PrecisionRange, hull.include(&p));
    p.uncertainty = std.math.nan(f64);
    try testing.expectError(error.PrecisionRange, P.Hull.init(.{ 1, 0 }, &p));

    const max = std.math.floatMax(f64);
    const lo = try P.constant(-max);
    const hi = try P.constant(max);
    var full = try P.Hull.init(.{ 0, 0 }, &lo);
    try full.include(&hi);
    const result = full.finish();
    try testing.expectEqual(0, result.net.coeff[0]);
    try testing.expectEqual(max, result.uncertainty);
}

test "one-sided Bernstein restrictions agree with both outputs of a split" {
    inline for (.{ 1, 2 }) |dim| {
        const P = b.Polynomial(dim, 6);
        var p = P.variable(0, -0.1, 0.9);
        p = try p.mul(&p);
        if (dim == 2) p = try p.mul(&P.variable(1, 0.3, -0.7));
        inline for (0..dim) |axis| {
            for ([_]f64{ 0, 0.375, 0.9, 1 }) |t| {
                const parts = try p.split(axis, t);
                for (parts, [_][2]f64{ .{ 0, t }, .{ t, 1 } }) |expected, limits| {
                    const cut = try p.restrict(axis, limits[0], limits[1], 0);
                    const trimmed = p.net.trim(axis, limits);
                    for (0..p.net.rows()) |i| {
                        try testing.expectEqualSlices(f64, expected.net.row(i), cut.net.row(i));
                        try testing.expectEqualSlices(f64, expected.net.row(i), trimmed.row(i));
                    }
                }
                const point = p.net.trim(axis, .{ t, t });
                var sample: [dim]f64 = @splat(0.75);
                const value = point.evaluate(f64, sample);
                sample[axis] = t;
                try testing.expectApproxEqAbs(p.net.evaluate(f64, sample), value, 1e-15);
            }
        }
    }
}
