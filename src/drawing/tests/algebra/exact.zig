const std = @import("std");
const t = std.testing;
const Q = @import("../../algebra/Rational.zig");
const power = @import("../../algebra/power.zig");

test "paired interval endpoints agree with scalar extrema and nextAfter" {
    @setFloatMode(.strict);
    const B = @import("../../algebra/Bounds.zig");
    const tiny = std.math.floatTrueMin(f64);
    const inf = std.math.inf(f64);
    const max = std.math.floatMax(f64);
    const values = [_]f64{ -inf, -max, -1, -tiny, -0.0, 0, tiny, 1, max, inf };
    for (values, 0..) |l, i| for (values[i..]) |h| {
        const a = B{ .low = l, .high = h };
        for (values, 0..) |u, j| for (values[j..]) |v| {
            const b = B{ .low = u, .high = v };
            const product = B{
                .low = B.down(@min(l * u, l * v, h * u, h * v)),
                .high = B.up(@max(l * u, l * v, h * u, h * v)),
            };
            const sum = B{ .low = B.down(l + u), .high = B.up(h + v) };
            for ([_]B{ sum, product }, [_]B{ a.add(b), a.mul(b) }) |want, got| {
                inline for (.{ "low", "high" }) |key| {
                    const x = @field(want, key);
                    const y = @field(got, key);
                    if (std.math.isNan(x)) try t.expect(std.math.isNan(y)) else try t.expectEqual(@as(u64, @bitCast(x)), @as(u64, @bitCast(y)));
                }
            }
        };
    };
}

test "common denominator convolution agrees with direct rational products" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var p: [5]Q = undefined;
    for (&p, [_]f64{ -3, 0, 0.1, 0x1p60, std.math.floatTrueMin(f64) }) |*c, v| c.* = try Q.from(a, v);
    var dst: [9]Q = undefined;
    try t.expect(try Q.convolve(a, &p, &p, &dst));
    for (dst, 0..) |v, k| {
        var sum = try Q.fromInt(a, 0);
        for (p, 0..) |q, i| {
            if (k >= i and k - i < p.len) sum = try sum.add(try q.mul(p[k - i]));
        }
        try t.expect(v.equal(sum));
    }
    p[0] = try (try Q.fromInt(a, 1)).div(try Q.fromInt(a, 3));
    try t.expect(!try Q.convolve(a, &p, &p, &dst));
}

test "finite binary64 inputs are exact across exponent and sign boundaries" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zero = try Q.from(a, -0.0);
    const one = try Q.from(a, 1);
    for ([_]f64{ 0, std.math.floatTrueMin(f64), std.math.floatMin(f64), 0.1, std.math.floatMax(f64) }) |v| {
        const x = try Q.from(a, v);
        try t.expectEqual(v, x.float());
        try t.expectEqual(-v, x.neg().float());
        try t.expect((try x.add(x.neg())).equal(zero));
        try t.expect((try (try one.add(x)).sub(one)).equal(x));
        if (v != 0) try t.expect((try x.div(x.neg())).equal(one.neg()));
    }
    try t.expectError(error.NonFinite, Q.from(a, std.math.inf(f64)));
    try t.expectError(error.NonFinite, Q.from(a, std.math.nan(f64)));
    try t.expectError(error.DivisionByZero, one.div(zero));
}

test "a finite ratio can have two components outside the f128 range" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var huge = try Q.from(a, 2);
    for (0..14) |_| huge = try huge.square();
    const one = try Q.from(a, 1);
    const above = try huge.div(try huge.sub(one));
    try t.expectEqual(std.math.Order.gt, above.orderOne());
    try t.expectEqual(@as(f128, 1), above.wide());
    try t.expectEqual(@as(f64, -1), above.neg().float());
}

test "dyadic and general reductions preserve the sign and the original fractions" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try Q.from(a, -0.75);
    try t.expect((try base.add(base)).equal(try Q.from(a, -1.5)));
    try t.expect(base.equal(try Q.from(a, -0.75)));
    for (1..18) |den| {
        const d = try Q.from(a, @floatFromInt(den));
        const q = try base.div(d);
        try t.expect((try q.mul(d)).equal(base));
        try t.expect((try (try q.add(base)).sub(base)).equal(q));
    }
}

