//! Source intervals through adaptive reconstruction, chords and dash cuts.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const Path = @import("Path.zig");
const Source = Path.Source;
const mapping = @import("../transform/map.zig");
const flattening = Path.flattening;
const pen = @import("../pen/root.zig");
const opts: flattening.Options = .{ .tolerance = 0.01, .length_tolerance = 0.01, .max_depth = 24, .max_segments = 65536 };

const Warp = struct {
    calls: usize = 0,

    pub fn point(self: *Warp, p: Path.Point) !Path.Point {
        self.calls += 1;
        // The bend is concentrated at one end. x reveals the original
        // parameter independently of the number or length of fitted pieces.
        const q = p.x * p.x;
        return .{ .x = 100 * p.x, .y = 100 * q * q * q * q };
    }
};

fn checkTime(trace: Source.Trace) !void {
    try t.expectEqual(trace.path.segments.len, trace.spans.len);
    for (trace.spans, 0..) |span, i| {
        try t.expectEqual(0, span.contour);
        const end = trace.path.segments.endPoint(i).?.x / 100;
        const begin = if (trace.path.segments.tag(i) == .move) end else trace.path.segments.endPoint(i - 1).?.x / 100;
        try t.expectApproxEqAbs(begin, span.begin, 1e-12);
        try t.expectApproxEqAbs(end, span.end, 1e-12);
    }
}

test "source intervals compose in either order after nonuniform adaptive mapping" {
    var path = Path.init(a);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 1, .y = 0 });
    var op: Warp = .{};
    var plain = try mapping.mapped(a, path, &op, .{});
    defer plain.deinit();
    const calls = op.calls;
    op.calls = 0;
    var mapped = try mapping.withSource(a, .{ .path = path }, &op, .{});
    defer mapped.deinit();
    try t.expectEqual(calls, op.calls);
    try t.expect(plain.segments.eql(mapped.path.segments.view()));
    try t.expect(mapped.spans[1].end > 1 - mapped.spans[mapped.spans.len - 1].begin);
    try checkTime(mapped);
    var flat = try flattening.withSource(a, mapped.source(), opts);
    defer flat.deinit();
    try t.expect(flat.spans.len > mapped.spans.len);
    try checkTime(flat);
    const pattern = &[_]f64{ 7, 3 };
    var d = try pen.dashedWithSource(a, flat.source(), pattern, 1, .{});
    defer d.deinit();
    try checkTime(d);
    var cuts = try pen.dashedWithSource(a, mapped.source(), pattern, 1, .{});
    defer cuts.deinit();
    try checkTime(cuts);
    var chords = try flattening.withSource(a, cuts.source(), opts);
    defer chords.deinit();
    try checkTime(chords);
    var copy = try pen.dashedWithSource(a, chords.source(), &.{}, 0, .{});
    defer copy.deinit();
    try t.expectEqualSlices(Source.Span, chords.spans, copy.spans);
}

const Identity = struct {
    pub fn point(_: @This(), p: Path.Point) !Path.Point {
        return p;
    }
};

test "source intervals fit in the original parameter and split in the sampling coordinate" {
    var grid = Path.init(a);
    defer grid.deinit();
    try grid.moveTo(.zero);
    try grid.lineTo(.{ .x = 1, .y = 0 });
    const Axis = struct {
        reverse: bool,
        pub fn parameter(self: @This(), p: Path.Point) !f64 {
            const u = if (self.reverse) 1 - p.x else p.x;
            return u * u;
        }
        pub fn point(_: @This(), x: f64) !Path.Point {
            return .{ .x = x, .y = @sqrt(x) };
        }
    };
    const options: mapping.Options = .{ .tolerance = 1e-6 };
    for ([_]bool{ false, true }) |reverse| {
        const axis: Axis = .{ .reverse = reverse };
        var traced = try mapping.parametric(.spans, a, grid, axis, options);
        defer traced.deinit();
        var plain = try mapping.parametric(.none, a, grid, axis, options);
        defer plain.deinit();
        try t.expect(plain.segments.eql(traced.path.segments.view()));
        var quarter = false;
        for (traced.spans[1..], 1..) |span, i| {
            try t.expectEqual(traced.spans[i - 1].end, span.begin);
            try t.expectEqual(reverse, span.begin > span.end);
            if (@abs(span.end - 0.25) < 1e-14) quarter = true;
            const sample = try plain.pointAt(@as(f64, @floatFromInt(i - 1)) + 0.5);
            try t.expectApproxEqAbs(span.at(0.5), sample.x, 1e-14);
            try t.expectApproxEqAbs(@sqrt(sample.x), sample.y, options.tolerance);
        }
        try t.expect(quarter);
        try t.expectError(error.GeometryWorkLimit, mapping.parametric(.spans, a, grid, axis, .{ .max_depth = 0 }));
    }
}

