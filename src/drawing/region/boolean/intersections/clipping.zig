// Paper.js v0.16.0: Curve.js, CurveLocation.js and Line.js.
// Copyright (c) 2011–2020 Jürg Lehni & Jonathan Puckey. MIT license.
//! Fat-line clipping: the recursive search of a curve pair by clipping each against the other's fat line, within call and depth limits.
const std = @import("std");
const types = @import("../types.zig");
const geometry = @import("../../../geometry.zig");
const curve = @import("../curve.zig");
const Cubic = geometry.Cubic;
const Point = types.Point;
const Source = types.Source;
const intersections = @import("../intersections.zig");
const implicit_form = @import("implicit.zig");
const lines = @import("lines.zig");
const Builder = intersections.Builder;
const BaselineDistance = lines.BaselineDistance;

const CurveError = std.mem.Allocator.Error || error{GeometryWorkLimit};

/// Fat-line clipping stops after this many calls in all, or this deep in one
/// branch, as upstream does to avoid massive call trees (paper.js #904).
/// Upstream then keeps what it found; here incomplete work is an error.
const max_clipping_calls = 4096;

const max_clipping_depth = 40;

/// The curve-time precision at which fat-line clipping stops: upstream's
/// fatLineEpsilon, smaller than CURVETIME_EPSILON.
const fat_line_epsilon = 1e-9;

/// A clip that keeps more than this share of a curve's interval has made too
/// little progress. As upstream, the neighbouring-end and implicit-form cases
/// are tried, and otherwise the curve that has converged least is split.
const slow_clip = 0.8;

/// The control hull and the interval in the original parameterization travel
/// together. A parameter interval alone cannot measure spatial convergence.
const Span = struct {
    source: usize,
    cubic: Cubic,
    low: f64 = 0,
    high: f64 = 1,

    fn width(self: *const Span) f64 {
        return self.high - self.low;
    }

    fn time(self: *const Span, t: f64) f64 {
        if (t == 1) return self.high;
        return self.low + self.width() * t;
    }

    fn part(self: *const Span, from: f64, to: f64) Span {
        return .{
            .source = self.source,
            .cubic = curve.getPart(&self.cubic, from, to),
            .low = self.time(from),
            .high = self.time(to),
        };
    }

    /// By the convex hull property every point of either restricted curve
    /// lies in this box. If its diagonal fits the graph's vertex resolution,
    /// no two crossings here could yield distinct vertices. A short chord
    /// alone would be insufficient: a loop can return to its starting point.
    fn oneVertex(self: *const Span, other: *const Span, epsilon: f64) bool {
        const box = self.cubic.controlBounds().unite(other.cubic.controlBounds());
        return curve.withinDistance(box.min, box.max, epsilon);
    }
};

pub fn addCurveIntersections(builder: *Builder, c1: usize, c2: usize) CurveError!void {
    var search: Search = .{ .builder = builder, .first = c1 };
    try search.visit(.{ .source = c1, .cubic = builder.sources[c1].cubic }, .{ .source = c2, .cubic = builder.sources[c2].cubic }, 0);
}

