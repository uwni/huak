const std = @import("std");
const expr = @import("../../expr.zig");
const units = @import("../../units.zig");

fn expectEqualValue(expected: anytype, actual: @TypeOf(expected)) !void {
    const t = std.testing;
    if (@TypeOf(expected) == f64) return t.expectEqual(expected, actual);
    try t.expectEqual(expected.range, actual.range);
    try t.expectEqual(expected.estimated, actual.estimated);
    try t.expectEqual(expected.poly.uncertainty, actual.poly.uncertainty);
    try t.expectEqual(expected.poly.net.degree, actual.poly.net.degree);
    for (0..expected.poly.net.rows()) |i| {
        try t.expectEqualSlices(u8, std.mem.sliceAsBytes(expected.poly.net.row(i)), std.mem.sliceAsBytes(actual.poly.net.row(i)));
    }
}

test "interval bounds reuse scalar roots and preserve cancellation and subdivision" {
    const t = std.testing;
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const v: expr.Operand = .{ .ref = x };
    const y: expr.Operand = .{ .ref = try b.binary(a, .multiply, v, v) };
    const sine: expr.Operand = .{ .ref = try b.unary(a, .sin, x) };
    const lost = try b.binary(a, .add, v, .{ .quantity = .{ .value = 1e30 } });
    const z: expr.Operand = .{ .ref = try b.binary(a, .subtract, .{ .ref = lost }, .{ .quantity = .{ .value = 1e30 } }) };
    const pole: expr.Operand = .{ .ref = try b.binary(a, .divide, .{ .integer = 1 }, v) };
    var remaining: usize = 32;
    var pass = expr.Bounds(1).init(a, try b.program().bind(1, .{x}), &remaining);
    defer pass.deinit();
    try pass.start(.{.{ .lo = -1, .hi = 1 }});
    try t.expectError(error.Subdivide, pass.evaluate(pole));
    try pass.start(.{.{ .lo = 3, .hi = 4 }});
    const square = try pass.evaluate(y);
    const work = remaining;
    try expectEqualValue(square, try pass.evaluate(y));
    try t.expectEqual(work, remaining);
    try t.expect(!pass.estimated);
    const d = square.deviation(.{ 9, 16 }, 0.26);
    try t.expect(d >= 0.25 and d <= 0.26);
    try t.expectEqual(0, (try pass.evaluate(z)).range.hi);
    _ = try pass.evaluate(sine);
    try t.expect(pass.estimated);
    try pass.start(.{.{ .lo = 1, .hi = 1.125 }});
    try t.expect(!pass.estimated);
    const reciprocal = try pass.evaluate(pole);
    try t.expect(reciprocal.deviation(.{ 1, 1.0 / 1.125 }, 0.01) < 0.01);
    remaining = 0;
    try t.expectError(error.ExpressionLimit, pass.evaluate(y));
}

