//! Immutable ratios for geometry predicates and polynomial identities.
//! Limbs belong to the scratch arena of a composite or one of its spans.
const std = @import("std");
const Int = std.math.big.int.Managed;
const Allocator = std.mem.Allocator;
const Q = @This();

n: Int,
d: Int,

pub fn arena(x: Q) Allocator {
    return x.n.allocator;
}

pub fn from(a: Allocator, x: f64) !Q {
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
    return x.n.eql(x.d);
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
    if (x.d.toConst().orderAgainstScalar(1) == .eq) return x;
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
    if (x.one()) return y;
    if (y.one()) return x;
    return (Q{ .n = try product(x.n, y.n), .d = try product(x.d, y.d) }).reduced();
}
pub fn square(x: Q) !Q {
    return x.mul(x);
}

pub fn div(x: Q, y: Q) !Q {
    std.debug.assert(!y.zero());
    var inv = Q{ .n = y.d, .d = y.n };
    if (y.negative()) {
        inv.n.negate();
        inv.d.negate();
    }
    return x.mul(inv);
}

pub fn equal(x: Q, y: Q) bool {
    return x.n.eql(y.n) and x.d.eql(y.d);
}

pub fn less(x: Q, y: Q) !bool {
    if (x.d.eql(y.d)) return x.n.order(y.n) == .lt;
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

/// Conversion belongs at the output boundary, never in a predicate.
pub fn wide(x: Q) f128 {
    return x.n.toFloat(f128, .nearest_even)[0] / x.d.toFloat(f128, .nearest_even)[0];
}
pub fn float(x: Q) f64 {
    return @floatCast(x.wide());
}

pub fn copy(x: Q, a: Allocator) !Q {
    return .{ .n = try x.n.cloneWithDifferentAllocator(a), .d = try x.d.cloneWithDifferentAllocator(a) };
}
