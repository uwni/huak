//! One-dimensional composites and exactness diagnostics.
const std = @import("std");
const testing = std.testing;
const DisplayList = @import("../../DisplayList.zig");
const style = @import("../../style.zig");
const Gradient = style.Gradient;
const transparency = @import("../../transparency.zig");
const fixtures = @import("testing.zig");
const a = testing.allocator;
const veil = [_]style.Color{ .{ .r = 1, .a = 0.5 }, .{ .g = 1, .a = 0.5 } };

fn check(gradients: []const Gradient, stops: ?[]const f64, warning: bool) !void {
    _ = try checked(gradients, stops, warning);
}

fn checked(gradients: []const Gradient, stops: ?[]const f64, warning: bool) !transparency.Approximations {
    var path = try fixtures.rectangle(a, -10, -10, 30, 30);
    defer path.deinit();
    var source = DisplayList.init(a);
    defer source.deinit();
    for (gradients) |*grad| try source.addPath(path, .{ .fill = .{ .gradient = grad } }, .{});
    var report: transparency.Approximations = .{};
    var flat = try transparency.flatten(a, &source, .{ .approximations = &report }, null);
    defer flat.deinit();
    try fixtures.expectOpaque(&flat);
    try testing.expectEqual(warning, report.gradient);
    try fixtures.expectSameColors(&source, &flat, .white, .{ .min = .{ .x = -10, .y = -10 }, .max = .{ .x = 20, .y = 20 } }, 12);
    if (stops) |expected| {
        for (flat.commands.items) |cmd| {
            if (cmd != .path) continue;
            const grad = cmd.path.style.gradientFor(.fill) orelse continue;
            const ramp = transparency.rampOf(grad).?;
            if (std.mem.eql(f64, expected, ramp.offsets)) return report;
        }
        return error.MissingStops;
    }
    return report;
}

test "oblique parallel ramps project to a common axis even across a reversed hard stop" {
    // Projecting (5,-5)..(15,5) onto y=x gives (0,0)..(10,10).
    const lower: Gradient = .{ .linear = .{
        .start = .{ .x = 5, .y = -5 },
        .end = .{ .x = 15, .y = 5 },
        .offsets = &.{ 0, 0.5, 0.5, 1 },
        .colors = &.{ .black, .white, .black, .white },
    } };
    var top: Gradient = .{ .linear = .{ .start = .{ .x = 15, .y = 15 }, .end = .{ .x = -5, .y = -5 }, .colors = &veil } };
    try check(&.{ lower, top }, &.{ 0, 0.25, 0.5, 0.5, 0.75, 1 }, false);
    top.linear.start.x = std.math.nextAfter(f64, 15, 16);
    try testing.expectError(error.OverlappingVaryingPaints, check(&.{ lower, top }, null, false));
}

test "concentric radii preserve implicit and repeated stops and extend the smaller disc" {
    const bottom: Gradient = .{ .radial = .{ .start = .zero, .end = .{ .x = -6, .y = 8 }, .colors = &.{ .black, .white, .black } } };
    var top: Gradient = .{ .radial = .{
        .start = .zero,
        .end = .{ .x = 5, .y = 0 },
        .colors = &.{ veil[0], veil[1], veil[0], veil[1] },
        .offsets = &.{ 0, 0.5, 0.5, 1 },
    } };
    try check(&.{ bottom, top }, &.{ 0, 0.25, 0.25, 0.5, 1 }, false);
    top.radial.start.x = 0.001;
    try testing.expectError(error.OverlappingVaryingPaints, check(&.{ bottom, top }, null, false));
}

test "a spatially constant ramp does not constrain another ramp's geometry" {
    const lower: Gradient = .{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &.{ .black, .white } } };
    const top: Gradient = .{ .radial = .{ .start = .zero, .end = .{ .x = 0, .y = 3 }, .colors = &.{ veil[0], veil[0] } } };
    try check(&.{ lower, top }, &.{ 0, 1 }, false);
}

