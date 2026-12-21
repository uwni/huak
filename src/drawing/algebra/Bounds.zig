//! Outward binary64 bounds on real values. These do not model the
//! evaluation of a rounded machine predicate in the expression language.
const std = @import("std");
const Q = @import("Rational.zig");
const Bounds = @This();
const Pair = @Vector(2, f64);

low: f64,
high: f64,

pub fn point(x: f64) Bounds {
    return .{ .low = x, .high = x };
}

pub fn hull(a: Bounds, b: Bounds) Bounds {
    return .{ .low = @min(a.low, b.low), .high = @max(a.high, b.high) };
}

/// The half-sum cannot overflow. A point remains exact even at the
/// smallest subnormal.
pub inline fn midpoint(self: Bounds) f64 {
    @setFloatMode(.strict);
    return if (self.low == self.high) self.low else self.low * 0.5 + self.high * 0.5;
}

/// Outward radius about a given center. Using both distances accounts
/// for rounding of the center itself. A finite range may round out to inf.
pub inline fn radius(self: Bounds, center: f64) f64 {
    @setFloatMode(.strict);
    if (self.low == self.high and center == self.low) return 0;
    return up(@max(center - self.low, self.high - center));
}

pub fn contains(self: Bounds, x: f64) bool {
    return self.low <= x and x <= self.high;
}

pub fn finite(self: Bounds) bool {
    return self.low <= self.high and std.math.isFinite(self.low) and std.math.isFinite(self.high);
}

pub fn neg(a: Bounds) Bounds {
    return .{ .low = -a.high, .high = -a.low };
}

pub fn add(a: Bounds, b: Bounds) Bounds {
    @setFloatMode(.strict);
    return fromOpposites(Pair{ -a.low, a.high } + Pair{ -b.low, b.high });
}

pub fn sub(a: Bounds, b: Bounds) Bounds {
    return a.add(b.neg());
}

pub fn mul(a: Bounds, b: Bounds) Bounds {
    @setFloatMode(.strict);
    // Paired endpoints, as in SIMD interval arithmetic (Goualard,
    // PARA 2008). Keep all four products, with no sign classification.
    const x = Pair{ a.low, a.high };
    const l = x * @as(Pair, @splat(b.low));
    const h = x * @as(Pair, @splat(b.high));
    return outward(@reduce(.Min, @min(l, h)), @reduce(.Max, @max(l, h)));
}

pub fn square(a: Bounds) Bounds {
    @setFloatMode(.strict);
    const ll = a.low * a.low;
    const hh = a.high * a.high;
    return .{ .low = if (a.contains(0)) 0 else @max(0, down(@min(ll, hh))), .high = up(@max(ll, hh)) };
}

pub fn divPositive(a: Bounds, b: Bounds) Bounds {
    @setFloatMode(.strict);
    std.debug.assert(b.low > 0);
    return outward(a.low / if (a.low < 0) b.low else b.high, a.high / if (a.high < 0) b.high else b.low);
}

/// Enclose (1-t)a + tb using endpoint monotonicity on the unit
/// interval. Each fused multiply-add incurs just one rounding.
pub inline fn mix(a: Bounds, b: Bounds, t: f64) Bounds {
    @setFloatMode(.strict);
    std.debug.assert(0 <= t and t <= 1);
    const start = outward(@mulAdd(f64, -t, a.low, a.low), @mulAdd(f64, -t, a.high, a.high));
    return outward(@mulAdd(f64, t, b.low, start.low), @mulAdd(f64, t, b.high, start.high));
}

/// One interval Horner step with a nonnegative argument. Both
/// coefficients and the argument may carry uncertainty.
pub inline fn horner(a: Bounds, x: Bounds, c: Bounds) Bounds {
    @setFloatMode(.strict);
    std.debug.assert(x.low >= 0);
    return outward(@mulAdd(f64, a.low, if (a.low < 0) x.high else x.low, c.low), @mulAdd(f64, a.high, if (a.high < 0) x.low else x.high, c.high));
}

/// Paired (-inf,sup) lanes as in CGAL Interval_nt. Apply the IEEE
/// successor in both lanes using std.math.nextAfter's binary64 order.
/// No global rounding mode, reassociation or flush-to-zero.
inline fn outward(lo: f64, hi: f64) Bounds {
    return fromOpposites(.{ -lo, hi });
}

inline fn fromOpposites(x: Pair) Bounds {
    @setFloatMode(.strict);
    const U = @Vector(2, u64);
    const bits: U = @bitCast(x);
    const inc: U = @splat(1);
    const delta = @select(u64, x < @as(Pair, @splat(0)), @as(U, @splat(std.math.maxInt(u64))), inc);
    const next = @select(u64, x == @as(Pair, @splat(0)), inc, bits +% delta);
    const result: Pair = @bitCast(@select(u64, x < @as(Pair, @splat(std.math.inf(f64))), next, bits));
    return .{ .low = -result[0], .high = result[1] };
}

