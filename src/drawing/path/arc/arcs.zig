//! Construction and recognition of exact circular paths. Polynomial
//! consumers explicitly request conversion at their own physical tolerance.
const std = @import("std");
const g = @import("../../geometry.zig");
const Point = g.Point;
const Path = @import("../Path.zig");
const Arc = Path.Arc;
const Allocator = std.mem.Allocator;

pub const CircleInfo = struct {
    center: Point,
    radius: f64,
    start: Point,
    orientation: i8,
    radial: Point,

    /// A counterclockwise circle with the same center and starting ray.
    pub fn path(self: CircleInfo, allocator: Allocator, r: f64) !Path {
        return full(allocator, self.center, r, self.radial, .arc);
    }
};

fn perpendicular(v: Point) Point {
    return .{ .x = -v.y, .y = v.x };
}

/// A directed turn from a unit radial vector. Producers with independently
/// constructed tangent points supply the exact final knot. The initial knot
/// always belongs to the receiving path.
pub const Sweep = struct {
    center: Point,
    radius: f64,
    radial: Point,
    angle: f64,
    end: ?Point = null,

    /// All spans have the same signed angle. Cutting off quarter turns first
    /// would leave a tiny final span just above a multiple of a quarter turn.
    pub fn count(self: Sweep) usize {
        return @intFromFloat(@ceil(@abs(self.angle) / Arc.quarter));
    }

    /// The sink owns the exact start, the placement of computed knots and
    /// the accounting for each arc. No intermediate path or span array.
    pub fn emit(self: Sweep, sink: anytype, start: Point, comptime place: anytype) !void {
        const n = self.count();
        const step = self.angle / @as(f64, @floatFromInt(n));
        const rotation = g.Transform.rotation(step);
        var u = self.radial.scale(self.radius);
        var current = start;
        for (0..n) |i| {
            const next = rotation.apply(u);
            const end = if (i + 1 == n and self.end != null) self.end.? else try place(sink, self.center, next);
            try sink.arcTo(.{
                .center = self.center,
                .circle_radius = self.radius,
                .u = u,
                .v = perpendicular(u),
                .start = current,
                .end = end,
                .sweep = step,
            });
            current = end;
            u = next;
        }
    }

    fn placeKnot(_: anytype, center: Point, displacement: Point) error{}!Point {
        return center.add(displacement);
    }

    pub fn append(self: Sweep, path: *Path) !void {
        if (!path.open) return error.InvalidPath;
        try self.emit(path, path.current.?, placeKnot);
    }

    const Output = enum { arc, cubic };
    const CubicWriter = struct {
        path: *Path,
        fn arcTo(self: @This(), a: Arc) !void {
            const c = a.cubic();
            try self.path.cubicTo(c.p1, c.p2, c.p3);
        }
    };
    fn build(self: Sweep, allocator: Allocator, closed: bool, comptime output: Output) !Path {
        var result = Path.init(allocator);
        errdefer result.deinit();
        var counts: Path.Segments.Counts = .{ .move = 1, .close = @intFromBool(closed) };
        @field(counts, @tagName(output)) = self.count();
        try result.segments.reserveKinds(allocator, counts);
        try result.moveTo(self.center.add(self.radial.scale(self.radius)));
        switch (output) {
            .arc => try self.append(&result),
            .cubic => try self.emit(CubicWriter{ .path = &result }, result.current.?, placeKnot),
        }
        if (closed) try result.close();
        return result;
    }
};

pub fn circleInfo(self: Path) ?CircleInfo {
    return circleFromSegments(self.segments.view());
}

/// Recognize only actual quarter-turns of one circle, with a common
/// orientation and no implicit closing chord.
pub fn circleFromSegments(s: Path.View) ?CircleInfo {
    if (s.len != 6 or s.tag(0) != .move or s.tag(1) != .arc or s.tag(5) != .close) return null;
    const first = s.get(1).arc;
    const r = first.radius() orelse return null;
    const direction: i8 = if (first.circleCCW()) 1 else -1;
    var start = s.get(0).move;
    var radial = first.u;
    for (1..5) |i| {
        const segment = s.get(i);
        if (segment != .arc) return null;
        const a = segment.arc;
        if (!a.center.eql(first.center) or !a.start.eql(start) or !a.u.eql(radial) or @abs(a.sweep) != Arc.quarter or a.radius() != r) return null;
        radial = perpendicular(radial).scale(@floatFromInt(direction));
        if (!radial.eql(if (a.sweep > 0) a.v else a.v.scale(-1))) return null;
        start = a.end;
    }
    if (!start.eql(s.get(0).move)) return null;
    return .{ .center = first.center, .radius = r, .start = start, .radial = first.u.normalized() catch return null, .orientation = direction };
}