test "exact cancellation of quadratic and cubic terms survives several layers and merged intervals" {
    const bottom: Gradient = .{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &.{ .black, .white } } };
    const middle: Gradient = .{ .linear = .{
        .start = .zero,
        .end = bottom.linear.end,
        .colors = &.{ .{ .a = 0.1 }, .{ .r = 0.375, .g = 0.375, .b = 0.375, .a = 0.8 }, .{ .r = 1, .g = 1, .b = 1, .a = 0.3 } },
        .offsets = &.{ 0, 0.375, 1 },
    } };
    const top: Gradient = .{ .linear = .{
        .start = .zero,
        .end = bottom.linear.end,
        .colors = &.{ .{ .a = 0.25 }, .{ .r = 1, .g = 1, .b = 1, .a = 0.75 } },
    } };
    try check(&.{ bottom, top }, &.{ 0, 1 }, false);
    try check(&.{ bottom, middle, top }, &.{ 0, 0.375, 1 }, false);
}

test "equal slopes cancel despite different colors, a one-ulp difference or underflow still warns" {
    const bottom: Gradient = .{ .linear = .{
        .start = .zero,
        .end = .{ .x = 10, .y = 0 },
        .colors = &.{ .black, .{ .b = 0.5 } },
    } };
    for ([_]f64{ 0.75, std.math.nextAfter(f64, 0.75, 1) }) |blue| {
        const colors = [_]style.Color{ .{ .b = 0.25, .a = 0.25 }, .{ .b = blue, .a = 0.75 } };
        const top: Gradient = .{ .linear = .{ .start = .zero, .end = bottom.linear.end, .colors = &colors } };
        try check(&.{ bottom, top }, &.{ 0, 1 }, blue != 0.75);
    }
    const tiny = std.math.floatTrueMin(f64);
    const ink: Gradient = .{ .linear = .{ .start = .zero, .end = bottom.linear.end, .colors = &.{ .{ .a = 0 }, .{ .r = tiny, .a = 0.5 } } } };
    try check(&.{ink}, &.{ 0, 1 }, true);
}

test "linearity uses source widths before projecting thirds to binary64" {
    const bottom: Gradient = .{ .linear = .{ .start = .zero, .end = .{ .x = 12, .y = 0 }, .colors = &.{ .black, .{ .r = 1 } } } };
    for ([_]f64{ 10, 8 }, [_]f64{ 0.5, 1.0 / 3.0 }, [_]bool{ false, true }) |end, red, warning| {
        const colors = [_]style.Color{ .{ .a = 0.25 }, .{ .r = red, .a = 0.75 } };
        const top: Gradient = .{ .linear = .{ .start = .{ .x = 4, .y = 0 }, .end = .{ .x = end, .y = 0 }, .colors = &colors } };
        try check(&.{ bottom, top }, null, warning);
    }
}

test "exact parallelism includes nonrepresentable differences" {
    const first: Gradient = .{ .linear = .{ .start = .{ .x = 0.1, .y = 0.1 }, .end = .{ .x = 12, .y = 12 }, .colors = &.{ .black, .white } } };
    const second: Gradient = .{ .linear = .{ .start = .zero, .end = first.linear.end, .colors = &veil } };
    try check(&.{ first, second }, null, false);
}

test "gradients use the output path frame under translation, shear and scaled radii" {
    const g = @import("../../geometry.zig");
    var path = try fixtures.rectangle(a, -12, -12, 24, 24);
    defer path.deinit();
    for ([_]g.Transform{ .translation(2, 0), .{ .c = 1 }, .scaling(2, 2) }, 0..) |t, i| {
        var source = DisplayList.init(a);
        defer source.deinit();
        const lower: Gradient = if (i == 2) .{ .radial = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &.{ .black, .white } } } else .{ .linear = .{ .start = .zero, .end = if (i == 1) .{ .x = 5, .y = -5 } else .{ .x = 10, .y = 0 }, .colors = &.{ .black, .white } } };
        const top: Gradient = if (i == 2) .{ .radial = .{ .start = .zero, .end = .{ .x = 3, .y = 0 }, .colors = &veil } } else .{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &veil } };
        try source.fill(path, .{ .gradient = &lower }, .{});
        try source.fill(path, .{ .gradient = &top }, t);
        var notes: transparency.Approximations = .{};
        var flat = try transparency.flatten(a, &source, .{ .approximations = &notes }, null);
        defer flat.deinit();
        try testing.expect(!notes.gradient);
        try fixtures.expectSameColors(&source, &flat, .white, .{ .min = .{ .x = -10, .y = -10 }, .max = .{ .x = 10, .y = 10 } }, 10);
    }
}