test "parameter order is independent of insertion and only reachable symbols need bindings" {
    const t = std.testing;
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    var other: expr.Builder = .{};
    defer other.deinit(a);
    const x = try b.symbol(a, .scalar);
    const distance = try b.symbol(a, .distance);
    const y = try b.symbol(a, .scalar);
    const foreign = try other.symbol(a, .scalar);
    const z = try b.symbol(a, .scalar);
    const diff = try b.binary(a, .subtract, .{ .ref = y }, .{ .ref = x });
    const relation = try b.relate(a, .less, .{ .ref = x }, .{ .ref = y });
    const p = b.program();
    try t.expectError(error.DuplicateVariable, p.bind(2, .{ x, x }));
    try t.expectError(error.ForeignExpression, p.bind(2, .{ x, foreign }));
    try t.expectError(error.InvalidExpression, p.bind(1, .{.{ .owner = p.owner, .index = 64 }}));
    try t.expectError(error.Unsupported, p.bind(2, .{ distance, y }));
    try t.expectError(error.Unsupported, p.bind(1, .{diff}));
    try t.expectError(error.ExpectedScalar, p.bind(1, .{relation}));

    const args = try p.bind(2, .{ y, x });
    var work: usize = 24;
    var values = expr.PointValues(2).init(a, args, &work);
    defer values.deinit();
    var bounds = expr.Bounds(2).init(a, args, &work);
    defer bounds.deinit();
    try values.start(.{ 3, 2 });
    try bounds.start(.{ .{ .lo = 2, .hi = 4 }, .{ .lo = -1, .hi = 3 } });
    try t.expectEqual(1, try values.evaluate(.{ .ref = diff }));
    const range = (try bounds.evaluate(.{ .ref = diff })).range;
    try t.expectEqual(-1, range.lo);
    try t.expectEqual(5, range.hi);
    inline for (.{ &values, &bounds }) |pass| {
        try t.expectError(error.Unsupported, pass.evaluate(.{ .ref = z }));
        try t.expectError(error.Unsupported, pass.evaluate(.{ .ref = distance }));
        try t.expectError(error.Unsupported, pass.evaluate(.{ .quantity = .{ .value = 1, .dimension = .rotation } }));
        try t.expectError(error.NonFinite, pass.evaluate(.{ .quantity = .{ .value = std.math.inf(f64) } }));
        try t.expectError(error.ExpectedScalar, pass.evaluate(.{ .ref = relation }));
        try t.expectError(error.ForeignExpression, pass.evaluate(.{ .ref = foreign }));
        try t.expectError(error.InvalidExpression, pass.evaluate(.{ .ref = .{ .owner = p.owner, .index = 64 } }));
    }
}

test "derived symbols bind once per domain without changing the independent axes" {
    const t = std.testing;
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    const xy = try b.binary(a, .multiply, .{ .ref = x }, .{ .ref = y });
    const z = try b.symbol(a, .scalar);
    const out = try b.binary(a, .add, .{ .ref = x }, .{ .ref = z });
    const axes = try b.program().bind(2, .{ x, y });
    inline for (.{ expr.PointValues(2), expr.Bounds(2) }) |Pass| {
        const point = Pass.Value == f64;
        var work: usize = 32;
        var p = Pass.init(a, axes, &work);
        defer p.deinit();
        const inputs: [2]Pass.Input = if (point) .{ 2, 3 } else .{ .{ .lo = 1, .hi = 2 }, .{ .lo = 2, .hi = 3 } };
        try p.start(inputs);
        try t.expectError(error.Unsupported, p.bindSymbol(y, x.index));
        try t.expectError(error.Unsupported, p.bindSymbol(xy, x.index));
        try t.expectError(error.ForeignExpression, p.bindSymbol(.{ .owner = 0, .index = z.index }, x.index));
        try t.expectError(error.InvalidExpression, p.bindSymbol(z, out.index));
        try t.expectError(error.Unsupported, p.evaluate(.{ .ref = z }));
        const model = try p.evaluate(.{ .ref = xy });
        const before = work;
        try p.bindSymbol(z, xy.index);
        try expectEqualValue(model, try p.evaluate(.{ .ref = z }));
        try t.expectEqual(before - 1, work);
        try t.expectError(error.InvalidExpression, p.bindSymbol(z, x.index));
        _ = try p.evaluate(.{ .ref = out });
        try p.start(inputs);
        try t.expectError(error.Unsupported, p.evaluate(.{ .ref = out }));
        _ = try p.evaluate(.{ .ref = y });
        work = 0;
        try t.expectError(error.ExpressionLimit, p.bindSymbol(z, y.index));
        work = 1;
        try p.bindSymbol(z, y.index);
        try expectEqualValue(try p.evaluate(.{ .ref = y }), try p.evaluate(.{ .ref = z }));
    }
}

