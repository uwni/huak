//! A real algebraic number in [0,1]. Keep one progressively refined
//! enclosure for all the tests on this root. Equality uses the defining
//! equation, never the width of an interval or a rounded ordinate.
const std = @import("std");
const sturm = @import("sturm.zig");
const Q = @import("Rational.zig");
const Value = @This();

isolation: sturm.Isolation,
root: sturm.Root,
bracket: sturm.Local,

pub fn init(isolation: sturm.Isolation, root: sturm.Root) !Value {
    std.debug.assert(root.low >= 0 and root.high <= 1);
    const bracket: sturm.Local = if (try isolation.rationalRoot(root)) |t|
        .{ .low = t, .high = t }
    else
        try isolation.refine(root, 0);
    return .{ .isolation = isolation, .root = root, .bracket = bracket };
}

pub fn refine(self: *Value, bits: usize) !void {
    var root = self.root;
    root.local = &self.bracket;
    self.bracket = try self.isolation.refine(root, bits);
}

/// Compare defining roots from different polynomials on the same
/// parameter axis. As in CGAL's algebraic kernel, count common zeros
/// on the intersection of the two isolators. Neither need contain the
/// other. Only distinct roots are ever refined to separate them.
pub fn order(x: *Value, y: *Value) !std.math.Order {
    var distinct = false;
    while (true) {
        const a = x.bracket;
        const b = y.bracket;
        if (a.low.equal(b.low) and a.low.equal(a.high) and b.low.equal(b.high)) return .eq;
        if (!try b.low.less(a.high)) return .lt;
        if (!try a.low.less(b.high)) return .gt;
        if (!distinct) {
            const low = if (try a.low.less(b.low)) b.low else a.low;
            const high = if (try a.high.less(b.high)) a.high else b.high;
            if (try x.isolation.commonRoot(low, high, y.isolation.chain[0].coefficients)) return .eq;
            distinct = true;
        }
        try x.refine(1);
        try y.refine(1);
    }
}

pub fn sample(self: Value) !Q {
    const b = self.bracket;
    return if (b.low.equal(b.high)) b.low else (try b.low.add(b.high)).mul(try Q.from(self.isolation.arena, 0.5));
}

pub fn range(self: Value, p: []const Q) !sturm.Local {
    if (!@import("../algebra.zig").takeWork(self.isolation.remaining, p.len)) return error.WorkLimit;
    if (p.len == 0) {
        const zero = try Q.fromInt(self.isolation.arena, 0);
        return .{ .low = zero, .high = zero };
    }
    const b = self.bracket;
    const r = try @import("power.zig").enclose(Q, p, b.low, b.high, {});
    return .{ .low = r.low, .high = r.high };
}

pub fn sign(self: *Value, p: []const Q) !std.math.Order {
    var checked = false;
    while (true) {
        const r = try self.range(p);
        if (r.high.negative()) return .lt;
        if (!r.low.negative() and !r.low.zero()) return .gt;
        if (r.low.zero() and r.high.zero()) return .eq;
        if (!checked and try self.isolation.vanishes(self.root, p)) return .eq;
        checked = true;
        try self.refine(24);
    }
}

/// Output only, after establishing the sign. Tighten until the range is
/// small relative to its magnitude, even for a nearly singular inverse.
/// Either both bounds have that sign or another cut is needed.
pub fn approximate(self: *Value, p: []const Q, s: std.math.Order) !f128 {
    if (s == .eq) return 0;
    while (true) {
        const r = try self.range(p);
        const lo = r.low.wide();
        const hi = r.high.wide();
        if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or (lo == 0 and hi == 0)) return error.ResolutionLimit;
        if (hi - lo <= 0x1p-62 * @abs(lo)) return (lo + hi) * 0.5;
        try self.refine(24);
    }
}
