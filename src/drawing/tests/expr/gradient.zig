//! Unit tests for 2D interval forward-mode automatic differentiation.
const std = @import("std");
const expr = @import("../../expr.zig");
const gradient = @import("../../expr/gradient.zig");
const Range = gradient.Range;
const t = std.testing;

test "gradient AD matches central differences across operators" {
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    const x2 = try b.binary(a, .power, .{ .ref = x }, .{ .integer = 2 });
    const y2 = try b.binary(a, .multiply, .{ .ref = y }, .{ .ref = y });
    const sum = try b.binary(a, .add, .{ .ref = x2 }, .{ .ref = y2 });
    const xy = try b.binary(a, .multiply, .{ .ref = x }, .{ .ref = y });
    const roots = [_]expr.Id{
        try b.binary(a, .subtract, .{ .ref = try b.unary(a, .sin, sum) }, .{ .ref = try b.unary(a, .cos, xy) }),
        try b.binary(a, .divide, .{ .ref = sum }, .{ .ref = try b.binary(a, .add, .{ .ref = x }, .{ .integer = 3 }) }),
        try b.unary(a, .sqrt, try b.binary(a, .add, .{ .ref = sum }, .{ .integer = 1 })),
        try b.unary(a, .log, try b.binary(a, .add, .{ .ref = x2 }, .{ .integer = 2 })),
        try b.unary(a, .log10, try b.binary(a, .add, .{ .ref = y2 }, .{ .integer = 2 })),
        try b.binary(a, .power, .{ .ref = try b.binary(a, .add, .{ .ref = x }, .{ .integer = 2 }) }, .{ .integer = -2 }),
        try b.unary(a, .abs, try b.binary(a, .subtract, .{ .ref = x }, .{ .ref = y })),
        try b.extremum(a, .min, .{ .ref = xy }, .{ .ref = sum }),
        try b.extremum(a, .max, .{ .ref = xy }, .{ .ref = sum }),
    };

    const bindings = try b.program().bind(2, .{ x, y });
    var rem: usize = 100_000;
    var ge = gradient.Evaluator.init(a, bindings, &rem);
    defer ge.deinit();
    var pe = expr.PointValues(2).init(a, bindings, &rem);
    defer pe.deinit();

    const h = 1e-6;
    for (roots) |root| {
        for ([_][2]f64{ .{ 0.7, -1.1 }, .{ 1.4, 0.3 }, .{ -0.4, 1.8 } }) |p| {
            try ge.start(.{ Range.point(p[0]), Range.point(p[1]) });
            const val = try ge.evaluate(.{ .ref = root });
            try t.expect(val.continuous);
            try pe.start(.{ p[0] + h, p[1] });
            const fx1 = try pe.evaluate(.{ .ref = root });
            try pe.start(.{ p[0] - h, p[1] });
            const fx0 = try pe.evaluate(.{ .ref = root });
            try pe.start(.{ p[0], p[1] + h });
            const fy1 = try pe.evaluate(.{ .ref = root });
            try pe.start(.{ p[0], p[1] - h });
            const fy0 = try pe.evaluate(.{ .ref = root });
            try t.expectApproxEqAbs((fx1 - fx0) / (2 * h), (val.dx.lo + val.dx.hi) * 0.5, 1e-4);
            try t.expectApproxEqAbs((fy1 - fy0) / (2 * h), (val.dy.lo + val.dy.hi) * 0.5, 1e-4);
        }
    }
}