test "source intervals can decrease or stand still through mapping, flattening and dash cuts" {
    var path = Path.init(a);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 1, .y = 0 });
    try path.lineTo(.{ .x = 1, .y = 1 });
    const input: Source = .{ .path = path, .spans = &.{
        .{ .contour = 0, .begin = 3, .end = 3 },
        .{ .contour = 0, .begin = 3, .end = -1 },
        .{ .contour = 0, .begin = -1, .end = -1 },
    } };
    const Bend = struct {
        pub fn point(_: @This(), p: Path.Point) !Path.Point {
            return .{ .x = 100 * p.x, .y = 100 * (p.x * p.x * p.x * p.x + p.y) };
        }
    };
    var warped = try mapping.withSource(a, input, Bend{}, .{ .max_step = 0.1 });
    defer warped.deinit();
    var flat = try flattening.withSource(a, warped.source(), opts);
    defer flat.deinit();
    var dashed = try pen.dashedWithSource(a, flat.source(), &.{ 7, 3 }, 1, .{});
    defer dashed.deinit();
    for ([_]Source.Trace{ warped, flat, dashed }) |trace| {
        var held = false;
        var descending = false;
        for (trace.spans, 0..) |span, i| {
            const point = trace.path.segments.endPoint(i).?;
            try t.expectApproxEqAbs(3 - 0.04 * point.x, span.end, 1e-12);
            try t.expect(span.begin >= span.end);
            if (point.y > 100 and trace.path.segments.tag(i) != .move) held = held or span.begin == span.end;
            descending = descending or span.begin > span.end;
        }
        try t.expect(held and descending);
    }
}

test "source intervals count lifts, explicit stationary segments, implicit closing lines and arcs" {
    var p = Path.init(a);
    defer p.deinit();
    try p.moveTo(.zero);
    try p.close();
    try p.moveTo(.zero);
    try p.lineTo(.zero);
    try p.lineTo(.{ .x = 1, .y = 0 });
    try p.close();
    var circle = try Path.circle(a, .zero, 10);
    defer circle.deinit();
    try p.append(circle);
    var mapped = try mapping.withSource(a, .{ .path = p }, Identity{}, .{});
    defer mapped.deinit();
    const spans = mapped.spans;
    try t.expectEqualSlices(Source.Span, &.{
        .{ .contour = 0, .begin = 0, .end = 0 },
        .{ .contour = 0, .begin = 0, .end = 0 },
        .{ .contour = 1, .begin = 0, .end = 0 },
        .{ .contour = 1, .begin = 0, .end = 1 },
        .{ .contour = 1, .begin = 1, .end = 2 },
        .{ .contour = 1, .begin = 2, .end = 3 },
        .{ .contour = 1, .begin = 3, .end = 3 },
        .{ .contour = 2, .begin = 3, .end = 3 },
    }, spans[0..8]);
    try t.expect(spans.len > 13);
    for (spans[8 .. spans.len - 1], 8..) |span, i| {
        try t.expectEqual(2, span.contour);
        try t.expectEqual(spans[i - 1].end, span.begin);
        try t.expect((try p.pointAt(span.end)).distance(mapped.path.segments.endPoint(i).?) < 1e-10);
    }
    try t.expectEqual(Source.Span{ .contour = 2, .begin = 7, .end = 7 }, spans[spans.len - 1]);
    var flat = try flattening.withSource(a, .{ .path = p }, opts);
    defer flat.deinit();
    try t.expectEqual(spans[5], flat.spans[5]); // flatten retains the implicit edge as CLOSE
    try t.expectEqual(spans[7], flat.spans[6]);
}