test "integer scaling preserves borrowed denominators and signed units" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const one = try Q.fromInt(a, 1);
    const minus = try Q.fromInt(a, -1);
    const zero = try Q.fromInt(a, 0);
    const three = try Q.fromInt(a, 3);
    const third = try minus.div(three);
    try t.expect((try third.mul(three)).equal(minus));
    try t.expect((try three.mul(third.neg())).equal(one));
    try t.expect((try third.add(one)).equal(try third.neg().add(third.neg())));
    try t.expect(try third.less(zero));
    try t.expect(try zero.less(third.neg()));
    try t.expect(try third.less(third.neg()));
    try t.expect((try third.reciprocal()).equal(three.neg()));
    try t.expect(minus.negative() and minus.neg().one() and one.one());
}

test "exact fractions distinguish rounded values and survive explicit arena transfer" {
    var dst = std.heap.ArenaAllocator.init(t.allocator);
    defer dst.deinit();
    const third = blk: {
        var src = std.heap.ArenaAllocator.init(t.allocator);
        defer src.deinit();
        const a = src.allocator();
        const q = try (try Q.from(a, -2)).div(try Q.from(a, -6));
        break :blk try q.copy(dst.allocator());
    };
    const a = dst.allocator();
    try t.expect((try third.mul(try Q.from(a, 3))).one());
    try t.expect(try (try Q.from(a, 1.0 / 3.0)).less(third));
    try t.expect((try (try third.square()).sqrt()).?.equal(third));
    try t.expect(try third.sqrt() == null);
    try t.expect(try third.neg().sqrt() == null);
}

test "tensor products, cancellation, total degree, compaction and a one-ulp residual" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const P = power.Polynomial(16);
    const one = try Q.from(a, 1);
    const zero = try Q.from(a, 0);
    const x = try P.init(a, 2, 1);
    const y = try P.init(a, 1, 2);
    x.c[1] = one;
    y.c[1] = one;
    const xy = try x.mul(y);
    try t.expect(xy.get(1, 1).one());
    try t.expect(!xy.atMost(1, 1, 1));
    try t.expect(xy.atMost(1, 1, 2));
    const sum = try xy.add(y);
    const reduced = try sum.add(try xy.affine(one.neg(), zero));
    try t.expectEqual(1, reduced.nx);
    try t.expectEqual(2, reduced.ny);
    try t.expect(reduced.get(0, 1).one());
    try t.expect(xy.get(1, 1).one());
    const tiny = try xy.affine(try Q.from(a, -std.math.nextAfter(f64, 1, 2)), zero);
    const residual = try sum.add(tiny);
    try t.expect(!residual.atMost(1, 1, 1));
    try t.expect(residual.get(1, 1).equal(try Q.from(a, -std.math.floatEps(f64))));
}

test "exact forward differences preserve a cubic and its subnormal perturbation" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const z = try Q.from(a, 0);
    const u = try Q.from(a, std.math.floatTrueMin(f64));
    const linear = try power.fromBernstein(3, .{ z, u, try u.add(u), try u.mul(try Q.from(a, 3)) });
    try t.expect(linear[0].zero() and linear[2].zero() and linear[3].zero());
    try t.expect(linear[1].equal(try u.mul(try Q.from(a, 3))));
    const cubic = try power.fromBernstein(3, .{ z, u, try u.add(u), try linear[1].add(u) });
    try t.expect(cubic[3].equal(u));
}

test "shape and coefficient limits are checked before allocation" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const P = power.Polynomial(4);
    try t.expectError(error.InvalidShape, P.init(a, 2, 0));
    try t.expectError(error.InvalidShape, P.init(a, 0, 1));
    try t.expectError(error.CoefficientLimit, power.Polynomial(std.math.maxInt(usize)).init(a, std.math.maxInt(usize), 2));
    const p = try P.init(a, 2, 2);
    try t.expectError(error.CoefficientLimit, p.mul(p));
    try t.expectError(error.CoefficientLimit, p.add(try P.init(a, 3, 1)));
    try t.expectError(error.OutOfMemory, P.init(std.testing.failing_allocator, 1, 1));
}
