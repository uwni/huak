const std = @import("std");
const t = std.testing;
const expr = @import("../../drawing/expr.zig");
const style = @import("../../drawing/style.zig");
const Color = style.Color;
const Scale = style.Gradient.Scale;
const Graph = @import("color_graph.zig").ColorGraph;
const Node = Graph(1).Node;
const Range = expr.Bounds(1).Input;
const unit: Range = .{ .lo = 0, .hi = 1 };
const red: Color = .{ .r = 1 };
const blue: Color = .{ .b = 1 };
const step: Scale = .{
    .colors = &.{ red, red, .{ .g = 1 }, blue, blue },
    .positions = &.{ 0, 0.25, 0.25, 0.25, 1 },
};

fn enclosed(comptime dim: usize, channels: *const Color.Bounds(dim).Channels, point: [dim]f128, actual: Color) !void {
    for (channels, actual.values()) |*v, x| {
        try t.expect(v.range.lo <= x and x <= v.range.hi);
        const fitted = v.poly.net.evaluate(f128, point);
        try t.expect(@abs(fitted - x) <= v.poly.uncertainty);
    }
}

fn square(b: *expr.Builder, x: expr.Id) !expr.Id {
    const twice = try b.binary(t.allocator, .multiply, .{ .integer = 2 }, .{ .ref = x });
    const offset = try b.binary(t.allocator, .subtract, .{ .ref = twice }, .{ .integer = 1 });
    return b.binary(t.allocator, .multiply, .{ .ref = offset }, .{ .ref = offset });
}

test "color graph circle, folded section and exact repeated stop" {
    var b: expr.Builder = .{};
    defer b.deinit(t.allocator);
    const y = try b.symbol(t.allocator, .scalar);
    const x = try b.symbol(t.allocator, .scalar);
    const xx = try square(&b, x);
    const q = try b.binary(t.allocator, .add, .{ .ref = xx }, .{ .ref = try square(&b, y) });
    const nodes = [_]Node{
        .{ .sample = .{ .stops = step, .space = .rgb, .coordinate = .{ .ref = xx } } },
        .{ .sample = .{ .stops = step, .space = .rgb, .coordinate = .{ .ref = q } } },
    };
    const line = try Graph(1).bind(b.program(), .{x}, &nodes);
    const field = try Graph(2).bind(b.program(), .{ x, y }, &nodes);
    var work: usize = 100000;
    var slice = Graph(1).Values.init(t.allocator, line, &work);
    defer slice.deinit();
    var points = Graph(2).Values.init(t.allocator, field, &work);
    defer points.deinit();
    var bounds = Graph(2).Bounds.init(t.allocator, field, &work);
    defer bounds.deinit();
    try bounds.start(.{ unit, unit });
    const channels = try bounds.evaluate(1);
    // The middle color in a run of three is never reached.
    try t.expectEqual(0, channels[1].range.hi);
    try t.expect(!channels[0].estimated);
    for (0..33) |i| {
        const u = @as(f64, @floatFromInt(i)) / 32;
        try slice.start(.{u});
        for (0..33) |j| {
            const v = @as(f64, @floatFromInt(j)) / 32;
            try points.start(.{ u, v });
            const actual = try points.evaluate(1);
            const dx = 2 * u - 1;
            const dy = 2 * v - 1;
            try t.expectEqual(if (dx * dx + dy * dy < 0.25) red else blue, actual);
            if (v == 0.5) try t.expectEqual(try slice.evaluate(0), actual);
            try enclosed(2, &channels, .{ u, v }, actual);
        }
    }
    // The lower half of the coordinate interval touches the jump only
    // at the final point. Both one-sided colors must still be enclosed.
    try bounds.start(.{ .{ .lo = 0.5, .hi = 0.75 }, .point(0.5) });
    const touching = try bounds.evaluate(1);
    try enclosed(2, &touching, .{ 0, 0 }, red);
    try enclosed(2, &touching, .{ 1, 0 }, blue);
    try bounds.start(.{ .point(0.75), .point(0.5) });
    try t.expectEqual(Range.point(1), (try bounds.evaluate(1))[2].range);
    try bounds.start(.{ .{ .lo = 0.75, .hi = 1 }, .point(0.5) });
    try t.expectEqual(0, (try bounds.evaluate(1))[0].range.hi);
}

