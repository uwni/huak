//! Opposite oriented edges contribute zero winding. Cancel them before
//! planar arrangement, including the spokes of a collapsed fan. Comparing
//! vertex coordinates exactly leaves near-coincident edges for the region
//! kernel. Euler walks need no angular sort since only their winding is used.
const std = @import("std");
const Point = @import("../geometry.zig").Point;
const Path = @import("../path/Path.zig");
const Piece = @import("Index.zig").Piece;
const Facet = @import("Facet.zig");

fn before(a: Point, b: Point) bool {
    return a.x < b.x or (a.x == b.x and a.y < b.y);
}

const Edge = struct {
    from: Point,
    to: Point,
    path: u32,
    count: i32,

    fn init(from: Point, to: Point, path: u32) Edge {
        if (before(from, to)) return .{ .from = from, .to = to, .path = path, .count = 1 };
        return .{ .from = to, .to = from, .path = path, .count = -1 };
    }

    fn less(_: void, a: Edge, b: Edge) bool {
        if (a.path != b.path) return a.path < b.path;
        if (!a.from.eql(b.from)) return before(a.from, b.from);
        return before(a.to, b.to);
    }

    fn same(a: Edge, b: Edge) bool {
        return a.path == b.path and a.from.eql(b.from) and a.to.eql(b.to);
    }
};

fn cancel(edges: []Edge) ![]Edge {
    std.mem.sortUnstable(Edge, edges, {}, Edge.less);
    var i: usize = 0;
    var n: usize = 0;
    while (i < edges.len) {
        var edge = edges[i];
        i += 1;
        while (i < edges.len and edge.same(edges[i])) : (i += 1) {
            edge.count = try std.math.add(i32, edge.count, edges[i].count);
        }
        if (edge.count == 0) continue;
        if (edge.count < 0) {
            std.mem.swap(Point, &edge.from, &edge.to);
            edge.count = try std.math.negate(edge.count);
        }
        edges[n] = edge;
        n += 1;
    }
    std.mem.sortUnstable(Edge, edges[0..n], {}, Edge.less);
    return edges[0..n];
}

fn find(edges: []Edge, path: u32, at: Point) !*Edge {
    const key: Edge = .{ .from = at, .to = at, .path = path, .count = 0 };
    const i = std.sort.partitionPoint(Edge, edges, key, struct {
        fn left(k: Edge, e: Edge) bool {
            return e.path < k.path or (e.path == k.path and before(e.from, k.from));
        }
    }.left);
    for (edges[i..]) |*e| {
        if (e.path != path or !e.from.eql(at)) break;
        if (e.count != 0) return e;
    }
    return error.GeometryFailed;
}

pub fn assemble(a: std.mem.Allocator, facets: []const Facet, pieces: []const Piece, paths: []Path) !void {
    const all = try a.alloc(Edge, try std.math.mul(usize, pieces.len, 3));
    defer a.free(all);
    for (pieces, 0..) |*piece, i| {
        const path = facets[piece.source].path;
        inline for (0..3) |j| all[i * 3 + j] = Edge.init(piece.points[j], piece.points[(j + 1) % 3], path);
    }
    const edges = try cancel(all);
    for (edges) |*start| {
        const p = &paths[start.path];
        while (start.count != 0) {
            try p.moveTo(start.from);
            var edge = start;
            while (true) {
                edge.count -= 1;
                if (edge.to.eql(start.from)) break;
                try p.lineTo(edge.to);
                edge = try find(edges, start.path, edge.to);
            }
            try p.close();
        }
    }
}
