//! Real roots of a degree-four or degree-six conic substitution on [0,1].
//! The graph solver reports intervals where Bernstein coefficients are
//! indistinguishable from zero. Near a multiple root these intervals can
//! produce several candidates for a single contact. Use it on the derivative
//! to partition by extrema, then check the original wide coefficients.
const std = @import("std");
const numeric = @import("../region/boolean/numeric.zig");
const Allocator = std.mem.Allocator;

fn differences(coefficients: []const f128, buffer: *[6]f128) []const f128 {
    const out = buffer[0 .. coefficients.len - 1];
    for (out, coefficients[1..], 0..) |*v, next, i| v.* = next - coefficients[i];
    return out;
}

fn eval(coefficients: []const f128, t: f128) f128 {
    if (t == 0) return coefficients[0];
    if (t == 1) return coefficients[coefficients.len - 1];
    var v: [7]f128 = undefined;
    @memcpy(v[0..coefficients.len], coefficients);
    var n = coefficients.len - 1;
    while (n != 0) : (n -= 1) {
        for (0..n) |i| v[i] = v[i] * (1 - t) + v[i + 1] * t;
    }
    return v[0];
}

/// Bound evaluation roundoff locally. A far-away control is weighted
/// by its actual Bernstein basis, including zero at the opposite endpoint.
fn extremumValue(coefficients: []const f128, t: f128) f128 {
    const value = eval(coefficients, t);
    var magnitude: [7]f128 = undefined;
    for (coefficients, 0..) |c, i| magnitude[i] = @abs(c);
    const roundoff = 32 * std.math.floatEps(f128) * eval(magnitude[0..coefficients.len], t);
    return if (@abs(value) <= roundoff) 0 else value;
}

fn bracket(coefficients: []const f128, from: f128, to: f128, negative: bool) f64 {
    var lo = from;
    var hi = to;
    while (@as(f64, @floatCast(lo)) != @as(f64, @floatCast(hi))) {
        const mid = (lo + hi) / 2;
        if (mid == lo or mid == hi) break;
        const value = eval(coefficients, mid);
        if (value == 0) return @floatCast(mid);
        if ((value < 0) == negative) lo = mid else hi = mid;
    }
    return @floatCast((lo + hi) / 2);
}

pub fn solve(allocator: Allocator, coefficients: []const f128, roots: *std.ArrayList(f64)) !void {
    // Each Bernstein basis function is positive in the open interval.
    // Without a sign change only the endpoints can be roots, since the
    // caller has already classified the identically zero polynomial.
    if (std.mem.min(f128, coefficients) >= 0 or std.mem.max(f128, coefficients) <= 0) {
        if (coefficients[0] == 0) try roots.append(allocator, 0);
        if (coefficients[coefficients.len - 1] == 0) try roots.append(allocator, 1);
        return;
    }
    var first: [6]f128 = undefined;
    const slope = differences(coefficients, &first);
    var magnitude: f128 = 0;
    for (slope) |s| magnitude = @max(magnitude, @abs(s));
    std.debug.assert(magnitude > 0);
    var values: [6]f64 = undefined;
    var bounds: [6]f64 = undefined;
    for (slope, 0..) |s, i| {
        values[i] = @floatCast(s / magnitude);
        bounds[i] = @abs(values[i]) * std.math.floatEps(f64);
    }
    var extrema: std.ArrayList(f64) = .empty;
    defer extrema.deinit(allocator);
    _ = try numeric.solveBernstein(allocator, values[0..slope.len], bounds[0..slope.len], &extrema, 2 * std.math.floatEps(f64));
    var second: [6]f128 = undefined;
    const curvature = differences(slope, &second);
    var previous: f128 = 0;
    var before = coefficients[0];
    if (before == 0) try roots.append(allocator, 0);
    for (0..extrema.items.len + 1) |i| {
        var t: f128 = 1;
        if (i < extrema.items.len) {
            t = extrema.items[i];
            const derivative = eval(curvature, t) * @as(f128, @floatFromInt(curvature.len));
            if (derivative != 0) {
                const refined = t - eval(slope, t) / derivative;
                if (refined >= 0 and refined <= 1 and @abs(refined - t) <= 16 * std.math.floatEps(f64)) t = refined;
            }
        }
        if (t <= previous) continue;
        const value = extremumValue(coefficients, t);
        if (value == 0) {
            const root: f64 = @floatCast(t);
            if (roots.items.len == 0 or roots.items[roots.items.len - 1] != root) try roots.append(allocator, root);
        } else if (before != 0 and (before < 0) != (value < 0)) {
            try roots.append(allocator, bracket(coefficients, previous, t, before < 0));
        }
        previous = t;
        before = value;
    }
}