test "point values execute scalar operations in DAG order, including ties and eager failures" {
    const t = std.testing;
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const v: expr.Operand = .{ .ref = x };
    const big: expr.Operand = .{ .quantity = .{ .value = 1e30 } };
    const lost = try b.binary(a, .add, big, v);
    const result = try b.binary(a, .subtract, .{ .ref = lost }, big);
    const tied = try b.extremum(a, .max, v, .{ .integer = 0 });
    const pole = try b.binary(a, .divide, .{ .integer = 1 }, v);
    const nested = try b.extremum(a, .min, v, .{ .ref = pole });
    const unary = std.enums.values(units.Unary);
    const binary = std.enums.values(units.Arithmetic);
    var functions: [unary.len]expr.Id = undefined;
    var arithmetic: [binary.len]expr.Id = undefined;
    for (unary, &functions) |op, *id| id.* = try b.unary(a, op, x);
    for (binary, &arithmetic) |op, *id| id.* = try b.binary(a, op, v, .{ .quantity = .{ .value = 0.75 } });
    var work: usize = 512;
    var pass = expr.PointValues(1).init(t.failing_allocator, try b.program().bind(1, .{x}), &work);
    defer pass.deinit();
    try pass.start(.{-0.0});
    try t.expect(std.math.signbit(try pass.evaluate(.{ .ref = tied })));
    try t.expectError(error.DivisionByZero, pass.evaluate(.{ .ref = nested }));
    for ([_]f64{ -1.5, 0.25, 2.5 }) |value| {
        try pass.start(.{value});
        try t.expectEqual(0, try pass.evaluate(.{ .ref = result }));
        for (unary, functions) |op, id| try t.expectEqual(op.scalar(value), pass.evaluate(.{ .ref = id }));
        for (binary, arithmetic) |op, id| try t.expectEqual(op.scalar(value, 0.75), pass.evaluate(.{ .ref = id }));
    }
    try t.expectEqual(0x1p53, try pass.evaluate(.{ .integer = 9007199254740993 }));
}

test "point and box phases share roots, not values, and reject invalid restarts atomically" {
    const t = std.testing;
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    const xy: expr.Operand = .{ .ref = try b.binary(a, .multiply, .{ .ref = x }, .{ .ref = y }) };
    const sum: expr.Operand = .{ .ref = try b.binary(a, .add, xy, xy) };
    const args = try b.program().bind(2, .{ x, y });
    var work: usize = 8;
    var points = expr.PointValues(2).init(a, args, &work);
    defer points.deinit();
    var bounds = expr.Bounds(2).init(a, args, &work);
    defer bounds.deinit();
    try points.start(.{ 2, 3 });
    try bounds.start(.{ .point(4), .point(5) });
    try t.expectEqual(12, try points.evaluate(sum));
    try t.expectEqual(40, (try bounds.evaluate(sum)).range.lo);
    try t.expectEqual(0, work);
    try t.expectError(error.NonFinite, points.start(.{ 9, std.math.nan(f64) }));
    try t.expectError(error.NonFinite, bounds.start(.{ .point(1), .point(std.math.inf(f64)) }));
    try t.expectError(error.InvalidDomain, bounds.start(.{ .point(0), .{ .lo = 2, .hi = 1 } }));
    try t.expectEqual(6, try points.evaluate(xy));
    try t.expectEqual(20, (try bounds.evaluate(xy)).range.hi);
    try points.start(.{ 2, 5 });
    try bounds.start(.{ .point(4), .point(6) });
    inline for (.{ &points, &bounds }) |pass| try t.expectError(error.ExpressionLimit, pass.evaluate(sum));
    work = 8;
    try t.expectEqual(20, try points.evaluate(sum));
    try t.expectEqual(48, (try bounds.evaluate(sum)).range.hi);
}