test "color graph combines independent channels, shared children and a nonlinear palette coordinate" {
    var b: expr.Builder = .{};
    defer b.deinit(t.allocator);
    const x = try b.symbol(t.allocator, .scalar);
    const y = try b.symbol(t.allocator, .scalar);
    const u: expr.Operand = .{ .ref = x };
    const v: expr.Operand = .{ .ref = y };
    const xy = try b.binary(t.allocator, .multiply, u, v);
    const scale: Scale = .{ .colors = &.{ .{ .a = 0.25 }, red, blue, .white } };
    const nodes = [_]Node{
        .{ .channels = .{ .model = .rgb, .inputs = .{ u, v, .{ .integer = 0 }, v } } },
        .{ .sample = .{ .stops = scale, .space = .oklab, .coordinate = .{ .ref = xy } } },
        .{ .mix = .{ .a = 0, .b = 1, .weight = u, .space = .rgb } },
        .{ .mix = .{ .a = 2, .b = 0, .weight = v, .space = .oklab } },
    };
    const g = try Graph(2).bind(b.program(), .{ x, y }, &nodes);
    var work: usize = 100000;
    var points = Graph(2).Values.init(t.allocator, g, &work);
    defer points.deinit();
    var pass = Graph(2).Bounds.init(t.allocator, g, &work);
    defer pass.deinit();
    const boxes = [_][2]Range{
        .{ unit, unit },
        .{ .{ .lo = 0, .hi = 0.25 }, unit },
        .{ .{ .lo = 0.875, .hi = 1 }, .{ .lo = 0.875, .hi = 1 } },
        .{ .{ .lo = 0, .hi = 0.25 }, unit },
        .{ .{ .lo = 0.5, .hi = 1 }, .{ .lo = 0.5, .hi = 1 } },
    };
    for (boxes) |box| {
        try pass.start(box);
        const palette = try pass.evaluate(1);
        const mixed = try pass.evaluate(3);
        const after = work;
        _ = try pass.evaluate(2);
        try t.expectEqual(after, work);
        for (0..17) |i| for (0..17) |j| {
            const s = @as(f64, @floatFromInt(i)) / 16;
            const t0 = @as(f64, @floatFromInt(j)) / 16;
            const a = box[0].lo + (box[0].hi - box[0].lo) * s;
            const d = box[1].lo + (box[1].hi - box[1].lo) * t0;
            const base: Color = .{ .r = a, .g = d, .a = d };
            const sample = scale.sample(.{ .value = a * d }, .oklab);
            const result = try (try base.mix(sample, a, .rgb)).mix(base, d, .oklab);
            try points.start(.{ a, d });
            try t.expectEqual(result, try points.evaluate(3));
            try enclosed(2, &palette, .{ s, t0 }, sample);
            try enclosed(2, &mixed, .{ s, t0 }, result);
        };
    }
}

test "color graph carries the coordinate through collinear stops and constant extensions" {
    var b: expr.Builder = .{};
    defer b.deinit(t.allocator);
    const x = try b.symbol(t.allocator, .scalar);
    const y = try b.symbol(t.allocator, .scalar);
    const xy = try b.binary(t.allocator, .multiply, .{ .ref = x }, .{ .ref = y });
    const scale: Scale = .{ .colors = &.{ .black, .{ .r = 0.25 }, red }, .positions = &.{ 0, 0.25, 1 } };
    const nodes = [_]Node{
        .{ .sample = .{ .stops = scale, .space = .rgb, .coordinate = .{ .ref = x } } },
        .{ .sample = .{ .stops = scale, .space = .rgb, .coordinate = .{ .ref = xy } } },
    };
    var work: usize = 100;
    const line = try Graph(1).bind(b.program(), .{x}, &nodes);
    var pass = Graph(1).Bounds.init(t.failing_allocator, line, &work);
    defer pass.deinit();
    try pass.start(.{unit});
    const a = try pass.evaluate(0);
    try t.expect(a[0].deviation(.{ 0, 1 }, 1e-12) < 1e-12);
    try pass.start(.{.{ .lo = -1, .hi = 2 }});
    const extended = try pass.evaluate(0);
    for (0..49) |i| {
        const u = @as(f64, @floatFromInt(i)) / 48;
        try enclosed(1, &extended, .{u}, scale.sample(.{ .value = 3 * u - 1 }, .rgb));
    }
    const field = try Graph(2).bind(b.program(), .{ x, y }, &nodes);
    var box = Graph(2).Bounds.init(t.failing_allocator, field, &work);
    defer box.deinit();
    try box.start(.{ unit, unit });
    const c = try box.evaluate(1);
    try t.expect(c[0].deviation(.{ 0, 0, 1, 0 }, 1e-12) < 1e-12);
    try t.expect(!c[0].estimated);
}

