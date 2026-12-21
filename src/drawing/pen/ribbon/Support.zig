//! Fixed convex nib support as in MetaPost offset_prep. A change
//! occurs only at a tangent parallel to a nib side. Between consecutive
//! events both envelope rails are translations of the original curve.
const std = @import("std");
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const Ribbon = @import("../Ribbon.zig");
const prep = @import("../envelope/prepare.zig");
const frames = @import("frame.zig");
const Build = @import("build.zig");
const Builder = Build.Builder;
const Endpoint = Build.Endpoint;
const Support = @This();
const Point = g.Point;
const DD = @import("../../algebra.zig").DoubleDouble;
const Vec = @import("range.zig").Vec;
right: usize,
left: usize,

/// Half the minimum strip width, by rotating calipers. With this
/// choice of transverse unit, a full dimensional nib has at least
/// unit normal projection on every active ruling. The bounding
/// footprint thus contains every directional clearance band.
pub fn radius(nib: []const Point) !f64 {
    if (nib.len < 2) return 0;
    if (nib.len == 2) return nib[1].sub(nib[0]).norm() / 2;
    var opposite: usize = 0;
    var width = std.math.inf(f64);
    for (nib, 0..) |p, i| {
        const q = nib[(i + 1) % nib.len];
        opposite = try prep.supportNear(nib, p.sub(q), opposite);
        const edge = Vec.point(q).sub(.point(p));
        const length = edge.norm();
        if (length.low <= 0) return error.PrecisionRange;
        const distance = edge.cross(Vec.point(nib[opposite]).sub(.point(p))).divPositive(length);
        width = @min(width, distance.low);
    }
    if (!(width > 0) or !std.math.isFinite(width)) return error.PrecisionRange;
    return width / 2;
}

fn at(nib: []const Point, dir: Point, previous: ?Support) !Support {
    const start = previous orelse Support{ .right = 0, .left = 0 };
    return .{ .right = try prep.supportNear(nib, dir, start.right), .left = try prep.supportNear(nib, dir.scale(-1), start.left) };
}

fn events(b: *Builder, c: Path.Curve) !void {
    b.cuts.clearRetainingCapacity();
    const v = b.vertices;
    switch (c) {
        .line => {},
        .cubic => |poly| try prep.cutsFor(b.allocator, v, try prep.Derivative.init(poly), &b.cuts, .{
            .max_segments = b.options.max_segments,
            .max_vertices = b.options.max_vertices,
            .max_depth = b.options.max_depth,
        }),
        .arc => |a| {
            // (V cos - U sin) x edge = 0. Use the directed quadrant
            // conversion of the native arc, retaining its source time.
            for (v, 0..) |p, i| {
                const e = v[(i + 1) % v.len].sub(p);
                const x = @as(f128, a.u.x) * e.y - @as(f128, a.u.y) * e.x;
                const y = @as(f128, a.v.x) * e.y - @as(f128, a.v.y) * e.x;
                const u = if (a.sweep < 0) -y else y;
                const t = a.direction(x, u) orelse a.direction(-x, -u) orelse continue;
                if (t > 0 and t < 1) {
                    if (b.cuts.items.len >= b.options.max_vertices) return error.StrokeWorkLimit;
                    try b.cuts.append(b.allocator, @floatCast(t));
                }
            }
            std.mem.sort(f64, b.cuts.items, {}, std.sort.asc(f64));
        },
    }
}

pub fn sweep(b: *Builder, c: Path.Curve, index: usize, lo: f64, hi: f64) !void {
    try events(b, c);
    var prev = lo;
    var start = lo;
    var pending: ?Support = null;
    for (b.cuts.items) |stop| {
        if (stop <= prev) continue;
        if (stop >= hi) break;
        const s = try at(b.vertices, try frames.direction(c, std.math.lerp(prev, stop, 0.5)), pending);
        if (pending) |before| {
            if (!std.meta.eql(s, before)) {
                try before.emit(b, c, index, start, prev);
                start = prev;
            }
        }
        pending = s;
        prev = stop;
    }
    const s = try at(b.vertices, try frames.direction(c, std.math.lerp(prev, hi, 0.5)), pending);
    if (pending) |before| if (!std.meta.eql(s, before)) {
        try before.emit(b, c, index, start, prev);
        start = prev;
    };
    try s.emit(b, c, index, start, hi);
}

