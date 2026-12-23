//! Tests of line/cubic and cubic/cubic intersection: tangency, endpoint contacts, near-tangent crossings and coincidence.
const std = @import("std");
const g = @import("../../../geometry.zig");
const Point = g.Point;
const Cubic = g.Cubic;
const cubic_intersect = @import("../../../path/cubic/intersect.zig");
const intersectLineCubic = cubic_intersect.intersectLineCubic;
const intersectCubics = cubic_intersect.intersectCubics;

test "line-cubic intersections include tangency and endpoints once" {
    const allocator = std.testing.allocator;
    const c: Cubic = .{ .p0 = .{ .x = 0, .y = 3 }, .p1 = .{ .x = 1.0 / 3.0, .y = -1 }, .p2 = .{ .x = 2.0 / 3.0, .y = -1 }, .p3 = .{ .x = 1, .y = 3 } };
    const hits = try intersectLineCubic(allocator, .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 }, c);
    defer allocator.free(hits);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), hits[0].b, 1e-10);
    const endpoints = try intersectLineCubic(allocator, .{ .x = -1, .y = 3 }, .{ .x = 2, .y = 3 }, c);
    defer allocator.free(endpoints);
    try std.testing.expectEqual(@as(usize, 2), endpoints.len);
    try std.testing.expectError(error.DegenerateLine, intersectLineCubic(allocator, .zero, .zero, c));
    try std.testing.expectError(error.CoincidentCurves, intersectLineCubic(allocator, .zero, .{ .x = 1, .y = 0 }, Cubic.line(.zero, .{ .x = 1, .y = 0 })));
    const isolated = try intersectLineCubic(allocator, .zero, .{ .x = 1, .y = 0 }, Cubic.line(.{ .x = 0.5, .y = 0 }, .{ .x = 0.5, .y = 0 }));
    defer allocator.free(isolated);
    try std.testing.expectEqual(@as(usize, 1), isolated.len);
    const disjoint = try intersectLineCubic(allocator, .zero, .{ .x = 1, .y = 0 }, Cubic.line(.{ .x = 2, .y = 0 }, .{ .x = 3, .y = 0 }));
    defer allocator.free(disjoint);
    try std.testing.expectEqual(@as(usize, 0), disjoint.len);
}

test "collinear endpoint contacts are finite and overlap still diagnoses coincidence" {
    const allocator = std.testing.allocator;
    const adjoining = Cubic.line(.{ .x = 1, .y = 0 }, .{ .x = 2, .y = 0 });
    const hits = try intersectLineCubic(allocator, .zero, .{ .x = 1, .y = 0 }, adjoining);
    defer allocator.free(hits);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqual(@as(f64, 1), hits[0].a);
    try std.testing.expectEqual(@as(f64, 0), hits[0].b);
    const backwards = try intersectLineCubic(allocator, .{ .x = 1, .y = 0 }, .zero, adjoining);
    defer allocator.free(backwards);
    try std.testing.expectEqual(@as(usize, 1), backwards.len);
    try std.testing.expectEqual(@as(f64, 0), backwards[0].a);
    const touch: Cubic = .{ .p0 = .{ .x = 4, .y = 0 }, .p1 = .{ .x = 0, .y = 0 }, .p2 = .{ .x = 0, .y = 0 }, .p3 = .{ .x = 4, .y = 0 } };
    const interior = try intersectLineCubic(allocator, .zero, .{ .x = 1, .y = 0 }, touch);
    defer allocator.free(interior);
    try std.testing.expectEqual(@as(usize, 1), interior.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), interior[0].b, 1e-12);
    try std.testing.expectError(error.CoincidentCurves, intersectLineCubic(allocator, .zero, .{ .x = 1.5, .y = 0 }, adjoining));
    const point = Cubic.line(.{ .x = 1, .y = 0 }, .{ .x = 1, .y = 0 });
    const points = try intersectCubics(allocator, point, point, 1e-12);
    defer allocator.free(points);
    try std.testing.expectEqual(@as(usize, 1), points.len);
    for ([_]Point{ .{ .x = 3, .y = 4 }, .{ .x = 4, .y = 3 }, .{ .x = -3, .y = 4 }, .{ .x = 3, .y = -4 } }) |direction| {
        const start: Point = .{ .x = 7, .y = -11 };
        const end = start.add(direction);
        try std.testing.expectError(error.CoincidentCurves, intersectLineCubic(allocator, start, end, Cubic.line(start, end)));
        const contact = try intersectLineCubic(allocator, start, end, Cubic.line(end, end.add(direction)));
        defer allocator.free(contact);
        try std.testing.expectEqual(@as(usize, 1), contact.len);
        try std.testing.expectEqual(@as(f64, 1), contact[0].a);
        try std.testing.expectEqual(@as(f64, 0), contact[0].b);
    }
}