test "color graph validates ownership, inputs, node order, palette and work" {
    var b: expr.Builder = .{};
    defer b.deinit(t.allocator);
    var other: expr.Builder = .{};
    defer other.deinit(t.allocator);
    const x = try b.symbol(t.allocator, .scalar);
    const y = try b.symbol(t.allocator, .scalar);
    const foreign = try other.symbol(t.allocator, .scalar);
    const G = Graph(2);
    const p = b.program();
    const lookup: Node = .{ .sample = .{ .stops = step, .space = .rgb, .coordinate = .{ .ref = x } } };
    try t.expectError(error.DuplicateVariable, G.bind(p, .{ x, x }, &.{lookup}));
    var bad = lookup;
    bad.sample.coordinate = .{ .ref = foreign };
    try t.expectError(error.ForeignExpression, G.bind(p, .{ x, y }, &.{bad}));
    bad = lookup;
    bad.sample.stops.positions = &.{ 0, 0, 1, 0, 1 };
    try t.expectError(error.InvalidStyle, G.bind(p, .{ x, y }, &.{bad}));
    var bld: G.Builder = .{};
    defer bld.nodes.deinit(t.allocator);
    try t.expectError(error.InvalidStyle, bld.append(t.failing_allocator, bad, 1));
    try t.expectEqual(0, bld.nodes.items.len);
    bad = lookup;
    bad.sample.coordinate = .{ .ref = foreign };
    _ = try bld.append(t.allocator, bad, 1);
    try t.expectError(error.ForeignExpression, bld.view(p, .{ x, y }));
    try t.expectError(error.InvalidColor, G.bind(p, .{ x, y }, &.{.{ .fixed = .{ .a = -1 } }}));
    const mix: Node = .{ .mix = .{ .a = 0, .b = 0, .weight = .{ .ref = x }, .space = .oklab } };
    try t.expectError(error.InvalidExpression, G.bind(p, .{ x, y }, &.{mix}));
    const g = try G.bind(p, .{ x, y }, &.{ lookup, mix });
    var work: usize = 3;
    var points = G.Values.init(t.failing_allocator, g, &work);
    defer points.deinit();
    try points.start(.{ 0, 0 });
    try t.expectError(error.InvalidExpression, points.evaluate(std.math.maxInt(u32)));
    try t.expectEqual(red, try points.evaluate(1));
    try t.expectEqual(0, work);
    try t.expectError(error.NonFinite, points.start(.{ 1, std.math.nan(f64) }));
    try t.expectEqual(red, try points.evaluate(0));
    try points.start(.{ 1, 0 });
    try t.expectError(error.ExpressionLimit, points.evaluate(1));

    var bounds = G.Bounds.init(t.failing_allocator, g, &work);
    defer bounds.deinit();
    work = 3;
    try bounds.start(.{ unit, unit });
    try t.expectError(error.ExpressionLimit, bounds.evaluate(0));
    work = 20;
    try bounds.start(.{ .point(1), unit });
    const value = try bounds.evaluate(0);
    work = 0;
    try t.expectError(error.InvalidDomain, bounds.start(.{ unit, .{ .lo = 1, .hi = 0 } }));
    try t.expectEqual(value[0].range, (try bounds.evaluate(0))[0].range);
}

