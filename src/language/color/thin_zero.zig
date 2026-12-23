//! Region mask helpers and measure-zero equality branch detection for 2D fields.
const std = @import("std");
const g = @import("drawing").geometry;
const Path = @import("drawing").Path;
const region_ops = @import("drawing").region;
const implicit = @import("drawing").implicit;
const expr = @import("drawing").expr;
const subdivision = @import("drawing").subdivision;
const Field = @import("drawing").style.linearize.Field;
const logic = @import("../symbolic/boolean.zig");
const leaf_query = @import("leaf_query.zig");
const Allocator = std.mem.Allocator;

const Box = Field.Patch.Box;

pub fn rectPath(allocator: Allocator, box: Box) !Path {
    var path = Path.init(allocator);
    errdefer path.deinit();
    const x0 = box[0].lo;
    const x1 = box[0].hi;
    const y0 = box[1].lo;
    const y1 = box[1].hi;
    try path.moveTo(.{ .x = x0, .y = y0 });
    try path.lineTo(.{ .x = x1, .y = y0 });
    try path.lineTo(.{ .x = x1, .y = y1 });
    try path.lineTo(.{ .x = x0, .y = y1 });
    try path.close();
    return path;
}

pub fn maskFor(
    allocator: Allocator,
    part: *const implicit.Partition,
    op: expr.Comparison,
    truth: bool,
    region_opts: region_ops.Options,
) !Path {
    const eff: expr.Comparison = if (truth) op else op.negate();
    return switch (eff) {
        .less => part.negative.clone(allocator),
        .greater => part.positive.clone(allocator),
        .equal => part.zero.clone(allocator),
        .less_equal => uniteOptional(allocator, part.negative, part.zero, region_opts),
        .greater_equal => uniteOptional(allocator, part.positive, part.zero, region_opts),
        .not_equal => uniteOptional(allocator, part.negative, part.positive, region_opts),
    };
}

fn uniteOptional(allocator: Allocator, a: Path, b: Path, opts: region_ops.Options) !Path {
    if (a.segments.len == 0) return b.clone(allocator);
    if (b.segments.len == 0) return a.clone(allocator);
    return region_ops.combine(allocator, a, b, .unite, opts);
}

pub fn findInteriorPoint(clip: *const Path, bbox: g.BBox) !?g.Point {
    const cx = subdivision.midpoint(bbox.min.x, bbox.max.x);
    const cy = subdivision.midpoint(bbox.min.y, bbox.max.y);
    const center: g.Point = .{ .x = cx, .y = cy };
    if ((try region_ops.windingAt(clip.*, center)) != 0) return center;
    for ([_]usize{ 3, 7 }) |grid| {
        for (1..grid) |i| for (1..grid) |j| {
            const px = std.math.lerp(bbox.min.x, bbox.max.x, @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(grid)));
            const py = std.math.lerp(bbox.min.y, bbox.max.y, @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(grid)));
            const pt: g.Point = .{ .x = px, .y = py };
            if ((try region_ops.windingAt(clip.*, pt)) != 0) return pt;
        };
    }
    return null;
}

