//! Absolute error on a binary64 value. Retaining exact zeros is important
//! for Bernstein subdivision at a dyadic root. A failed range check always
//! disables the filter, including when a subsequent operation multiplies by 0.
const std = @import("std");
const DD = @import("DoubleDouble.zig");
const Ball = @This();
const floor = std.math.floatMin(f64);

value: f64,
radius: f64 = 0,

pub fn from(_: std.mem.Allocator, x: f64) !Ball {
    return .{ .value = x };
}

pub fn sign(x: Ball) ?std.math.Order {
    if (!std.math.isFinite(x.value) or !std.math.isFinite(x.radius)) return null;
    if (x.radius == 0 or @abs(x.value) > x.radius) return std.math.order(x.value, 0);
    return null;
}

pub fn neg(x: Ball) Ball {
    return .{ .value = -x.value, .radius = x.radius };
}

// At most eight rounded, nonnegative operations on any path through
// an error bound. The absolute term also covers subnormal error terms.
fn inflate(r: f64) f64 {
    return @mulAdd(f64, r, 1 + 16 * std.math.floatEps(f64), floor);
}

pub fn add(x: Ball, y: Ball) !Ball {
    @setFloatMode(.strict);
    const pair = DD.sum(x.value, y.value);
    const r = x.radius + y.radius + @abs(pair.lo);
    return .{ .value = pair.hi, .radius = if (r == 0) 0 else inflate(r) };
}

pub fn sub(x: Ball, y: Ball) !Ball {
    return x.add(y.neg());
}

pub fn midpoint(x: Ball, y: Ball) Ball {
    const sum = DD.sum(x.value, y.value);
    const mid = 0.5 * sum.hi;
    const r = x.radius + y.radius + @abs(sum.lo);
    return .{ .value = mid, .radius = if (r == 0 and 2 * mid == sum.hi) 0 else inflate(r * 0.5) };
}

pub fn mul(x: Ball, y: Ball) !Ball {
    @setFloatMode(.strict);
    const p = DD.product(x.value, y.value);
    // At most 106 significant product bits. Outside this range the
    // residual can round to zero, even for two exact operands.
    if (x.radius == 0 and y.radius == 0 and p.lo == 0 and
        (x.value == 0 or y.value == 0 or @abs(p.hi) >= 0x1p-968)) return .{ .value = p.hi };
    const r = @abs(p.lo) + x.radius * (@abs(y.value) + y.radius) + @abs(x.value) * y.radius;
    return .{ .value = p.hi, .radius = inflate(r) };
}

test "error radii distinguish exact cancellation from lost product tails" {
    const t = std.testing;
    const x: Ball = .{ .value = 1 };
    const tiny: Ball = .{ .value = 0x1p-600 };
    try t.expectEqual(.eq, (try x.sub(x)).sign().?);
    try t.expectEqual(null, (try tiny.mul(tiny)).sign());
    try t.expectEqual(null, (try (try x.add(tiny)).sub(x)).sign());
    try t.expectEqual(.gt, (try tiny.mul(x)).sign().?);
    try t.expectEqual(null, (try (Ball{ .value = std.math.floatMax(f64) }).add(.{ .value = std.math.floatMax(f64) })).sign());
}
