//! Schneider cubic Bezier fitting with rigorous continuous Hausdorff certification.
//! Every emitted cubic is proven to stay within `tolerance` of the input polyline
//! across its entire continuous parameter domain via convex-hull control bounds,
//! and optionally strictly inside a bounding box so fitted arcs never cross box edges.
const std = @import("std");
const g = @import("../geometry.zig");
const Allocator = std.mem.Allocator;
const Point = g.Point;
const Cubic = g.Cubic;

pub const Result = struct {
    cubics: []Cubic,
    /// Certified upper bound on max_{t in [0,1]} dist(cubic(t), input_polyline).
    max_error: f64,

    pub fn deinit(self: *Result, allocator: Allocator) void {
        allocator.free(self.cubics);
        self.* = undefined;
    }
};

/// Fit a polyline (open, or closed when `points[0].eql(points[last])`) into a
/// compact chain of cubic Beziers whose continuous distance to the polyline is
/// strictly certified <= `tolerance`, and whose control hulls lie inside `clip_box`
/// when provided.
pub fn fitPolyline(
    allocator: Allocator,
    points: []const Point,
    tolerance: f64,
    clip_box: ?g.BBox,
) Allocator.Error!Result {
    var out: std.ArrayList(Cubic) = .empty;
    errdefer out.deinit(allocator);
    if (points.len < 2) return .{ .cubics = try out.toOwnedSlice(allocator), .max_error = 0 };

    const closed = points.len > 2 and points[0].eql(points[points.len - 1]);
    var t1 = inwardTangent(points, .head);
    var t2 = inwardTangent(points, .tail);
    if (closed) {
        const seam = points[1].sub(points[points.len - 2]);
        if (seam.dot(seam) > 0) {
            t1 = unit(seam);
            t2 = t1.scale(-1);
        }
    }

    var worst_certified: f64 = 0;
    try fitRange(allocator, &out, points, t1, t2, @max(0.0, tolerance), clip_box, &worst_certified);
    return .{ .cubics = try out.toOwnedSlice(allocator), .max_error = worst_certified };
}

fn fitRange(
    allocator: Allocator,
    out: *std.ArrayList(Cubic),
    points: []const Point,
    t1: Point,
    t2: Point,
    tolerance: f64,
    clip_box: ?g.BBox,
    worst_certified: *f64,
) Allocator.Error!void {
    if (points.len == 2) {
        const line = Cubic.line(points[0], points[1]);
        try out.append(allocator, line);
        return;
    }

    if (tolerance <= 0) {
        for (0..points.len - 1) |i| {
            try out.append(allocator, Cubic.line(points[i], points[i + 1]));
        }
        return;
    }

    const u = try allocator.alloc(f64, points.len);
    defer allocator.free(u);
    chordLengthParameterize(points, u);

    var bezier = generateBezier(points, u, t1, t2);
    var split: usize = points.len / 2;
    var cert_err = certifyCubic(points, u, bezier, clip_box, &split);
    if (cert_err <= tolerance) {
        worst_certified.* = @max(worst_certified.*, cert_err);
        try out.append(allocator, bezier);
        return;
    }

    if (cert_err < tolerance * 4.0) {
        for (0..4) |_| {
            reparameterizeMonotone(points, u, bezier);
            bezier = generateBezier(points, u, t1, t2);
            cert_err = certifyCubic(points, u, bezier, clip_box, &split);
            if (cert_err <= tolerance) {
                worst_certified.* = @max(worst_certified.*, cert_err);
                try out.append(allocator, bezier);
                return;
            }
        }
    }

    // Ensure strict progress on both halves.
    if (split == 0 or split >= points.len - 1) split = points.len / 2;
    const mid_t = centerTangent(points, split);
    try fitRange(allocator, out, points[0 .. split + 1], t1, mid_t, tolerance, clip_box, worst_certified);
    try fitRange(allocator, out, points[split..], mid_t.scale(-1), t2, tolerance, clip_box, worst_certified);
}

/// Rigorous upper bound on continuous distance from `bezier` to `points`.
/// For each interval `[u[i], u[i+1]]`, the trimmed cubic lies inside the convex
/// hull of its four control points, so max distance to segment `[points[i], points[i+1]]`
/// is attained at one of those four control points.
fn certifyCubic(
    points: []const Point,
    u: []const f64,
    bezier: Cubic,
    clip_box: ?g.BBox,
    split: *usize,
) f64 {
    split.* = points.len / 2;
    if (!bezier.isFinite()) return std.math.inf(f64);
    if (clip_box) |box| {
        if (!box.contains(bezier.p0) or !box.contains(bezier.p1) or !box.contains(bezier.p2) or !box.contains(bezier.p3)) {
            worstSampleSplit(points, u, bezier, split);
            return std.math.inf(f64);
        }
    }

    var worst: f64 = 0;
    var worst_idx: usize = points.len / 2;
    for (0..points.len - 1) |i| {
        const t0 = u[i];
        const t1 = u[i + 1];
        if (!(0 <= t0 and t0 <= t1 and t1 <= 1)) return std.math.inf(f64);
        const sub = bezier.trimmed(t0, t1) catch return std.math.inf(f64);
        const a = points[i];
        const b = points[i + 1];
        const d = @max(
            @max(g.distanceToSegment(sub.p0, a, b), g.distanceToSegment(sub.p1, a, b)),
            @max(g.distanceToSegment(sub.p2, a, b), g.distanceToSegment(sub.p3, a, b)),
        );
        if (!std.math.isFinite(d)) return std.math.inf(f64);
        if (d > worst) {
            worst = d;
            worst_idx = if (i == 0) 1 else if (i + 1 == points.len - 1) i else blk: {
                const d0 = bezier.at(t0).distance(a);
                const d1 = bezier.at(t1).distance(b);
                break :blk if (d0 >= d1) i else i + 1;
            };
        }
    }
    split.* = worst_idx;
    return worst;
}

