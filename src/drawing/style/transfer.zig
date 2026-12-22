//! Transfer functions shared by point sampling and interval evaluation.
//! Clipping belongs to the final encoded channels, never the LMS inputs.
const std = @import("std");
const Range = @import("../expr/range.zig").Range;
const eps = std.math.floatEps(f64);
const toe = 0.0031308;
const encoded_toe = 0.04045;
const gain = 12.92;
const scale = 1.055;
const offset = 0.055;

pub fn linear(x: f64) f64 {
    if (x <= encoded_toe) return x / gain;
    return std.math.pow(f64, (x + offset) / scale, 2.4);
}

pub fn linearBound(x: anytype) @TypeOf(x) {
    const l = linear(x.range.lo);
    const h = linear(x.range.hi);
    if (x.isPoint()) return .interval(.point(l), x.estimated);
    const r = Range.hull(l, h);
    if (x.range.hi <= encoded_toe) return x.secant(r, l, h, 0, eps, false);
    if (x.range.lo <= encoded_toe) return .interval(r, true);
    const width = (x.range.hi - x.range.lo) / scale;
    return x.secant(r, l, h, 2.4 * 1.4 * width * width, 16 * eps, true);
}

pub fn cubeRootBound(x: anytype) @TypeOf(x) {
    const l = std.math.cbrt(x.range.lo);
    const h = std.math.cbrt(x.range.hi);
    if (x.isPoint()) return .interval(.point(l), x.estimated);
    const r = Range.hull(l, h);
    if (x.range.lo <= 0) return .interval(r, true);
    const width = (x.range.hi - x.range.lo) / x.range.lo;
    return x.secant(r, l, h, 2 * l / 9 * width * width, 16 * eps, true);
}

fn twelfth(y: f64) f64 {
    const y3 = y * y * y;
    const y6 = y3 * y3;
    return y6 * y6;
}

// The sRGB exponent is 5/12. Validate the library candidate against
// y^12 = x^5, so the bound does not assume any accuracy of log or exp.
// For x in [toe,1], x^5 >= 2^-42 and the root is in [1/16,1].
// Repeated factors count with multiplicity: at most 11 roundings in
// y^12 and 4 in x^5. The 64-epsilon residual test therefore implies a
// relative error below 8 epsilon in y. Outside that test the sign is
// unambiguous and bisection retains a bracket of the exact root.
fn root(x: f64) f64 {
    const x2 = x * x;
    const target = x2 * x2 * x;
    // The library candidate normally passes the residual check on the first try.
    var y = std.math.pow(f64, x, 1.0 / 2.4);
    var lo: f64 = 1.0 / 16.0;
    var hi: f64 = 1;
    if (!(y >= lo and y <= hi)) {
        @branchHint(.unlikely);
        y = (lo + hi) / 2;
    }
    while (true) {
        const difference = twelfth(y) - target;
        if (@abs(difference) <= 64 * eps * target) {
            @branchHint(.likely);
            return y;
        }
        if (difference < 0) lo = y else hi = y;
        y = (lo + hi) / 2;
        if (y == lo or y == hi) return y;
    }
}

fn curve(x: f64) f64 {
    return scale * root(x) - offset;
}

pub fn encoded(x: f64) f64 {
    if (!std.math.isFinite(x)) return std.math.nan(f64);
    if (x <= toe) return @max(0, x * gain);
    if (x >= 1) return 1;
    return curve(x);
}

