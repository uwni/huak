//! Exercise the physical disk sweep before Boolean normalization.
const std = @import("std");
const t = std.testing;
const g = @import("../../../geometry.zig");
const Path = @import("../../../path/Path.zig");
const windingAt = @import("../../../region/root.zig").windingAt;
const outline = @import("../../../pen/outline.zig");
const Nib = @import("../../../pen/nib.zig").Nib;

fn exerciseArcSeam(allocator: std.mem.Allocator) !void {
    const Piece = @import("../../../pen/envelope/Piece.zig");
    const Builder = @import("../../../pen/envelope/Builder.zig");
    var arcs: Piece.Arcs = .empty;
    defer arcs.deinit(allocator);
    // A corner at either end forces the closed contour's construction
    // seam into the arc itself. Its two temporary spans require growth.
    try arcs.ensureTotalCapacityPrecise(allocator, 1);
    var path = try Path.arcs.arc(allocator, .zero, 10, 0, Path.Arc.quarter);
    defer path.deinit();
    const a = path.segments.get(1).arc;
    const first = try Piece.fromArc(allocator, &arcs, a);
    const closing: Piece = .{ .curve = .line(a.end, a.start), .cubic = false };
    var builder = try Builder.init(allocator, .{ .disk = 1 }, .{});
    defer builder.result.deinit();
    builder.subpath(&.{ first, closing }, &arcs, a.start, true) catch |err| {
        try t.expectEqual(@as(usize, 1), arcs.items.len);
        try t.expectEqual(a, first.arc(arcs.items).?);
        return err;
    };
    try t.expectEqual(@as(usize, 1), arcs.items.len);
    try t.expect(arcs.capacity > 1);
    try t.expectEqual(a, first.arc(arcs.items).?);
    try t.expect(builder.result.segments.contains(.arc));
    try Path.validateSegments(builder.result.segments.view(), true);
}

test "disk seam drops temporary arcs on success and every allocation failure" {
    var stable = std.testing.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), exerciseArcSeam, .{});
}

test "disk sweep follows both normals of a cubic through its inflection" {
    const c: g.Cubic = .{ .p0 = .zero, .p1 = .{ .x = 10, .y = 10 }, .p2 = .{ .x = 20, .y = -10 }, .p3 = .{ .x = 30, .y = 0 } };
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(c.p0);
    try path.cubicTo(c.p1, c.p2, c.p3);
    const budget: f64 = 1e-4;
    const nib: Nib = .{ .ellipse = g.Transform.scaling(2, -2).then(.rotation(0.3)) };
    var ink = try outline.strokeOutline(t.allocator, nib, path, .{ .tolerance = budget, .cap = .butt, .max_segments = 128 });
    defer ink.deinit();
    for (1..100) |i| {
        const u = @as(f64, @floatFromInt(i)) / 100;
        const tangent = try c.derivative(u).normalized();
        const n = g.Point{ .x = -tangent.y, .y = tangent.x };
        for ([_]f64{ 1, -1 }) |sign| {
            const p = c.at(u);
            try t.expect(try windingAt(ink, p.add(n.scale(sign * (1 - budget / 4)))) != 0);
            try t.expectEqual(@as(i32, 0), try windingAt(ink, p.add(n.scale(sign * (1 + budget / 4)))));
        }
    }
    try t.expectError(error.StrokeWorkLimit, outline.strokeOutline(t.allocator, nib, path, .{ .max_depth = 0 }));
}

test "disk caps bound radial error through the entire semicircle" {
    var dot = Path.init(t.allocator);
    defer dot.deinit();
    try dot.moveTo(.zero);
    const radius = 1234;
    const nib: Nib = .{ .ellipse = .scaling(2 * radius, 2 * radius) };
    const budget: f64 = 1e-5;
    var ink = try outline.strokeOutline(t.allocator, nib, dot, .{ .max_segments = 128, .tolerance = budget });
    defer ink.deinit();
    for (0..ink.segmentCount()) |i| {
        const c = try ink.curveAt(@floatFromInt(i));
        for (0..100) |j| try t.expectApproxEqAbs(@as(f64, radius), c.at(@as(f64, @floatFromInt(j)) / 100).norm(), budget / 4);
    }
    try t.expectError(error.StrokeWorkLimit, outline.strokeOutline(t.allocator, nib, dot, .{ .max_vertices = 3 }));
    var empty = try outline.strokeOutline(t.allocator, nib, dot, .{ .cap = .butt });
    defer empty.deinit();
    try t.expectEqual(@as(usize, 0), empty.segmentCount());
}