pub fn circle(allocator: Allocator, center: Point, radius: f64) !Path {
    return full(allocator, center, radius, .{ .x = 1, .y = 0 }, .arc);
}

fn full(allocator: Allocator, center: Point, radius: f64, radial: Point, comptime output: Sweep.Output) !Path {
    if (!center.isFinite() or !std.math.isFinite(radius)) return error.NonFinite;
    if (radius <= 0) return error.InvalidParameter;
    const turn: Sweep = .{ .center = center, .radius = radius, .radial = radial, .angle = std.math.tau };
    return turn.build(allocator, true, output);
}

/// Explicit four-cubic kappa model for clients working on polynomial
/// controls, independent of the tolerance used to draw a native circle.
pub fn cubicCircle(allocator: Allocator, center: Point, radius: f64) !Path {
    return full(allocator, center, radius, .{ .x = 1, .y = 0 }, .cubic);
}

pub fn toCubics(self: Path, allocator: Allocator, tolerance: f64) !Path {
    if (!(tolerance > 0) or !std.math.isFinite(tolerance)) return error.InvalidTolerance;
    if (!self.hasArcs()) return self.clone(allocator);
    var result = Path.init(allocator);
    errdefer result.deinit();
    var count: usize = 0;
    for (0..self.segments.len) |i| {
        const s = self.segments.get(i);
        const n = if (s == .arc) try s.arc.cubicCount(tolerance) else 1;
        if (n > Path.max_segments - count) return error.GeometryWorkLimit;
        count += n;
        switch (s) {
            .move => |p| try result.moveTo(p),
            .line => |p| try result.lineTo(p),
            .close => try result.close(),
            .cubic => |c| {
                const src: g.Cubic = .{ .p0 = result.current orelse return error.InvalidPath, .p1 = c.c1, .p2 = c.c2, .p3 = c.end };
                const dirs = self.solvedAt(i, src);
                try result.solvedCubicTo(src, dirs[0], dirs[1]);
            },
            .arc => |a| for (0..n) |j| {
                const c = a.cubicPiece(j, n);
                try result.cubicTo(c.p1, c.p2, c.p3);
            },
        }
    }
    return result;
}

/// An oriented circular arc, in spans of at most 90 degrees.
pub fn arc(allocator: std.mem.Allocator, center: Point, radius: f64, start: f64, sweep: f64) !Path {
    const turn = try fromAngles(center, radius, start, sweep);
    return turn.build(allocator, false, .arc);
}

/// The current point is the arc start, at angle `start`.
pub fn appendArc(self: *Path, center: Point, radius: f64, start: f64, sweep: f64) !void {
    const turn = try fromAngles(center, radius, start, sweep);
    try turn.append(self);
}

fn fromAngles(center: Point, radius: f64, start: f64, sweep: f64) error{InvalidParameter}!Sweep {
    if (!std.math.isFinite(start) or !std.math.isFinite(sweep) or !std.math.isFinite(radius) or
        radius <= 0 or sweep == 0 or @abs(sweep) > std.math.tau) return error.InvalidParameter;
    const rotation = g.Transform.rotation(start);
    return .{ .center = center, .radius = radius, .radial = .{ .x = rotation.a, .y = rotation.b }, .angle = sweep };
}

test "appendArc continues the current point exactly as arc constructs it" {
    var whole = try arc(std.testing.allocator, .{ .x = 3, .y = -2 }, 5, 0.25, -2.5);
    defer whole.deinit();
    try std.testing.expectEqual(@as(usize, 3), whole.segments.len);
    try std.testing.expectEqual(whole.segments.len, whole.segments.capacity());

    var continued = Path.init(std.testing.allocator);
    defer continued.deinit();
    try std.testing.expectError(error.InvalidPath, appendArc(&continued, .{ .x = 3, .y = -2 }, 5, 0.25, -2.5));
    try continued.moveTo(whole.segments.get(0).move);
    try appendArc(&continued, .{ .x = 3, .y = -2 }, 5, 0.25, -2.5);
    try std.testing.expect(whole.segments.eql(continued.segments.view()));
    try std.testing.expectError(error.InvalidParameter, appendArc(&continued, .zero, 0, 0, 1));
}
