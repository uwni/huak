//! Topology of certified single graphs in one convex cell. Distinct
//! exits are already sorted in positive boundary order.
const std = @import("std");
const B = @import("../../algebra.zig").Bounds;
const g = @import("../../geometry.zig");
const Chart = @import("Chart.zig");
const Cell = @import("Cell.zig");
const Exit = @import("Boundary.zig").Exit;
const implicit = @import("implicit.zig");
const Joint = @import("Joint.zig");

/// In a transverse arrangement two independent equations fix a
/// vertex. Equations in their equivalence closure add no constraint.
/// Use the same disjoint sets as the lift solver. The two operands
/// name continuous fields, independently of the number of charts.
fn equalityRank(cell: *const Cell, exits: []const Exit) !?usize {
    for (exits) |e| {
        const s = cell.cuts.items[e.cut].support;
        if (s != .depth or s.depth.over >= cell.inks) return null;
    }
    if (cell.inks > std.math.maxInt(i32) / 2) return error.GeometryWorkLimit;
    try cell.ctx.debit(2 * cell.inks + exits.len);
    const storage = try cell.a.alloc(i32, 2 * cell.inks);
    defer cell.a.free(storage);
    const forest = @import("../../Forest.zig").init(storage);
    var rank: usize = 0;
    for (exits) |e| {
        const row = cell.cuts.items[e.cut].support.depth;
        const ids = row.identities(cell.inks);
        rank += @intFromBool(forest.join(@intCast(ids[0]), @intCast(ids[1])));
    }
    return rank;
}

/// Starting with f(a)=g(b)=0, enclose f on the whole graph g=0.
/// For example if g_y excludes zero then df/dx=det(D(f,g))/g_y.
/// The anchor uses the segment ab; both derivative boxes enclose
/// the entire cell, including one-sided derivatives at trims.
fn apart(f: Chart.Field, h: Chart.Field, det: B, a: Chart.Vec, b: Chart.Vec, end: Chart.Vec) bool {
    const base = f.gradient.dot(b.sub(a));
    if (!base.finite() or base.contains(0)) return false;
    for (0..2) |i| {
        const denom = h.component(1 - i);
        if (denom.contains(0)) continue;
        const run = if (i == 0) b.x.hull(end.x).sub(b.x) else b.y.hull(end.y).sub(b.y);
        const d = Chart.divide(if (i == 0) det else det.neg(), denom);
        const bound = base.add(d.mul(run));
        if (bound.finite() and !bound.contains(0)) return true;
    }
    return false;
}

/// A nonzero determinant bounds the number of crossings by one.
/// Interleaved endpoints force that crossing. Multiple crossings
/// are permitted only with a proof they are the same vertex.
/// Otherwise all pairs must be separated, including nested arcs.
pub fn intersects(cell: *Cell, exits: []const Exit, box: g.BBox, small: bool, grouped: bool) !?bool {
    if (!grouped) {
        if (transverse(cell, exits, box)) |v| return v else |err| if (err != error.Refine) return err;
    }
    if (!small) return null;
    return @import("incidence.zig").classify(cell, exits, box) catch |err| return if (err == error.WorkLimit) error.GeometryWorkLimit else err;
}

fn transverse(cell: *Cell, exits: []const Exit, box: g.BBox) !bool {
    const n = exits.len / 2;
    const cuts = cell.cuts.items;
    var meets: ?bool = null;
    for (exits, 0..) |e, i| {
        const x = &cuts[e.cut];
        if (i == x.last) continue;
        try cell.ctx.debit(i);
        for (exits[0..i], 0..) |other, j| {
            const y = &cuts[other.cut];
            if (j == y.last) continue;
            const alternates = i < y.last and y.last < x.last;
            if (alternates and meets == false) return error.Refine;
            const f = x.enclosure;
            const h = y.enclosure;
            const d = f.gradient.cross(h.gradient);
            if (!d.finite()) return error.Refine;
            const hit = if (!d.contains(0) or independent(f.gradient, h.gradient)) alternates else blk: {
                if (alternates) return error.Refine;
                const a = e.position(box);
                const b = other.position(box);
                if (apart(f, h, d, a, b, exits[y.last].position(box)) or apart(h, f, d.neg(), b, a, exits[x.last].position(box))) break :blk false;
                return error.Refine;
            };
            if (meets != null and meets.? != hit) return error.Refine;
            meets = hit;
        }
    }
    if (meets != true) return false;
    // Without contact all pairs alternate, hence the first half
    // contains exactly one exit of each graph. Two transverse
    // constraints already determine a point in the plane.
    if (n > 2 and (try equalityRank(cell, exits[0..n])) != 2 and !try implicit.concurrent(cell, exits[0..n])) return error.Refine;
    return true;
}

/// A point gradient is exact. The interval determinant can still
/// straddle zero through cancellation in the two products.
fn independent(a: Chart.Vec, b: Chart.Vec) bool {
    for ([_]B{ a.x, a.y, b.x, b.y }) |v| if (v.low != v.high) return false;
    return g.crossSign(.zero, .{ .x = a.x.low, .y = a.y.low }, .zero, .{ .x = b.x.low, .y = b.y.low }) != .eq;
}