pub fn encodedBound(x: anytype) !@TypeOf(x) {
    const lo = x.range.lo;
    const hi = x.range.hi;
    if (x.isPoint() or hi <= 0 or lo >= 1) return .interval(.point(encoded(lo)), x.estimated);
    if (lo >= 0 and hi <= toe) return x.binary(.multiply, &.constant(gain));
    // Include both one-sided values. The decimal toe is not the exact
    // intersection of the two formulas. Never assume continuity there.
    const slack = 32 * eps;
    const l = encoded(lo);
    const h = encoded(hi);
    var r: Range = .{ .lo = @max(0, l - slack), .hi = @min(1, h + slack) };
    if (lo <= toe and hi > toe) {
        r.lo = @min(r.lo, curve(toe) - slack);
        r.hi = @max(r.hi, toe * gain);
    }
    // Bound the deviation from the *same* chord on every encoding
    // branch. On linear pieces its extrema are at the ends. The power
    // branch is concave: its minimum is also at an end and its maximum
    // lies below any tangent. There is no need to locate crossings.
    const width = hi - lo;
    if (!std.math.isFinite(width)) return .interval(r, x.estimated);
    const slope = (h - l) / width;
    if (!std.math.isFinite(slope)) return .interval(r, x.estimated);
    var residual = Range.point(0);
    if (lo < 0) extend(&residual, slope * lo - l);
    if (lo <= toe and hi > toe) {
        const chord = l + (toe - lo) * slope;
        extend(&residual, gain * toe - chord);
        extend(&residual, curve(toe) - chord);
    }
    if (hi >= 1) extend(&residual, 1 - (l + (1 - lo) * slope));
    const a = @max(lo, toe);
    const b = @min(hi, 1);
    if (a < b) {
        const z = (a + b) * 0.5;
        const value = curve(z);
        const derivative = (5.0 / 12.0) * (value + offset) / z;
        const mid = value - (l + (z - lo) * slope);
        const delta = derivative - slope;
        residual.hi = @max(residual.hi, mid + @max(delta * (a - z), delta * (b - z)));
    }
    // Root validation bounds ordinate error by 32 eps. In a tangent
    // the derivative error is multiplied by |x-z|/z <= 1. Normalized
    // chord evaluation and branch comparisons use unit-scale values.
    return x.withResidual(r, l, h, residual, 256 * eps, false);
}

fn extend(r: *Range, v: f64) void {
    r.lo = @min(r.lo, v);
    r.hi = @max(r.hi, v);
}

test "encoded interval includes both sides of gamut clipping and the sRGB toe" {
    const t = std.testing;
    for ([_]f64{ 0, toe, 1 }) |cut| {
        const a = std.math.nextAfter(f64, cut, -1);
        const b = std.math.nextAfter(f64, cut, 2);
        inline for (.{ 1, 2 }) |dim| {
            const B = @import("../expr/scalar_bound.zig").Bound(dim);
            const bound = try encodedBound(B.variable(dim - 1, a, b));
            try t.expect(!bound.estimated);
            for ([_]f64{ a, cut, b }) |x| {
                const v = encoded(x);
                try t.expect(bound.range.lo <= v and v <= bound.range.hi);
            }
        }
    }
    for (0..1025) |i| {
        const x = std.math.lerp(toe, 1.0, @as(f64, @floatFromInt(i)) / 1024);
        const y: f128 = root(x);
        const z: f128 = x;
        const lhs = y * y * y * y * y * y;
        const rhs = z * z * z * z * z;
        try t.expect(@abs(lhs * lhs - rhs) < 82 * eps * rhs);
    }
}

test "color transfer tracks estimated decoding and cube roots on both domains" {
    const t = std.testing;
    const cut = encoded_toe;
    const lo = std.math.nextAfter(f64, cut, 0);
    const hi = std.math.nextAfter(f64, cut, 1);
    inline for (.{ 1, 2 }) |dim| {
        const B = @import("../expr/scalar_bound.zig").Bound(dim);
        const toe_only = linearBound(B.variable(dim - 1, 0, cut));
        try t.expect(!toe_only.estimated);
        const crossing = linearBound(B.variable(dim - 1, lo, hi));
        try t.expect(crossing.estimated);
        for ([_]f64{ lo, cut, hi }) |x| {
            const v = linear(x);
            try t.expect(crossing.range.lo <= v and v <= crossing.range.hi);
        }
        const roots = cubeRootBound(B.variable(dim - 1, 0, 1));
        try t.expect(roots.estimated and roots.range.lo == 0 and roots.range.hi == 1);
        const fixed = cubeRootBound(B.constant(0.125));
        try t.expect(!fixed.estimated and fixed.isPoint());
        try t.expectEqual(std.math.cbrt(@as(f64, 0.125)), fixed.range.lo);
    }
}