test "interval gradients enclose interior point derivatives and detect jumps" {
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    const x2 = try b.binary(a, .power, .{ .ref = x }, .{ .integer = 2 });
    const y2 = try b.binary(a, .power, .{ .ref = y }, .{ .integer = 2 });
    const f_smooth = try b.binary(
        a,
        .subtract,
        .{ .ref = try b.unary(a, .sin, try b.binary(a, .add, .{ .ref = x2 }, .{ .ref = y2 })) },
        .{ .ref = try b.unary(a, .cos, try b.binary(a, .multiply, .{ .ref = x }, .{ .ref = y })) },
    );
    const f_kink = try b.extremum(a, .max, .{ .ref = try b.unary(a, .abs, x) }, .{ .ref = y });
    const f_pole = try b.binary(a, .divide, .{ .integer = 1 }, .{ .ref = x });
    const f_step = try b.unary(a, .floor, try b.binary(a, .multiply, .{ .integer = 2 }, .{ .ref = x }));
    const f_log = try b.unary(a, .log, x);
    const f_sqrt = try b.unary(a, .sqrt, x);
    const rel_same = try b.relate(a, .equal, .{ .ref = f_smooth }, .{ .ref = f_smooth });

    const bindings = try b.program().bind(2, .{ x, y });
    var rem: usize = 500_000;
    var ge = gradient.Evaluator.init(a, bindings, &rem);
    defer ge.deinit();

    var prng = std.Random.DefaultPrng.init(0x5A17_2026);
    const rng = prng.random();
    for ([_]expr.Id{ f_smooth, f_kink }) |root| {
        for (0..60) |_| {
            const x0 = (rng.float(f64) - 0.5) * 3.0;
            const y0 = (rng.float(f64) - 0.5) * 3.0;
            const w = 0.05 + rng.float(f64) * 0.35;
            try ge.start(.{ .{ .lo = x0, .hi = x0 + w }, .{ .lo = y0, .hi = y0 + w } });
            const box_v = try ge.evaluate(.{ .ref = root });
            try t.expect(box_v.continuous);
            for (0..4) |k| {
                const s = (@as(f64, @floatFromInt(k)) + 0.5) / 4.0;
                try ge.start(.{ Range.point(x0 + w * s), Range.point(y0 + w * (1 - s)) });
                const pv = try ge.evaluate(.{ .ref = root });
                try t.expect(box_v.v.lo <= pv.v.lo and pv.v.hi <= box_v.v.hi);
                try t.expect(box_v.dx.lo <= pv.dx.lo and pv.dx.hi <= box_v.dx.hi);
                try t.expect(box_v.dy.lo <= pv.dy.lo and pv.dy.hi <= box_v.dy.hi);
            }
        }
    }

    // Poles, domain boundaries, and step plateaus.
    try ge.start(.{ .{ .lo = -0.5, .hi = 0.5 }, .{ .lo = 0, .hi = 1 } });
    try t.expect(!(try ge.evaluate(.{ .ref = f_pole })).continuous);
    try t.expect(!(try ge.evaluate(.{ .ref = f_log })).continuous);
    try t.expect(!(try ge.evaluate(.{ .ref = f_sqrt })).continuous);

    try ge.start(.{ .{ .lo = -2, .hi = -1 }, .{ .lo = 0, .hi = 1 } });
    try t.expectError(error.InvalidDomain, ge.evaluate(.{ .ref = f_log }));
    try t.expectError(error.InvalidDomain, ge.evaluate(.{ .ref = f_sqrt }));

    try ge.start(.{ .{ .lo = 0, .hi = 0.4 }, .{ .lo = 0, .hi = 1 } });
    const plateau = try ge.evaluate(.{ .ref = f_step });
    try t.expect(plateau.continuous and plateau.v.lo == 0 and plateau.v.hi == 0 and plateau.dx.lo == 0 and plateau.dx.hi == 0);
    try ge.start(.{ .{ .lo = 0, .hi = 0.6 }, .{ .lo = 0, .hi = 1 } });
    try t.expect(!(try ge.evaluate(.{ .ref = f_step })).continuous);

    try ge.start(.{ .{ .lo = -1, .hi = 1 }, .{ .lo = -1, .hi = 1 } });
    const zero = try ge.difference(rel_same);
    try t.expect(zero.continuous and !zero.estimated);
    try t.expectEqual(Range.point(0), zero.v);
    try t.expectEqual(Range.point(0), zero.dx);
    try t.expectEqual(Range.point(0), zero.dy);
}