test "disk sweep keeps the closed seam when the inward parallel folds over" {
    var loop = try Path.circle(t.allocator, .zero, 1);
    defer loop.deinit();
    try loop.transform(.scaling(-2, 1));
    for ([_]f64{ 0.25, 4 }) |radius| {
        var stroke = try outline.strokeOutline(t.allocator, .{ .ellipse = .scaling(radius * 2, radius * 2) }, loop, .{ .cap = .butt });
        defer stroke.deinit();
        try t.expectEqual(radius > 1, try windingAt(stroke, .zero) != 0);
        try t.expect(try windingAt(stroke, .{ .x = 0, .y = 1 }) != 0);
        try t.expectEqual(@as(i32, 0), try windingAt(stroke, .{ .x = 0, .y = 1 + radius + 0.001 }));
    }
}

test "disk sweep cancels endpoint stops and defers an internal reversal to the support tracer" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.cubicTo(.zero, .{ .x = 3, .y = 0 }, .{ .x = 6, .y = 3 });
    const tip = try outline.prepare(t.allocator, Nib.circle(), path, .{});
    defer outline.release(t.allocator, Nib.circle(), tip);
    try t.expect(tip == .disk);
    var ink = try outline.strokeOutline(t.allocator, Nib.circle(), path, .{});
    defer ink.deinit();
    try t.expectApproxEqAbs(@as(f64, -0.5), ink.bounds().?.min.x, g.curve_tolerance);
    try path.cubicTo(.{ .x = 8, .y = 3 }, .{ .x = 8, .y = 3 }, .{ .x = 6, .y = 3 });
    const fallback = try outline.prepare(t.allocator, Nib.circle(), path, .{});
    defer outline.release(t.allocator, Nib.circle(), fallback);
    try t.expect(fallback == .polygon);
    var folded = try outline.strokeOutline(t.allocator, Nib.circle(), path, .{});
    defer folded.deinit();
    try t.expect(try windingAt(folded, .{ .x = 7, .y = 3 }) != 0);
}

test "disk join styles miter limit and cap extensions use the requested radius" {
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 10, .y = 0 });
    try path.lineTo(.{ .x = 10, .y = 10 });
    const nib: Nib = .{ .ellipse = .scaling(2, 2) };
    const Case = struct { style: outline.Options, cap_corner: bool, join_mid: bool, join_tip: bool };
    const cases = [_]Case{
        .{ .style = .{ .cap = .butt, .join = .bevel }, .cap_corner = false, .join_mid = false, .join_tip = false },
        .{ .style = .{ .cap = .square, .join = .round }, .cap_corner = true, .join_mid = true, .join_tip = false },
        .{ .style = .{ .cap = .round, .join = .miter }, .cap_corner = false, .join_mid = true, .join_tip = true },
        .{ .style = .{ .cap = .round, .join = .miter, .miter_limit = 1 }, .cap_corner = false, .join_mid = false, .join_tip = false },
    };
    for (cases) |case| {
        var ink = try outline.strokeOutline(t.allocator, nib, path, case.style);
        defer ink.deinit();
        try t.expectEqual(case.style.cap != .butt, try windingAt(ink, .{ .x = -0.5, .y = 0.1 }) != 0);
        try t.expectEqual(case.cap_corner, try windingAt(ink, .{ .x = -0.9, .y = 0.9 }) != 0);
        try t.expectEqual(case.cap_corner, try windingAt(ink, .{ .x = 9.1, .y = 10.9 }) != 0);
        try t.expectEqual(case.join_mid, try windingAt(ink, .{ .x = 10.6, .y = -0.6 }) != 0);
        try t.expectEqual(case.join_tip, try windingAt(ink, .{ .x = 10.9, .y = -0.9 }) != 0);
    }
}

test "disk stroke of a native circle preserves an exact thin ring or a single wide disk" {
    const center = g.Point{ .x = 11, .y = -7 };
    var source = try Path.circle(t.allocator, center, 4);
    defer source.deinit();
    var reversed = try source.reverse(t.allocator);
    defer reversed.deinit();
    for ([_]f64{ 0.00001, 4, 7 }) |r| {
        var ink = try outline.strokeOutline(t.allocator, .{ .ellipse = .scaling(r * 2, r * 2) }, reversed, .{ .cap = .square, .join = .bevel });
        defer ink.deinit();
        try t.expectEqual(@as(usize, if (r < 4) 12 else 6), ink.segments.len);
        for (0..ink.segments.len / 6) |i| {
            const info = Path.arcs.circleFromSegments(ink.segments.slice(6 * i, 6 * i + 6)) orelse return error.TestUnexpectedResult;
            try t.expectEqual(center, info.center);
            try t.expectEqual(if (i == 0) 4 + r else 4 - r, info.radius);
            try t.expectEqual(@as(i8, if (i == 0) 1 else -1), info.orientation);
        }
    }
    try t.expectError(error.StrokeWorkLimit, outline.strokeOutline(t.allocator, Nib.circle(), source, .{ .max_vertices = 25 }));
}

