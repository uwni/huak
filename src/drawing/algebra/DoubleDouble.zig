// Copyright 2012 Google Inc.; binary64 adaptation copyright 2026 Huak contributors.
// BSD-style license: ../region/pathops/LICENSE.
//! Compensated binary64 arithmetic adapted from SkPathOpsExact at Skia
//! 1c2b83b5af8f53181742af1505edd18c2418c777. Only the error-free transforms
//! with finite, representable residuals give exact identities. Composed
//! operations keep a finite-precision high and low part.
const std = @import("std");
const DD = @This();

hi: f64,
lo: f64 = 0,

/// Knuth's TwoSum. With finite intermediates, hi + lo is the exact sum.
pub fn twoSum(comptime F: type, a: F, b: F) struct { hi: F, lo: F } {
    @setFloatMode(.strict);
    const s = a + b;
    const v = s - a;
    return .{ .hi = s, .lo = (a - (s - v)) + (b - v) };
}

pub fn sum(a: f64, b: f64) DD {
    const pair = twoSum(f64, a, b);
    return .{ .hi = pair.hi, .lo = pair.lo };
}

pub fn difference(a: f64, b: f64) DD {
    return sum(a, -b);
}
pub fn product(a: f64, b: f64) DD {
    const p = a * b;
    return .{ .hi = p, .lo = @mulAdd(f64, a, b, -p) };
}
fn neg(a: DD) DD {
    return .{ .hi = -a.hi, .lo = -a.lo };
}
pub fn add(a: DD, b: DD) DD {
    const high = sum(a.hi, b.hi);
    const low = sum(a.lo, b.lo);
    const middle = sum(high.lo, low.hi);
    const result = sum(high.hi, middle.hi);
    return sum(result.hi, result.lo + middle.lo + low.lo);
}
pub fn sub(a: DD, b: DD) DD {
    return a.add(b.neg());
}
pub fn mul(a: DD, b: DD) DD {
    return product(a.hi, b.hi).add(product(a.hi, b.lo)).add(product(a.lo, b.hi)).add(product(a.lo, b.lo));
}
pub fn dividedBy(a: DD, b: DD) f64 {
    const first = a.hi / b.hi;
    const remainder = a.sub(b.mul(.{ .hi = first }));
    const correction = (remainder.hi + remainder.lo) / b.hi;
    return first + correction;
}

pub inline fn mulScalar(value: DD, scalar: f64) DD {
    const low: f64 = 0x1p-400;
    const high: f64 = 0x1p400;
    const magnitude = @abs(value.hi);
    const tail = @abs(value.lo);
    const multiplier = @abs(scalar);
    if (magnitude >= low and magnitude <= high and multiplier >= low and multiplier <= high and
        (value.lo == 0 or (tail >= low and tail <= high)))
    {
        // Exact product bits are multiples of at least 2^-904; every
        // intermediate remains far from subnormal and overflow. Product's
        // FMA remainder is exact, and Add's final TwoSum is normalized.
        // Adding either signed zero product therefore leaves both fixed
        // points unchanged. Preserve the nonzero products and their Add order.
        return DD.product(value.hi, scalar).add(DD.product(value.lo, scalar));
    }
    // Keep the original signed-zero, special-number and extreme-scale path.
    return value.mul(.{ .hi = scalar });
}

test "compensated products and subtraction keep cancellation tails" {
    const t = std.testing;
    const a = DD.difference(1, 0x1p-54);
    try t.expectEqual(@as(f64, 1), a.hi);
    try t.expectEqual(@as(f64, -0x1p-54), a.lo);
    const b = DD.product(1 + 0x1p-27, 1 - 0x1p-27);
    try t.expectEqual(@as(f64, 1), b.hi);
    try t.expectEqual(@as(f64, -0x1p-54), b.lo);
    try t.expectEqual(@as(f64, 0x1p-54), (DD{ .hi = 1 }).sub(b).hi);
    try t.expectEqual(@as(f64, 0.25), (DD{ .hi = 1 }).dividedBy(.{ .hi = 4 }));
}

test "scalar multiplication preserves normal bits and exceptional fallback" {
    const subnormal: f64 = @bitCast(@as(u64, 1));
    const values = [_]f64{
        0,        -0.0,                   subnormal,         -subnormal,         std.math.floatMin(f64),
        0x1p-401, 0x1p-400,               -0x1p-400,         0x1p-54,            -0x1p-54,
        0.1,      -1,                     1,                 0x1p400,            -0x1p400,
        0x1p401,  std.math.floatMax(f64), std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64),
    };
    for (values) |hi| for (values) |lo| for (values) |scalar| {
        const value: DD = .{ .hi = hi, .lo = lo };
        const expected = value.mul(.{ .hi = scalar });
        const actual = value.mulScalar(scalar);
        try std.testing.expectEqual(@as(u64, @bitCast(expected.hi)), @as(u64, @bitCast(actual.hi)));
        try std.testing.expectEqual(@as(u64, @bitCast(expected.lo)), @as(u64, @bitCast(actual.lo)));
    };
}