test "source intervals survive a dash seam without interpolating across it" {
    var p = Path.init(a);
    defer p.deinit();
    try p.moveTo(.zero);
    try p.lineTo(.{ .x = 10, .y = 0 });
    try p.lineTo(.{ .x = 10, .y = 10 });
    try p.lineTo(.{ .x = 0, .y = 10 });
    try p.close();
    var cuts = try pen.dashedWithSource(a, .{ .path = p }, &.{ 15, 10 }, 0, .{});
    defer cuts.deinit();
    try t.expectEqualSlices(Source.Span, &.{
        .{ .contour = 0, .begin = 2.5, .end = 2.5 },
        .{ .contour = 0, .begin = 2.5, .end = 3 },
        .{ .contour = 0, .begin = 3, .end = 4 },
        .{ .contour = 0, .begin = 0, .end = 1 },
        .{ .contour = 0, .begin = 1, .end = 1.5 },
    }, cuts.spans);
    var again = try mapping.withSource(a, cuts.source(), Identity{}, .{ .max_step = 10 });
    defer again.deinit();
    try t.expectEqualSlices(Source.Span, cuts.spans, again.spans);
    var dots = try pen.dashedWithSource(a, again.source(), &.{ 0, 4 }, 0, .{});
    defer dots.deinit();
    try t.expect(dots.spans.len > 2);
    for (dots.spans, 0..) |span, i| {
        try t.expectEqual(span.begin, span.end);
        try t.expect((try p.pointAt(span.begin)).distance(dots.path.segments.endPoint(i).?) < 1e-10);
    }
}

fn exercise(allocator: std.mem.Allocator) !void {
    var path = Path.init(allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 2, .y = 0 });
    try path.close();
    var m = try mapping.withSource(allocator, .{ .path = path }, Identity{}, .{ .max_step = 0.5 });
    defer m.deinit();
    var f = try flattening.withSource(allocator, m.source(), opts);
    defer f.deinit();
    var d = try pen.dashedWithSource(allocator, f.source(), &.{ 5, 1 }, 0, .{});
    defer d.deinit();
    try t.expectEqual(Source.Span{ .contour = 0, .begin = 2, .end = 2 }, d.spans[d.spans.len - 1]);
}

test "source intervals require no untracked storage and release partial outputs" {
    try t.expectEqual(0, @sizeOf(Source.Cursor(.none)));
    try t.expectEqual(0, @sizeOf(Source.Mode.none.Interval()));
    try t.expectEqual(@sizeOf(Path), @sizeOf(Source.Builder(.none)));
    try t.expectEqual(@sizeOf(f64), @sizeOf(Source.Cursor(.times)));
    try t.expectEqual(@sizeOf(Path) + @sizeOf(*std.ArrayList(f64)), @sizeOf(Source.Builder(.times)));
    try t.expectEqual(@sizeOf(Path) + @sizeOf(std.ArrayList(Source.Span)), @sizeOf(Source.Builder(.spans)));
    var moving = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(moving.allocator(), exercise, .{});
}

test "source intervals reject mismatches and exhausted precision without partial metadata" {
    var p = Path.init(a);
    defer p.deinit();
    try p.moveTo(.zero);
    try p.cubicTo(.{ .x = 0, .y = 5 }, .{ .x = 5, .y = 5 }, .{ .x = 5, .y = 0 });
    const truncated: Source = .{ .path = p, .spans = &.{} };
    try t.expectError(error.InvalidPath, mapping.withSource(a, truncated, Identity{}, .{}));
    try t.expectError(error.InvalidPath, flattening.withSource(a, truncated, opts));
    try t.expectError(error.InvalidPath, pen.dashedWithSource(a, truncated, &.{}, 0, .{}));

    // The next needed bisection would collapse one nonzero interval.
    const narrow: Source = .{ .path = p, .spans = &.{
        .{ .contour = 0, .begin = 1, .end = 1 },
        .{ .contour = 0, .begin = 1, .end = 1 + std.math.floatEps(f64) },
    } };
    try t.expectError(error.GeometryWorkLimit, mapping.withSource(a, narrow, Identity{}, .{}));
    try t.expectError(error.StrokeWorkLimit, flattening.withSource(a, narrow, opts));
    try t.expectError(error.PrecisionRange, pen.dashedWithSource(a, narrow, &.{ 1, 1 }, 0, .{}));

    var times: std.ArrayList(f64) = .empty;
    defer times.deinit(a);
    try times.append(a, 7);
    var low = opts;
    low.max_depth = 0;
    try t.expectError(error.StrokeWorkLimit, flattening.withTimes(a, p, low, &times));
    try t.expectEqualSlices(f64, &.{7}, times.items);
}

