const std = @import("std");
const Bound = @import("../../expr/scalar_bound.zig").Bound(1);

fn expectEqualBound(expected: anytype, actual: @TypeOf(expected)) !void {
    const t = std.testing;
    try t.expectEqual(expected.range, actual.range);
    try t.expectEqual(expected.estimated, actual.estimated);
    try t.expectEqual(expected.poly.uncertainty, actual.poly.uncertainty);
    try t.expectEqual(expected.poly.net.degree, actual.poly.net.degree);
    for (0..expected.poly.net.rows()) |i| {
        try t.expectEqualSlices(u8, std.mem.sliceAsBytes(expected.poly.net.row(i)), std.mem.sliceAsBytes(actual.poly.net.row(i)));
    }
}

test "scalar multiplication by a known factor agrees with the full Bernstein product" {
    const t = std.testing;
    inline for (.{ 1, 2 }) |dim| {
        const B = @import("../../expr/scalar_bound.zig").Bound(dim);
        const x = B.variable(0, 0, 1);
        const xy = if (dim == 1) x else try x.binary(.multiply, &B.variable(1, -0.75, 0.5));
        var full = xy;
        for (1..6) |_| full = try full.binary(.multiply, &xy);
        try t.expectEqual(@as(@TypeOf(full.poly.net.degree), @splat(6)), full.poly.net.degree);
        full.estimated = true;
        var sparse = xy;
        sparse.poly.net.coeff[2] = std.math.nan(f64);
        const residual = B.interval(.{ .lo = -0.25, .hi = 1 }, true);
        var overflow = x;
        overflow.poly.uncertainty = std.math.floatMax(f64);
        for ([_]B{ .constant(-0.0), sparse, full, residual, overflow }) |a| {
            for ([_]f64{ -2, -0.0, 0, 0x1p-1074, 0.3, 1 }) |k| {
                const expected = try B.constant(k).binary(.multiply, &a);
                const actual = try a.scaled(k);
                try expectEqualBound(expected, actual);
            }
        }
        try t.expectError(error.Subdivide, B.variable(0, 0, std.math.floatMax(f64)).scaled(2));
    }
}

test "scalar bound join keeps shared parameter dependence and independent estimate status" {
    const t = std.testing;
    inline for (.{ 1, 2 }) |dim| {
        const B = @import("../../expr/scalar_bound.zig").Bound(dim);
        const a = B.variable(0, 0, 0.5);
        const offset: f64 = 0x1p-10;
        const b = try a.binary(.add, &.constant(offset));
        const c = B.variable(0, offset / 2, 0.5 + offset / 2);
        try t.expectEqual(null, B.join(&.{}));
        try expectEqualBound(b, B.join(&.{&b}).?);
        const result = B.join(&.{ &a, &b, &c }).?;
        try expectEqualBound(result, B.join(&.{ &c, &b, &a, &a }).?);
        try t.expectEqual(B.Range{ .lo = 0, .hi = 0.5 + offset }, result.range);
        try t.expect(!result.estimated);
        const error_bound = result.deviation(c.poly.net.corners(), offset);
        try t.expect(error_bound >= offset / 2 and error_bound < offset / 2 + 1e-12);
        const residual = try result.binary(.subtract, &a);
        try t.expect(residual.range.lo >= -1e-12 and residual.range.hi <= offset + 1e-12);
        var e = a;
        e.estimated = true;
        try t.expect(B.join(&.{ &a, &e }).?.estimated);
        e = B.interval(.point(1), true);
        const exact = B.join(&.{ &B.constant(1), &e }).?;
        try t.expect(exact.estimated and exact.isPoint());
    }
}

test "tensor bound join compresses once across all alternatives in the original coordinates" {
    const t = std.testing;
    const B = @import("../../expr/scalar_bound.zig").Bound(2);
    // A pairwise reduction would spread the variation on one axis to
    // every coefficient before the third input arrived.
    const x = B.variable(0, 0, 1);
    const y = B.variable(1, 0, 1);
    const xy = try x.binary(.multiply, &y);
    const result = B.join(&.{ &x, &xy, &y }).?;
    try expectEqualBound(result, B.join(&.{ &xy, &y, &x }).?);
    try t.expectEqual([2]usize{ 1, 1 }, result.poly.net.degree);
    try t.expect(result.poly.uncertainty >= 0.5 and result.poly.uncertainty < 0.5 + 1e-12);
    for (0..17) |i| for (0..17) |j| {
        const u = @as(f128, @floatFromInt(i)) / 16;
        const v = @as(f128, @floatFromInt(j)) / 16;
        const center = result.poly.net.evaluate(f128, .{ u, v });
        for ([_]f128{ u, u * v, v }) |a| try t.expect(@abs(center - a) <= result.poly.uncertainty);
    };
}

test "scalar bound join preserves the full range and later estimates if the polynomial overflows" {
    const t = std.testing;
    const B = @import("../../expr/scalar_bound.zig").Bound(2);
    var wide = B.variable(0, -1, 0);
    wide.poly.uncertainty = std.math.floatMax(f64);
    const b = B.variable(1, 1, 2);
    const last = B.interval(.point(3), true);
    const fallback = B.interval(.{ .lo = -1, .hi = 3 }, true);
    try expectEqualBound(fallback, B.join(&.{ &wide, &b, &last }).?);
    try expectEqualBound(fallback, B.join(&.{ &b, &wide, &last }).?);
    try t.expect(!B.join(&.{ &wide, &b }).?.estimated);
}