pub const Vertex = struct {
    region: Chart.Vec,
    point: g.Point,
    pivots: [2]?struct { cut: usize, clocks: Joint.Parameters } = @splat(null),

    pub fn clocksFor(self: *const Vertex, id: usize) ?Joint.Parameters {
        for (self.pivots) |item| if (item) |it| {
            if (it.cut == id) return it.clocks;
        };
        return null;
    }
};

fn size(p: Chart.Vec) f64 {
    return B.up(B.up(p.x.high - p.x.low) + B.up(p.y.high - p.y.low));
}

/// Contract a proved crossing, never infer a crossing from convergence.
/// Both material systems are reduced about the same center. Each row
/// gives A·(p-m) + b = 0 for some coefficients in the enclosed intervals.
/// Cramer's rule therefore bounds the next joint box whenever all the
/// matrices are nonsingular (interval Newton with slope enclosures).
fn contract(cell: *const Cell, ids: [2]usize, result: *Vertex, target: f64) !void {
    var rows: [2]?Joint = undefined;
    var local: [2][2]Chart.View = undefined;
    var p = result.region;
    for (0..cell.ctx.max_depth) |iteration| {
        try cell.ctx.debit(rows.len);
        const mid = g.Point{ .x = std.math.lerp(p.x.low, p.x.high, 0.5), .y = std.math.lerp(p.y.low, p.y.high, 0.5) };
        const center = Chart.Vec.point(mid);
        var eq: [2]Chart.Field = undefined;
        for (ids, &rows, &local, &eq) |id, *row, *views, *f| {
            const cut = &cell.cuts.items[id];
            if (cut.support == .section) {
                f.* = cut.support.section.field(center);
                continue;
            }
            if (iteration == 0) row.* = try cell.joint(id, mid);
            const j = if (row.*) |*r| r else return error.Refine;
            const clocks = j.parameters(p) orelse return error.Refine;
            j.* = try j.reanchor(cell.ctx, p, center, clocks, views, false) orelse return error.Refine;
            f.* = j.equation;
        }
        const a, const b = eq;
        const det = a.gradient.cross(b.gradient);
        if (det.contains(0)) return error.Refine;
        const d = a.gradient.scale(b.value).sub(b.gradient.scale(a.value)).right();
        const q = center.add(d.scale(Chart.divide(B.point(1), det)));
        const old = size(p);
        p.x = Chart.intersect(p.x, q.x) orelse return error.Refine;
        p.y = Chart.intersect(p.y, q.y) orelse return error.Refine;
        const width = size(p);
        if (width <= target) {
            for (ids, &rows, &result.pivots) |id, *row, *pivot| {
                if (cell.cuts.items[id].support != .section) {
                    pivot.* = .{ .cut = id, .clocks = row.*.?.parameters(p) orelse return error.Refine };
                }
            }
            result.region = p;
            return;
        }
        if (!(width < old)) return error.Refine;
    }
    return error.Refine;
}

/// A unique vertex is already proved. At its position p the two
/// mean-value equations are f·(p-a) = h·(p-b) = 0. Eliminate with
/// interval rows, just as for the boundary roots in Joint. Intersect
/// all independent enclosures before choosing the drawing coordinate.
pub fn vertex(cell: *const Cell, exits: []const Exit, box: g.BBox, tol: f64) !Vertex {
    const cuts = cell.cuts.items;
    const a = exits[0].position(box);
    const f = cuts[exits[0].cut].enclosure.gradient;
    var region = cell.projection;
    var pivot: ?usize = null;
    for (exits[1..], 1..) |e, i| {
        if (cuts[e.cut].last == i) continue;
        const h = cuts[e.cut].enclosure.gradient;
        const d = f.cross(h);
        if (d.contains(0)) continue;
        if (pivot == null) pivot = e.cut;
        const b = e.position(box);
        const p = a.add(f.right().scale(Chart.divide(h.dot(a.sub(b)), d)));
        if (!p.x.finite() or !p.y.finite()) continue;
        region.x = Chart.intersect(region.x, p.x) orelse return error.Refine;
        region.y = Chart.intersect(region.y, p.y) orelse return error.Refine;
    }
    // A long chord reserves half its error budget for curvature.
    // Within the remaining enclosure maximize clearance to the sides
    // of the box independently on the two axes.
    var result = Vertex{ .region = region, .point = undefined };
    if (size(region) >= tol or (B.up(box.width() + box.height()) >= tol and size(region) > tol * 0.5)) {
        try contract(cell, .{ exits[0].cut, pivot orelse return error.Refine }, &result, tol * 0.5);
        region = result.region;
    }
    const center = box.min.lerp(box.max, 0.5);
    const point = g.Point{ .x = std.math.clamp(center.x, region.x.low, region.x.high), .y = std.math.clamp(center.y, region.y.low, region.y.high) };
    if (point.x <= box.min.x or point.x >= box.max.x or point.y <= box.min.y or point.y >= box.max.y) return error.Refine;
    result.point = point;
    return result;
}
