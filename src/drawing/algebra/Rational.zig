//! Reduced immutable ratios with positive denominators. Use a scratch arena
//! for all operands of one calculation. Operations may share either input's
//! limbs, including when returning an identity. Use copy to outlive the arena.
const std = @import("std");
const Int = std.math.big.int.Managed;
const Allocator = std.mem.Allocator;
const Q = @This();

n: Int,
d: Int,

pub fn arena(x: Q) Allocator {
    return x.n.allocator;
}

pub fn fromInt(a: Allocator, x: i64) !Q {
    const unit = try Int.initSet(a, 1);
    const q = Q{ .n = if (@abs(x) == 1) unit else try Int.initSet(a, x), .d = unit };
    return if (x == -1) q.neg() else q;
}

pub fn from(a: Allocator, x: f64) !Q {
    if (!std.math.isFinite(x)) return error.NonFinite;
    if (@abs(x) == 1) return fromInt(a, @intFromFloat(x));
    const parts = std.math.frexp(x);
    const mantissa: i64 = @intFromFloat(parts.significand * 0x1p53);
    const shift: i32 = 53 - parts.exponent;
    const trim: u6 = @intCast(@min(@ctz(mantissa), @max(0, shift)));
    var q = Q{ .n = try Int.initSet(a, mantissa >> trim), .d = try Int.initSet(a, 1) };
    if (shift < 0) {
        try q.n.shiftLeft(&q.n, @intCast(-shift));
    } else try q.d.shiftLeft(&q.d, @intCast(shift - trim));
    return q;
}

pub fn zero(x: Q) bool {
    return x.n.eqlZero();
}
pub fn one(x: Q) bool {
    return x.orderOne() == .eq;
}
pub fn orderOne(x: Q) std.math.Order {
    return x.n.order(x.d);
}
pub fn negative(x: Q) bool {
    return !x.zero() and !x.n.isPositive();
}
pub fn neg(x: Q) Q {
    var result = x;
    if (!x.zero()) result.n.negate();
    return result;
}

fn product(x: Int, y: Int) !Int {
    // Scaling by an integer denominator of one is an identity. As in
    // math/big.Rat.scaleDenom, avoid a long multiplication. Our operands
    // are immutable, so the non-unit limb buffer can be borrowed.
    if (x.toConst().orderAgainstScalar(1) == .eq) return y;
    if (y.toConst().orderAgainstScalar(1) == .eq) return x;
    var result = try Int.init(x.allocator);
    try result.mul(&x, &y);
    return result;
}

fn quotient(x: Int, y: Int) !Int {
    var result = try Int.init(x.allocator);
    var rem = try Int.init(x.allocator);
    try result.divTrunc(&rem, &x, &y);
    std.debug.assert(rem.eqlZero());
    return result;
}

fn reduced(x: Q) !Q {
    if (x.zero()) return from(x.arena(), 0);
    const denominator = x.d.toConst();
    if (denominator.orderAgainstScalar(1) == .eq) return x;
    // Sums and products of binary floating-point inputs remain dyadic.
    // For d = 2^k the full gcd is 2^min(k, v2(n)). Do not mutate d:
    // addition of like fractions borrows it from the first operand.
    const k = denominator.log2();
    if (denominator.ctz(k) == k) {
        const shift = x.n.toConst().ctz(k);
        if (shift == 0) return x;
        var n = try Int.init(x.arena());
        var d = try Int.init(x.arena());
        try n.shiftRight(&x.n, shift);
        try d.shiftRight(&x.d, shift);
        return .{ .n = n, .d = d };
    }
    var g = try Int.init(x.arena());
    var mag = x.n;
    mag.setSign(true);
    try g.gcd(&mag, &x.d);
    if (g.toConst().orderAgainstScalar(1) == .eq) return x;
    return .{ .n = try quotient(x.n, g), .d = try quotient(x.d, g) };
}

pub fn add(x: Q, y: Q) !Q {
    if (x.zero()) return y;
    if (y.zero()) return x;
    var n = try Int.init(x.arena());
    if (x.d.eql(y.d)) {
        try n.add(&x.n, &y.n);
        return (Q{ .n = n, .d = x.d }).reduced();
    }
    try n.add(&try product(x.n, y.d), &try product(y.n, x.d));
    return (Q{ .n = n, .d = try product(x.d, y.d) }).reduced();
}

pub fn sub(x: Q, y: Q) !Q {
    return x.add(y.neg());
}

pub fn mul(x: Q, y: Q) !Q {
    if (x.zero()) return x;
    if (y.zero()) return y;
    if (x.n.eqlAbs(x.d)) return if (x.negative()) y.neg() else y;
    if (y.n.eqlAbs(y.d)) return if (y.negative()) x.neg() else x;
    return (Q{ .n = try product(x.n, y.n), .d = try product(x.d, y.d) }).reduced();
}
pub fn square(x: Q) !Q {
    return x.mul(x);
}

pub fn reciprocal(y: Q) !Q {
    if (y.zero()) return error.DivisionByZero;
    var inv = Q{ .n = y.d, .d = y.n };
    if (y.negative()) {
        inv.n.negate();
        inv.d.negate();
    }
    return inv;
}

pub fn div(x: Q, y: Q) !Q {
    return x.mul(try y.reciprocal());
}