test "scalar secants remain conservative when curvature would underflow" {
    const t = std.testing;
    const x = Bound.variable(0, 1e240, 4e240);
    const y = try x.unary(.sqrt);
    try t.expect(y.deviation(.{ 1e120, 2e120 }, 0) >= @sqrt(2.5e240) - 1.5e120);
    const q = try Bound.constant(1e240).binary(.divide, &x);
    try t.expect(q.deviation(.{ 1, 0.25 }, 0) >= 0.625 - 0.4);
}

test "small integral powers cover the executed result for both signs and subnormals" {
    const t = std.testing;
    for (0..7) |i| {
        const n: f64 = @floatFromInt(i);
        for ([_]f64{ 1, 1e-52, 1e-105, 1e-159, 1e48 }) |k| {
            const x = Bound.variable(0, -k, 2 * k);
            const y = try x.binary(.power, &.constant(n));
            try t.expect(!y.estimated);
            for (0..65) |j| {
                const u = @as(f64, @floatFromInt(j)) / 64;
                const actual = std.math.pow(f64, k * (3 * u - 1), n);
                try t.expect(actual >= y.range.lo and actual <= y.range.hi);
                var coeff = y.poly.net.coeff;
                const fitted = @import("../../algebra.zig").bernstein.evaluateInPlace(f64, coeff[0 .. y.poly.net.degree[0] + 1], u);
                try t.expect(@abs(actual - fitted) <= y.poly.uncertainty);
            }
        }
    }
}

test "tensor bounds retain the candidate when refining a single curved axis" {
    const t = std.testing;
    const B = @import("../../expr/scalar_bound.zig").Bound(2);
    const u = B.variable(0, 0, 1);
    const v = B.variable(1, 0, 1);
    const xy = try u.binary(.multiply, &v);
    const corners = [4]f64{ 0, 0, 1, 0 };
    try t.expect(!xy.estimated);
    try t.expect(xy.deviation(corners, 0) < 1e-12);
    inline for (.{ u, v }, 0..) |x, axis| {
        const f = try xy.binary(.multiply, &x);
        // u^2 v - uv and uv^2 - uv have maximum deviation 1/4.
        try t.expect(f.deviation(corners, 0) >= 0.25);
        const err = f.deviation(corners, 0.26);
        try t.expect(err >= 0.25 and err < 0.25 + 1e-12);
        const cut = try f.restrict(axis, 0, 0.5, 0);
        const fixed = cut.deviation(.{ 0, 0, 0.5, 0 }, 0.26);
        const refit = cut.deviation(.{ 0, 0, 0.25, 0 }, 0.07);
        try t.expect(fixed >= 0.25 and fixed < 0.25 + 1e-12);
        try t.expect(refit >= 0.0625 and refit < 0.0625 + 1e-12);
    }
}

test "tensor scalar bounds enclose nonlinear operations, execution rounding and degree overflow" {
    const t = std.testing;
    const B = @import("../../expr/scalar_bound.zig").Bound(2);
    const u = B.variable(0, 0, 1);
    const v = B.variable(1, 0, 1);
    const product = try u.binary(.multiply, &v);
    const root = try product.unary(.sqrt);
    const ratio = try root.binary(.divide, &try u.binary(.add, &.constant(1)));
    try t.expect(!ratio.estimated);
    try t.expect((try ratio.unary(.cos)).estimated);
    try t.expectError(error.Subdivide, u.binary(.divide, &v));
    const sixth = try product.binary(.power, &.constant(6));
    const seventh = try sixth.binary(.multiply, &product);
    try t.expect(seventh.poly.net.isConstant());
    try t.expect(seventh.range.lo == 0 and seventh.range.hi == 1);
    const big = B.constant(0x1p52);
    const rounded = try (try big.binary(.add, &product)).binary(.subtract, &big);
    try t.expect(rounded.deviation(.{ 0, 0, 1, 0 }, 0) >= 0.5);
    for (0..17) |i| for (0..17) |j| {
        const x = @as(f64, @floatFromInt(i)) / 16;
        const y = @as(f64, @floatFromInt(j)) / 16;
        const expected = @sqrt(x * y) / (1 + x);
        try t.expect(ratio.range.lo <= expected and expected <= ratio.range.hi);
        try t.expect(@abs(ratio.poly.net.evaluate(f128, .{ x, y }) - expected) <= ratio.poly.uncertainty);
        const z = @as(f128, x) * y;
        const exact = z * z * z * z * z * z * z;
        try t.expect(@abs(seventh.poly.net.evaluate(f128, .{ x, y }) - exact) <= seventh.poly.uncertainty);
    };
}

test "joint tensor refinement proves the original bilinear fit on all four boxes" {
    const B = @import("../../expr/scalar_bound.zig").Bound(2);
    const x = B.variable(0, 0, 1);
    const y = B.variable(1, 0, 1);
    const f = try (try x.binary(.multiply, &x)).binary(.add, &try y.binary(.multiply, &y));
    // Residual x²-x + y²-y peaks in magnitude at the center. A single
    // axis split only reduces the initial control bound from 1 to 3/4.
    const d = f.deviation(.{ 0, 1, 2, 1 }, 0.51);
    try std.testing.expect(d >= 0.5 and d < 0.5 + 1e-12);
}