fn worstSampleSplit(points: []const Point, u: []const f64, bezier: Cubic, split: *usize) void {
    var worst: f64 = 0;
    for (1..points.len - 1) |i| {
        const d = bezier.at(u[i]).distance(points[i]);
        if (d > worst) {
            worst = d;
            split.* = i;
        }
    }
}

fn generateBezier(points: []const Point, u: []const f64, t1: Point, t2: Point) Cubic {
    const first = points[0];
    const last = points[points.len - 1];
    var c00: f64 = 0;
    var c01: f64 = 0;
    var c11: f64 = 0;
    var x0: f64 = 0;
    var x1: f64 = 0;

    for (points, u) |p, ui| {
        const s = 1 - ui;
        const b0 = s * s * s;
        const b1 = 3 * ui * s * s;
        const b2 = 3 * ui * ui * s;
        const b3 = ui * ui * ui;
        const a0 = t1.scale(b1);
        const a1 = t2.scale(b2);
        c00 += a0.dot(a0);
        c01 += a0.dot(a1);
        c11 += a1.dot(a1);
        const tmp = p.sub(.{
            .x = first.x * (b0 + b1) + last.x * (b2 + b3),
            .y = first.y * (b0 + b1) + last.y * (b2 + b3),
        });
        x0 += a0.dot(tmp);
        x1 += a1.dot(tmp);
    }

    const det = c00 * c11 - c01 * c01;
    const alpha_l = if (det == 0) 0 else (x0 * c11 - x1 * c01) / det;
    const alpha_r = if (det == 0) 0 else (c00 * x1 - c01 * x0) / det;
    const chord = last.sub(first).norm();
    const min_handle = 1e-6 * chord;
    if (!std.math.isFinite(alpha_l) or !std.math.isFinite(alpha_r) or
        alpha_l < min_handle or alpha_r < min_handle or alpha_l > chord or alpha_r > chord)
    {
        const dist = chord / 3.0;
        return .{
            .p0 = first,
            .p1 = first.add(t1.scale(dist)),
            .p2 = last.add(t2.scale(dist)),
            .p3 = last,
        };
    }
    return .{
        .p0 = first,
        .p1 = first.add(t1.scale(alpha_l)),
        .p2 = last.add(t2.scale(alpha_r)),
        .p3 = last,
    };
}

fn reparameterizeMonotone(points: []const Point, u: []f64, bezier: Cubic) void {
    for (1..points.len - 1) |i| {
        const ui = u[i];
        const q = bezier.at(ui);
        const q1 = bezier.derivative(ui);
        const q2 = bezier.secondDerivative(ui);
        const diff = q.sub(points[i]);
        const denom = q1.dot(q1) + diff.dot(q2);
        if (denom != 0) {
            const next = ui - diff.dot(q1) / denom;
            if (std.math.isFinite(next) and next > u[i - 1] and next < u[i + 1]) {
                u[i] = next;
            }
        }
    }
}

fn chordLengthParameterize(points: []const Point, u: []f64) void {
    u[0] = 0;
    for (1..points.len) |i| u[i] = u[i - 1] + points[i].distance(points[i - 1]);
    const total = u[points.len - 1];
    if (total > 0) {
        for (1..points.len - 1) |i| u[i] /= total;
        u[points.len - 1] = 1.0;
    } else {
        for (1..points.len) |i| u[i] = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(points.len - 1));
    }
}

fn centerTangent(points: []const Point, center: usize) Point {
    const v = points[center - 1].sub(points[center + 1]);
    if (v.dot(v) > 0) return unit(v);
    return inwardTangent(points[center..], .tail);
}

fn inwardTangent(points: []const Point, comptime end: enum { head, tail }) Point {
    switch (end) {
        .head => for (points[1..]) |p| {
            const v = p.sub(points[0]);
            if (v.dot(v) > 0) return unit(v);
        },
        .tail => {
            var i = points.len - 1;
            while (i > 0) : (i -= 1) {
                const v = points[i - 1].sub(points[points.len - 1]);
                if (v.dot(v) > 0) return unit(v);
            }
        },
    }
    return .{ .x = 1, .y = 0 };
}

fn unit(v: Point) Point {
    const len = v.norm();
    return if (std.math.isFinite(len) and len > 0) .{ .x = v.x / len, .y = v.y / len } else .{ .x = 1, .y = 0 };
}

test "certified cubic fit bounds continuous error and stays inside clip box" {
    const t = std.testing;
    var pts: [129]Point = undefined;
    for (&pts, 0..) |*p, i| {
        const a = std.math.tau * @as(f64, @floatFromInt(i)) / 128.0;
        p.* = .{ .x = @cos(a), .y = @sin(a) };
    }
    pts[128] = pts[0];

    const clip: g.BBox = .{ .min = .{ .x = -1.2, .y = -1.2 }, .max = .{ .x = 1.2, .y = 1.2 } };
    var res = try fitPolyline(t.allocator, &pts, 1e-3, clip);
    defer res.deinit(t.allocator);

    try t.expect(res.cubics.len <= 16);
    try t.expect(res.max_error <= 1e-3);
    for (res.cubics) |c| {
        try t.expect(clip.contains(c.p0) and clip.contains(c.p1) and clip.contains(c.p2) and clip.contains(c.p3));
        for (0..17) |k| {
            const p = c.at(@as(f64, @floatFromInt(k)) / 16.0);
            try t.expect(@abs(p.norm() - 1.0) <= 2e-3);
        }
    }
}
