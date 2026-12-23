//! Dash placement in the original path's physical arc metric. The output is
//! one owned compound path; arc lookup uses shared metrics while each retained
//! cubic is an exact de Casteljau restriction of its source curve.
const std = @import("std");
const g = @import("../geometry.zig");
const Path = @import("../path/Path.zig");
const flattening = Path.flattening;
const Measure = @import("../path/Measure.zig");
const Options = @import("outline.zig").Options;
const placement = @import("dash/placement.zig");
pub const Error = flattening.Error || error{ InvalidDash, PrecisionRange };
const Source = Path.Source;

// The buffered commands and their intervals must undergo the same rotation
// when two on-intervals meet across the seam of a closed contour.
fn appendSubpath(comptime mode: Source.Mode, output: *Source.Builder(mode), subpath: *Source.Builder(mode), closed: bool, origin: g.Point) !void {
    if (subpath.path.segments.len == 0) return;
    const segments = subpath.path.segments.view();
    if (closed and segments.get(0).move.eql(origin) and subpath.path.current.?.eql(origin)) {
        var last_begin: usize = 0;
        for (1..segments.len) |index| if (segments.tag(index) == .move) {
            last_begin = index;
        };
        if (last_begin != 0) {
            // Omit the first move to avoid two artificial end caps.
            try output.appendRange(subpath, last_begin, segments.len);
            try output.appendRange(subpath, 1, last_begin);
            return;
        }
        try subpath.closeAtEnd();
    }
    try output.append(subpath);
}

/// Pattern elements are nonnegative physical lengths with positive total.
/// Odd patterns repeat with reversed parity. Phase is consumed from the
/// pattern and resets for each moveto, matching native SVG/PDF dash offsets.
/// Zero on-lengths are retained as move+zero line for round-capped dots.
pub fn dashed(allocator: std.mem.Allocator, path: Path, pattern: []const f64, phase: f64, options: Options) Error!Path {
    return build(.none, allocator, path, pattern, phase, options, {});
}

pub fn withSource(allocator: std.mem.Allocator, input: Source, pattern: []const f64, phase: f64, options: Options) Error!Source.Trace {
    return build(.spans, allocator, input, pattern, phase, options, null);
}

/// Reuse the metric when a caller also needs distances on the uncut path.
pub fn measuredTrace(allocator: std.mem.Allocator, metric: *const Measure, pattern: []const f64, phase: f64, options: Options) Error!Source.Trace {
    const path = Path.borrowed(allocator, metric.source);
    return build(.spans, allocator, .{ .path = path }, pattern, phase, options, metric);
}

test "mapped dashes preserve the shared traversal and original contour times" {
    const t = std.testing;
    var source = Path.init(t.allocator);
    defer source.deinit();
    try source.moveTo(.zero);
    try source.cubicTo(.zero, .zero, .{ .x = 100, .y = 0 });
    try source.moveTo(.{ .x = 200, .y = 0 });
    try source.lineTo(.{ .x = 210, .y = 0 });
    var plain = try dashed(t.allocator, source, &.{ 50, 50 }, 0, .{ .tolerance = 1e-4 });
    defer plain.deinit();
    var traced = try withSource(t.allocator, .{ .path = source }, &.{ 50, 50 }, 0, .{ .tolerance = 1e-4 });
    defer traced.deinit();
    try t.expect(plain.segments.eql(traced.path.segments.view()));
    try t.expectEqual(plain.segments.len, traced.spans.len);
    try t.expectEqual(@as(usize, 0), traced.spans[1].contour);
    try t.expectApproxEqAbs(std.math.pow(f64, 0.5, 1.0 / 3.0), traced.spans[1].end, 1e-4);
    try t.expectEqual(@as(usize, 1), traced.spans[3].contour);
    try t.expectEqual(@as(f64, 1), traced.spans[3].begin);
    try t.expectEqual(@as(f64, 2), traced.spans[3].end);
}

