//! Value and first two derivatives of one branch at a finite endpoint.
//! Differentiation concerns the underlying scalar formula, not rounding
//! steps of its machine implementation. Unknown derivatives stay unknown.
const std = @import("std");
const units = @import("../units.zig");
const Jet = @This();
const unknown = std.math.nan(f64);
const inf = std.math.inf(f64);

value: f64,
d1: f64 = 0,
d2: f64 = 0,
leading: ?Term = null,

const Side = enum { left, right };

// At an excluded endpoint write h for the inward distance. A nonzero
// leading term c h^p (-log h)^q determines which limits exist, even when
// the two factors separately vanish and diverge. Exact order arithmetic
// is bounded; cancellation or an unproved order stays unknown.
const Term = struct {
    c: f64,
    p: i32 = 0,
    q: i32 = 0,

    fn get(a: Jet, side: Side) ?Term {
        if (a.leading) |term| return term;
        if (!std.math.isFinite(a.value)) return null;
        if (a.value != 0) return .{ .c = a.value };
        if (!std.math.isFinite(a.d1)) return null;
        if (a.d1 != 0) return .{ .c = if (side == .left) a.d1 else -a.d1, .p = 1 };
        if (std.math.isFinite(a.d2) and a.d2 / 2 != 0) return .{ .c = a.d2 / 2, .p = 2 };
        return null;
    }

    fn combine(a: Term, op: units.Arithmetic, b: Term) ?Term {
        switch (op) {
            .multiply, .divide => {
                return .{
                    .c = op.scalar(a.c, b.c) catch return null,
                    .p = if (op == .multiply) std.math.add(i32, a.p, b.p) catch return null else std.math.sub(i32, a.p, b.p) catch return null,
                    .q = if (op == .multiply) std.math.add(i32, a.q, b.q) catch return null else std.math.sub(i32, a.q, b.q) catch return null,
                };
            },
            .add, .subtract => {
                if (a.p == b.p and a.q == b.q) return .{ .c = op.scalar(a.c, b.c) catch return null, .p = a.p, .q = a.q };
                if (a.p < b.p or (a.p == b.p and a.q > b.q)) return a;
                return .{ .c = if (op == .add) b.c else -b.c, .p = b.p, .q = b.q };
            },
            .power => {
                if (b.p != 0 or b.q != 0 or @trunc(b.c) != b.c or @abs(b.c) > std.math.maxInt(i32)) return null;
                const exponent: i32 = @intFromFloat(b.c);
                return .{
                    .c = op.scalar(a.c, b.c) catch return null,
                    .p = std.math.mul(i32, a.p, exponent) catch return null,
                    .q = std.math.mul(i32, a.q, exponent) catch return null,
                };
            },
            .remainder => return null,
        }
    }

    fn limit(t: Term, side: Side) Jet {
        if (t.c == 0 or !std.math.isFinite(t.c)) return unresolved(unknown);
        if (t.p == 0 and t.q == 0) return unresolved(t.c);
        const large = if (t.c < 0) -inf else inf;
        if (t.p < 0 or (t.p == 0 and t.q > 0)) return .{ .value = large, .d1 = unknown, .d2 = unknown, .leading = t };
        const slope = if (t.p > 1 or (t.p == 1 and t.q < 0)) 0 else if (t.p == 1 and t.q == 0) t.c else large;
        return .{ .value = 0, .d1 = if (side == .left) slope else -slope, .d2 = unknown, .leading = t };
    }
};

fn unresolved(value: f64) Jet {
    return .{ .value = value, .d1 = unknown, .d2 = unknown };
}