pub fn equal(x: Q, y: Q) bool {
    return x.n.eql(y.n) and x.d.eql(y.d);
}

pub fn less(x: Q, y: Q) !bool {
    if (x.d.eql(y.d)) return x.n.order(y.n) == .lt;
    if (x.zero() or y.zero() or x.negative() != y.negative()) return x.n.order(y.n) == .lt;
    return (try product(x.n, y.d)).order(try product(y.n, x.d)) == .lt;
}

pub fn sqrt(x: Q) !?Q {
    if (x.negative()) return null;
    var q = Q{ .n = try Int.init(x.arena()), .d = try Int.init(x.arena()) };
    try q.n.sqrt(&x.n);
    try q.d.sqrt(&x.d);
    if (!(try product(q.n, q.n)).eql(x.n) or !(try product(q.d, q.d)).eql(x.d)) return null;
    return q;
}

/// Approximation for output only. Keep large integers in range independently:
/// both numerator and denominator can overflow f128 while their ratio is near 1.
pub fn wide(x: Q) f128 {
    const limb_bits = @bitSizeOf(std.math.big.Limb);
    const limit = std.math.floatExponentMax(f128) / limb_bits;
    if (x.n.len() <= limit and x.d.len() <= limit) {
        return x.n.toFloat(f128, .nearest_even)[0] / x.d.toFloat(f128, .nearest_even)[0];
    }
    // Keep at least 128 significant bits, even with a one-bit leading limb.
    const keep = 1 + 128 / limb_bits;
    var n = x.n.toConst();
    var d = x.d.toConst();
    const drop_n = n.limbs.len -| keep;
    const drop_d = d.limbs.len -| keep;
    n.limbs = n.limbs[drop_n..];
    d.limbs = d.limbs[drop_d..];
    const ratio = n.toFloat(f128, .nearest_even)[0] / d.toFloat(f128, .nearest_even)[0];
    const delta = @as(i64, @intCast(drop_n)) - @as(i64, @intCast(drop_d));
    return std.math.ldexp(ratio, @intCast(std.math.clamp(delta, -2 * limit, 2 * limit) * limb_bits));
}
pub fn float(x: Q) f64 {
    return @floatCast(x.wide());
}

pub fn copy(x: Q, a: Allocator) !Q {
    return .{ .n = try x.n.cloneWithDifferentAllocator(a), .d = try x.d.cloneWithDifferentAllocator(a) };
}

pub const IntegerRow = struct { coefficients: []const Q, exponent: usize };

/// Rescale dyadic coefficients to a common positive power of two. Leave
/// other rationals alone: their least common denominator can be enormous.
pub fn integers(a: Allocator, p: []const Q) !?IntegerRow {
    var exponent: usize = 0;
    for (p) |c| {
        const den = c.d.toConst();
        const k = den.log2();
        if (den.ctz(k) != k) return null;
        exponent = @max(exponent, k);
    }
    if (exponent == 0) return .{ .coefficients = p, .exponent = 0 };
    const scaled = try a.alloc(Q, p.len);
    const unit = try Int.initSet(a, 1);
    for (scaled, p) |*dst, c| {
        var n = try Int.init(a);
        try n.shiftLeft(&c.n, exponent - c.d.toConst().log2());
        dst.* = .{ .n = n, .d = unit };
    }
    return .{ .coefficients = scaled, .exponent = exponent };
}

/// A common denominator per polynomial as in FLINT fmpq_poly.
/// Do integer convolution with one product buffer and normalize once
/// per output coefficient. The immutable inputs may share storage.
pub fn convolve(a: Allocator, x: []const Q, y: []const Q, dst: []Q) !bool {
    const u = try integers(a, x) orelse return false;
    const v = try integers(a, y) orelse return false;
    const unit = try Int.initSet(a, 1);
    const denominator = if (u.exponent + v.exponent == 0) unit else blk: {
        var d = try Int.init(a);
        try d.shiftLeft(&unit, u.exponent + v.exponent);
        break :blk d;
    };
    for (dst) |*q| q.* = .{ .n = try Int.initSet(a, 0), .d = denominator };
    var term = try Int.init(a);
    for (u.coefficients, 0..) |s, i| {
        if (s.zero()) continue;
        for (v.coefficients, 0..) |t, j| {
            if (t.zero()) continue;
            try term.mul(&s.n, &t.n);
            const z = &dst[i + j].n;
            try z.add(z, &term);
        }
    }
    if (u.exponent + v.exponent != 0) for (dst) |*q| {
        q.* = try q.reduced();
    };
    return true;
}

/// Divide an integer row by its positive content. Each input can
/// borrow its numerator from a previous row, so never change a limb.
pub fn primitive(p: []Q) !void {
    if (p.len == 0) return;
    const a = p[0].arena();
    var g = p[p.len - 1].n;
    g.setSign(true);
    for (p[0 .. p.len - 1]) |c| {
        if (g.toConst().orderAgainstScalar(1) == .eq) return;
        if (c.zero()) continue;
        var mag = c.n;
        mag.setSign(true);
        var next = try Int.init(a);
        try next.gcd(&g, &mag);
        g = next;
    }
    if (g.toConst().orderAgainstScalar(1) == .eq) return;
    for (p) |*c| if (!c.zero()) {
        c.n = try quotient(c.n, g);
    };
}