test "disk sweep retains native open arcs, semicircular caps and exact dash parameters" {
    var source = try Path.arcs.arc(t.allocator, .zero, 10, 0.1, Path.Arc.quarter);
    defer source.deinit();
    var ink = try outline.strokeOutline(t.allocator, .{ .ellipse = .scaling(4, 4) }, source, .{});
    defer ink.deinit();
    try t.expectEqual(@as(usize, 8), ink.segments.len);
    for (1..7, [_]f64{ 12, 2, 2, 8, 2, 2 }) |i, r| {
        const segment = ink.segments.get(i);
        try t.expect(segment == .arc);
        try t.expectEqual(r, segment.arc.radius().?);
    }
    var dashes = try @import("../../../pen/dash.zig").withSource(t.allocator, .{ .path = source }, &.{ 5, 20 }, 0, .{});
    defer dashes.deinit();
    const piece = dashes.path.segments.get(1).arc;
    try t.expectApproxEqAbs(@as(f64, 0.5), piece.sweep, 1e-12);
    try t.expectApproxEqAbs(0.5 / Path.Arc.quarter, dashes.spans[1].end, 1e-12);
}

test "disk joins at nearly right angles survive offset of a dashed filled circle" {
    const region = @import("../../../region/root.zig");
    var circle = try Path.circle(t.allocator, .zero, 4);
    defer circle.deinit();
    var picture = @import("../../../DisplayList.zig").init(t.allocator);
    defer picture.deinit();
    try picture.filldraw(circle, .black, .{ .width = 1, .dash = &.{ 1, 0.5 } }, .{});
    var painted = try region.coverage.extract(t.allocator, &picture, .{});
    defer painted.deinit();
    var mask = try region.offset(t.allocator, painted, 1, .{ .join = .round });
    defer mask.deinit();

    // The outer radius is 5.5 along a dash. Midway through each gap
    // the closer butt corner is 0.0625 radians away, out of reach at 5.48.
    for (0..16) |i| {
        const start = 1.5 * @as(f64, @floatFromInt(i));
        for ([_]f64{ 0.5, 1.25 }, [_]bool{ true, false }) |distance, covered| {
            const angle = (start + distance) / 4;
            const point = g.Point{ .x = 5.48 * @cos(angle), .y = 5.48 * @sin(angle) };
            try t.expectEqual(covered, try windingAt(mask, point) != 0);
        }
    }
}

test "disk offset across a barely moving endpoint retains the support sweep" {
    // A 0.001 point offset of a previous stroke can have a nonzero handle
    // only a few ulps long. Its curvature radius is below spatial resolution.
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.{ .x = 59.74951975680642, .y = 19.39480545842505 });
    try path.cubicTo(.{ .x = 59.749963795485904, .y = 19.39502613083409 }, .{ .x = 59.75018855821613, .y = 19.395135419134107 }, .{ .x = 59.7501885582162, .y = 19.395135419134142 });
    const nib: Nib = .{ .ellipse = .scaling(0.002, 0.002) };
    var result = try outline.strokeOutline(t.allocator, nib, path, .{ .join = .bevel, .cap = .butt, .tolerance = 0.00025 });
    defer result.deinit();
    try t.expect(try windingAt(result, .{ .x = 59.74995, .y = 19.39502 }) != 0);
}

test "disk sweep retains the central ink of two sharply bent cubic arms" {
    const region = @import("../../../region/root.zig");
    const Measure = @import("../../../path/Measure.zig");
    const Bend = @import("../../../transform/Bend.zig");
    var guide = try Path.arcs.arc(t.allocator, .zero, 30, 0, std.math.pi * (150.0 / 180.0));
    defer guide.deinit();
    var measure = try Measure.init(t.allocator, guide, .{});
    defer measure.deinit();
    var bend = try Bend.init(t.allocator, guide, measure.length, g.curve_tolerance);
    defer bend.deinit();

    // The stationary endpoint of each arm becomes a non-zero but very
    // short handle after interpolation in arc-length coordinates.
    var arms = Path.init(t.allocator);
    defer arms.deinit();
    const tip = g.Point{ .x = -1.25, .y = 0 };
    try arms.moveTo(.{ .x = -5.985, .y = -5.875 });
    try arms.cubicTo(.{ .x = -4.56, .y = -0.175 }, tip, tip);
    try arms.cubicTo(tip, .{ .x = -4.56, .y = 0.175 }, .{ .x = -5.985, .y = 5.875 });
    var path = try bend.path(t.allocator, arms);
    defer path.deinit();
    var ink = try region.stroke(t.allocator, path, 2.5, .{ .cap = .round, .join = .round });
    defer ink.deinit();
    try t.expectEqual(@as(usize, 1), ink.segments.count(.move));
    const p = try bend.point(tip);
    for (0..12) |i| {
        const angle = std.math.tau * @as(f64, @floatFromInt(i)) / 12;
        try t.expect(try windingAt(ink, p.add(.{ .x = @cos(angle), .y = @sin(angle) })) != 0);
    }
}