pub fn unary(a: Jet, op: units.Unary, side: Side) Jet {
    if ((op == .log or op == .log10) and a.value == 0) {
        const term = Term.get(a, side) orelse return unresolved(-inf);
        if (term.p <= 0) return unresolved(-inf);
        const base: f64 = if (op == .log) 1 else std.math.log10e;
        return (Term{ .c = -base * @as(f64, @floatFromInt(term.p)), .q = 1 }).limit(side);
    }
    if (op == .negate) if (a.leading) |t| return (Term{ .c = -t.c, .p = t.p, .q = t.q }).limit(side);
    const v = op.scalar(a.value) catch return unresolved(unknown);
    const x = a.value;
    const first, const second = switch (op) {
        .negate => .{ @as(f64, -1), @as(f64, 0) },
        .sin => .{ @cos(x), -v },
        .cos => .{ -@sin(x), -v },
        .sqrt => blk: {
            if (v == 0) {
                if (a.d1 != 0 and std.math.isFinite(a.d1)) return .{ .value = 0, .d1 = if (a.d1 > 0) inf else -inf, .d2 = unknown };
                if (a.d1 == 0 and a.d2 > 0 and std.math.isFinite(a.d2)) {
                    const slope = @sqrt(a.d2 / 2);
                    return .{ .value = 0, .d1 = if (side == .left) slope else -slope, .d2 = unknown };
                }
                return unresolved(0);
            }
            break :blk .{ 0.5 / v, -0.25 / (v * x) };
        },
        .log, .log10 => blk: {
            const k: f64 = if (op == .log) 1 else std.math.log10e;
            break :blk .{ k / x, -k / (x * x) };
        },
        // The univariate solver normally selects a smooth arm first.
        .abs => if (x == 0) return unresolved(v) else .{ if (x < 0) @as(f64, -1) else @as(f64, 1), @as(f64, 0) },
        .floor, .ceil, .round => return unresolved(v),
    };
    return .{ .value = v, .d1 = first * a.d1, .d2 = first * a.d2 + second * a.d1 * a.d1 };
}

pub fn binary(a: Jet, op: units.Arithmetic, b: Jet, side: Side) Jet {
    if (op == .power and b.value == 0) return .{ .value = 1 };
    if (!std.math.isFinite(a.value) or !std.math.isFinite(b.value) or
        (op == .divide and b.value == 0) or (op == .power and a.value == 0 and b.value < 0))
    {
        const left = Term.get(a, side) orelse return unresolved(unknown);
        const right = Term.get(b, side) orelse return unresolved(unknown);
        const term = left.combine(op, right) orelse return unresolved(unknown);
        return term.limit(side);
    }
    const v = op.scalar(a.value, b.value) catch return unresolved(unknown);
    const x = a.value;
    const y = b.value;
    var result: Jet = switch (op) {
        .add => .{ .value = v, .d1 = a.d1 + b.d1, .d2 = a.d2 + b.d2 },
        .subtract => .{ .value = v, .d1 = a.d1 - b.d1, .d2 = a.d2 - b.d2 },
        .multiply => .{ .value = v, .d1 = a.d1 * y + x * b.d1, .d2 = a.d2 * y + 2 * a.d1 * b.d1 + x * b.d2 },
        .divide => blk: {
            const d = (a.d1 - v * b.d1) / y;
            break :blk .{ .value = v, .d1 = d, .d2 = (a.d2 - 2 * d * b.d1 - v * b.d2) / y };
        },
        .power => blk: {
            if (y == 1) return a;
            const f = y * std.math.pow(f64, x, y - 1);
            const g = y * (y - 1) * std.math.pow(f64, x, y - 2);
            break :blk .{ .value = v, .d1 = f * a.d1, .d2 = f * a.d2 + g * a.d1 * a.d1 };
        },
        .remainder => return unresolved(v),
    };
    // A zero of order three or higher cannot be recovered from d1,d2.
    // Carry its order through the finite operations that created it.
    if (v == 0 and (result.d1 == 0 or !std.math.isFinite(result.d1))) {
        const left = Term.get(a, side) orelse return result;
        const right = Term.get(b, side) orelse return result;
        const term = left.combine(op, right) orelse return result;
        if (term.c != 0 and (term.p > 2 or term.q != 0)) {
            const inferred = term.limit(side);
            result.leading = inferred.leading;
            if (std.math.isNan(result.d1)) result.d1 = inferred.d1;
        }
    }
    return result;
}

pub const Boundary = enum { edge, isolated, gap, singular, jump, vertical, corner, continuous, curvature, c1, c2 };

pub fn edge(a: Jet) Boundary {
    if (!std.math.isFinite(a.value)) return .singular;
    if (std.math.isInf(a.d1)) return .vertical;
    return .edge;
}

pub fn join(a: Jet, b: Jet) Boundary {
    if (!std.math.isFinite(a.value) or !std.math.isFinite(b.value)) return .singular;
    if (a.value != b.value) return .jump;
    if (std.math.isInf(a.d1) or std.math.isInf(b.d1)) return .vertical;
    if (std.math.isNan(a.d1) or std.math.isNan(b.d1)) return .continuous;
    if (a.d1 != b.d1) return .corner;
    if (!std.math.isFinite(a.d2) or !std.math.isFinite(b.d2)) return .c1;
    return if (a.d2 != b.d2) .curvature else .c2;
}
