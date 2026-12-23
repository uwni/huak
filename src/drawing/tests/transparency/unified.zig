//! Regression pairs for the choice of exact output representation.
const std = @import("std");
const testing = std.testing;
const a = testing.allocator;
const t = @import("../../transparency.zig");
const fixture = @import("testing.zig");
const DisplayList = @import("../../DisplayList.zig");
const Path = @import("../../path/Path.zig");
const Point = @import("../../geometry.zig").Point;
const Gradient = DisplayList.Gradient;
const Color = DisplayList.Color;
const x: Point = .{ .x = 96, .y = 0 };
const y: Point = .{ .x = 0, .y = 96 };
const end: Point = .{ .x = 96, .y = 96 };
const vertical: Gradient = .{ .linear = .{ .start = .zero, .end = y, .colors = &.{ .{ .a = 0.5 }, .{ .b = 1, .a = 0.5 } } } };

fn check(path: Path, inputs: []const Gradient, tag: std.meta.Tag(Gradient)) !void {
    var src = DisplayList.init(a);
    defer src.deinit();
    for (inputs) |*grad| try src.fill(path, .{ .gradient = grad }, .{});
    var report: t.Approximations = .{};
    var result = try t.flatten(a, &src, .{ .approximations = &report }, null);
    defer result.deinit();
    try testing.expectEqualDeep(t.Approximations{}, report);
    try fixture.expectOpaque(&result);
    var last: ?*const Gradient = null;
    for (result.commands.items) |command| if (command == .path) {
        last = command.path.style.gradientFor(.fill);
    };
    const grad = last orelse return error.NoGradient;
    try testing.expectEqual(tag, std.meta.activeTag(grad.*));
    if (tag == .color_patches) try testing.expectEqual(1, grad.color_patches.points.len);
    try fixture.expectSameColors(&src, &result, .white, .{ .min = .zero, .max = end }, 8);
}

test "affine rank two and a genuine product share one exact rectangle" {
    var path = try Path.rectangle(a, .zero, 96, 96);
    defer path.deinit();
    const red: Gradient = .{ .linear = .{ .start = .zero, .end = x, .colors = &.{ .black, .{ .r = 1 } } } };
    try check(path, &.{ red, vertical }, .color_patches);
    var top = vertical;
    top.linear.colors = &.{ .{ .b = 1, .a = 0 }, .{ .b = 1 } };
    try check(path, &.{ red, top }, .color_patches);
    // A y^2 term cannot be inferred from the four corners.
    top.linear.colors = &.{ .{ .a = 0 }, .{ .b = 1 } };
    try testing.expectError(error.OverlappingVaryingPaints, check(path, &.{ red, top }, .color_patches));
}

test "constant subtrees remove kinked and radial parameters but a one-ulp difference survives" {
    var path = try Path.rectangle(a, .zero, 96, 96);
    defer path.deinit();
    for ([_]bool{ false, true }) |radial| {
        const r: Gradient.Ramp = .{ .start = .zero, .end = x, .colors = &.{ .black, .white, .black } };
        const under: Gradient = if (radial) .{ .radial = r } else .{ .linear = r };
        for ([_]f64{ 0.5, std.math.nextAfter(f64, 0.5, 1) }) |alpha| {
            var inv = r;
            const colors = [_]Color{ .{ .r = 1, .g = 1, .b = 1, .a = alpha }, .{ .a = alpha }, .{ .r = 1, .g = 1, .b = 1, .a = alpha } };
            inv.colors = &colors;
            const middle: Gradient = if (radial) .{ .radial = inv } else .{ .linear = inv };
            const run = check(path, &.{ under, middle, vertical }, .linear);
            if (alpha == 0.5) try run else try testing.expectError(error.OverlappingVaryingPaints, run);
        }
    }
}

test "hard stops on a uniform subtree impose no direction, an uncancelled jump still does" {
    var path = try Path.rectangle(a, .zero, 96, 96);
    defer path.deinit();
    const offsets = &[_]f64{ 0, 0.5, 0.5, 1 };
    const ink = Color{ .a = 0.5 };
    const light = Color{ .r = 1, .g = 1, .b = 1, .a = 0.5 };
    const under: Gradient = .{ .linear = .{ .start = .zero, .end = x, .offsets = offsets, .colors = &.{ .black, .black, .white, .white } } };
    const middle: Gradient = .{ .linear = .{ .start = .zero, .end = x, .offsets = offsets, .colors = &.{ light, light, ink, ink } } };
    const top: Gradient = .{ .linear = .{ .start = x, .end = .zero, .offsets = &.{ 0, 0.25, 0.25, 1 }, .colors = &.{ ink, ink, light, light } } };
    try check(path, &.{ under, middle, top }, .linear);
    try testing.expectError(error.OverlappingVaryingPaints, check(path, &.{ under, top }, .linear));
}

