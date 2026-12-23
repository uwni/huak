//! Color coordinates and borrowed scales, independent of stroke tessellation.
const std = @import("std");
const t = std.testing;
const DisplayList = @import("../../DisplayList.zig");
const Color = DisplayList.Color;
const Gradient = DisplayList.Gradient;
const Scale = Gradient.Scale;
const Coordinate = Gradient.Coordinate;
const Path = @import("../../path/Path.zig");
const Measure = @import("../../path/Measure.zig");
const Point = Path.Point;

const ramp: Gradient.Ramp = .{ .start = .zero, .end = .{ .x = 1, .y = 0 }, .colors = &.{ .black, .white } };

test "color coordinates separate position, length and source time on x = t cubed" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.cubicTo(.zero, .zero, ramp.end);
    var measure = try Measure.init(t.allocator, path, .{ .tolerance = 1e-5 });
    defer measure.deinit();
    const sample = try measure.sample(0.125);
    try t.expectEqual(0.5, sample.time);
    const spatial = try Coordinate.spatial(.linear, ramp.start, ramp.end, sample.point);
    const length = try Coordinate.arcLengthAt(&measure, sample.contour, sample.distance, .contour);
    var trace = try (Path.Source{ .path = path }).cloneTrace(t.allocator);
    defer trace.deinit();
    const source = try Coordinate.source(trace.spans[1], sample.time);
    const scale = ramp.scale();
    try t.expectEqual(0.125, scale.sample(spatial, .rgb).r);
    try t.expectEqual(0.125, scale.sample(length, .rgb).r);
    try t.expectEqual(0.5, scale.sample(source, .rgb).r);
    const time = try source.remap(.{ 0, 1 }, .{ -0.5, 0.5 });
    try t.expectEqual(0, time.value);
    try t.expectEqual(@sizeOf(f64), @sizeOf(Coordinate));
}

test "color coordinates distinguish the two ends of a lift and stationary contours" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 1, .y = 0 });
    try path.moveTo(.{ .x = 10, .y = 0 });
    try path.lineTo(.{ .x = 13, .y = 0 });
    try path.moveTo(.zero);
    var measure = try Measure.init(t.allocator, path, .{});
    defer measure.deinit();
    const samples = try measure.samples(t.allocator, 3);
    defer t.allocator.free(samples);
    for (samples, [_]f64{ 0, 0.5, 1, 0, 0.5, 1, 0, 0, 0 }) |s, local| {
        try t.expectEqual(local, (try Coordinate.arcLengthAt(&measure, s.contour, s.distance, .contour)).value);
        try t.expectEqual(s.u, (try Coordinate.arcLengthAt(&measure, s.contour, s.distance, .path)).value);
    }
    var invalid = samples[0];
    invalid.contour = 1;
    try t.expectError(error.InvalidParameter, Coordinate.arcLengthAt(&measure, invalid.contour, invalid.distance, .contour));
    invalid.contour = 9;
    try t.expectError(error.InvalidParameter, Coordinate.arcLengthAt(&measure, invalid.contour, invalid.distance, .path));
}

test "color coordinates follow the original parameter across mapped, flattened and dashed pieces" {
    const a = t.allocator;
    var path = Path.init(a);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 1, .y = 0 });
    const Warp = struct {
        pub fn point(_: @This(), p: Point) !Point {
            return .{ .x = p.x * 10, .y = p.x * p.x * 10 };
        }
    };
    var mapped = try @import("../../transform/map.zig").withSource(a, .{ .path = path }, Warp{}, .{ .max_step = 0.1 });
    defer mapped.deinit();
    var flat = try Path.flattening.withSource(a, mapped.source(), .{ .tolerance = 0.005, .length_tolerance = 0.005, .max_segments = 4096, .max_depth = 24 });
    defer flat.deinit();
    var dashed = try @import("../../pen/dash.zig").withSource(a, flat.source(), &.{ 1, 0.5 }, 0, .{});
    defer dashed.deinit();
    const spectrum: Scale = .{ .colors = &.{ .{ .r = 1 }, .{ .b = 1 } }, .positions = &.{ 30, 70 } };
    try spectrum.validate();
    try t.expect(dashed.spans.len > 10);
    for (dashed.spans, 0..) |span, i| {
        const u = try Coordinate.source(span, 1);
        const time = try u.remap(.{ 0, 1 }, .{ -0.5, 0.5 });
        const frequency = try Coordinate.scalar(50 + 40 * time.value);
        const color = spectrum.sample(frequency, .rgb);
        const x = dashed.path.segments.endPoint(i).?.x / 10;
        try t.expectApproxEqAbs(x, color.b, 1e-13);
        try t.expectApproxEqAbs(1 - x, color.r, 1e-13);
    }
}

