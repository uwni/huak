//! Independent evaluations of the real functions enclosed by the
//! native filters. Exercise both point and interval evaluation.
const std = @import("std");
const range = @import("../../../pen/ribbon/range.zig");
const g = @import("../../../geometry.zig");
const B = @import("../../../algebra.zig").Bounds;
const expect = std.testing.expect;

fn covers(b: B, x: f128) !void {
    try expect(b.finite() and b.low <= x and b.high >= x);
}

test "ribbon half turns enclose direct high precision series in both quadrants" {
    for (0..1025) |i| {
        const t = @as(f64, @floatFromInt(i)) / 1024;
        const x = @as(f128, t) * std.math.pi;
        // Straight Taylor summation in the original angle, with no
        // half-angle reduction, Horner steps or binary64 coefficients.
        var c: f128 = 1;
        var s = x;
        var term: f128 = 1;
        for (1..33) |j| {
            const k: f128 = @floatFromInt(2 * j);
            term *= -x * x / ((k - 1) * k);
            c += term;
            s += term * x / (k + 1);
        }
        const p = range.halfTurn(t);
        try covers(p.x, c);
        try covers(p.y, s);
    }
}

test "ribbon blossom bounds include point values and derivatives across scales" {
    for ([_]f64{ 0x1p-1018, 0x1p-400, 1, 0x1p400, 0x1p1000 }) |scale| {
        const c = g.Cubic{
            .p0 = .{ .x = scale, .y = -scale },
            .p1 = .{ .x = -3 * scale, .y = scale },
            .p2 = .{ .x = 3 * scale, .y = scale },
            .p3 = .{ .x = -scale, .y = -scale },
        };
        for (0..65) |i| {
            const t = @as(f64, @floatFromInt(i)) / 64;
            const x: f128 = t;
            const y = 1 - x;
            for ([_]B{ .point(t), .{ .low = t / 2, .high = (1 + t) / 2 } }) |u| {
                const f = range.frame(.{ .cubic = c }, u);
                const d = range.derivative(.{ .cubic = c }, u);
                try covers(f.origin.x, scale * (y * y * y - 9 * x * y * y + 9 * x * x * y - x * x * x));
                try covers(f.origin.y, scale * (-y * y * y + 3 * x * y * y + 3 * x * x * y - x * x * x));
                try covers(d.x, scale * (-12 * y * y + 36 * x * y - 12 * x * x));
                try covers(d.y, scale * (6 * y * y - 6 * x * x));
            }
        }
    }
}