test "coverage excludes a constant extension and invisible nonlinear spans" {
    const lower: Gradient = .{ .linear = .{ .start = .zero, .end = .{ .x = 12, .y = 0 }, .colors = &.{ .black, .white } } };
    const upper: Gradient = .{ .linear = .{ .start = .{ .x = 0, .y = 25 }, .end = .{ .x = 0, .y = 50 }, .colors = &.{ .{ .a = 0.25 }, .{ .r = 1, .a = 0.75 } } } };
    try check(&.{ lower, upper }, null, false);
    const partial: Gradient = .{ .linear = .{ .start = .zero, .end = .{ .x = 40, .y = 0 }, .colors = &.{ veil[0], veil[1], .{ .b = 1, .a = 0.25 } } } };
    try check(&.{partial}, null, false);
    const ring: Gradient = .{ .radial = .{ .start = .zero, .end = .{ .x = 60, .y = 0 }, .colors = partial.linear.colors } };
    try check(&.{ring}, null, false);
}

test "a rank one field is one diagonal ramp, independent RGB directions use one tensor patch" {
    const bottom: Gradient = .{ .linear = .{ .start = .{ .x = -10, .y = 0 }, .end = .{ .x = 20, .y = 0 }, .colors = &.{ .black, .{ .r = 1 } } } };
    const top: Gradient = .{ .linear = .{ .start = .{ .x = 0, .y = -10 }, .end = .{ .x = 0, .y = 20 }, .colors = &.{ .{ .a = 0.5 }, .{ .r = 1, .a = 0.5 } } } };
    try check(&.{ bottom, top }, null, false);
    var independent = top;
    independent.linear.colors = &.{ .{ .a = 0.5 }, .{ .g = 1, .a = 0.5 } };
    try check(&.{ bottom, independent }, null, false);
}

test "deep constant opacity stacks stay affine and nonlinear stacks keep the warning" {
    var stack: [12]Gradient = undefined;
    stack[0] = .{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &.{ .black, .white } } };
    for (stack[1..]) |*grad| grad.* = .{ .linear = .{ .start = .zero, .end = stack[0].linear.end, .colors = &veil } };
    try check(&stack, &.{ 0, 1 }, false);
    for (stack[1..]) |*grad| grad.linear.colors = &.{ .{ .r = 1, .a = 0.25 }, .{ .b = 1, .a = 0.75 } };
    try check(&stack, null, true);
}

test "mesh products in independent parameters are bilinear, same-parameter squares are not" {
    var path = try fixtures.rectangle(a, 0, 0, 12, 12);
    defer path.deinit();
    const nets = [_][16]@import("../../geometry.zig").Point{fixtures.plane(.zero, 12, 12)};
    var u: [16]f64 = undefined;
    var v: [16]f64 = undefined;
    for (0..16) |i| {
        u[i] = @as(f64, @floatFromInt(i / 4)) / 4;
        v[i] = @as(f64, @floatFromInt(i % 4)) / 4;
    }
    for ([_]usize{ 1, 6 }) |count| for ([_]bool{ false, true }) |square| {
        const under: Gradient = .{ .patches = .{ .points = &nets, .values = &.{u}, .stops = .{ .levels = &.{ 0, 1 }, .colors = &.{ .black, .white } }, .tolerance = 0.001 } };
        const top: Gradient = .{ .patches = .{ .points = &nets, .values = &.{if (square) u else v}, .stops = .{ .levels = &.{ 0, 1 }, .colors = &.{ .{ .a = 0.25 }, .{ .a = 0.75 } } }, .tolerance = 0.001 } };
        var source = DisplayList.init(a);
        defer source.deinit();
        try source.fill(path, .{ .gradient = &under }, .{});
        for (0..count) |_| try source.fill(path, .{ .gradient = &top }, .{});
        var report: transparency.Approximations = .{};
        var flat = try transparency.flatten(a, &source, .{ .approximations = &report }, null);
        defer flat.deinit();
        try testing.expectEqual(square or count > 1, report.mesh);
        try fixtures.expectOpaque(&flat);
        try fixtures.expectSameColors(&source, &flat, .white, .{ .min = .zero, .max = .{ .x = 12, .y = 12 } }, 7);
    };
}