test "near tangent crossings are distinct and linear shortcuts enforce spatial residuals" {
    const allocator = std.testing.allocator;
    const line = Cubic.line(.zero, .{ .x = 1, .y = 0 });
    for ([_]f64{ 1, 1e6 }) |scale| {
        const e = 1e-15 * scale;
        const curve: Cubic = .{
            .p0 = .{ .x = 0, .y = 0.25 * scale - e },
            .p1 = .{ .x = 1.0 / 3.0, .y = -scale / 12 - e },
            .p2 = .{ .x = 2.0 / 3.0, .y = -scale / 12 - e },
            .p3 = .{ .x = 1, .y = 0.25 * scale - e },
        };
        const raw = try intersectLineCubic(allocator, .zero, .{ .x = 1, .y = 0 }, curve);
        defer allocator.free(raw);
        try std.testing.expectEqual(@as(usize, 2), raw.len);
        try std.testing.expect(raw[0].b < 0.5 and raw[1].b > 0.5);
        const limit = 1e-12;
        const hits = try intersectCubics(allocator, line, curve, limit);
        defer allocator.free(hits);
        const swapped = try intersectCubics(allocator, curve, line, limit);
        defer allocator.free(swapped);
        try std.testing.expectEqual(@as(usize, 2), hits.len);
        try std.testing.expectEqual(hits.len, swapped.len);
        for (hits, swapped) |hit, other| {
            try std.testing.expect(line.at(hit.a).distance(curve.at(hit.b)) <= limit);
            try std.testing.expect(curve.at(other.a).distance(line.at(other.b)) <= limit);
        }
    }
    // A tiny but nonzero line is not a point; do not square its length into 0.
    const tiny = try intersectLineCubic(allocator, .zero, .{ .x = 1e-250, .y = 0 }, Cubic.line(.{ .x = 1e-250, .y = 0 }, .{ .x = 2e-250, .y = 0 }));
    defer allocator.free(tiny);
    try std.testing.expectEqual(@as(usize, 1), tiny.len);
}

test "bounded cubic intersection refinement and coincident diagnostics" {
    const allocator = std.testing.allocator;
    const a = Cubic.line(.{ .x = 0, .y = 0 }, .{ .x = 10, .y = 10 });
    const b: Cubic = .{ .p0 = .{ .x = 0, .y = 10 }, .p1 = .{ .x = 4, .y = 10 }, .p2 = .{ .x = 6, .y = 0 }, .p3 = .{ .x = 10, .y = 0 } };
    const hits = try intersectCubics(allocator, a, b, 1e-8);
    defer allocator.free(hits);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), hits[0].a, 1e-8);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), hits[0].b, 1e-8);
    try std.testing.expectError(error.CoincidentCurves, intersectCubics(allocator, b, b.reversed(), 1e-8));
    const tangent: Cubic = .{ .p0 = .{ .x = 0, .y = 3 }, .p1 = .{ .x = 1.0 / 3.0, .y = -1 }, .p2 = .{ .x = 2.0 / 3.0, .y = -1 }, .p3 = .{ .x = 1, .y = 3 } };
    const touching = try intersectCubics(allocator, tangent, Cubic.line(.{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 }), 1e-8);
    defer allocator.free(touching);
    try std.testing.expectEqual(@as(usize, 1), touching.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), touching[0].a, 2e-5);
    const lower = tangent.transformed(g.Transform.scaling(1, -1));
    const curved_touch = try intersectCubics(allocator, tangent, lower, 1e-8);
    defer allocator.free(curved_touch);
    try std.testing.expectEqual(@as(usize, 1), curved_touch.len);
}

