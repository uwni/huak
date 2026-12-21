//! Height between consecutive constraints, parametrized by distance.
//! With fixed second derivatives of zero the two free slopes minimize
//! the integrated squared slope. A free outer slope continues past
//! the first or last visit of an open strand.
const Profile = @This();
const B = @import("../../algebra.zig").Bounds;
pub const Jet = struct {
    value: f64,
    slope: f64 = 0,
    second: f64 = 0,
};

left_free: bool,
right_free: bool,

pub fn between(closed: bool, left: usize, count: usize) Profile {
    return .{ .left_free = !closed and left == 0, .right_free = !closed and left + 2 == count };
}

/// Integral of the squared derivative on the normalized interval.
pub fn cost(p: Profile) f64 {
    if (p.left_free and p.right_free) return 1;
    if (p.left_free or p.right_free) return 275.0 / 224.0;
    return 10.0 / 7.0;
}

fn startSlope(p: Profile) f64 {
    if (!p.left_free) return 0;
    return if (p.right_free) 1 else 15.0 / 16.0;
}

fn reversed(p: Profile) Profile {
    return .{ .left_free = p.right_free, .right_free = p.left_free };
}

/// Bernstein coefficients of the second derivative are 0, A, -B, 0.
/// The endpoint slopes and both coefficients are exactly dyadic.
fn curvature(p: Profile) [2]f64 {
    const a = p.startSlope();
    const b = p.reversed().startSlope();
    return .{ 20 - 12 * a - 8 * b, 20 - 8 * a - 12 * b };
}

pub fn curvatureBound(p: Profile) f64 {
    const first, const last = p.curvature();
    return @max(first, last);
}

/// Enclose the normalized derivative on a subinterval. The quartic's
/// Bernstein ordinates are a,a,5-2a-2b,b,b. Open tails have fixed slope.
pub fn slopeRange(p: Profile, u: B) B {
    const a = p.startSlope();
    const b = p.reversed().startSlope();
    if (u.high <= 0 or (a == 1 and b == 1)) return B.point(a);
    if (u.low >= 1) return B.point(b);
    const lo = @max(0, u.low);
    const hi = @min(1, u.high);
    // h'' = 3u(1-u)(A(1-u)-Bu). Thus h' has a single maximum.
    // Enclose the rounded division as well as evaluation at that
    // possibly inexact critical parameter. Tails are constant.
    const first, const last = p.curvature();
    const peak = first / (first + last);
    const x = p.at(0, 1, 1, lo).slope;
    const y = p.at(0, 1, 1, hi).slope;
    var upper = @max(x, y);
    if (lo <= B.up(peak) and hi >= B.down(peak)) {
        const error_u = @max(B.up(peak) - peak, peak - B.down(peak));
        upper = @max(upper, B.up(p.at(0, 1, 1, peak).slope + B.up(p.curvatureBound() * error_u)));
    }
    const guard = roundoff(5);
    return .{ .low = @max(0, B.down(@min(x, y) - guard)), .high = @min(5 - 2 * a - 2 * b, B.up(upper + guard)) };
}

/// Roundoff allowance for comparing interior samples with endpoint
/// samples on the measured clock. In Bernstein form the normalized
/// ordinates 0, a/5, 2a/5, 1-2b/5, 1-b/5, 1 are monotone. In the
/// evaluation below u <= 1/2, so the sum of absolute monomials is < 3.
/// Allow 16 roundings per monomial, |z1-z0| <= 2*scale, and errors
/// on both samples, plus the final sum and gradual underflow.
pub fn roundoff(scale: f64) f64 {
    const math = @import("std").math;
    return 128 * (math.floatEps(f64) * scale + math.nextAfter(f64, 0, 1));
}

/// Evaluate from the closer end to avoid cancellation at a flat knot.
/// Outside the span only an open strand's linear tail is evaluated.
pub fn at(p: Profile, z0: f64, z1: f64, d: f64, s: f64) Jet {
    if (z0 == z1) return .{ .value = z0 };
    const rate = (z1 - z0) / d;
    if (s <= 0) {
        const slope = rate * p.startSlope();
        return .{ .value = @mulAdd(f64, s, slope, z0), .slope = slope };
    }
    if (s >= d) {
        const slope = rate * p.reversed().startSlope();
        return .{ .value = @mulAdd(f64, s - d, slope, z1), .slope = slope };
    }
    const back = s > d * 0.5;
    const local = if (back) p.reversed() else p;
    const u = if (back) (d - s) / d else s / d;
    const a = local.startSlope();
    const b = local.reversed().startSlope();
    // Q(u)+a G(u)-b G(1-u), G(u)=u(1-u)^3(1+3u).
    const c = 10 - 6 * a - 4 * b;
    const e = -15 + 8 * a + 7 * b;
    const f = 6 - 3 * a - 3 * b;
    const q = u * (a + u * u * (c + u * (e + u * f)));
    const first = a + u * u * (3 * c + u * (4 * e + 5 * f * u));
    const second = u * (6 * c + u * (12 * e + 20 * f * u));
    return .{ .value = if (back) @mulAdd(f64, z0 - z1, q, z1) else @mulAdd(f64, z1 - z0, q, z0), .slope = rate * first, .second = (if (back) -rate else rate) * second / d };
}

test "lift slope enclosure contains Bernstein evaluation through endpoints, interior extremum and linear tails" {
    for ([_]bool{ false, true }) |left| for ([_]bool{ false, true }) |right| {
        const p = Profile{ .left_free = left, .right_free = right };
        const a: f128 = p.startSlope();
        const b: f128 = p.reversed().startSlope();
        const top = 5 - 2 * a - 2 * b;
        for (0..130) |i| {
            const lo = (@as(f64, @floatFromInt(i)) - 1) / 128;
            const bounds = p.slopeRange(.{ .low = lo, .high = lo + 1.0 / 128.0 });
            for (0..17) |j| {
                const u = @max(0, @min(1, @as(f128, lo) + @as(f128, @floatFromInt(j)) / 2048));
                const v = 1 - u;
                const expected = a * v * v * v * (v + 4 * u) + 6 * top * v * v * u * u + b * u * u * u * (u + 4 * v);
                try @import("std").testing.expect(bounds.low <= expected and expected <= bounds.high);
            }
        }
    };
}

test "lift Hermite cost, no overshoot, reversal and free tails" {
    const t = @import("std").testing;
    for ([_]bool{ true, false }) |left| for ([_]bool{ true, false }) |right| {
        const p = Profile{ .left_free = left, .right_free = right };
        var sum: f64 = 0;
        const count = 4096;
        for (0..count + 1) |i| {
            const u = @as(f64, @floatFromInt(i)) / count;
            const jet = p.at(0, 1, 1, u);
            try t.expect(jet.value >= 0 and jet.value <= 1 and jet.slope >= 0);
            try t.expectApproxEqAbs(jet.value, p.reversed().at(1, 0, 1, 1 - u).value, 1e-14);
            const weight: f64 = if (i == 0 or i == count) 1 else if (i % 2 == 0) 2 else 4;
            sum += weight * jet.slope * jet.slope;
        }
        try t.expectApproxEqAbs(p.cost(), sum / (3 * count), 1e-12);
        try t.expectEqual(0, p.at(1, 7, 3, 0).second);
        try t.expectEqual(0, p.at(1, 7, 3, 3).second);
        try t.expectEqual(1 - 2 * p.startSlope(), p.at(1, 7, 3, -1).value);
    };
}