test "an exact third and its rounded neighbors retain the open span" {
    const lower: Gradient = .{ .linear = .{ .start = .zero, .end = .{ .x = 4, .y = 0 }, .colors = &.{ .black, .{ .r = 1 } } } };
    const t: f64 = 1.0 / 3.0;
    for ([_]f64{ std.math.nextAfter(f64, t, 0), t, std.math.nextAfter(f64, t, 1) }, [_]bool{ true, true, false }) |edge, warning| {
        const upper: Gradient = .{ .linear = .{ .start = .zero, .end = .{ .x = 12, .y = 0 }, .colors = &.{ .{ .a = 0 }, .{ .a = 0 }, .{ .a = 0.5 } }, .offsets = &.{ 0, edge, 1 } } };
        const report = try checked(&.{ lower, upper }, null, warning);
        try testing.expectEqual(edge == t, report.stop_precision);
    }
}

test "a redundant stop preserves a bilinear product, a one-ulp kink or interior change does not" {
    var path = try fixtures.rectangle(a, 0, 0, 24, 12);
    defer path.deinit();
    const nets = [_][16]@import("../../geometry.zig").Point{ fixtures.plane(.zero, 12, 12), fixtures.plane(.{ .x = 12, .y = 0 }, 12, 12) };
    const u = fixtures.bilinearField(.{ 0, 0, 0.75, 0.75 });
    const v = fixtures.bilinearField(.{ 0, 0.75, 0.75, 0 });
    for (0..3) |variant| {
        var inputs = [2][16]f64{ u, u };
        if (variant == 2) inputs[1][5] = std.math.nextAfter(f64, inputs[1][5], 1);
        const red = if (variant == 1) std.math.nextAfter(f64, 0.5, 1) else 0.5;
        const under: Gradient = .{ .patches = .{ .points = &nets, .values = &inputs, .stops = .{ .levels = &.{ 0, 0.5, 1 }, .colors = &.{ .black, .{ .r = red }, .{ .r = 1 } } }, .tolerance = 0.001 } };
        const top: Gradient = .{ .patches = .{ .points = &nets, .values = &.{ v, v }, .stops = .{ .levels = &.{ 0, 1 }, .colors = &.{ .{ .a = 0.25 }, .{ .a = 0.75 } } }, .tolerance = 0.001 } };
        var source = DisplayList.init(a);
        defer source.deinit();
        try source.fill(path, .{ .gradient = &under }, .{});
        try source.fill(path, .{ .gradient = &top }, .{});
        var report: transparency.Approximations = .{};
        var flat = try transparency.flatten(a, &source, .{ .approximations = &report }, null);
        defer flat.deinit();
        try testing.expectEqual(variant != 0, report.mesh);
        try fixtures.expectSameColors(&source, &flat, .white, .{ .min = .zero, .max = .{ .x = 24, .y = 12 } }, 7);
    }
}

test "visible prefix and disjoint patches keep field rows aligned" {
    const g = @import("../../geometry.zig");
    const mesh = @import("../../color_patches.zig");
    const visible = @import("../../transparency/meshes.zig").showingPatches;
    const nets = [_][16]g.Point{
        fixtures.plane(.zero, 1, 1), fixtures.plane(.{ .x = 10, .y = 0 }, 1, 1), fixtures.plane(.{ .x = 4, .y = 0 }, 1, 1),
    };
    const fields = [_][16]f64{ @splat(0), @splat(0.5), @splat(1) };
    var memory = std.heap.ArenaAllocator.init(a);
    defer memory.deinit();
    const context = .{ .arena = memory.allocator(), .gpa = a, .options = transparency.Options{} };
    for ([_]f64{ 2, 6, 12 }, 1..) |width, n| {
        var paints = [_]mesh.Coloring{.{ .field = .{ .values = &fields, .stops = .{ .levels = &.{ 0, 1 }, .colors = &.{ .black, .white } } } }};
        const shown = (try visible(context, &nets, &paints, .{ .cover = .{ .min = .zero, .max = .{ .x = width, .y = 1 } } }, false)).?;
        try testing.expectEqual(n, shown.len);
        for (shown, paints[0].field.values, 0..) |net, values, k| {
            const index = if (n == 2 and k == 1) 2 else k;
            try testing.expectEqual(nets[index], net);
            try testing.expectEqual(fields[index], values);
        }
    }
}