/// Check whether a measure-zero `{g == 0}` set inside `clip` carries a color
/// differing from the complementary `{g != 0}` branch by more than `options.tolerance`.
/// Returns `error.UnrepresentablePoint` when an isolated thin color is detected.
pub fn checkThinZero(
    allocator: Allocator,
    clip: *const Path,
    bbox: g.BBox,
    facts: []const ?bool,
    test_id: logic.Id,
    r: expr.Relation,
    part: *const implicit.Partition,
    eq_truth: bool,
    options: Field.Options,
    function: anytype,
    points: anytype,
    domain_box: Box,
) !void {
    const eq_facts = try allocator.dupe(?bool, facts);
    defer allocator.free(eq_facts);
    eq_facts[test_id] = eq_truth;
    const ne_facts = try allocator.dupe(?bool, facts);
    defer allocator.free(ne_facts);
    ne_facts[test_id] = !eq_truth;

    var eq_eval: leaf_query.LeafPoints(@TypeOf(function), @TypeOf(points)) = .{
        .function = function,
        .points = points,
        .facts = eq_facts,
    };
    var ne_eval: leaf_query.LeafPoints(@TypeOf(function), @TypeOf(points)) = .{
        .function = function,
        .points = points,
        .facts = ne_facts,
    };

    var tested: usize = 0;
    const sources = [_]Path{ part.negative, part.positive };
    for (sources) |src| {
        var cur: g.Point = .zero;
        var it = src.segments.iterator();
        while (it.next()) |seg| {
            const pt = switch (seg) {
                .move => |p| blk: {
                    cur = p;
                    break :blk p;
                },
                .line => |p| blk: {
                    const mid = g.Point{ .x = 0.5 * (cur.x + p.x), .y = 0.5 * (cur.y + p.y) };
                    cur = p;
                    break :blk mid;
                },
                .cubic => |c| blk: {
                    const mid = (g.Cubic{ .p0 = cur, .p1 = c.c1, .p2 = c.c2, .p3 = c.end }).at(0.5);
                    cur = c.end;
                    break :blk mid;
                },
                .arc => |a| blk: {
                    const mid = (Path.Curve{ .arc = a }).at(0.5);
                    cur = a.end;
                    break :blk mid;
                },
                .close => continue,
            };
            if (!try pointNearClip(clip, bbox, pt, options.boundary_tolerance)) continue;
            if (!try isNearZero(points, r, pt, domain_box, options.boundary_tolerance)) continue;
            tested += 1;
            try checkProbe(&eq_eval, &ne_eval, pt, options.tolerance);
            if (tested >= 16) break;
        }
        if (tested >= 16) break;
    }

    if (tested == 0) {
        const probes = [_]g.Point{
            .{ .x = subdivision.midpoint(bbox.min.x, bbox.max.x), .y = subdivision.midpoint(bbox.min.y, bbox.max.y) },
            bbox.min,
            bbox.max,
            .{ .x = bbox.min.x, .y = bbox.max.y },
            .{ .x = bbox.max.x, .y = bbox.min.y },
        };
        for (probes) |pt| {
            if (!try isNearZero(points, r, pt, domain_box, options.boundary_tolerance)) continue;
            try checkProbe(&eq_eval, &ne_eval, pt, options.tolerance);
        }
    }
}

fn checkProbe(eq_eval: anytype, ne_eval: anytype, pt: g.Point, tolerance: f64) !void {
    const c_eq = eq_eval.evaluate(.{ pt.x, pt.y }) catch |err| switch (err) {
        error.OutOfMemory, error.ExpressionLimit => return err,
        else => return error.UnrepresentablePoint,
    };
    const c_ne = ne_eval.evaluate(.{ pt.x, pt.y }) catch |err| switch (err) {
        error.OutOfMemory, error.ExpressionLimit => return err,
        else => return error.UnrepresentablePoint,
    };
    if (c_eq.maxDiff(c_ne) > tolerance) return error.UnrepresentablePoint;
}

fn isNearZero(points: anytype, r: expr.Relation, pt: g.Point, box: Box, boundary_tol: f64) !bool {
    const x = std.math.clamp(pt.x, box[0].lo, box[0].hi);
    const y = std.math.clamp(pt.y, box[1].lo, box[1].hi);
    try points.state.start(.{ x, y });
    const l = points.state.scalars.evaluate(.{ .ref = r.left }) catch |err| switch (err) {
        error.OutOfMemory, error.ExpressionLimit => return err,
        else => return false,
    };
    const rv = points.state.scalars.evaluate(.{ .ref = r.right }) catch |err| switch (err) {
        error.OutOfMemory, error.ExpressionLimit => return err,
        else => return false,
    };
    const scale = @max(1.0, @abs(l), @abs(rv));
    return @abs(l - rv) <= @max(1e-9, boundary_tol * 4.0) * scale;
}

fn pointNearClip(clip: *const Path, bbox: g.BBox, pt: g.Point, tol: f64) !bool {
    const pad = @max(1e-9, tol);
    if (pt.x < bbox.min.x - pad or pt.x > bbox.max.x + pad or pt.y < bbox.min.y - pad or pt.y > bbox.max.y + pad) return false;
    if ((try region_ops.windingAt(clip.*, pt)) != 0) return true;
    const offsets = [_][2]f64{ .{ pad, 0 }, .{ -pad, 0 }, .{ 0, pad }, .{ 0, -pad } };
    for (offsets) |d| {
        if ((try region_ops.windingAt(clip.*, .{ .x = pt.x + d[0], .y = pt.y + d[1] })) != 0) return true;
    }
    return false;
}