test "source intervals stay aligned when either allocation or path validation fails" {
    const span: Source.Span = .{ .contour = 3, .begin = 5, .end = 6 };
    for (0..2) |fail| {
        var failing = t.FailingAllocator.init(a, .{ .fail_index = fail });
        var trace = blk: {
            var output = Source.Builder(.spans).init(failing.allocator(), {});
            errdefer output.deinit();
            try t.expectError(error.OutOfMemory, output.moveTo(.zero, span));
            failing.fail_index = std.math.maxInt(usize);
            try t.expectError(error.InvalidPath, output.lineTo(.zero, span));
            try output.moveTo(.zero, span);
            try t.expectError(error.NonFinite, output.lineTo(.{ .x = std.math.nan(f64), .y = 0 }, span));
            try output.lineTo(.{ .x = 1, .y = 0 }, span);
            break :blk try output.finish();
        };
        defer trace.deinit();
        try t.expectEqual(2, trace.path.segments.len);
        try t.expectEqualSlices(Source.Span, &.{ span.portion(0, 0), span }, trace.spans);
    }
}

test "source intervals preserve borrowed time prefixes on replay, reset and abort" {
    var times: std.ArrayList(f64) = .empty;
    defer times.deinit(a);
    try times.append(a, 11);
    var buffer = Source.Builder(.times).init(a, &times);
    defer buffer.deinit();
    const span: Source.Span = .{ .contour = 0, .begin = 2, .end = 3 };
    try buffer.moveTo(.zero, span);
    try buffer.lineTo(.zero, span);
    try buffer.closeAtEnd();
    try t.expectEqualSlices(f64, &.{ 11, 2, 3, 3 }, times.items);

    var copied: std.ArrayList(f64) = .empty;
    defer copied.deinit(a);
    try copied.append(a, 7);
    {
        var output = Source.Builder(.times).init(a, &copied);
        defer output.deinit();
        try output.append(&buffer);
        try t.expectEqualSlices(f64, &.{ 7, 2, 3, 3 }, copied.items);
        output.reset();
        try t.expectEqualSlices(f64, &.{7}, copied.items);
        try output.appendRange(&buffer, 0, 2);
        try t.expectEqualSlices(f64, &.{ 7, 2, 3 }, copied.items);
    }
    try t.expectEqualSlices(f64, &.{7}, copied.items);
}

test "source intervals on an empty dash pattern clone either native time or supplied spans" {
    var path = Path.init(a);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 2, .y = 0 });
    try path.close();
    try path.moveTo(.zero);
    try path.close();
    var first = try pen.dashedWithSource(a, .{ .path = path }, &.{}, 0, .{});
    defer first.deinit();
    try t.expectEqualSlices(Source.Span, &.{
        .{ .contour = 0, .begin = 0, .end = 0 },
        .{ .contour = 0, .begin = 0, .end = 1 },
        .{ .contour = 0, .begin = 1, .end = 2 },
        .{ .contour = 1, .begin = 2, .end = 2 },
        .{ .contour = 1, .begin = 2, .end = 2 },
    }, first.spans);
    var second = try pen.dashedWithSource(a, first.source(), &.{}, 0, .{});
    defer second.deinit();
    try t.expect(first.spans.ptr != second.spans.ptr);
    try t.expect(!first.path.segments.overlaps(second.path.segments.view()));
    try t.expectEqualSlices(Source.Span, first.spans, second.spans);
}
