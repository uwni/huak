// Copyright 2018 Google LLC. BSD-style license: LICENSE.
//! Signed winding at a point off the contour, using a half-open ray to the
//! left. Each open contour contributes its implicit closing line.
const std = @import("std");
const Path = @import("../../path/Path.zig");
const g = @import("../../geometry.zig");

fn transition(a: bool, b: bool) i32 {
    return @as(i32, @intFromBool(a)) - @as(i32, @intFromBool(b));
}

// If the entire span lies left of the point, opposite crossings cancel
// and the net count depends only on the sides of its two endpoints.
fn bounded(box: g.BBox, a: g.Point, b: g.Point, p: g.Point) ?i32 {
    if (box.min.y > p.y or box.max.y <= p.y or box.min.x >= p.x) return 0;
    if (box.max.x < p.x) return transition(a.y > p.y, b.y > p.y);
    return null;
}

fn lineWinding(a: g.Point, b: g.Point, p: g.Point) i32 {
    if (bounded(.fromPoints(a, b), a, b, p)) |count| return count;
    const side: std.math.Order = if (a.y > p.y) .gt else .lt;
    if (g.orientation(a, b, p) != side) return 0;
    return transition(a.y > p.y, b.y > p.y);
}

// Sterbenz's lemma guarantees exact differences in this range. Recenter
// large coordinates without rounding a small query into the controls.
fn localOrigin(lo: f64, hi: f64, p: f64) f64 {
    return if (lo >= @min(p / 2, 2 * p) and hi <= @max(p / 2, 2 * p)) p else 0;
}

// Split only while the control hull can contain the query. This counts
// stationary crossings without classifying or merging polynomial roots.
fn cubicWinding(c: g.Cubic, p: g.Point, remaining: usize) i32 {
    const box = c.controlBounds();
    if (bounded(box, c.p0, c.p3, p)) |count| return count;
    // At the parameter precision limit use the chord of the remaining span.
    if (remaining == 0) return lineWinding(c.p0, c.p3, p);
    const x = localOrigin(box.min.x, box.max.x, p.x);
    const y = localOrigin(box.min.y, box.max.y, p.y);
    const local = if (x == 0 and y == 0) c else c.transformed(.translation(-x, -y));
    const q = p.sub(.{ .x = x, .y = y });
    const halves = local.split(0.5);
    return cubicWinding(halves.left, q, remaining - 1) + cubicWinding(halves.right, q, remaining - 1);
}

fn arcWinding(arc: Path.Arc, p: g.Point) i32 {
    if (bounded(arc.bounds(), arc.start, arc.end, p)) |count| return count;
    // Keep the stored knots even when rounding puts an analytic root just
    // outside [0,1]. Heights between consecutive roots have constant sign.
    var times: [4]f64 = undefined;
    const count = arc.axisTimes("y", p.y, times[1..3]);
    times[0] = 0;
    times[count + 1] = 1;
    var above = arc.start.y > p.y;
    var winding: i32 = 0;
    for (times[0 .. count + 2], 0..) |time, i| {
        if (i <= count and time == times[i + 1]) continue;
        const before = above;
        // Two roots on a span of at most a quadrant bracket one extremum.
        // Its side of the center identifies the whole intervening interval,
        // even when a sample there rounds back to the query height.
        above = if (i > count)
            arc.end.y > p.y
        else if (count == 2)
            (i == 1) == (p.y > arc.center.y)
        else
            arc.at((time + times[i + 1]) / 2).y > p.y;
        if (before != above and arc.at(time).x < p.x) winding += transition(before, above);
    }
    return winding;
}

pub fn windingAt(source: Path, point: g.Point) !i32 {
    if (!point.isFinite()) return error.NonFinite;
    var winding: i32 = 0;
    var origin: ?g.Point = null;
    var current: g.Point = .zero;
    var it = source.segments.iterator();
    while (it.next()) |segment| {
        if (segment == .move) {
            if (!segment.move.isFinite()) return error.NonFinite;
            if (origin) |start| winding += lineWinding(current, start, point);
            origin = segment.move;
            current = segment.move;
            continue;
        }
        const curve = Path.Curve.fromSegment(segment, current, origin orelse return error.InvalidPath);
        try curve.validate(current);
        winding += switch (curve) {
            .line => |l| lineWinding(l[0], l[1], point),
            .cubic => |c| cubicWinding(c, point, std.math.floatMantissaBits(f64)),
            .arc => |a| arcWinding(a, point),
        };
        current = curve.end();
        if (segment == .close) origin = null;
    }
    if (origin) |start| winding += lineWinding(current, start, point);
    return winding;
}
