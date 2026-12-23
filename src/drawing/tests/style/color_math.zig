const std = @import("std");
const t = std.testing;
const Color = @import("../../style/Color.zig");
const Bound = @import("../../expr/scalar_bound.zig").Bound;

fn enclosed(comptime dim: usize, channels: *const Color.Bounds(dim).Channels, point: [dim]f128, actual: Color) !void {
    for (channels, actual.values()) |*v, x| {
        try t.expect(v.range.lo <= x and x <= v.range.hi);
        const fitted = v.poly.net.evaluate(f128, point);
        try t.expect(@abs(fitted - x) <= v.poly.uncertainty);
    }
}

fn sameBounds(comptime dim: usize, a: *const Color.Bounds(dim).Channels, b: *const Color.Bounds(dim).Channels) !void {
    for (a, b) |*x, *y| {
        try t.expectEqual(x.range, y.range);
        try t.expectEqual(x.estimated, y.estimated);
        try t.expectEqual(x.poly.uncertainty, y.poly.uncertainty);
        try t.expectEqual(x.poly.net.degree, y.poly.net.degree);
        for (0..x.poly.net.rows()) |row| try t.expectEqualSlices(f64, x.poly.net.row(row), y.poly.net.row(row));
    }
}

const Span = struct {
    lo: f64,
    hi: f64,

    fn at(s: Span, t0: f64) f64 {
        return s.lo + (s.hi - s.lo) * t0;
    }
};

test "color math constructs all models on intervals and rectangles" {
    const light: Span = .{ .lo = 0.25, .hi = 0.75 };
    const small: Span = .{ .lo = -0.125, .hi = 0.125 };
    const hue: Span = .{ .lo = -1, .hi = 1 };
    const chroma: Span = .{ .lo = 0, .hi = 0.25 };
    const unit: Span = .{ .lo = 0, .hi = 1 };
    inline for (.{ 1, 2 }) |dim| {
        const B = Bound(dim);
        const Math = Color.Bounds(dim);
        for (std.enums.values(Color.Model)) |model| {
            const limits: [4]Span = switch (model) {
                .rgb => .{ unit, light, chroma, unit },
                .hsl, .hsv => .{ hue, light, light, unit },
                .oklab => .{ light, small, small, unit },
                .oklch => .{ light, chroma, hue, unit },
            };
            var inputs: Math.Channels = undefined;
            inline for (&inputs, 0..) |*v, i| v.* = B.variable(i % dim, limits[i].lo, limits[i].hi);
            const channels = try Math.make(model, inputs);
            var owned = inputs;
            try Math.convertInPlace(model, &owned);
            try sameBounds(dim, &channels, &owned);
            const angular = model == .hsl or model == .hsv or model == .oklch;
            try t.expectEqual(angular, channels[0].estimated);
            try t.expect(!channels[3].estimated);
            for (0..17) |i| for (0..if (dim == 1) 1 else 17) |j| {
                const u = @as(f64, @floatFromInt(i)) / 16;
                const v = if (dim == 1) u else @as(f64, @floatFromInt(j)) / 16;
                const sample = try Color.make(model, .{ limits[0].at(u), limits[1].at(v), limits[2].at(u), limits[3].at(v) });
                try enclosed(dim, &channels, if (dim == 1) .{u} else .{ u, v }, sample);
            };
        }
    }
}

test "color math interpolates fixed Lab and alpha endpoints like constant bounds" {
    const left = [3]f64{ 0.7, -0.125, 0 };
    const right = [3]f64{ 0.4, 0.125, -0.25 };
    inline for (.{ 1, 2 }) |dim| {
        const B = Bound(dim);
        const Box = @import("../../style/space.zig").Transform(B);
        const Math = Color.Bounds(dim);
        var a: [3]B = undefined;
        var b: [3]B = undefined;
        for (&a, &b, left, right) |*x, *y, l, r| {
            x.* = .constant(l);
            y.* = .constant(r);
        }
        const x = B.variable(0, 0, 1);
        const y = B.variable(dim - 1, 0, 1);
        const weight = try x.binary(.multiply, &y);
        for ([_]B{ .constant(0), .constant(1), weight, .interval(.{ .lo = 0.2, .hi = 0.7 }, true) }) |u| {
            const fixed = try Box.interpolate(left, right, u);
            const lifted = try Box.interpolate(a, b, u);
            const alpha: f64 = 0.3;
            const end: f64 = 0;
            const actual = fixed ++ [1]B{try Math.interpolate(alpha, end, u)};
            const expected = lifted ++ [1]B{try Math.interpolate(B.constant(alpha), B.constant(end), u)};
            try sameBounds(dim, &expected, &actual);
        }
    }
}

test "color math mixes varying endpoints and nonlinear weights with straight alpha" {
    inline for (.{ 1, 2 }) |dim| {
        const B = Bound(dim);
        const Math = Color.Bounds(dim);
        const x = B.variable(0, 0, 1);
        const y = B.variable(dim - 1, 0, 1);
        const first = try Math.make(.rgb, .{ x, .constant(0.5), y, .constant(0) });
        const last = try Math.make(.rgb, .{ .constant(1), y, .constant(0.25), .constant(1) });
        const xy = try x.binary(.multiply, &y);
        const half = B.constant(0.5);
        for (std.enums.values(Color.Space)) |space| {
            const mixed = try Math.mix(first, last, xy, space);
            const interior = try Math.mix(first, last, half, space);
            try t.expectEqual(space == .oklab, mixed[0].estimated);
            try t.expect(!mixed[3].estimated and !mixed[3].poly.net.isConstant());
            for (0..17) |i| for (0..if (dim == 1) 1 else 17) |j| {
                const u = @as(f64, @floatFromInt(i)) / 16;
                const v = if (dim == 1) u else @as(f64, @floatFromInt(j)) / 16;
                const a: Color = .{ .r = u, .g = 0.5, .b = v, .a = 0 };
                const b: Color = .{ .r = 1, .g = v, .b = 0.25 };
                const coord: [dim]f128 = if (dim == 1) .{u} else .{ u, v };
                const actual = try a.mix(b, u * v, space);
                try t.expectEqual(u * v, actual.a);
                try enclosed(dim, &mixed, coord, actual);
                try enclosed(dim, &interior, coord, try a.mix(b, 0.5, space));
            };
        }
    }
}