test "color coordinates preserve both values at a wrapped dash seam" {
    var square = try Path.rectangle(t.allocator, .zero, 10, 10);
    defer square.deinit();
    var dashed = try @import("../../pen/dash.zig").withSource(t.allocator, .{ .path = square }, &.{ 15, 10 }, 0, .{});
    defer dashed.deinit();
    const end = try Coordinate.source(dashed.spans[2], 1);
    const start = try Coordinate.source(dashed.spans[3], 0);
    const scale: Scale = .{ .colors = ramp.colors, .positions = &.{ 0, 4 } };
    try t.expectEqual(Color.white, scale.sample(end, .rgb));
    try t.expectEqual(Color.black, scale.sample(start, .rgb));
    try t.expectEqual(1, (try Coordinate.source(dashed.spans[3], 1)).value);
    try t.expectEqual(0.75, (try (try Coordinate.scalar(1)).remap(.{ 0, 4 }, .{ 1, 0 })).value);
}

test "color coordinates project in local space and survive extreme finite axes" {
    const origin = Point{ .x = 1, .y = 1 };
    const end = Point{ .x = 7, .y = 9 };
    const p = Point{ .x = 1, .y = 6 };
    try t.expectEqual(0.4, (try Coordinate.spatial(.linear, origin, end, p)).value);
    try t.expectEqual(0.5, (try Coordinate.spatial(.radial, origin, end, p)).value);
    const big = std.math.floatMax(f64);
    const tiny = std.math.floatMin(f64);
    for ([_]f64{ big, tiny }) |m| {
        const from: Point = .{ .x = -m, .y = 0 };
        const to: Point = .{ .x = m, .y = 0 };
        try t.expectEqual(0.5, (try Coordinate.spatial(.linear, from, to, .zero)).value);
        try t.expectEqual(0.5, (try Coordinate.spatial(.radial, from, to, .zero)).value);
    }
    const mid = try Coordinate.scalar(0);
    try t.expectEqual(0.5, (try mid.remap(.{ -big, big }, .{ 0, 1 })).value);
    try t.expectEqual(0, (try mid.remap(.{ 1, -1 }, .{ -big, big })).value);
}

const red: Color = .{ .r = 1, .a = 0.25 };
const blue: Color = .{ .b = 1, .a = 0.75 };

test "color scale uses the same stops, color spaces and alpha for fields and path coordinates" {
    const big = std.math.floatMax(f64);
    const stops: Gradient.Stops = .{ .levels = &.{ -big, big }, .colors = &.{ red, blue } };
    try stops.validate();
    const implicit: Scale = .{ .colors = stops.colors };
    const placed: Scale = .{ .colors = stops.colors, .positions = &.{ 0, 1 } };
    try implicit.validate();
    for ([_]Color.Space{ .rgb, .oklab }) |space| {
        const center = try red.mix(blue, 0.5, space);
        try t.expectEqual(0.5, center.a);
        try t.expectEqual(center, stops.sample(0, space));
        try t.expectEqual(center, stops.scale().sample(try Coordinate.scalar(0), space));
        try t.expectEqual(center, implicit.sample(try Coordinate.scalar(0.5), space));
        try t.expectEqual(center, placed.sample(try Coordinate.scalar(0.5), space));
        try t.expectEqual(red, implicit.sample(try Coordinate.scalar(-1), space));
        try t.expectEqual(blue, placed.sample(try Coordinate.scalar(2), space));
    }
    const single: Scale = .{ .colors = &.{red} };
    try single.validate();
    try t.expectEqual(red, single.sample(try Coordinate.scalar(2), .oklab));
}