test "tensor evaluation encloses the same executed expression on boxes, lines and points" {
    const t = std.testing;
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const y = try b.symbol(a, .scalar);
    const x = try b.symbol(a, .scalar);
    const u: expr.Operand = .{ .ref = x };
    const v: expr.Operand = .{ .ref = y };
    const xy = try b.binary(a, .multiply, u, v);
    const xxy = try b.binary(a, .multiply, .{ .ref = xy }, u);
    const f = try b.binary(a, .subtract, .{ .ref = xxy }, v);
    const g = try b.unary(a, .sqrt, try b.binary(a, .add, .{ .ref = f }, .{ .integer = 16 }));
    const h = try b.extremum(a, .min, .{ .ref = g }, .{ .ref = f });
    const sine = try b.unary(a, .sin, y);
    const args = try b.program().bind(2, .{ x, y });
    var work: usize = 4 * (17 * 17 + 2) * b.program().nodes.len;
    var values = expr.PointValues(2).init(a, args, &work);
    defer values.deinit();
    var bounds = expr.Bounds(2).init(a, args, &work);
    defer bounds.deinit();
    const Range = expr.Bounds(2).Input;
    for ([_]Range{ .{ .lo = -1, .hi = 2 }, .point(1.5) }) |dx| {
        for ([_]Range{ .{ .lo = -2, .hi = 3 }, .point(1) }) |dy| {
            try bounds.start(.{ dx, dy });
            const roots = [_]expr.Id{ f, g, h };
            var results: [roots.len]expr.Bounds(2).Value = undefined;
            for (roots, &results) |id, *result| result.* = try bounds.evaluate(.{ .ref = id });
            try t.expect(!bounds.estimated);
            _ = try bounds.evaluate(.{ .ref = sine });
            try t.expectEqual(dy.lo != dy.hi, bounds.estimated);
            for (0..17) |i| for (0..17) |j| {
                const s = @as(f64, @floatFromInt(i)) / 16;
                const r = @as(f64, @floatFromInt(j)) / 16;
                const xx = dx.lo + s * (dx.hi - dx.lo);
                const yy = dy.lo + r * (dy.hi - dy.lo);
                try values.start(.{ xx, yy });
                const p = xx * yy * xx - yy;
                const q = @sqrt(p + 16);
                for (roots, &results, [_]f64{ p, q, @min(p, q) }) |id, *result, expected| {
                    const z = try values.evaluate(.{ .ref = id });
                    try t.expectEqual(expected, z);
                    try t.expect(result.range.lo <= z and z <= result.range.hi);
                    const fitted = result.poly.net.evaluate(f128, .{ s, r });
                    try t.expect(@abs(fitted - z) <= result.poly.uncertainty);
                }
            };
        }
    }
}

test "independent symbols are not equal factors even with identical ranges" {
    const t = std.testing;
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    const nx: expr.Operand = .{ .ref = try b.unary(a, .negate, x) };
    const square = try b.binary(a, .multiply, nx, .{ .ref = try b.unary(a, .negate, x) });
    const product = try b.binary(a, .multiply, nx, .{ .ref = try b.unary(a, .negate, y) });
    const pole = try b.binary(a, .divide, nx, .{ .ref = y });
    var work: usize = 32;
    var pass = expr.Bounds(2).init(a, try b.program().bind(2, .{ x, y }), &work);
    defer pass.deinit();
    try pass.start(@splat(.{ .lo = -1, .hi = 1 }));
    try t.expectEqual(0, (try pass.evaluate(.{ .ref = square })).range.lo);
    try t.expectEqual(-1, (try pass.evaluate(.{ .ref = product })).range.lo);
    try t.expectError(error.Subdivide, pass.evaluate(.{ .ref = pole }));
}

test "cache collisions, depth and work limits apply to both numeric representations" {
    const t = std.testing;
    const a = t.allocator;
    inline for (.{ expr.PointValues(1), expr.Bounds(1) }) |Pass| {
        var b: expr.Builder = .{};
        defer b.deinit(a);
        const x = try b.symbol(a, .scalar);
        const cache: @FieldType(Pass, "cache") = .{};
        for (1..cache.ids.len) |_| _ = try b.symbol(a, .scalar);
        const negated = try b.unary(a, .negate, x);
        var deep = negated;
        for (1..65) |_| deep = try b.unary(a, .negate, deep);
        const args = try b.program().bind(1, .{x});
        var work: usize = 4;
        var pass = Pass.init(a, args, &work);
        defer pass.deinit();
        const input: [1]Pass.Input = if (Pass.Value == f64) .{2} else .{.point(2)};
        try pass.start(input);
        try t.expectError(error.ExpressionLimit, pass.evaluate(.{ .ref = deep }));
        _ = try pass.evaluate(.{ .ref = negated });
        work = 0;
        _ = try pass.evaluate(.{ .ref = x });
        _ = try pass.evaluate(.{ .ref = negated });
        try pass.start(input);
        try t.expectError(error.ExpressionLimit, pass.evaluate(.{ .ref = negated }));
        var failing = Pass.init(t.failing_allocator, args, &work);
        defer failing.deinit();
        work = 2;
        try failing.start(input);
        try t.expectError(error.OutOfMemory, failing.evaluate(.{ .ref = negated }));
    }
}