test "color graph estimates are root local, eager domains survive zero weights" {
    var b: expr.Builder = .{};
    defer b.deinit(t.allocator);
    const x = try b.symbol(t.allocator, .scalar);
    const sin = try b.unary(t.allocator, .sin, x);
    const nodes = [_]Node{
        .{ .fixed = red },
        .{ .sample = .{ .stops = .{ .colors = &.{blue} }, .space = .rgb, .coordinate = .{ .ref = sin } } },
        .{ .mix = .{ .a = 0, .b = 1, .space = .rgb, .weight = .{ .integer = 0 } } },
        .{ .channels = .{ .model = .rgb, .inputs = .{ .{ .ref = x }, .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 1 } } } },
        .{ .mix = .{ .a = 0, .b = 3, .space = .rgb, .weight = .{ .integer = 0 } } },
    };
    const g = try Graph(1).bind(b.program(), .{x}, &nodes);
    var work: usize = 100;
    var pass = Graph(1).Bounds.init(t.allocator, g, &work);
    defer pass.deinit();
    try pass.start(.{unit});
    try t.expect((try pass.evaluate(1))[0].estimated);
    try t.expect((try pass.evaluate(2))[0].estimated);
    try t.expect(!(try pass.evaluate(0))[0].estimated);
    try pass.start(.{.{ .lo = -1, .hi = 1 }});
    try t.expectError(error.Subdivide, pass.evaluate(4));
    try pass.start(.{.point(-1)});
    try t.expectError(error.InvalidColor, pass.evaluate(4));
    var points = Graph(1).Values.init(t.allocator, g, &work);
    defer points.deinit();
    try points.start(.{-1});
    try t.expectError(error.InvalidColor, points.evaluate(4));
}

test "color graph normalizes very wide and subnormal spans before and after a cut" {
    var b: expr.Builder = .{};
    defer b.deinit(t.allocator);
    const x = try b.symbol(t.allocator, .scalar);
    const y = try b.symbol(t.allocator, .scalar);
    var work: usize = 10000;
    for ([_]f64{ std.math.floatMax(f64), 16 * std.math.floatTrueMin(f64) }) |m| {
        const nodes = [_]Node{
            .{ .sample = .{ .coordinate = .{ .ref = x }, .space = .rgb, .stops = .{ .colors = &.{ red, blue }, .positions = &.{ -m, m } } } },
            .{ .sample = .{ .coordinate = .{ .ref = x }, .space = .oklab, .stops = .{ .colors = &.{ red, .white, blue }, .positions = &.{ -m, 0, m } } } },
        };
        const g = try Graph(2).bind(b.program(), .{ x, y }, &nodes);
        var box = Graph(2).Bounds.init(t.allocator, g, &work);
        defer box.deinit();
        try box.start(.{ .{ .lo = -m, .hi = m }, unit });
        for (nodes, 0..) |n, index| {
            const channels = try box.evaluate(@intCast(index));
            for (0..33) |i| {
                const u = @as(f64, @floatFromInt(i)) / 32;
                const actual = n.sample.stops.sample(.{ .value = m * (2 * u - 1) }, n.sample.space);
                try enclosed(2, &channels, .{ u, 0.5 }, actual);
            }
        }
    }
}

test "color graph updates inline and spilled OKLab pairs without evicting other roots" {
    var b: expr.Builder = .{};
    defer b.deinit(t.allocator);
    const x = try b.symbol(t.allocator, .scalar);
    const scale: Scale = .{ .colors = &.{ red, .black, blue } };
    const nodes: [16]Node = @splat(.{ .sample = .{ .coordinate = .{ .ref = x }, .stops = scale, .space = .oklab } });
    const g = try Graph(1).bind(b.program(), .{x}, &nodes);
    var work: usize = 1000;
    var pass = Graph(1).Bounds.init(t.allocator, g, &work);
    defer pass.deinit();
    for ([_]f64{ 0, 0.75, 0 }) |lo| {
        try pass.start(.{.{ .lo = lo, .hi = lo + 0.25 }});
        const actual = scale.sample(.{ .value = lo + 0.125 }, .oklab);
        for (0..nodes.len) |i| {
            const value = try pass.evaluate(@intCast(i));
            try enclosed(1, &value, .{0.5}, actual);
        }
    }
}