fn build(comptime mode: Source.Mode, allocator: std.mem.Allocator, input: if (mode == .spans) Source else Path, pattern: []const f64, phase: f64, options: Options, metric: if (mode == .spans) ?*const Measure else void) Error!Source.Builder(mode).Result {
    if (!std.math.isFinite(phase)) return error.InvalidDash;
    if (!std.math.isFinite(options.tolerance) or options.tolerance <= 0) return error.InvalidTolerance;
    if (options.max_segments == 0 or options.max_vertices < 3 or options.max_depth > 64) return error.StrokeWorkLimit;
    if (pattern.len == 0) return if (mode == .spans) input.cloneTrace(allocator) else input.clone(allocator);
    const path = if (mode == .spans) input.path else input;
    var cursor: Source.Cursor(mode) = if (mode == .spans) try input.cursor() else .{};
    if (pattern.len > options.max_segments or pattern.len > std.math.maxInt(usize) / 2) return error.StrokeWorkLimit;
    var period: f64 = 0;
    for (pattern) |length| {
        if (!std.math.isFinite(length) or length < 0) return error.InvalidDash;
        period += length;
    }
    if (pattern.len % 2 != 0) period *= 2;
    if (!std.math.isFinite(period) or period <= 0) return error.InvalidDash;
    var measured = if (mode == .spans and metric != null) metric.?.* else try measure(allocator, path, options);
    defer if (mode == .none or metric == null) measured.deinit();
    var result = Source.Builder(mode).init(allocator, {});
    errdefer result.deinit();
    var placer: placement.Placer(mode) = .{ .output = .init(allocator, {}), .state = placement.State.init(pattern, phase, period), .options = options };
    defer placer.output.deinit();
    var current: ?g.Point = null;
    var start: g.Point = .zero;
    var path_iter = path.segments.iterator();
    var edge: usize = 0;
    // Measure always addresses the immediate input, even when the output
    // intervals are being composed with an earlier operation.
    var time: f64 = 0;
    var distance: f64 = 0;
    while (path_iter.next()) |segment| {
        const step = cursor.next(segment, current, start);
        switch (segment) {
            .move => |point| {
                if (current != null) try appendSubpath(mode, &result, &placer.output, false, start);
                placer.reset();
                placer.state = placement.State.init(pattern, phase, period);
                current = point;
                start = point;
            },
            .line, .cubic, .arc, .close => {
                const previous = current orelse return error.InvalidPath;
                const source = Path.Curve.fromSegment(segment, previous, start);
                const point = source.end();
                const begin = distance;
                const source_time = time;
                if (step.advances) {
                    time += 1;
                    // Measure's table already maps physical distance to source
                    // segment time. Use its exact segment endpoints to delimit
                    // this curve, without a second arc-length implementation.
                    while (edge < measured.edges.len and measured.edges[edge].end_time <= time) : (edge += 1) distance = measured.edges[edge].end;
                }
                if (source == .line)
                    try placer.line(previous, point, step.interval)
                else
                    try placer.curve(source, measured, begin, distance, source_time, step.interval);
                current = point;
                if (segment == .close) {
                    try appendSubpath(mode, &result, &placer.output, true, start);
                    placer.reset();
                    current = null;
                }
            },
        }
    }
    if (current != null) try appendSubpath(mode, &result, &placer.output, false, start);
    return result.finish();
}

pub fn measure(allocator: std.mem.Allocator, path: Path, options: Options) Error!Measure {
    return Measure.init(allocator, path, .{
        .tolerance = options.tolerance * 0.25,
        .max_segments = options.max_segments,
        .max_depth = options.max_depth,
    }) catch |err| switch (err) {
        error.GeometryWorkLimit => return error.StrokeWorkLimit,
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTolerance => return error.InvalidTolerance,
        error.NonFinite => return error.NonFinite,
        error.PrecisionRange => return error.PrecisionRange,
        else => return error.InvalidPath,
    };
}