test "round pen joins match path sweeps and keep sub-tolerance turns as arcs" {
    const envelope = @import("../../../pen/envelope.zig");
    const before: g.Cubic = .line(.{ .x = 0, .y = -3 }, .zero);
    const radius: f64 = 5;
    for ([_]f64{ 1e-24, Path.Arc.quarter - 1e-12, Path.Arc.quarter + 1e-12, 2.71 }) |angle| {
        const tip: g.Point = .{ .x = -@sin(angle), .y = @cos(angle) };
        const after: g.Cubic = .{ .p0 = .zero, .p1 = tip, .p2 = tip.scale(2), .p3 = tip.scale(3) };
        const direction = try tip.normalized();
        const sweep = std.math.atan2(-direction.x, direction.y);
        const endpoint = (g.Point{ .x = direction.y, .y = -direction.x }).scale(radius);
        var source = try Path.arcs.arc(t.allocator, .zero, radius, 0, sweep);
        defer source.deinit();
        const n = source.segmentCount();
        try t.expectEqual(@as(usize, if (angle > Path.Arc.quarter) 2 else 1), n);
        for ([_]f64{ 1e-12, 0.1 }) |budget| {
            var outline_join = try envelope.joinOutline(t.allocator, .{ .disk = radius }, .{ .curve = before, .cubic = false }, .{ .curve = after, .cubic = false }, &.{}, .{ .join = .round, .tolerance = budget });
            defer outline_join.deinit();
            const spans = outline_join.segments.slice(1, n + 1);
            for (0..spans.len) |i| {
                const actual = spans.get(i);
                const expected = source.segments.get(i + 1);
                try t.expect(actual == .arc);
                try t.expectEqual(expected.arc.start, actual.arc.start);
                try t.expectEqual(expected.arc.u, actual.arc.u);
                try t.expectEqual(expected.arc.v, actual.arc.v);
                try t.expectEqual(expected.arc.sweep, actual.arc.sweep);
                try t.expectEqual(radius, actual.arc.radius().?);
            }
            try t.expectEqual(endpoint, spans.get(n - 1).arc.end);
            try t.expect(outline_join.segments.tag(1 + n) == .line);
            try Path.validateSegments(outline_join.segments.view(), true);
        }
    }
}

test "round caps and point stamps match native half and full circles within builder budgets" {
    const diskStroke = @import("../../../pen/envelope.zig").diskStroke;
    const center: g.Point = .{ .x = 17, .y = -11 };
    const radius: f64 = 2;
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(center);
    var dot = try diskStroke(t.allocator, radius, path, .{ .max_segments = 4, .max_vertices = 13 });
    defer dot.deinit();
    var circle = try Path.circle(t.allocator, center, radius);
    defer circle.deinit();
    try t.expect(circle.segments.eql(dot.segments.view()));
    try t.expectError(error.StrokeWorkLimit, diskStroke(t.allocator, radius, path, .{ .max_segments = 3 }));
    try t.expectError(error.StrokeWorkLimit, diskStroke(t.allocator, radius, path, .{ .max_vertices = 12 }));
    const tip = center.add(.{ .x = 0, .y = 9 });
    try path.lineTo(tip);
    var stroke = try diskStroke(t.allocator, radius, path, .{ .cap = .round });
    defer stroke.deinit();
    var cap = try Path.arcs.arc(t.allocator, tip, radius, 0, std.math.pi);
    defer cap.deinit();
    try t.expect(cap.segments.slice(1, cap.segments.len).eql(stroke.segments.slice(2, 4)));
}

test "the pen checks placement precision even for an intermediate cap knot" {
    const diskStroke = @import("../../../pen/envelope.zig").diskStroke;
    var path = Path.init(t.allocator);
    defer path.deinit();
    // Both exact contact points are representable. The intermediate knot
    // at x = 2^53+1 has no binary64 representation.
    try path.moveTo(.{ .x = 0x1p53 - 6, .y = 0 });
    try path.lineTo(.{ .x = 0x1p53, .y = 0 });
    try t.expectError(error.PrecisionRange, diskStroke(t.allocator, 1, path, .{ .cap = .round }));
}
