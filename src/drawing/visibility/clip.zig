//! Subtract the portion of one projected triangle above another.
//! Intersect the XY footprints first. Only the common polygon is used
//! for depth comparisons, avoiding extrapolation on very thin facets.
const std = @import("std");
const g = @import("../geometry.zig");
const Facet = @import("Facet.zig");
const Point = g.Point;
const Triangle = Facet.Triangle;

const Line = union(enum) {
    edge: [2]Point,
    depth: struct { over: *const Facet, under: *const Facet },

    fn value(line: Line, p: Point) !f128 {
        return switch (line) {
            .depth => |z| try z.over.difference(z.under, p),
            .edge => |e| blk: {
                const sign = g.orientation(e[0], e[1], p);
                if (sign == .eq) break :blk 0;
                const v = Facet.determinant(e[0], e[1], p);
                if (std.math.order(v, 0) != sign) return error.PrecisionRange;
                break :blk v;
            },
        };
    }
};

const Points = std.ArrayList(Point);
const Allocator = std.mem.Allocator;

/// Convex remainders of a single source facet. Splitting each remainder
/// into triangles between cuts introduces diagonals that later masks split
/// again. Keep only true half-plane cuts until the whole pass is complete.
pub const Batch = struct {
    points: Points = .empty,
    ends: std.ArrayList(usize) = .empty,

    pub fn deinit(self: *Batch, a: Allocator) void {
        self.points.deinit(a);
        self.ends.deinit(a);
    }

    pub fn clear(self: *Batch) void {
        self.points.clearRetainingCapacity();
        self.ends.clearRetainingCapacity();
    }

    pub fn add(self: *Batch, a: Allocator, points: []const Point) !void {
        try self.points.appendSlice(a, points);
        try self.ends.append(a, self.points.items.len);
    }

    pub fn polygon(self: *const Batch, i: usize) []const Point {
        return self.points.items[if (i == 0) 0 else self.ends.items[i - 1]..self.ends.items[i]];
    }
};

fn separated(a: []const Point, b: []const Point) bool {
    var p = a[a.len - 1];
    for (a) |q| {
        if (p.eql(q)) continue;
        for (b) |v| {
            if (g.orientation(p, q, v) == .gt) break;
        } else return true;
        p = q;
    }
    return false;
}

/// Extending the short end of a thin mask across a large face can
/// partition the face far away from the overlap. Bound the strip by
/// the two long edges first. Order has no effect on its intersection.
pub fn ordered(mask: Triangle) Triangle {
    var best: usize = 0;
    var length = std.math.inf(f64);
    inline for (0..3) |i| {
        const d = mask[i].sub(mask[(i + 1) % 3]);
        const sq = d.dot(d);
        if (sq < length) {
            best = i;
            length = sq;
        }
    }
    return .{ mask[(best + 1) % 3], mask[(best + 2) % 3], mask[best] };
}

fn push(a: Allocator, points: *Points, start: usize, p: Point) !void {
    if (points.items.len == start or !points.items[points.items.len - 1].eql(p)) try points.append(a, p);
}

fn finish(points: *Points, start: usize) bool {
    if (points.items.len - start > 1 and points.items[start].eql(points.items[points.items.len - 1])) _ = points.pop();
    const p = points.items[start..];
    if (p.len >= 3) {
        for (2..p.len) |i| if (g.orientation(p[0], p[i - 1], p[i]) == .gt) return true;
    }
    points.shrinkRetainingCapacity(start);
    return false;
}

fn split(alloc: Allocator, poly: []const Point, line: Line, keep_equal: bool, inside: *Points, out: *Batch) !bool {
    inside.clearRetainingCapacity();
    const start = out.points.items.len;
    var a = poly[poly.len - 1];
    var va = try line.value(a);
    var pos = false;
    var neg = false;
    for (poly) |b| {
        const vb = try line.value(b);
        if ((va < 0 and vb > 0) or (va > 0 and vb < 0)) {
            // A symmetric interpolation rounds to the same vertex
            // when an adjacent fragment traverses this edge backwards.
            const h = va - vb;
            const p: Point = .{
                .x = @floatCast((va * b.x - vb * a.x) / h),
                .y = @floatCast((va * b.y - vb * a.y) / h),
            };
            if (!p.isFinite()) return error.PrecisionRange;
            try push(alloc, inside, 0, p);
            try push(alloc, &out.points, start, p);
        }
        if (vb >= 0) try push(alloc, inside, 0, b);
        if (vb <= 0) try push(alloc, &out.points, start, b);
        pos = pos or vb > 0;
        neg = neg or vb < 0;
        va = vb;
        a = b;
    }
    if ((!pos and (!keep_equal or neg)) or !finish(inside, 0)) return false;
    if (neg and finish(&out.points, start)) {
        try out.ends.append(alloc, out.points.items.len);
    } else {
        out.points.shrinkRetainingCapacity(start);
    }
    return true;
}

pub const Cutter = struct {
    scratch: [2]Points = .{ .empty, .empty },

    pub fn deinit(self: *Cutter, alloc: Allocator) void {
        for (&self.scratch) |*p| p.deinit(alloc);
    }

    /// An empty intersection leaves the original polygon intact, including
    /// its topology. Discard all provisional cuts in that case.
    pub fn subtract(self: *Cutter, alloc: Allocator, target: []const Point, under: *const Facet, mask: Triangle, over: *const Facet, dominates: bool, out: *Batch) !enum { unchanged, covered, compared } {
        const start = out.points.items.len;
        const n = out.ends.items.len;
        if (!separated(&mask, target) and !separated(target, &mask)) {
            var inside = target;
            for (0..3) |i| {
                const next = &self.scratch[i % 2];
                if (!try split(alloc, inside, .{ .edge = .{ mask[i], mask[(i + 1) % 3] } }, true, next, out)) break;
                inside = next.items;
            } else {
                if (dominates) return .covered;
                if (try split(alloc, inside, .{ .depth = .{ .over = over, .under = under } }, over.winsTie(under), &self.scratch[1], out)) return .compared;
            }
            out.points.shrinkRetainingCapacity(start);
            out.ends.shrinkRetainingCapacity(n);
        }
        try out.add(alloc, target);
        return .unchanged;
    }
};