test "color scale samples exact uniform positions and repeats jumps on the right" {
    var colors: [50]Color = undefined;
    for (&colors, 0..) |*c, i| c.* = if (i % 2 == 0) red else blue;
    const uniform: Scale = .{ .colors = &colors };
    for (colors, 0..) |color, i| {
        const coordinate = try Coordinate.scalar(uniform.position(i));
        try t.expectEqual(color, uniform.sample(coordinate, .oklab));
        try t.expectEqual([2]Color{ color, color }, uniform.sides(coordinate, .oklab));
    }
    var hard = ramp;
    hard.colors = &.{ .black, red, .white, blue, .black };
    hard.offsets = &.{ 0, 0.25, 0.25, 0.25, 1 };
    try hard.validate();
    const stop = try Coordinate.scalar(0.25);
    try t.expectEqual([2]Color{ red, blue }, hard.scale().sides(stop, .rgb));
    try t.expectEqual(blue, hard.scale().sample(stop, .oklab));
    try t.expectEqual(try Color.black.mix(red, 0.5, .rgb), hard.scale().sample(try Coordinate.scalar(0.125), .rgb));
    try t.expectEqual(try blue.mix(.black, 0.5, .rgb), hard.scale().sample(try Coordinate.scalar(0.625), .rgb));
    const strict: Gradient.Stops = .{ .colors = hard.colors, .levels = hard.offsets };
    try t.expectError(error.InvalidStyle, strict.validate());
}

test "color scale and coordinate validation reject invalid domains without clamping errors" {
    const bad = std.math.nan(f64);
    try t.expectError(error.InvalidStyle, (Scale{ .colors = &.{} }).validate());
    try t.expectError(error.InvalidStyle, (Scale{ .colors = ramp.colors, .positions = &.{0} }).validate());
    try t.expectError(error.InvalidStyle, (Scale{ .colors = ramp.colors, .positions = &.{ 1, 0 } }).validate());
    try t.expectError(error.InvalidStyle, (Scale{ .colors = ramp.colors, .positions = &.{ 0, bad } }).validate());
    try t.expectError(error.InvalidColor, (Scale{ .colors = &.{.{ .r = 2 }} }).validate());
    try t.expectError(error.NonFinite, Coordinate.scalar(bad));
    try t.expectError(error.InvalidParameter, Coordinate.spatial(.linear, .zero, .zero, .zero));
    try t.expectError(error.NonFinite, Coordinate.spatial(.radial, .zero, ramp.end, .{ .x = 0, .y = bad }));
    const span: Path.Source.Span = .{ .contour = 1, .begin = 5, .end = 5 };
    try t.expectEqual(5, (try Coordinate.source(span, 0.5)).value);
    try t.expectError(error.InvalidParameter, Coordinate.source(span, -1));
    try t.expectError(error.NonFinite, Coordinate.source(span, bad));
    const coordinate = try Coordinate.scalar(5);
    try t.expectError(error.InvalidParameter, coordinate.remap(.{ 5, 5 }, .{ 0, 1 }));
    try t.expectError(error.InvalidParameter, coordinate.remap(.{ 0, 4 }, .{ 0, 1 }));
    try t.expectError(error.NonFinite, coordinate.remap(.{ 0, 5 }, .{ bad, 0 }));
}

test "color scale intervals visit uniform positions and hard stops in traversal order" {
    const uniform: Scale = .{ .colors = &.{ .black, .white, .black, .white } };
    const a = uniform.position(1);
    const b = uniform.position(2);
    var forward = uniform.intervals(.{ .value = 0 }, .{ .value = 1 }, .rgb);
    try t.expectEqual(a, forward.next().?.cut.?);
    try t.expectEqual(b, forward.next().?.cut.?);
    try t.expectEqual(3, forward.next().?.end.level);
    try t.expectEqual(null, forward.next());
    try t.expectEqual(1.5, uniform.locate(.{ .value = 0.5 }, .left, .rgb).level);

    const hard: Scale = .{ .colors = uniform.colors, .positions = &.{ 0, a, a, 1 } };
    var reversed = hard.intervals(.{ .value = 1 }, .{ .value = 0 }, .rgb);
    const above = reversed.next().?;
    const below = reversed.next().?;
    try t.expectEqual(null, reversed.next());
    try t.expectEqual(a, above.cut.?);
    try t.expectEqual(2, above.end.level);
    try t.expectEqual(1, below.start.level);
    try t.expectEqual(0, hard.locate(.{ .value = -2 }, .right, .rgb).level);
    try t.expectEqual(3, hard.locate(.{ .value = 4 }, .left, .rgb).level);
    var point = hard.intervals(.{ .value = a }, .{ .value = a }, .rgb);
    const stamp = point.next().?;
    try t.expectEqual(2, stamp.start.level);
    try t.expectEqual(stamp.start, stamp.end);
    try t.expectEqual(null, point.next());
}
