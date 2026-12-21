//! Descartes' rule on a dyadic parameter window. As in the classical
//! Möbius transform (https://cs.nyu.edu/~exact/doc/descartes.pdf),
//! coefficients count variations on the open interval. Zero excludes
//! roots and one proves a simple root. Multiple variations are a bound.
const std = @import("std");
const algebra = @import("../algebra.zig");
const Q = algebra.Rational;
const Int = std.math.big.int.Managed;
const Allocator = std.mem.Allocator;

const Variation = struct {
    changes: usize,
    low_zero: bool,
    high_zero: bool,
    negative_after_low: bool,
};

/// In-place triangular Taylor shift. Only the integer limb buffers
/// of the coefficient vector and one product are live between rows.
fn shift(row: []Int, v: ?*const Int, tmp: *Int) !void {
    if (v) |k| if (k.eqlZero()) return;
    var i = row.len - 1;
    while (i != 0) {
        i -= 1;
        for (i..row.len - 1) |j| {
            const next = &row[j + 1];
            if (v) |k| try tmp.mul(next, k);
            try row[j].add(&row[j], if (v == null) next else tmp);
        }
    }
}

/// Evaluate (1+z)^n P((hi+lo*z)/(1+z)) up to a positive
/// multiplier. Clear all dyadic denominators before shifting.
fn variations(a: Allocator, p: []const Q, low: f64, high: f64, work: *usize) !?Variation {
    const c = try Q.integers(a, p) orelse return null;
    const ends = [_]Q{ try Q.from(a, low), try Q.from(a, high) };
    const bounds = (try Q.integers(a, &ends)).?;
    const n = p.len - 1;
    if (n > work.* / p.len or !algebra.takeWork(work, n * p.len)) return error.WorkLimit;
    // The common dyadic denominator is the larger input denominator.
    const bits = bounds.exponent;
    const row = try a.alloc(Int, p.len);
    for (row, c.coefficients, 0..) |*dst, src, i| {
        dst.* = try Int.init(a);
        try dst.shiftLeft(&src.n, (n - i) * bits);
    }
    var tmp = try Int.init(a);
    try shift(row, &bounds.coefficients[0].n, &tmp);
    var width = try Int.init(a);
    try width.sub(&bounds.coefficients[1].n, &bounds.coefficients[0].n);
    var scale = try Int.initSet(a, 1);
    for (row[1..]) |*coefficient| {
        try tmp.mul(&scale, &width);
        std.mem.swap(Int, &tmp, &scale);
        try tmp.mul(coefficient, &scale);
        std.mem.swap(Int, &tmp, coefficient);
    }
    std.mem.reverse(Int, row);
    try shift(row, null, &tmp);
    var count: usize = 0;
    var sign: ?bool = null;
    for (row) |v| {
        if (v.eqlZero()) continue;
        if (sign != null and sign.? != v.isPositive()) count += 1;
        sign = v.isPositive();
    }
    return .{
        .changes = count,
        .negative_after_low = !(sign orelse return null),
        .low_zero = row[n].eqlZero(),
        .high_zero = row[0].eqlZero(),
    };
}

/// No root in the open isolator implies no common root there. This
/// filter also rejects near cancellation when interval Horner cannot.
pub fn excludes(gpa: Allocator, p: []const Q, low: f64, high: f64, work: *usize) !bool {
    if (low == high) return false;
    var temp = std.heap.ArenaAllocator.init(gpa);
    defer temp.deinit();
    const v = try variations(temp.allocator(), p, low, high, work) orelse return false;
    return v.changes == 0;
}

/// Pick the coarsest dyadic strictly between the endpoints. Within
/// one binade this is the leading differing bit followed by zeros.
/// Across binades the greatest power of two below hi suffices.
/// Using the shortest denominator limits the integer Taylor shifts.
fn separator(lo: f64, hi: f64) ?f64 {
    if (lo < 0 and hi > 0) return 0;
    const neg = hi <= 0;
    const lower = if (neg) -hi else lo;
    const upper = if (neg) -lo else hi;
    const last = std.math.nextAfter(f64, upper, lower);
    if (last <= lower) return null;
    const high: u64 = @bitCast(last);
    const low: u64 = if (lower == 0) 0 else @bitCast(lower);
    const k = @min(std.math.log2_int(u64, high ^ low), std.math.floatMantissaBits(f64));
    const split: f64 = @bitCast(high & (~@as(u64, 0) << @intCast(k)));
    return if (neg) -split else split;
}

/// Each subdivision owns the left endpoint. The outer high endpoint
/// is emitted only once. Delegate the original window to Sturm when
/// the variation bound stops decreasing (e.g. a multiple real root).
pub fn isolate(s: anytype, lo: f64, hi: f64, previous: usize, include_high: bool) algebra.sturm.Error!bool {
    const v = blk: {
        defer _ = s.temp.reset(.retain_capacity);
        break :blk try variations(s.temp.allocator(), s.chain[0].coefficients, lo, hi, s.remaining) orelse return false;
    };
    if (v.changes > 1) {
        if (v.changes >= previous) return false;
        const mid = separator(lo, hi) orelse return false;
        return try isolate(s, lo, mid, v.changes, false) and try isolate(s, mid, hi, v.changes, include_high);
    }
    if (v.low_zero) try s.append(lo, lo, null);
    if (v.changes == 1) {
        var l = algebra.orderedBits(lo);
        var r = algebra.orderedBits(hi);
        while (r - l > 1) {
            const k = l + (r - l) / 2;
            const x = algebra.fromOrderedBits(k);
            const cut = try s.at(x);
            if (cut.multiplicity != 0) {
                l = k;
                r = k;
                break;
            }
            if (cut.last_negative == v.negative_after_low) l = k else r = k;
        }
        try s.append(algebra.fromOrderedBits(l), algebra.fromOrderedBits(r), 1);
    }
    if (include_high and v.high_zero) try s.append(hi, hi, null);
    return true;
}
