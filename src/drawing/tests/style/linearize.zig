const std = @import("std");
const t = std.testing;
const style = @import("../../style.zig");
const linear = @import("../../style/linearize.zig");
const Scale = style.Gradient.Scale;
const Color = style.Color;
const Interpolant = @import("../../style/color_bounds.zig").Interpolant;

test "color interpolant uses the original axes even for overflow, subnormals and a collapsed axis" {
    const large = std.math.floatMax(f64);
    const tiny = std.math.floatTrueMin(f64);
    const left: Color = .{ .r = 1 };
    const right: Color = .{ .r = tiny };
    const line: Interpolant(1) = .{
        .domain = .{ .lo = -large, .hi = large },
        .colors = .{ left, right },
    };
    try t.expectEqual(right, line.at(large));
    try t.expectEqual(@as(f64, 0.5), line.at(0).r);
    try t.expectEqual(@sizeOf([2]Color) + 2 * @sizeOf(f64), @sizeOf(Interpolant(1)));

    var patch: Interpolant(2) = .{
        .domain = .{ line.domain, .{ .lo = 0, .hi = 4 * tiny } },
        .colors = .{ .{ .a = 0 }, .{ .g = 1, .a = 0 }, .white, .{ .r = 1, .a = 0 } },
    };
    try t.expectEqualDeep(patch.colors, patch.restrict(patch.domain));
    const sub: Interpolant(2).Box = .{ .{ .lo = 0, .hi = large }, .{ .lo = tiny, .hi = 3 * tiny } };
    const c = patch.restrict(sub);
    try t.expectEqual(Color{ .r = 0.5, .g = 0.25, .b = 0.125, .a = 0.125 }, c[0]);
    try t.expectEqualDeep(patch.at(.{ large, tiny }), c[3]);
    patch.domain[0] = .point(3);
    try t.expectEqual(Color{ .g = 0.25, .a = 0 }, patch.at(.{ 3, tiny }));
    try t.expectEqualDeep(patch.restrict(patch.domain), [4]Color{ patch.colors[0], patch.colors[1], patch.colors[1], patch.colors[0] });
}

test "color interpolation rounding covers evaluation and restriction in original coordinates" {
    const Patch = Interpolant(2);
    const large = std.math.floatMax(f64);
    const tiny = std.math.floatTrueMin(f64);
    var patch: Patch = .{
        .domain = .{ .{ .lo = -large, .hi = large }, .{ .lo = -17 * tiny, .hi = 13 * tiny } },
        .colors = undefined,
    };
    const box: Patch.Box = .{ .{ .lo = -large / 3, .hi = large / 7 }, .{ .lo = -7 * tiny, .hi = 5 * tiny } };
    var rng = std.Random.DefaultPrng.init(7703);
    const random = rng.random();
    for (0..128) |_| {
        for (&patch.colors) |*c| c.* = .{
            .r = random.float(f64),
            .g = random.float(f64),
            .b = random.float(f64),
            .a = random.float(f64),
        };
        const restricted: Patch = .{ .domain = box, .colors = patch.restrict(box) };
        const p: Patch.Point = .{
            std.math.lerp(box[0].lo, box[0].hi, random.float(f64)),
            std.math.lerp(box[1].lo, box[1].hi, random.float(f64)),
        };
        var uv: [2]f128 = undefined;
        for (&uv, p, patch.domain) |*s, x, axis| {
            s.* = (@as(f128, x) - axis.lo) / (@as(f128, axis.hi) - axis.lo);
        }
        const u, const v = uv;
        const direct = patch.at(p);
        const sub = restricted.at(p);
        for (direct.values(), sub.values(), 0..) |actual, fitted, i| {
            var c: [4]f128 = undefined;
            for (&c, patch.colors) |*dest, color| dest.* = color.values()[i];
            const a = c[0] + u * (c[3] - c[0]);
            const b = c[1] + u * (c[2] - c[1]);
            const reference = a + v * (b - a);
            try t.expect(@abs(actual - reference) <= Patch.rounding / 2);
            try t.expect(@abs(fitted - reference) <= Patch.rounding);
        }
    }
}