test "closed all-on dashes retain closure and on intervals join across seam" {
    var square = Path.init(std.testing.allocator);
    defer square.deinit();
    try square.moveTo(.zero);
    try square.lineTo(.{ .x = 10, .y = 0 });
    try square.lineTo(.{ .x = 10, .y = 10 });
    try square.lineTo(.{ .x = 0, .y = 10 });
    try square.close();
    var whole = try dashed(std.testing.allocator, square, &.{ 50, 10 }, 0, .{});
    defer whole.deinit();
    try std.testing.expect(whole.segments.tag(whole.segments.len - 1) == .close);
    var seamed = try dashed(std.testing.allocator, square, &.{ 15, 10 }, 0, .{});
    defer seamed.deinit();
    var contours: usize = 0;
    var seamed_iter = seamed.segments.iterator();
    while (seamed_iter.next()) |segment| if (segment == .move) {
        contours += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), contours);
}

test "curved dash subpaths reset and closed seam stitching preserves cubics" {
    var curves = Path.init(std.testing.allocator);
    defer curves.deinit();
    try curves.moveTo(.zero);
    try curves.cubicTo(.{ .x = 0, .y = 100 }, .{ .x = 100, .y = 100 }, .{ .x = 100, .y = 0 });
    try curves.moveTo(.{ .x = 500, .y = 0 });
    try curves.cubicTo(.{ .x = 500, .y = 100 }, .{ .x = 600, .y = 100 }, .{ .x = 600, .y = 0 });
    var reset = try dashed(std.testing.allocator, curves, &.{ 100, 300 }, 0, .{});
    defer reset.deinit();
    try std.testing.expectEqual(@as(usize, 4), reset.segments.len);
    try std.testing.expectApproxEqAbs(@as(f64, 500), reset.segments.get(3).cubic.end.x - reset.segments.get(1).cubic.end.x, 1e-9);
    var circle = try Path.cubicCircle(std.testing.allocator, .zero, 10);
    defer circle.deinit();
    var whole = try dashed(std.testing.allocator, circle, &.{ 100, 10 }, 0, .{});
    defer whole.deinit();
    try std.testing.expect(circle.segments.eql(whole.segments.view()));
    var seamed = try dashed(std.testing.allocator, circle, &.{ 20, 10 }, 0, .{});
    defer seamed.deinit();
    var contours: usize = 0;
    var cubics: usize = 0;
    var seamed_iter = seamed.segments.iterator();
    while (seamed_iter.next()) |segment| switch (segment) {
        .move => contours += 1,
        .cubic => cubics += 1,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2), contours);
    try std.testing.expect(cubics >= 4);
}

test "circular dash subpaths retain native arcs through the closed seam" {
    var circle = try Path.circle(std.testing.allocator, .zero, 10);
    defer circle.deinit();
    var whole = try dashed(std.testing.allocator, circle, &.{ 100, 10 }, 0, .{});
    defer whole.deinit();
    try std.testing.expect(circle.segments.eql(whole.segments.view()));
    var cut = try dashed(std.testing.allocator, circle, &.{ 20, 10 }, 0, .{});
    defer cut.deinit();
    var contours: usize = 0;
    var length: f64 = 0;
    var cut_iter = cut.segments.iterator();
    while (cut_iter.next()) |segment| switch (segment) {
        .move => contours += 1,
        .arc => |a| length += a.radius().? * a.sweep,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2), contours);
    try std.testing.expectApproxEqAbs(@as(f64, 10 * std.math.tau - 20), length, 1e-12);
}

fn allocationExercise(allocator: std.mem.Allocator) !void {
    var line = Path.init(allocator);
    defer line.deinit();
    try line.moveTo(.zero);
    try line.cubicTo(.{ .x = 0, .y = 3 }, .{ .x = 3, .y = 3 }, .{ .x = 3, .y = 0 });
    try line.lineTo(.{ .x = 3, .y = 3 });
    try line.close();
    var result = try dashed(allocator, line, &.{ 2, 1 }, -1, .{});
    defer result.deinit();
    try std.testing.expect(result.segments.len != 0);
}
test "dash allocation failures release subdivision and closed-seam buffers" {
    var moving = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(moving.allocator(), allocationExercise, .{});
}

test {
    _ = @import("../tests/pen/dash/placement.zig");
}