const bowl: Cubic = .{
    .p0 = .{ .x = -1, .y = 1 },
    .p1 = .{ .x = 0, .y = -1 },
    .p2 = .{ .x = 1, .y = 0 },
    .p3 = .{ .x = 2, .y = 4 },
};

test "native precision separates local roots before projecting onto the finite segment" {
    // x = 3t-1, y = x². Both t values round to the same binary64.
    const a = std.testing.allocator;
    const r = 0x1p-60;
    for ([_]f64{ r * r, 0, -r * r }, [_]usize{ 2, 1, 0 }) |y, n| {
        const hits = try intersectLineCubic(a, .{ .x = -2 * r, .y = y }, .{ .x = 2 * r, .y = y }, bowl);
        defer a.free(hits);
        try std.testing.expectEqual(n, hits.len);
        if (n == 2) {
            try std.testing.expectEqual(hits[0].b, hits[1].b);
            for (hits, [_]f64{ -r, r }, [_]f64{ 0.25, 0.75 }) |hit, x, u| {
                try std.testing.expectEqual(u, hit.a);
                try std.testing.expectEqual(x, hit.point.x);
                try std.testing.expectEqual(y, hit.point.y);
            }
        }
    }
}

test "native precision does not invent a contact below a multiple root" {
    const a = std.testing.allocator;
    const hits = try intersectLineCubic(a, .{ .x = -1, .y = -0x1p-120 }, .{ .x = 2, .y = -0x1p-120 }, bowl);
    defer a.free(hits);
    try std.testing.expectEqual(0, hits.len);
}

test "native precision preserves the actual sign of rounded thirds" {
    const a = std.testing.allocator;
    // At t=1/2 the stored ordinates give +2^-56. The collinear
    // projection below instead reaches 1-2^-55, an open overlap.
    const c: Cubic = .{ .p0 = .{ .x = 0, .y = 1 }, .p1 = .{ .x = 1.0 / 3.0, .y = -1.0 / 3.0 }, .p2 = .{ .x = 2.0 / 3.0, .y = -1.0 / 3.0 }, .p3 = .{ .x = 1, .y = 1 } };
    const miss = try intersectLineCubic(a, .zero, .{ .x = 1, .y = 0 }, c);
    defer a.free(miss);
    try std.testing.expectEqual(0, miss.len);
    const folded: Cubic = .{ .p0 = .{ .x = 2, .y = 0 }, .p1 = .{ .x = 2.0 / 3.0, .y = 0 }, .p2 = .{ .x = 2.0 / 3.0, .y = 0 }, .p3 = .{ .x = 2, .y = 0 } };
    try std.testing.expectError(error.CoincidentCurves, intersectLineCubic(a, .zero, .{ .x = 1, .y = 0 }, folded));
}