fn emit(s: Support, b: *Builder, c: Path.Curve, index: usize, start: f64, end: f64) !void {
    const base: f64 = @floatFromInt(index);
    const first = Endpoint{ .time = base + start, .tangent = try frames.direction(c, start), .support = s, .residual = DD.sum(base, start).lo };
    if (b.last) |prior| try b.join(prior, first) else b.first = first;
    const p = b.vertices[s.right];
    const q = b.vertices[s.left];
    const d = q.sub(p).scale(0.5);
    if (prep.zero(d) or !d.isFinite()) return error.PrecisionRange;
    try b.append(.body, index, start, end);
    var chord = Ribbon.Chord.init(p, q, b.width);
    const f = @import("range.zig").directed(c, .{ .low = start, .high = end }, &chord);
    chord.slab = f.origin.dot(f.ray.right());
    try b.chords.append(b.allocator, chord);
    b.patches.items[b.patches.items.len - 1].ruling = @intCast(b.chords.items.len);
    b.last = .{ .time = base + end, .tangent = try frames.direction(c, end), .support = s, .residual = DD.sum(base, end).lo };
}

fn triangle(b: *Builder, kind: Ribbon.Kind, time: f64, origin: Point, p: Point, q: Point) !void {
    try b.appendFan(kind, .{ .time = time, .from = p, .to = q, .offset = origin }, .ink);
}

pub fn stamp(b: *Builder) !void {
    const v = b.vertices;
    for (1..v.len - 1) |i| try triangle(b, .dot, b.anchor, v[0], v[i], v[i + 1]);
}

fn connect(b: *Builder, kind: Ribbon.Kind, endpoint: Endpoint, origin: Point, i: usize, j: usize, from: Point, to: Point) !void {
    if (i == j) return;
    // Validate the nib once, charge every transition to the same
    // envelope budget, and recycle the short walk after each join.
    const tracer = &b.walk.?;
    tracer.result.segments.clearRetainingCapacity();
    try tracer.move(b.vertices[i]);
    try tracer.connect(.zero, i, j, from, to, if (kind == .cap) b.options.cap else null, true);
    const path = tracer.result.segments.view();
    const n = b.fans.items.len;
    for (1..path.len) |k| try triangle(b, kind, endpoint.time, origin, path.endPoint(k - 1).?, path.endPoint(k).?);
    for (b.fans.items[n..]) |*f| f.residual = endpoint.residual;
}

pub fn cap(s: Support, b: *Builder, end: Endpoint, sign: f64) !void {
    const center = b.vertices[s.right].lerp(b.vertices[s.left], 0.5);
    try connect(b, .cap, end, center, if (sign > 0) s.right else s.left, if (sign > 0) s.left else s.right, end.tangent.scale(sign), end.tangent.scale(-sign));
}

pub fn join(b: *Builder, incoming: Endpoint, outgoing: Endpoint) !void {
    const first = incoming.support.?;
    const last = outgoing.support.?;
    if (std.meta.eql(first, last)) return;
    const a = b.vertices[first.right];
    const c = b.vertices[last.right];
    const x = b.vertices[first.left].sub(a);
    const y = b.vertices[last.left].sub(c);
    // Consecutive support chords have alternating endpoints on the
    // convex nib. Their common point is the center of the outer fan.
    const det = x.cross(y);
    const mid = a.lerp(b.vertices[first.left], 0.5);
    const center = if (det == 0 or mid.eql(c.lerp(b.vertices[last.left], 0.5))) mid else a.add(x.scale(c.sub(a).cross(y) / det));
    const positive = if (det == 0) incoming.tangent.cross(outgoing.tangent) >= 0 else det > 0;
    if (positive) try connect(b, .join, outgoing, center, first.right, last.right, incoming.tangent, outgoing.tangent) else try connect(b, .join, outgoing, center, last.left, first.left, outgoing.tangent.scale(-1), incoming.tangent.scale(-1));
}