fn verify(scale: Scale, domain: ?[2]f64, tolerance: f64) !void {
    var result = try linear.palette(t.allocator, scale, .oklab, domain, .{ .tolerance = tolerance });
    defer result.deinit(t.allocator);
    try result.scale.validate();
    try t.expect(!result.estimated);
    try t.expect(result.max_error <= tolerance);
    const lo, const hi = domain orelse [2]f64{ scale.position(0), scale.position(scale.colors.len - 1) };
    for (0..1025) |i| {
        const x = try (style.Gradient.Coordinate{ .value = @as(f64, @floatFromInt(i)) / 1024 }).remap(.{ 0, 1 }, .{ lo, hi });
        const error_at_point = scale.sample(x, .oklab).maxDiff(result.scale.sample(x, .rgb));
        try t.expect(error_at_point <= result.max_error);
    }
}

test "linearized palette preserves clipping thresholds, alpha, hard stops and original coordinates" {
    const palette: Scale = .{
        .colors = &.{ .{ .b = 1, .a = 0.25 }, .{ .g = 1 }, .{ .r = 1, .a = 0.5 }, .white, .black },
        .positions = &.{ -3, 0, 0, 1, 1 },
    };
    try verify(palette, null, Color.tolerance);
    try verify(palette, .{ -2, 0.75 }, 0.0001);
    try verify(palette, .{ 0, 1 }, 0.001);
    try verify(palette, .{ 0, 0 }, Color.tolerance);
    try verify(palette, .{ -5, -4 }, Color.tolerance);
    try verify(palette, .{ 1, 2 }, Color.tolerance);
    try verify(.{ .colors = &.{ .black, .white }, .positions = &.{ -1e308, 1e308 } }, null, Color.tolerance);
    var result = try linear.palette(t.allocator, palette, .oklab, null, .{});
    defer result.deinit(t.allocator);
    for ([_]f64{ 0, 1 }) |at| {
        try t.expectEqualDeep(palette.sides(.{ .value = at }, .oklab), result.scale.sides(.{ .value = at }, .rgb));
    }
}

test "linearized palette bounds saturated and near-neutral OKLab ramps" {
    var random = std.Random.DefaultPrng.init(112358);
    for (0..36) |i| {
        var pair: [2]Color = undefined;
        for (&pair) |*c| {
            const k = random.random().float(f64);
            c.* = if (i % 2 == 0)
                .{ .r = k, .g = k, .b = k }
            else
                .{ .r = k, .g = random.random().float(f64), .b = random.random().float(f64) };
        }
        try verify(.{ .colors = &pair }, null, Color.tolerance);
    }
}

fn allocation(allocator: std.mem.Allocator) !void {
    var result = try linear.palette(allocator, .{ .colors = &.{ .black, .white } }, .oklab, null, .{});
    defer result.deinit(allocator);
}

test "linearized palette borrows RGB, respects limits and releases partial output" {
    const palette: Scale = .{ .colors = &.{ .black, .white } };
    var result = try linear.palette(t.failing_allocator, palette, .rgb, null, .{ .max_work = 0 });
    defer result.deinit(t.failing_allocator);
    try t.expectEqual(palette.colors.ptr, result.scale.colors.ptr);
    try t.expectEqual(0, result.max_error);
    try t.expectError(error.InvalidTolerance, linear.palette(t.allocator, palette, .oklab, null, .{ .tolerance = 0 }));
    try t.expectError(error.PrecisionRange, linear.palette(t.allocator, .{
        .colors = palette.colors,
        .positions = &.{ 1, std.math.nextAfter(f64, 1, 2) },
    }, .oklab, null, .{}));
    try t.checkAllAllocationFailures(t.allocator, allocation, .{});
}