test "shared scalar patch and fan keep their field with independently placed stops" {
    var path = try Path.rectangle(a, .zero, 96, 96);
    defer path.deinit();
    const net = fixture.plane(.zero, 96, 96);
    const value = [_]f64{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1 };
    const first: Gradient.Stops = .{ .levels = &.{ 0, 0.25, 1 }, .colors = &.{ .black, .{ .r = 1 }, .white } };
    const other: Gradient.Stops = .{ .levels = &.{ -1, 0.5, 2 }, .colors = &.{ .{ .a = 0.5 }, .{ .b = 1, .a = 0.5 }, .{ .g = 1, .a = 0.5 } } };
    const patch: Gradient = .{ .patches = .{ .points = &.{net}, .values = &.{value}, .stops = first, .tolerance = 0.001 } };
    const fan: Gradient = .{ .fan = .{ .center = .zero, .points = &.{ x, end, y }, .values = &.{ 0, 0.5, 1 }, .stops = first, .tolerance = 0.001 } };
    var tint = patch;
    tint.patches.stops = other;
    try check(path, &.{ patch, tint }, .patches);
    tint = fan;
    tint.fan.stops = other;
    try check(path, &.{ fan, tint }, .fan);
}

test "a triangle excludes the nonlinear span inside its bounding box" {
    var path = Path.init(a);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(x);
    try path.lineTo(y);
    try path.close();
    const ink: Gradient = .{ .linear = .{ .start = .zero, .end = end, .colors = &.{ .{ .a = 0.5 }, .{ .r = 1, .a = 0.5 }, .black } } };
    try check(path, &.{ink}, .linear);
}

test "nested uniform grids use the finest knots and non-nested grids retain the union" {
    var path = try Path.rectangle(a, .zero, 96, 96);
    defer path.deinit();
    const base: Gradient = .{ .linear = .{ .start = .zero, .end = x, .colors = &.{ .black, .white, .black } } };
    const ink = Color{ .a = 0.5 };
    const red = Color{ .r = 1, .a = 0.5 };
    const colors = [_]Color{ ink, red, ink, red, ink };
    for ([_]usize{ 5, 4 }) |n| {
        const veil: Gradient = .{ .linear = .{ .start = .zero, .end = x, .colors = colors[0..n] } };
        try check(path, &.{ base, veil }, .linear);
    }
}

test "translucent ColorField flattens solid and varying-alpha patch pieces accurately" {
    var left = try Path.rectangle(a, .zero, 48, 96);
    defer left.deinit();
    var right = try Path.rectangle(a, .{ .x = 48, .y = 0 }, 48, 96);
    defer right.deinit();
    var box = try Path.rectangle(a, .zero, 96, 96);
    defer box.deinit();

    var clips: @import("../../path/Segments.zig") = .empty;
    defer clips.deinit(a);
    try clips.appendView(a, left.segments.view());
    const right_start: u32 = @intCast(clips.len);
    try clips.appendView(a, right.segments.view());

    const net = fixture.plane(.{ .x = 48, .y = 0 }, 48, 96);
    const cols = [4]Color{
        .{ .r = 0, .g = 0.2, .b = 1, .a = 0.25 },
        .{ .r = 0, .g = 0.8, .b = 1, .a = 0.75 },
        .{ .r = 0.4, .g = 0.8, .b = 0.6, .a = 1 },
        .{ .r = 0.4, .g = 0.2, .b = 0.6, .a = 0.5 },
    };
    const pieces = [_]Gradient.ColorField.Piece{
        .{ .clip_start = 0, .clip_len = right_start, .fill = .{ .solid = .{ .r = 1, .g = 0, .b = 0, .a = 0.5 } } },
        .{ .clip_start = right_start, .clip_len = @intCast(clips.len - right_start), .fill = .{ .patches = .{ .start = 0, .len = 1 } } },
    };
    const field: Gradient = .{ .field = .{ .clips = clips, .pieces = &pieces, .points = &.{net}, .colors = &.{cols} } };
    var source = DisplayList.init(a);
    defer source.deinit();
    try source.addPath(box, .{ .fill = .{ .gradient = &field } }, .{});

    var store = DisplayList.MeshStore.init(a);
    defer store.deinit();
    var flat = try t.flatten(a, &source, .{ .paper = .white, .meshes = &store }, null);
    defer flat.deinit();
    try fixture.expectOpaque(&flat);
    try fixture.expectSameColors(&source, &flat, .white, .{ .min = .zero, .max = end }, 16);
}
