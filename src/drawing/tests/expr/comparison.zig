const std = @import("std");
const expr = @import("../../expr.zig");
const Range = @import("../../expr/range.zig").Range;
const t = std.testing;
const a = t.allocator;
const ops = std.enums.values(expr.Comparison);

fn number(value: f64) expr.Operand {
    return .{ .quantity = .{ .value = value } };
}

test "comparison decisions preserve truth and order independently on every pair of closed ranges" {
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    var roots: [ops.len]expr.Id = undefined;
    for (ops, &roots) |op, *root| root.* = try b.relate(a, op, .{ .ref = x }, .{ .ref = y });
    const axes = try b.program().bind(2, .{ y, x });
    var work: usize = 200000;
    var points = expr.PointValues(2).init(t.failing_allocator, axes, &work);
    defer points.deinit();
    var boxes = expr.Bounds(2).init(t.failing_allocator, axes, &work);
    defer boxes.deinit();

    // Include signed zeros and adjacent nonzero floats. On independent
    // axes, these endpoint samples witness every possible order.
    const tiny = std.math.floatTrueMin(f64);
    const samples = [_]f64{ -1, -tiny, -0.0, 0, tiny, 1 };
    for (0..samples.len) |i| for (i..samples.len) |j| {
        const u: Range = .{ .lo = samples[i], .hi = samples[j] };
        for (0..samples.len) |k| for (k..samples.len) |l| {
            const v: Range = .{ .lo = samples[k], .hi = samples[l] };
            try boxes.start(.{ v, u });
            for (ops, roots) |op, root| {
                const first = std.math.order(u.lo, v.lo);
                var order: ?std.math.Order = first;
                var truth: ?bool = op.matches(first);
                for (samples[i .. j + 1]) |s| for (samples[k .. l + 1]) |r| {
                    const cmp = std.math.order(s, r);
                    const value = op.matches(cmp);
                    if (cmp != first) order = null;
                    if (value != op.matches(first)) truth = null;
                    try points.start(.{ r, s });
                    try t.expectEqual(value, try points.compare(root));
                };
                const decision = u.compare(op, v);
                try t.expectEqual(truth != null, decision != null);
                if (decision) |d| {
                    try t.expectEqual(truth.?, d.truth);
                    try t.expectEqual(order, d.order);
                }
                try t.expectEqual(truth, try boxes.compare(root));
            }
        };
    };
}

test "comparison follows rounded operations at an equality plateau and agrees with solver cuts" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var solver: expr.Solver = .{ .arena = arena.allocator(), .scratch = a };
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const sum: expr.Operand = .{ .ref = try b.binary(a, .add, .{ .ref = x }, number(1)) };
    const half = 0x1p-53;
    const next = std.math.nextAfter(f64, half, 1);
    const inputs = [_]f64{ -0x1p-54, -0.0, half, next };
    for (ops) |op| {
        const root = try b.relate(a, op, sum, number(1));
        const p = b.program();
        const parts = try solver.solve(p, x, sum, op, number(1), .{ .low = inputs[0], .high = next });
        const axes = try p.bind(1, .{x});
        var work: usize = 40;
        var points = expr.PointValues(1).init(t.failing_allocator, axes, &work);
        defer points.deinit();
        var boxes = expr.Bounds(1).init(t.failing_allocator, axes, &work);
        defer boxes.deinit();
        try boxes.start(.{.{ .lo = inputs[0], .hi = half }});
        try t.expectEqual(op.matches(.eq), (try boxes.compare(root)).?);
        for (inputs) |v| {
            try points.start(.{v});
            try boxes.start(.{.{ .lo = v, .hi = v }});
            const expected = op.matches(std.math.order(v + 1, 1));
            try t.expectEqual(expected, try points.compare(root));
            try t.expectEqual(expected, (try boxes.compare(root)).?);
            var owners: usize = 0;
            for (parts) |part| if (part.domain.contains(v)) {
                try t.expectEqual(expected, part.result.truth);
                owners += 1;
            };
            try t.expectEqual(1, owners);
        }
    }
}

test "comparison uses correlated models on intervals and boxes without forgetting execution errors" {
    inline for (.{ 1, 2 }) |dim| {
        var b: expr.Builder = .{};
        defer b.deinit(a);
        const x: expr.Operand = .{ .ref = try b.symbol(a, .scalar) };
        const y: expr.Operand = if (dim == 2) .{ .ref = try b.symbol(a, .scalar) } else x;
        const f: expr.Operand = .{ .ref = try b.binary(a, .multiply, x, y) };
        const copy: expr.Operand = .{ .ref = try b.binary(a, .multiply, x, y) };
        const g: expr.Operand = .{ .ref = try b.binary(a, .add, f, number(0.25)) };
        const h: expr.Operand = .{ .ref = try b.binary(a, .add, f, number(0x1p-54)) };
        const same = try b.relate(a, .equal, f, copy);
        const uncertain = try b.relate(a, .less, f, h);
        const not_proven_equal = try b.relate(a, .equal, f, h);
        var roots: [ops.len]expr.Id = undefined;
        for (ops, &roots) |op, *root| root.* = try b.relate(a, op, f, g);
        const axes = try b.program().bind(dim, if (dim == 2) .{ x.ref, y.ref } else .{x.ref});
        var work: usize = 1024;
        var boxes = expr.Bounds(dim).init(a, axes, &work);
        defer boxes.deinit();
        try boxes.start(@splat(.{ .lo = 0, .hi = 1 }));
        const u = try boxes.evaluate(f);
        const v = try boxes.evaluate(g);
        try t.expect(u.range.hi > v.range.lo);
        try t.expect((try boxes.compare(same)).?);
        for (ops, roots) |op, root| try t.expectEqual(op.matches(.lt), (try boxes.compare(root)).?);
        // At zero the small increment survives. At one it rounds away.
        try t.expectEqual(null, try boxes.compare(uncertain));
        try t.expectEqual(null, try boxes.compare(not_proven_equal));
        var point = expr.PointValues(dim).init(a, axes, &work);
        defer point.deinit();
        for ([_]f64{ 0, 1 }) |s| {
            try point.start(@splat(s));
            try t.expectEqual(s == 0, try point.compare(uncertain));
            try t.expectEqual(s == 1, try point.compare(not_proven_equal));
        }
    }
}