test "color math separates invalid channels and weights from partly valid domains" {
    const nan = std.math.nan(f64);
    try t.expectError(error.InvalidColor, Color.make(.hsl, .{ nan, 0, 0, 1 }));
    try t.expectError(error.InvalidColor, Color.make(.oklch, .{ 0.6, -1, 0, 1 }));
    try t.expectError(error.InvalidColor, Color.make(.oklab, .{ 0.6, nan, 0, 1 }));
    try t.expectError(error.InvalidColor, Color.black.mix(.white, nan, .rgb));
    for (std.enums.values(Color.Model)) |model| {
        try t.expectError(error.InvalidColor, Color.make(model, .{ 0, 0, 0, 1.5 }));
    }
    inline for (.{ 1, 2 }) |dim| {
        const B = Bound(dim);
        const Math = Color.Bounds(dim);
        const bad = B.variable(dim - 1, -2, -1);
        const partial = B.variable(dim - 1, -1, 0);
        const zero = B.constant(0);
        const one = B.constant(1);
        for (std.enums.values(Color.Model)) |model| {
            try t.expectError(error.InvalidColor, Math.make(model, .{ zero, zero, zero, bad }));
            try t.expectError(error.Subdivide, Math.make(model, .{ zero, zero, zero, partial }));
        }
        try t.expectError(error.Subdivide, Math.make(.oklch, .{ one, partial, zero, one }));
        const original: Math.Channels = .{ one, partial, zero, one };
        var owned = original;
        try t.expectError(error.Subdivide, Math.convertInPlace(.oklch, &owned));
        try sameBounds(dim, &original, &owned);
        try t.expectError(error.InvalidColor, Math.make(.oklch, .{ one, bad, zero, one }));
        try t.expectError(error.Subdivide, Math.make(.hsv, .{ zero, partial, one, one }));
        try t.expectError(error.InvalidColor, Math.make(.hsl, .{ zero, one, bad, one }));
        try t.expectError(error.Subdivide, Math.make(.rgb, .{ partial, zero, one, one }));
        try t.expectError(error.InvalidColor, Math.make(.oklab, .{ bad, zero, zero, one }));
        for (std.enums.values(Color.Space)) |space| {
            try t.expectError(error.InvalidColor, Math.mix(Math.fixed(.black), Math.fixed(.white), bad, space));
            try t.expectError(error.Subdivide, Math.mix(Math.fixed(.black), Math.fixed(.white), partial, space));
        }
    }
}

test "color math preserves exact mixed endpoints even when the chord rounds differently" {
    const a: Color = .{ .r = 1, .g = -0.0, .b = 0.75 };
    const b: Color = .{ .r = 0x1p-55, .g = 0.25, .a = 0x1p-55 };
    try t.expect(a.lerp(b, 1).r != b.r);
    for (std.enums.values(Color.Space)) |space| {
        for ([_]Color{ a, b }, [_]f64{ 0, 1 }) |expected, weight| {
            const actual = try a.mix(b, weight, space);
            try t.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&actual));
            inline for (.{ 1, 2 }) |dim| {
                const Math = Color.Bounds(dim);
                const exact = try Math.mix(Math.fixed(a), Math.fixed(b), .constant(weight), space);
                for (&exact, expected.values()) |*x, v| {
                    try t.expect(x.isPoint() and !x.estimated);
                    try t.expectEqual(v, x.range.lo);
                    try t.expectEqual(0, x.poly.uncertainty);
                }
                const varying = Bound(dim).variable(dim - 1, 0, 1);
                const both = try Math.mix(Math.fixed(a), Math.fixed(b), varying, space);
                var p: [dim]f128 = @splat(0);
                p[dim - 1] = weight;
                try enclosed(dim, &both, p, expected);
            }
        }
    }
}

test "color math evaluates fixed OKLCH hues identically in samples and bounds" {
    // A paired sincos and two independent calls may round differently.
    // No discrepancy can be hidden in a zero-width interval.
    const angles = [_]f64{ -39.696044921875, -std.math.pi, 0, 0.25, std.math.tau };
    for (angles) |h| {
        const raw = [4]f64{ 0.2828826904296875, 0.4573516845703125, h, 0.7918548583984375 };
        const actual = try Color.make(.oklch, raw);
        inline for (.{ 1, 2 }) |dim| {
            const Math = Color.Bounds(dim);
            var inputs: Math.Channels = undefined;
            for (&inputs, raw) |*x, v| x.* = .constant(v);
            const exact = try Math.make(.oklch, inputs);
            for (&exact) |*v| {
                try t.expect(v.isPoint() and !v.estimated);
                try t.expectEqual(0, v.poly.uncertainty);
            }
            try enclosed(dim, &exact, @splat(0), actual);
            inputs[2].estimated = true;
            const uncertain = try Math.make(.oklch, inputs);
            for (uncertain[0..3]) |v| try t.expect(v.estimated);
            try t.expect(!uncertain[3].estimated);
        }
    }
}
