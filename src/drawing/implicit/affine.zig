//! Exact affine implicit partition on an axis-aligned rectangle.
//! Detects affine relations via the Bernstein polynomial model, verifies exact
//! corner values and edge intersections with PointValues(2), and clips the box
//! into watertight CCW polygons with zero geometric error.
const std = @import("std");
const expr = @import("../expr.zig");
const g = @import("../geometry.zig");
const Path = @import("../path/Path.zig");
const implicit = @import("../implicit.zig");
const Allocator = std.mem.Allocator;
const Point = g.Point;

const Box = implicit.Box;
const Partition = implicit.Partition;

/// Build a closed CCW rectangle path for `box`.
pub fn rectPath(allocator: Allocator, box: Box) !Path {
    return Path.rectangle(
        allocator,
        .{ .x = box[0].lo, .y = box[1].lo },
        box[0].hi - box[0].lo,
        box[1].hi - box[1].lo,
    );
}

/// Attempt to partition `box` exactly when `left - right` is an affine function
/// on `box`. Returns `null` if the relation is nonlinear, uncertain, or estimated.
pub fn tryPartition(
    allocator: Allocator,
    bindings: expr.Bindings(2),
    relation_id: expr.Id,
    box: Box,
    remaining: *usize,
) !?Partition {
    const p = bindings.program;
    const rel = try p.relation(relation_id);
    const left_lit = try p.nodes[rel.left.index].comparisonLiteral();
    const right_lit = try p.nodes[rel.right.index].comparisonLiteral();

    var bounds = expr.Bounds(2).init(allocator, bindings, remaining);
    defer bounds.deinit();
    try bounds.start(box);

    const a = if (left_lit) |x| expr.Bounds(2).Value.constant(x) else bounds.evaluate(.{ .ref = rel.left }) catch |err| switch (err) {
        error.Subdivide => return null,
        else => return err,
    };
    const b = if (right_lit) |x| expr.Bounds(2).Value.constant(x) else bounds.evaluate(.{ .ref = rel.right }) catch |err| switch (err) {
        error.Subdivide => return null,
        else => return err,
    };
    if (a.estimated or b.estimated) return null;

    var diff = a.poly;
    diff.combine(.subtract, &b.poly) catch return null;
    if (diff.net.degree[0] > 1 or diff.net.degree[1] > 1) return null;

    const scale = diff.net.magnitude();
    const tol = 4096 * (std.math.floatEps(f64) * @max(1.0, scale) + std.math.floatMin(f64));
    if (diff.uncertainty > tol) return null;

    const nc = diff.net.corners(); // 00, 01, 11, 10
    const twist = (nc[0] + nc[2]) - (nc[1] + nc[3]);
    if (@abs(twist) > tol) return null;

    // Evaluate exact corner values in CCW box order: (x0,y0), (x1,y0), (x1,y1), (x0,y1).
    const corners = [4]Point{
        .{ .x = box[0].lo, .y = box[1].lo },
        .{ .x = box[0].hi, .y = box[1].lo },
        .{ .x = box[0].hi, .y = box[1].hi },
        .{ .x = box[0].lo, .y = box[1].hi },
    };
    var pts = expr.PointValues(2).init(allocator, bindings, remaining);
    defer pts.deinit();

    var vals: [4]f64 = undefined;
    var has_neg = false;
    var has_pos = false;
    var has_zero = false;
    for (corners, 0..) |pt, i| {
        const v = (try tryEvalDiff(&pts, rel, left_lit, right_lit, pt)) orelse return null;
        vals[i] = v;
        if (v < 0) has_neg = true else if (v > 0) has_pos = true else has_zero = true;
    }

    // All four corners zero => constant zero plateau on the box.
    if (!has_neg and !has_pos) {
        return .{
            .negative = Path.init(allocator),
            .positive = Path.init(allocator),
            .zero = try rectPath(allocator, box),
            .zero_is_thin = false,
            .has_zero = true,
            .max_boundary_error = 0,
            .estimated = false,
        };
    }

    // Single side (possibly touching zero on a boundary corner or edge).
    if (!has_neg or !has_pos) {
        const whole = try rectPath(allocator, box);
        return .{
            .negative = if (has_neg) whole else Path.init(allocator),
            .positive = if (has_pos) whole else Path.init(allocator),
            .zero = Path.init(allocator),
            .zero_is_thin = true,
            .has_zero = has_zero,
            .max_boundary_error = 0,
            .estimated = false,
        };
    }

    // Compute exact edge crossings on strictly sign-changing sides.
    var crossings: [4]?Point = .{ null, null, null, null };
    var cut_pts: [2]Point = undefined;
    var cut_len: usize = 0;
    for (0..4) |i| {
        const j = (i + 1) & 3;
        if (vals[i] == 0 and cut_len < 2) {
            cut_pts[cut_len] = corners[i];
            cut_len += 1;
        }
        if ((vals[i] < 0 and vals[j] > 0) or (vals[i] > 0 and vals[j] < 0)) {
            const eval: DiffEval = .{ .pts = &pts, .rel = rel, .left_lit = left_lit, .right_lit = right_lit };
            const c = try refineAxisEdge(eval, corners[i], vals[i], corners[j], vals[j], 60, 1e-14);
            crossings[i] = c;
            if (cut_len < 2) {
                cut_pts[cut_len] = c;
                cut_len += 1;
            }
        }
    }

    // Double-check linearity along the cut segment so a subtle nonlinear
    // function on a tiny box cannot sneak through the affine path.
    if (cut_len == 2) {
        for ([_]f64{ 1.0 / 3.0, 2.0 / 3.0 }) |t_sample| {
            const pt = Point.lerp(cut_pts[0], cut_pts[1], t_sample);
            const mv = (try tryEvalDiff(&pts, rel, left_lit, right_lit, pt)) orelse return null;
            if (@abs(mv) > 1e-11 * @max(1.0, scale)) return null;
        }
    }

    var neg = try buildClippedPoly(allocator, corners, vals, crossings, true);
    errdefer neg.deinit();
    var pos = try buildClippedPoly(allocator, corners, vals, crossings, false);
    errdefer pos.deinit();

    return .{
        .negative = neg,
        .positive = pos,
        .zero = Path.init(allocator),
        .zero_is_thin = true,
        .has_zero = true,
        .max_boundary_error = 0,
        .estimated = false,
    };
}