test "native precision clips individual roots and preserves multiplicity across order" {
    const t = std.testing;
    const r = 0x1p-60;
    const p: Point = .{ .x = 0, .y = r * r };
    const q: Point = .{ .x = r, .y = r * r };
    for ([_]bool{ false, true }) |reverse| {
        const hits = try intersectLineCubic(t.allocator, if (reverse) q else p, if (reverse) p else q, bowl);
        defer t.allocator.free(hits);
        try t.expectEqual(1, hits.len);
        try t.expectEqual(@as(f64, if (reverse) 0 else 1), hits[0].a);
        try t.expectEqual(q, hits[0].point);
    }
    const line = Cubic.line(.{ .x = -1, .y = 0 }, .{ .x = 1, .y = 0 });
    const tangent = try intersectCubics(t.allocator, bowl, line, 1e-12);
    defer t.allocator.free(tangent);
    try t.expectEqual(1, tangent.len);
    try t.expectEqual(2, tangent[0].multiplicity.?);
    try t.expectEqual(0.5, tangent[0].b);
    try t.expectEqual(Point.zero, tangent[0].point);
}

test "native precision reports a lost source pair but allows spatial merging" {
    const t = std.testing;
    const Path = @import("../../../path/Path.zig");
    const crossings = @import("../../../path/crossings.zig");
    var path = try Path.fromCubics(t.allocator, &.{bowl}, false);
    defer path.deinit();
    var line = Path.init(t.allocator);
    defer line.deinit();
    try line.moveTo(.{ .x = -1, .y = 0x1p-120 });
    try line.lineTo(.{ .x = 2, .y = 0x1p-120 });
    const points = try Path.intersect.intersections(path, t.allocator, line, 1e-12);
    defer t.allocator.free(points);
    try t.expectEqual(1, points.len);
    try t.expectError(error.ResolutionLimit, Path.intersect.intersectionDetails(path, t.allocator, line, 1e-12));
    try t.expectError(error.ResolutionLimit, crossings.find(t.allocator, &.{ path, line }, .{}));
}

test "native precision checks endpoint ownership after adding path offsets" {
    const t = std.testing;
    const P = @import("../../../path/intersect.zig");
    const input = [_]cubic_intersect.Intersection{.{ .point = .zero, .a = 0x1p-60, .b = 0.5 }};
    try P.checkTimes(&input, 0, 0);
    try t.expectError(error.ResolutionLimit, P.checkTimes(&input, 1, 0));
}

test "native precision distinguishes close crossings of two graphs independent of traversal and tolerance" {
    // They have the same strictly increasing projection. The ordinates
    // differ by (3t-1)² minus a small positive cubic, with two roots
    // closer than 2e-8 in t. Changing its sign makes them disjoint.
    const t = std.testing;
    const Path = @import("../../../path/Path.zig");
    const crossings = @import("../../../path/crossings.zig");
    var first = try Path.fromCubics(t.allocator, &.{bowl}, false);
    defer first.deinit();
    for ([_]f64{ 0x1p-56, -0x1p-56 }, [_]usize{ 2, 0 }) |e, count| {
        const c = Cubic{ .p0 = .{ .x = -1, .y = e }, .p1 = .{ .x = 0, .y = 2 * e }, .p2 = .{ .x = 1, .y = e }, .p3 = .{ .x = 2, .y = e } };
        for ([_]Cubic{ c, c.reversed() }) |other| {
            const hits = try intersectCubics(t.allocator, bowl, other, 1e-6);
            defer t.allocator.free(hits);
            try t.expectEqual(count, hits.len);
            if (count == 2) {
                try t.expect(hits[0].a < 1.0 / 3.0 and hits[1].a > 1.0 / 3.0);
                try t.expect(hits[1].a - hits[0].a < 2e-8);
                for (hits) |one| try t.expect(bowl.at(one.a).distance(other.at(one.b)) < 1e-13);
            }
            var second = try Path.fromCubics(t.allocator, &.{other}, false);
            defer second.deinit();
            const events = try crossings.find(t.allocator, &.{ first, second }, .{ .tolerance = 1e-11 });
            defer t.allocator.free(events);
            try t.expectEqual(count, events.len);
        }
    }
}

fn allocationProof(a: std.mem.Allocator) !void {
    const hits = try intersectLineCubic(a, .zero, .{ .x = 1, .y = 0 }, bowl);
    defer a.free(hits);
    try std.testing.expectEqual(1, hits.len);
}