test "comparison checks both operands and keeps estimates local to their dependents" {
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x: expr.Operand = .{ .ref = try b.symbol(a, .scalar) };
    const pole: expr.Operand = .{ .ref = try b.binary(a, .divide, number(1), x) };
    const invalid = try b.relate(a, .equal, pole, pole);
    const right = try b.relate(a, .greater, number(0), pole);
    const sine: expr.Operand = .{ .ref = try b.unary(a, .sin, x.ref) };
    const estimated = try b.relate(a, .less, sine, number(2));
    const low = try b.extremum(a, .min, number(-2), sine);
    const through_min = try b.relate(a, .less, .{ .ref = low }, number(0));
    const exact = try b.relate(a, .less, x, number(2));
    const axes = try b.program().bind(1, .{x.ref});
    var work: usize = 100;
    var point = expr.PointValues(1).init(a, axes, &work);
    defer point.deinit();
    var boxes = expr.Bounds(1).init(a, axes, &work);
    defer boxes.deinit();
    try point.start(.{0});
    try boxes.start(.{.{ .lo = -1, .hi = 1 }});
    for ([_]expr.Id{ invalid, right }) |id| {
        try t.expectError(error.DivisionByZero, point.compare(id));
        try t.expectError(error.Subdivide, boxes.compare(id));
    }
    try t.expect(try point.compare(estimated));
    try t.expectEqual(null, try boxes.compare(estimated));
    try t.expectEqual(null, try boxes.compare(through_min));
    try t.expect(boxes.estimated);
    try t.expect((try boxes.compare(exact)).?);
    try boxes.start(.{.point(1)});
    try t.expect((try boxes.compare(estimated)).?);
    try t.expect(!boxes.estimated);
}

test "comparison validates roots and thresholds, shares scalar caches and respects the work budget" {
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x: expr.Operand = .{ .ref = try b.symbol(a, .scalar) };
    const y: expr.Operand = .{ .ref = try b.symbol(a, .scalar) };
    const length: expr.Operand = .{ .ref = try b.symbol(a, .distance) };
    const dimensioned = try b.relate(a, .equal, length, length);
    const unbound = try b.relate(a, .equal, x, y);
    const inexact = try b.relate(a, .less, x, .{ .integer = 9007199254740993 });
    const exact = try b.relate(a, .less_equal, x, .{ .integer = 9007199254740992 });
    const axes = try b.program().bind(1, .{x.ref});
    inline for (.{ expr.PointValues(1), expr.Bounds(1) }) |Pass| {
        var work: usize = 10;
        var pass = Pass.init(t.failing_allocator, axes, &work);
        defer pass.deinit();
        const input: Pass.Input = if (Pass == expr.PointValues(1)) 0x1p53 else .point(0x1p53);
        try pass.start(.{input});
        try t.expectError(error.ExpectedRelation, pass.compare(x.ref));
        try t.expectError(error.ExpectedScalar, pass.evaluate(.{ .ref = exact }));
        try t.expectError(error.ForeignExpression, pass.compare(.{ .owner = 0, .index = exact.index }));
        try t.expectError(error.InvalidExpression, pass.compare(.{ .owner = exact.owner, .index = 999 }));
        try t.expectError(error.Unsupported, pass.compare(dimensioned));
        try t.expectError(error.Unsupported, pass.compare(unbound));
        try t.expectError(error.Unsupported, pass.compare(inexact));
        work = 0;
        _ = try pass.evaluate(x);
        _ = try pass.compare(exact);
        try pass.start(.{input});
        try t.expectError(error.ExpressionLimit, pass.compare(exact));
    }
}

test "comparison of finite operands does not require a representable difference" {
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x: expr.Operand = .{ .ref = try b.symbol(a, .scalar) };
    const y: expr.Operand = .{ .ref = try b.symbol(a, .scalar) };
    const root = try b.relate(a, .less, x, y);
    const axes = try b.program().bind(2, .{ x.ref, y.ref });
    var work: usize = 8;
    var points = expr.PointValues(2).init(t.failing_allocator, axes, &work);
    defer points.deinit();
    var boxes = expr.Bounds(2).init(t.failing_allocator, axes, &work);
    defer boxes.deinit();
    const maximum = std.math.floatMax(f64);
    try points.start(.{ -maximum, maximum });
    try t.expect(try points.compare(root));
    try boxes.start(.{ .{ .lo = -maximum, .hi = -1 }, .{ .lo = 1, .hi = maximum } });
    try t.expect((try boxes.compare(root)).?);
    // The optional model difference overflows but both operands are valid.
    try boxes.start(.{ .{ .lo = -maximum, .hi = 0 }, .{ .lo = -1, .hi = maximum } });
    try t.expectEqual(null, try boxes.compare(root));
}