const Search = struct {
    builder: *Builder,
    first: usize,
    calls: usize = 0,

    fn record(self: *Search, a: Span, b: Span) CurveError!void {
        const first, const second = if (a.source == self.first) .{ a, b } else .{ b, a };
        try self.builder.addLocation(first.source, first.time(0.5), second.source, second.time(0.5), false);
    }

    fn visit(self: *Search, input: Span, b: Span, depth: usize) CurveError!void {
        self.calls += 1;
        const next = depth + 1;
        if (self.calls >= max_clipping_calls or next >= max_clipping_depth) return error.GeometryWorkLimit;
        const range = clip(&input.cubic, &b.cubic) orelse return;
        const a = input.part(range.min, range.max);
        if (@max(a.width(), b.width()) < fat_line_epsilon or a.oneVertex(&b, self.builder.epsilon))
            return self.record(a, b);

        if (range.max - range.min <= slow_clip) {
            if (b.width() == 0 or b.width() >= fat_line_epsilon) return self.visit(b, a, next);
            return self.visit(a, b, next);
        }

        const sources = self.builder.sources;
        const adjacent = a.high == 1 and b.low == 0 and sources[a.source].next == b.source;
        const previous = a.low == 0 and b.high == 1 and sources[b.source].next == a.source;
        if (adjacent or previous) {
            const offset = if (adjacent) self.builder.epsilon else -self.builder.epsilon;
            const t = curve.getTimeAt(&a.cubic, -offset, null) orelse return;
            const u = curve.getTimeAt(&b.cubic, offset, null) orelse return;
            if (adjacent) return self.visit(a.part(0, t), b.part(u, 1), next);
            return self.visit(a.part(t, 1), b.part(0, u), next);
        }
        if (try implicit_form.addImplicitIntersections(self.builder, a.cubic, b.cubic, a.source, b.source, a.source != self.first, a.low, a.high, b.low, b.high)) return;
        if (a.width() > b.width()) {
            try self.visit(b, a.part(0, 0.5), next);
            try self.visit(b, a.part(0.5, 1), next);
        } else {
            try self.visit(b.part(0, 0.5), a, next);
            try self.visit(b.part(0.5, 1), a, next);
        }
    }
};

fn clip(a: *const Cubic, b: *const Cubic) ?struct { min: f64, max: f64 } {
    const baseline: BaselineDistance = .init(b.p0.x, b.p0.y, b.p3.x - b.p0.x, b.p3.y - b.p0.y);
    const d1 = baseline.at(b.p1.x, b.p1.y);
    const d2 = baseline.at(b.p2.x, b.p2.y);
    const factor: f64 = if (d1 * d2 > 0) 3.0 / 4.0 else 4.0 / 9.0;
    const d_min = factor * @min(0, d1, d2);
    const d_max = factor * @max(0, d1, d2);
    var dp: [4]f64 = undefined;
    inline for ([_]Point{ a.p0, a.p1, a.p2, a.p3 }, 0..) |p, i| {
        dp[i] = baseline.at(p.x, p.y);
    }
    if (d1 == 0 and d2 == 0 and dp[0] == 0 and dp[1] == 0 and dp[2] == 0 and dp[3] == 0) return null;
    var hull = convexHull(dp);
    const min_clip = clipHull(hull[0], hull[1], d_min, d_max) orelse return null;
    hull[0].reverse();
    hull[1].reverse();
    const max_clip = clipHull(hull[0], hull[1], d_min, d_max) orelse return null;
    return .{ .min = min_clip, .max = max_clip };
}

const Hull = struct {
    points: [4]Point = undefined,
    len: usize,
    pub fn init(points: []const Point) Hull {
        var result: Hull = .{ .len = points.len };
        @memcpy(result.points[0..points.len], points);
        return result;
    }
    fn reverse(self: *Hull) void {
        std.mem.reverse(Point, self.points[0..self.len]);
    }
};

fn convexHull(d: [4]f64) [2]Hull {
    const p0: Point = .{ .x = 0, .y = d[0] };
    const p1: Point = .{ .x = 1.0 / 3.0, .y = d[1] };
    const p2: Point = .{ .x = 2.0 / 3.0, .y = d[2] };
    const p3: Point = .{ .x = 1, .y = d[3] };
    const dist1 = d[1] - (2 * d[0] + d[3]) / 3;
    const dist2 = d[2] - (d[0] + 2 * d[3]) / 3;
    var result: [2]Hull = undefined;
    if (dist1 * dist2 < 0) {
        result = .{ Hull.init(&.{ p0, p1, p3 }), Hull.init(&.{ p0, p2, p3 }) };
    } else {
        const ratio = dist1 / dist2;
        result = .{ if (ratio >= 2) Hull.init(&.{ p0, p1, p3 }) else if (ratio <= 0.5) Hull.init(&.{ p0, p2, p3 }) else Hull.init(&.{ p0, p1, p2, p3 }), Hull.init(&.{ p0, p3 }) };
    }
    if ((if (dist1 != 0) dist1 else dist2) < 0) std.mem.swap(Hull, &result[0], &result[1]);
    return result;
}

