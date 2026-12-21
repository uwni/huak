//! Sweep an origin-centred disk along a regular path. Closed paths keep
//! their circular construction seam, except for native full circles with
//! exact, separately wound boundaries.
const std = @import("std");
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const styles = @import("../stroke.zig");
const prep = @import("prepare.zig");
const Builder = @import("Builder.zig");
const Error = @import("../envelope.zig").Error;
const parallel = @import("parallel.zig");
const right = parallel.right;
const Point = g.Point;

// At a nonstationary endpoint, the curvature radius is
// 3 |a|² / (2 |cross(unit(a), b)|), a and b the first two handles.
// If the turn itself is below the resolution of the parallel, opposite
// branches can retrace one another within that resolution. Use the same
// support-root tracing as for a singularity. True endpoint stops have a
// common derivative factor that can be removed instead.
fn unresolvedTurn(a: Point, b: Point, budget: f64) Error!bool {
    if (prep.zero(a)) return false;
    const tangent = try a.normalized();
    const length = a.norm();
    return 1.5 * length * length <= budget * @abs(tangent.cross(b));
}

pub fn regular(path: Path, options: @import("../envelope.zig").Options) Error!bool {
    var current: ?Point = null;
    var path_iter = path.segments.iterator();
    while (path_iter.next()) |segment| switch (segment) {
        .move, .line => |point| current = point,
        .arc => |a| {
            if (a.radius() == null and a.u.cross(a.v) == 0) return false;
            current = a.end;
        },
        .cubic => |c| {
            const curve: g.Cubic = .{ .p0 = current orelse return error.InvalidPath, .p1 = c.c1, .p2 = c.c2, .p3 = c.end };
            if (!curve.isFinite()) return error.NonFinite;
            const middle = curve.p2.sub(curve.p1);
            const budget = options.tolerance * 0.25;
            if (try unresolvedTurn(curve.p1.sub(curve.p0), middle, budget) or
                try unresolvedTurn(curve.p3.sub(curve.p2), middle, budget) or
                !try parallel.canTrace(curve, options.max_depth)) return false;
            current = c.end;
        },
        .close => current = null,
    };
    return true;
}

fn turn(builder: *Builder, at: Point, radius: f64, radial: Point, angle: f64, end: Point) Error!void {
    const sweep: Path.arcs.Sweep = .{
        .center = at,
        .radius = radius,
        .radial = radial,
        .angle = angle,
        .end = end,
    };
    try sweep.emit(builder, builder.result.current.?, Builder.offsetPoint);
}

fn circleBoundary(builder: *Builder, center: Point, radius: f64, radial: Point, outer: bool) Error!void {
    const first = try builder.offsetPoint(center, radial.scale(radius));
    try builder.move(first);
    try turn(builder, center, radius, radial, if (outer) std.math.tau else -std.math.tau, first);
    try builder.result.close();
}

/// The exact swept set of a complete circle needs no construction cut.
/// Once the disk reaches the center there is no inward boundary.
pub fn ring(builder: *Builder, circle: Path.CircleInfo, radius: f64) Error!void {
    for ([_]f64{ circle.radius + radius, circle.radius - radius }, 0..) |r, i| {
        if (r <= 0) break;
        if (r == circle.radius) return error.PrecisionRange;
        try circleBoundary(builder, circle.center, r, circle.radial, i == 0);
    }
}

// A circular parallel remains a circle. A negative scale carries the
// returning side through the center when the nib is wider than the bend.
fn circularParallel(builder: *Builder, a: Path.Arc, radius: f64) Error!void {
    const r = a.radius().?;
    const signed = r + if (a.circleCCW()) radius else -radius;
    if (signed == 0) return builder.line(a.center);
    const factor = signed / r;
    const tangent = try a.derivative(1).normalized();
    var result = a;
    result.start = builder.result.current.?;
    result.circle_radius = @abs(signed);
    result.u = a.u.scale(factor);
    result.v = a.v.scale(factor);
    result.end = try builder.offsetPoint(a.end, right(tangent).scale(radius));
    try builder.arcTo(result);
}

/// Intersection of the two tangent lines on the bisector. The gradient
/// cover uses the same limit as the stroke outline.
pub inline fn miterOffset(from: Point, to: Point, radius: f64, limit: f64) ?Point {
    const bisector = from.add(to);
    const length = bisector.norm();
    if (length > 0 and 2 / length <= limit) return bisector.scale(radius * 2 / (length * length));
    return null;
}