const DiffEval = struct {
    pts: *expr.PointValues(2),
    rel: expr.Relation,
    left_lit: ?f64,
    right_lit: ?f64,

    pub fn tryEval(self: DiffEval, p: Point) !?f64 {
        return tryEvalDiff(self.pts, self.rel, self.left_lit, self.right_lit, p);
    }
};

fn tryEvalDiff(
    pts: *expr.PointValues(2),
    rel: expr.Relation,
    left_lit: ?f64,
    right_lit: ?f64,
    p: Point,
) !?f64 {
    return evalDiff(pts, rel, left_lit, right_lit, p) catch |err| switch (err) {
        error.DivisionByZero, error.NonFinite => null,
        else => return err,
    };
}

fn evalDiff(
    pts: *expr.PointValues(2),
    rel: expr.Relation,
    left_lit: ?f64,
    right_lit: ?f64,
    p: Point,
) !f64 {
    try pts.start(.{ p.x, p.y });
    const lv = if (left_lit) |x| x else try pts.evaluate(.{ .ref = rel.left });
    const rv = if (right_lit) |x| x else try pts.evaluate(.{ .ref = rel.right });
    const d = lv - rv;
    if (!std.math.isFinite(d)) return error.NonFinite;
    return d;
}

/// Refine the root along an axis-aligned edge, preserving the constant coordinate bit-for-bit.
pub fn refineAxisEdge(
    eval: anytype,
    a: Point,
    va: f64,
    b: Point,
    vb: f64,
    max_iters: usize,
    rel_tol: f64,
) !Point {
    const horizontal = a.y == b.y;
    const fixed = if (horizontal) a.y else a.x;
    var lo = if (horizontal) a.x else a.y;
    var hi = if (horizontal) b.x else b.y;
    var flo = va;
    var fhi = vb;
    if (lo > hi) {
        std.mem.swap(f64, &lo, &hi);
        std.mem.swap(f64, &flo, &fhi);
    }

    // Secant estimate + safeguarded bisection to binary64 precision.
    var iter: usize = 0;
    while (iter < max_iters) : (iter += 1) {
        const span = hi - lo;
        if (span <= rel_tol * @max(1.0, @abs(lo), @abs(hi))) break;
        const mid_b = lo + span * 0.5;
        if (!(lo < mid_b and mid_b < hi)) break;
        const cand = if (iter % 2 == 0 and fhi != flo) blk: {
            const t = flo / (flo - fhi);
            const s = lo + span * std.math.clamp(t, 0.05, 0.95);
            break :blk if (lo < s and s < hi) s else mid_b;
        } else mid_b;

        const pt: Point = if (horizontal) .{ .x = cand, .y = fixed } else .{ .x = fixed, .y = cand };
        const fc = (try eval.tryEval(pt)) orelse break;
        if (fc == 0) return pt;
        if ((flo < 0) == (fc < 0)) {
            lo = cand;
            flo = fc;
        } else {
            hi = cand;
            fhi = fc;
        }
    }
    const final_coord = lo + (hi - lo) * 0.5;
    return if (horizontal) .{ .x = final_coord, .y = fixed } else .{ .x = fixed, .y = final_coord };
}

fn buildClippedPoly(
    allocator: Allocator,
    corners: [4]Point,
    vals: [4]f64,
    crossings: [4]?Point,
    keep_neg: bool,
) !Path {
    var ring: [6]Point = undefined;
    var len: usize = 0;
    for (0..4) |i| {
        const keep = if (keep_neg) vals[i] <= 0 else vals[i] >= 0;
        if (keep) appendUnique(&ring, &len, corners[i]);
        if (crossings[i]) |c| appendUnique(&ring, &len, c);
    }
    if (len > 1 and ring[0].eql(ring[len - 1])) len -= 1;

    var path = Path.init(allocator);
    errdefer path.deinit();
    if (len < 3) return path;
    try path.moveTo(ring[0]);
    for (ring[1..len]) |pt| try path.lineTo(pt);
    try path.close();
    return path;
}

fn appendUnique(ring: *[6]Point, len: *usize, p: Point) void {
    if (len.* > 0 and ring[len.* - 1].eql(p)) return;
    ring[len.*] = p;
    len.* += 1;
}