fn clipHull(top: Hull, bottom: Hull, minimum: f64, maximum: f64) ?f64 {
    return if (top.points[0].y < minimum) clipHullPart(top, true, minimum) else if (bottom.points[0].y > maximum) clipHullPart(bottom, false, maximum) else top.points[0].x;
}

fn clipHullPart(part: Hull, top: bool, threshold: f64) ?f64 {
    var p = part.points[0];
    for (part.points[1..part.len]) |q| {
        if (if (top) q.y >= threshold else q.y <= threshold)
            return if (q.y == threshold) q.x else p.x + (threshold - p.y) * (q.x - p.x) / (q.y - p.y);
        p = q;
    }
    return null;
}

test "paired intersections: fat-line and implicit Bernstein retain both quadratic crossings" {
    const t = std.testing;
    // x=3t in both curves, y=6t(1-t) and y=1-6t(1-t).
    // Intersections solve t(1-t)=1/12 and therefore have y=1/2.
    const sources = [_]Source{
        .{ .cubic = .{ .p0 = .{ .x = 0, .y = 0 }, .p1 = .{ .x = 1, .y = 2 }, .p2 = .{ .x = 2, .y = 2 }, .p3 = .{ .x = 3, .y = 0 } }, .next = 0, .contour = 0, .operand = 0 },
        .{ .cubic = .{ .p0 = .{ .x = 0, .y = 1 }, .p1 = .{ .x = 1, .y = -1 }, .p2 = .{ .x = 2, .y = -1 }, .p3 = .{ .x = 3, .y = 1 } }, .next = 1, .contour = 1, .operand = 1 },
    };
    for ([_]bool{ false, true }) |implicit| {
        var builder: Builder = .{ .allocator = t.allocator, .scratch = t.allocator, .sources = &sources, .epsilon = 1e-10 };
        defer builder.deinit();
        if (implicit) {
            try t.expect(try implicit_form.addImplicitIntersections(&builder, sources[0].cubic, sources[1].cubic, 0, 1, false, 0, 1, 0, 1));
        } else {
            try addCurveIntersections(&builder, 0, 1);
        }
        try t.expectEqual(@as(usize, 2), builder.events.items.len);
        for (builder.events.items, [_]f64{ (1 - @sqrt(@as(f64, 2.0 / 3.0))) / 2, (1 + @sqrt(@as(f64, 2.0 / 3.0))) / 2 }) |event, expected| {
            try t.expectApproxEqAbs(expected, event.first.location.time, 1e-9);
            try t.expectApproxEqAbs(expected, event.second.location.time, 1e-9);
            try t.expectApproxEqAbs(@as(f64, 0.5), event.point.y, 1e-9);
        }
    }
}

test "spatial convergence bounds both whole spans, including returning handles" {
    const t = std.testing;
    const origin = Span{ .source = 0, .cubic = .line(.zero, .zero) };
    const neighbor = Span{ .source = 1, .cubic = .line(.zero, .{ .x = 0.3, .y = 0.4 }) };
    var loop = origin;
    loop.cubic.p1.x = 2;
    loop.cubic.p2.x = -2;
    const far = Span{ .source = 2, .cubic = .line(.{ .x = 0.4, .y = 0.4 }, .{ .x = 0.4, .y = 0.4 }) };
    try t.expect(origin.oneVertex(&neighbor, 0.5));
    try t.expect(!origin.oneVertex(&far, 0.5));
    try t.expect(!loop.oneVertex(&neighbor, 0.5));
    try t.expect(!neighbor.oneVertex(&loop, 0.5));
}
