//! A finite pair of cubics has at most nine isolated parameter pairs.
//! The fast proof and the algebraic proof share just the output contract.
const std = @import("std");
const g = @import("../geometry.zig");
const equation = @import("equation.zig");
const cubic = @import("cubic_intersect.zig");
const Pair = @This();

a: g.Cubic,
b: g.Cubic,
tolerance: f64,
hits: [9]cubic.Intersection = undefined,
len: usize = 0,

pub fn emit(pair: *Pair, t: f64, v: f64, order: usize, image: ?g.Point) !void {
    if (!(t >= 0 and t <= 1 and v >= 0 and v <= 1) or pair.len == pair.hits.len) return error.ResolutionLimit;
    const p = pair.a.at(t);
    const q = pair.b.at(v);
    const point = image orelse p.lerp(q, 0.5);
    if (!p.isFinite() or !q.isFinite() or !point.isFinite() or p.distance(q) > pair.tolerance or
        point.distance(p) > pair.tolerance or point.distance(q) > pair.tolerance) return error.ResolutionLimit;
    pair.hits[pair.len] = .{ .point = point, .a = t, .b = v, .multiplicity = if (t == 0 or t == 1 or v == 0 or v == 1) null else @intCast(order) };
    pair.len += 1;
}

fn less(_: void, x: cubic.Intersection, y: cubic.Intersection) bool {
    return x.a < y.a or (x.a == y.a and x.b < y.b);
}

pub fn solve(allocator: std.mem.Allocator, a: g.Cubic, b: g.Cubic, tolerance: f64) ![]cubic.Intersection {
    if (!a.controlBounds().overlaps(b.controlBounds(), 0)) return allocator.alloc(cubic.Intersection, 0);
    var pair: Pair = .{ .a = a, .b = b, .tolerance = tolerance };
    if (!@import("cubic_filter.zig").certify(&pair)) {
        pair.len = 0;
        var proof: equation.Proof = undefined;
        proof.init(allocator);
        defer proof.deinit();
        @import("cubic_eliminate.zig").solve(&pair, &proof) catch |err| switch (err) {
            error.CoincidentCurves => return error.CoincidentCurves,
            else => return proof.failure(err),
        };
    }
    const hits = pair.hits[0..pair.len];
    std.mem.sort(cubic.Intersection, hits, {}, less);
    return allocator.dupe(cubic.Intersection, hits);
}