test "interval radius covers rounding of the midpoint even for subnormal endpoints" {
    const t = std.testing;
    const max = std.math.floatMax(f64);
    const tiny = std.math.floatTrueMin(f64);
    const values = [_]f64{ -max, down(-max / 2), -1, -tiny * 3, -tiny, 0, tiny, tiny * 3, 1, up(1), max / 2, down(max), max };
    for (values, 0..) |low, i| for (values[i..]) |high| {
        const b = Bounds{ .low = low, .high = high };
        const center = b.midpoint();
        const r = b.radius(center);
        try t.expect(std.math.isFinite(center));
        try t.expect(@as(f128, center) - low <= r);
        try t.expect(@as(f128, high) - center <= r);
        if (low == high) try t.expect(center == low and r == 0);
    };
}

test "paired outward rounding has nextAfter endpoints across the binary64 range" {
    const t = std.testing;
    for ([_]f64{ 0, -0.0, std.math.floatTrueMin(f64), std.math.floatMin(f64), 1, std.math.floatMax(f64), std.math.inf(f64) }) |v| {
        for ([_]f64{ v, -v }) |x| {
            try t.expectEqual(Bounds{ .low = down(x), .high = up(x) }, outward(x, x));
            try t.expectEqual(Bounds{ .low = down(-x), .high = up(x) }, outward(-x, x));
        }
    }
    var prng = std.Random.DefaultPrng.init(0);
    for (0..std.math.floatExponentMax(f64) * 2 + 2) |e| {
        const mantissa = prng.random().int(u52);
        const value: f64 = @bitCast(@as(u64, e) << 52 | mantissa);
        for ([_]f64{ value, -value }) |x| {
            const y = outward(x, x);
            if (std.math.isNan(x)) {
                try t.expect(std.math.isNan(y.low) and std.math.isNan(y.high));
            } else try t.expectEqual(Bounds{ .low = down(x), .high = up(x) }, y);
        }
    }
}

pub fn down(x: f64) f64 {
    return std.math.nextAfter(f64, x, -std.math.inf(f64));
}

pub fn up(x: f64) f64 {
    return std.math.nextAfter(f64, x, std.math.inf(f64));
}

/// Enclose the numerator and positive denominator before division.
/// Integers outside the conversion range deliberately disable the filter.
pub fn rational(q: Q) Bounds {
    @setFloatMode(.strict);
    if (q.zero()) return .{ .low = 0, .high = 0 };
    if (q.n.toConst().bitCountAbs() > std.math.floatExponentMax(f64) or
        q.d.toConst().bitCountAbs() > std.math.floatExponentMax(f64))
        return .{ .low = -std.math.inf(f64), .high = std.math.inf(f64) };
    const n, const ne = q.n.toFloat(f64, .trunc);
    const d, const de = q.d.toFloat(f64, .trunc);
    if (d == 1 and ne == .exact) return .{ .low = n, .high = n };
    const magnitude = @abs(n);
    const low = down(magnitude / if (de == .exact) d else up(d));
    const high = up((if (ne == .exact) magnitude else up(magnitude)) / d);
    return if (n < 0) .{ .low = -high, .high = -low } else .{ .low = low, .high = high };
}

/// Horner evaluation at a finite point. One outward step covers each
/// fused operation, even after cancellation and gradual underflow.
pub fn polynomialSign(p: []const Bounds, x: f64) ?std.math.Order {
    @setFloatMode(.strict);
    var i = p.len - 1;
    var b = p[i];
    while (i != 0) {
        i -= 1;
        if (x < 0) std.mem.swap(f64, &b.low, &b.high);
        b.low = down(@mulAdd(f64, b.low, x, p[i].low));
        b.high = up(@mulAdd(f64, b.high, x, p[i].high));
        if (!std.math.isFinite(b.low) or !std.math.isFinite(b.high)) return null;
    }
    if (b.low > 0) return .gt;
    if (b.high < 0) return .lt;
    return null;
}

test "rational bounds enclose both signs, inexact integers and unsafe exponents" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const n = try Q.fromInt(a, 0x7fff_ffff_ffff_ffff);
    const d = try Q.fromInt(a, 0x20_0000_0000_0001);
    for ([_]Q{ try n.div(d), try d.div(n.neg()), try (try Q.from(a, 1)).div(try Q.from(a, 3)) }) |v| {
        const b = rational(v);
        try t.expect(!try v.less(try Q.from(a, b.low)));
        try t.expect(!try (try Q.from(a, b.high)).less(v));
    }
    const huge = rational(try Q.from(a, std.math.floatMax(f64)));
    try t.expectEqual(null, polynomialSign(&.{ huge, huge }, 0));
    const one = rational(try Q.from(a, 1));
    try t.expectEqual(null, polynomialSign(&.{ one, one }, -1));
    try t.expectEqual(.lt, polynomialSign(&.{ one, one }, -2).?);
}