test "native precision releases proof arenas on allocator failure and distinguishes a hard cap" {
    const t = std.testing;
    const equation = @import("../../../path/equation.zig");
    try t.checkAllAllocationFailures(t.allocator, allocationProof, .{});
    var proof: equation.Proof = undefined;
    proof.init(t.allocator);
    defer proof.deinit();
    proof.budget.remaining = 8;
    try t.expectError(error.OutOfMemory, proof.arena.allocator().alloc(u8, 1024));
    try t.expectEqual(error.ResolutionLimit, proof.failure(error.OutOfMemory));
}

test "native precision keeps the source tag for authored cubics at rounded line thirds" {
    const t = std.testing;
    const Path = @import("../../../path/Path.zig");
    const p: Point = .{ .x = 0, .y = 0 };
    const q: Point = .{ .x = 3, .y = 1 };
    const line = Path.Curve{ .line = .{ p, q } };
    const authored = Path.Curve{ .cubic = Cubic.line(p, q) };
    const hits = try Path.intersect.spans(t.allocator, line, authored, 1e-10);
    defer t.allocator.free(hits);
    try t.expectEqual(2, hits.len);
    try t.expectEqual(0, hits[0].b);
    try t.expectEqual(1, hits[1].b);
    try t.expectError(error.CoincidentCurves, Path.intersect.spans(t.allocator, line, line, 1e-10));
}

test "native precision finite segment clipping does not snap an outside root" {
    const t = std.testing;
    const x = std.math.nextAfter(f64, 1, 2);
    const hits = try intersectLineCubic(t.allocator, .zero, .{ .x = 1, .y = 0 }, Cubic.line(.{ .x = x, .y = -1 }, .{ .x = x, .y = 1 }));
    defer t.allocator.free(hits);
    try t.expectEqual(0, hits.len);
    const maximum = std.math.floatMax(f64);
    const span = try intersectLineCubic(t.allocator, .{ .x = -maximum, .y = 0 }, .{ .x = maximum, .y = 0 }, Cubic.line(.zero, .zero));
    defer t.allocator.free(span);
    try t.expectEqual(1, span.len);
    try t.expectEqual(0.5, span[0].a);
}

test "native precision projections may be oblique and must be injective" {
    const t = std.testing;
    const SharedProjection = @import("../../../path/SharedProjection.zig");
    const a = Cubic{ .p0 = .{ .x = 0, .y = 0 }, .p1 = .{ .x = 3, .y = 1 }, .p2 = .{ .x = 1, .y = 3 }, .p3 = .{ .x = 4, .y = 4 } };
    // Displacements (1,1) and (-1,-1) are parallel but the common
    // projected coordinate y-x folds twice. The reduction must decline.
    const b = Cubic{ .p0 = .{ .x = 1, .y = 1 }, .p1 = .{ .x = 2, .y = 0 }, .p2 = .{ .x = 0, .y = 2 }, .p3 = .{ .x = 5, .y = 5 } };
    try t.expectEqual(null, try SharedProjection.intersections(t.allocator, a, b, 1e-9));
    // With a strictly monotone y-x, no other parameter pair is possible.
    const c = Cubic{ .p0 = .{ .x = 0, .y = 0 }, .p1 = .{ .x = 3, .y = 4 }, .p2 = .{ .x = 1, .y = 3 }, .p3 = .{ .x = 4, .y = 7 } };
    const d = Cubic{ .p0 = .{ .x = 3, .y = 3 }, .p1 = .{ .x = 2, .y = 3 }, .p2 = .{ .x = 0, .y = 2 }, .p3 = .{ .x = 7, .y = 10 } };
    const hits = (try SharedProjection.intersections(t.allocator, c, d, 1e-12)).?;
    defer t.allocator.free(hits);
    try t.expectEqual(1, hits.len);
    try t.expectEqual(2, hits[0].multiplicity.?);
}