fn transition(builder: *Builder, at: Point, incoming: Point, outgoing: Point, radius: f64) Error!void {
    if (incoming.eql(outgoing)) return;
    const from = right(incoming);
    const to = right(outgoing);
    const cross = incoming.cross(outgoing);
    const dot = incoming.dot(outgoing);
    if (cross > 0 or (cross == 0 and dot < 0)) switch (builder.options.join) {
        .round => return turn(builder, at, radius, from, std.math.atan2(@abs(cross), dot), try builder.offsetPoint(at, to.scale(radius))),
        .miter => {
            if (miterOffset(from, to, radius, builder.options.miter_limit)) |offset|
                try builder.line(try builder.offsetPoint(at, offset));
        },
        .bevel => {},
    };
    // The two swept rectangles meet along their radial end sections.
    // A chord on the inside subtracts a triangle from their union. A
    // short adjacent span need not cover that triangle a second time.
    if (cross < 0) try builder.line(at);
    try builder.line(try builder.offsetPoint(at, to.scale(radius)));
}

pub fn join(builder: *Builder, before: prep.Piece, after: prep.Piece, arcs: []const Path.Arc, radius: f64) Error!void {
    if (prep.stationary(before.curve) or prep.stationary(after.curve)) return;
    const incoming = try (if (before.arc(arcs)) |a| a.derivative(1) else before.curve.endTangent()).normalized();
    const outgoing = try (if (after.arc(arcs)) |a| a.derivative(0) else after.curve.startTangent()).normalized();
    if (incoming.eql(outgoing)) return;
    const at = before.curve.p3;
    const origin = try builder.offsetPoint(at, right(incoming).scale(radius));
    try builder.move(origin);
    try transition(builder, at, incoming, outgoing, radius);
    try builder.line(try builder.offsetPoint(at, right(outgoing).scale(-radius)));
    try transition(builder, at, outgoing.scale(-1), incoming.scale(-1), radius);
    try builder.line(origin);
    try builder.result.close();
}

fn cap(builder: *Builder, at: Point, incoming: Point, radius: f64, kind: styles.Cap) Error!void {
    const from = right(incoming);
    const to = from.scale(-1);
    switch (kind) {
        .round => return turn(builder, at, radius, from, std.math.pi, try builder.offsetPoint(at, to.scale(radius))),
        .square => {
            try builder.line(try builder.offsetPoint(at, incoming.add(from).scale(radius)));
            try builder.line(try builder.offsetPoint(at, incoming.add(to).scale(radius)));
        },
        .butt => {},
    }
    try builder.line(try builder.offsetPoint(at, to.scale(radius)));
}

fn side(builder: *Builder, pieces: []const prep.Piece, arcs: []const Path.Arc, radius: f64, reverse: bool, end: styles.Cap) Error!void {
    var previous: ?Point = null;
    var last: Point = undefined;
    for (0..pieces.len) |i| {
        const piece = pieces[if (reverse) pieces.len - 1 - i else i];
        const curve = if (reverse) piece.curve.reversed() else piece.curve;
        if (prep.stationary(curve)) continue;
        const native = if (piece.arc(arcs)) |a| if (reverse) a.reversed() else a else null;
        const first = try (if (native) |a| a.derivative(0) else curve.startTangent()).normalized();
        if (previous) |incoming| {
            try transition(builder, curve.p0, incoming, first, radius);
        } else if (!reverse) {
            try builder.move(try builder.offsetPoint(curve.p0, right(first).scale(radius)));
        }
        if (native != null and native.?.radius() != null) {
            try circularParallel(builder, native.?, radius);
        } else if (piece.cubic) {
            try parallel.trace(builder, curve, radius);
        } else {
            try builder.line(try builder.offsetPoint(curve.p3, right(first).scale(radius)));
        }
        previous = try (if (native) |a| a.derivative(1) else curve.endTangent()).normalized();
        last = curve.p3;
    }
    try cap(builder, last, previous.?, radius, end);
}

pub fn trace(builder: *Builder, pieces: []const prep.Piece, arcs: []const Path.Arc, at: Point, closed: bool, radius: f64) Error!void {
    const ends: Builder.Ends = if (closed) .{ .start = .round, .end = .round } else builder.ends orelse .{ .start = builder.options.cap, .end = builder.options.cap };
    for (pieces) |piece| {
        if (prep.stationary(piece.curve)) continue;
        try side(builder, pieces, arcs, radius, false, ends.end);
        try side(builder, pieces, arcs, radius, true, ends.start);
        return builder.result.close();
    }
    if (closed or (ends.start == .butt and ends.end == .butt)) return;
    try circleBoundary(builder, at, radius, .{ .x = 1, .y = 0 }, true);
}
