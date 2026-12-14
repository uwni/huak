//! An oriented arc of an affine image of the unit circle. At segment time t
//! the angle in the (u,v) frame is t*sweep. Keeping both axes also preserves
//! an ellipse under shear, reflection, and even singular transforms.
const std = @import("std");
const g = @import("../geometry.zig");
const Point = g.Point;
const Arc = @This();
pub const quarter: f64 = std.math.pi / 2.0;

center: Point,
u: Point,
v: Point,
sweep: f64,
// Keep the supplied radius independent of phase. Reconstructing it from
// r*cos(a), r*sin(a) can move a tangent line to either side of the circle.
// A zero value means the affine frame alone specifies the geometry.
circle_radius: f64 = 0,
// Shared knots are stored once rounded. Recomputing a translated endpoint
// from center and axes can introduce a spurious implicit closing edge.
start: Point,
end: Point,

pub fn isFinite(self: Arc) bool {
    return self.center.isFinite() and self.u.isFinite() and self.v.isFinite() and
        self.start.isFinite() and self.end.isFinite() and std.math.isFinite(self.sweep) and std.math.isFinite(self.circle_radius);
}

fn frame(self: Arc, angle: f64) [2]Point {
    const m = g.Transform.rotation(angle);
    return .{ self.u.scale(m.a).add(self.v.scale(m.b)), self.u.scale(m.c).add(self.v.scale(m.d)) };
}

pub fn at(self: Arc, t: f64) Point {
    if (t == 0 or self.sweep == 0) return self.start;
    if (t == 1) return self.end;
    return self.center.add(self.frame(self.sweep * t)[0]);
}

pub fn derivative(self: Arc, t: f64) Point {
    return self.frame(self.sweep * t)[1].scale(self.sweep);
}

fn directFrame(u: Point, v: Point) bool {
    return u.x == v.y and u.y == -v.x;
}

fn circularFrame(u: Point, v: Point) bool {
    return directFrame(u, v) or (u.x == -v.y and u.y == v.x);
}

/// For a verified circular frame, a reflection reverses angular travel.
pub fn circleCCW(self: Arc) bool {
    return directFrame(self.u, self.v) == (self.sweep > 0);
}

pub fn radius(self: Arc) ?f64 {
    if (circularFrame(self.u, self.v)) {
        if (self.circle_radius > 0) return self.circle_radius;
        const r = self.u.norm();
        if (r > 0 and std.math.isFinite(r)) return r;
    }
    return null;
}

/// A positive-weight conic's tangent triangle bounds its length from above.
/// Evaluate the chord locally to avoid subtracting distant world coordinates.
pub fn lengthBounds(self: Arc) struct { lower: f64, upper: f64 } {
    if (self.radius()) |r| {
        const length = @abs(self.sweep) * r;
        return .{ .lower = length, .upper = length };
    }
    const half = self.sweep * 0.5;
    const chord = self.frame(half)[1].norm() * (2 * @abs(@sin(half)));
    const factor = @abs(@tan(half));
    const polygon = self.v.norm() * factor + self.frame(self.sweep)[1].norm() * factor;
    return .{ .lower = chord, .upper = polygon };
}

pub fn transformed(self: Arc, m: g.Transform) Arc {
    var linear = m;
    linear.e = 0;
    linear.f = 0;
    const x = Point{ .x = m.a, .y = m.b };
    const y = Point{ .x = m.c, .y = m.d };
    return .{
        .center = m.apply(self.center),
        .start = m.apply(self.start),
        .end = m.apply(self.end),
        .u = linear.apply(self.u),
        .v = linear.apply(self.v),
        .sweep = self.sweep,
        .circle_radius = if (circularFrame(x, y) and self.circle_radius > 0) self.circle_radius * x.norm() else 0,
    };
}

pub fn subsegment(self: Arc, begin: f64, stop: f64) Arc {
    if (begin == 0 and stop == 1) return self;
    const u, const v = self.frame(self.sweep * begin);
    return .{ .center = self.center, .u = u, .v = v, .start = self.at(begin), .end = self.at(stop), .sweep = self.sweep * (stop - begin), .circle_radius = self.circle_radius };
}

pub fn reversed(self: Arc) Arc {
    return self.subsegment(1, 0);
}

/// The signed area between the arc and its chord. Using this with a local
/// polygon area avoids cancellation between terms at a distant origin.
pub fn twiceSegmentArea(self: Arc) f64 {
    const a = self.sweep;
    const d = if (@abs(a) < 0.01) a * a * a * (1.0 / 6.0 - a * a * (1.0 / 120.0 - a * a / 5040.0)) else a - @sin(a);
    return self.u.cross(self.v) * d;
}

pub fn angleTime(self: Arc, angle: f64) ?f64 {
    if (self.sweep == 0 or !std.math.isFinite(angle)) return null;
    var a = @rem(angle, std.math.tau);
    if (a > std.math.pi) a -= std.math.tau;
    if (a < -std.math.pi) a += std.math.tau;
    const t = a / self.sweep;
    const epsilon = 8 * std.math.floatEps(f64);
    if (t < -epsilon or t > 1 + epsilon) return null;
    return std.math.clamp(t, 0, 1);
}

/// Invert just the angular coordinate. The caller checks the residual in
/// physical units. A singular frame needs a one-coordinate solve instead.
pub fn timeOf(self: Arc, point: Point) ?f64 {
    if (point.eql(self.start)) return 0;
    if (point.eql(self.end)) return 1;
    const dx = @as(f128, point.x) - self.center.x;
    const dy = @as(f128, point.y) - self.center.y;
    const det = @as(f128, self.u.x) * self.v.y - @as(f128, self.u.y) * self.v.x;
    if (det == 0) return null;
    const x = dx * self.v.y - dy * self.v.x;
    const y = self.u.x * dy - self.u.y * dx;
    const magnitude = @max(@abs(x), @abs(y));
    if (magnitude == 0) return null;
    const scale = if (det < 0) -magnitude else magnitude;
    return self.angleTime(std.math.atan2(@as(f64, @floatCast(y / scale)), @as(f64, @floatCast(x / scale))));
}

/// Roots of one coordinate, including tangent contacts. A constant
/// coordinate gives no cuts. Adjacent intervals share the same endpoints.
pub fn axisTimes(self: Arc, comptime axis: []const u8, boundary: f64, out: *[2]f64) usize {
    const a = @field(self.u, axis);
    const b = @field(self.v, axis);
    const span = self.radius() orelse std.math.hypot(a, b);
    if (span == 0) return 0;
    const q = (boundary - @field(self.center, axis)) / span;
    if (@abs(q) > 1) return 0;
    const shift = std.math.atan2(b, a);
    const delta = std.math.acos(q);
    // At the negative extremum, shift-pi and shift+pi denote the same
    // contact. Reducing their rounded values separately can split it.
    if (@abs(q) == 1) {
        out[0] = self.angleTime(shift - delta) orelse return 0;
        return 1;
    }
    var n: usize = 0;
    for ([_]f64{ shift - delta, shift + delta }) |angle| {
        const t = self.angleTime(angle) orelse continue;
        if (n != 0 and t == out[0]) continue;
        out[n] = t;
        n += 1;
    }
    if (n == 2 and out[1] < out[0]) std.mem.swap(f64, &out[0], &out[1]);
    return n;
}

pub fn bounds(self: Arc) g.BBox {
    var box = g.BBox.fromPoints(self.start, self.end);
    inline for (.{ "x", "y" }) |axis| {
        const a = @field(self.u, axis);
        const b = @field(self.v, axis);
        if (a != 0 or b != 0) {
            const shift = std.math.atan2(b, a);
            const span = self.radius() orelse std.math.hypot(a, b);
            const c = @field(self.center, axis);
            if (self.angleTime(shift) != null) @field(box.max, axis) = @max(@field(box.max, axis), c + span);
            if (self.angleTime(shift + std.math.pi) != null) @field(box.min, axis) = @min(@field(box.min, axis), c - span);
        }
    }
    return box;
}

/// One tangent cubic. Use cubicCount before converting to a polynomial
/// consumer with a specified geometric tolerance.
pub fn cubic(self: Arc) g.Cubic {
    const k = (4.0 / 3.0) * @tan(self.sweep / 4);
    return .{
        .p0 = self.start,
        .p1 = self.start.add(self.v.scale(k)),
        .p2 = self.end.sub(self.frame(self.sweep)[1].scale(k)),
        .p3 = self.end,
    };
}
pub fn piece(self: Arc, index: usize, count: usize) Arc {
    const n: f64 = @floatFromInt(count);
    return self.subsegment(@as(f64, @floatFromInt(index)) / n, @as(f64, @floatFromInt(index + 1)) / n);
}

pub fn cubicPiece(self: Arc, index: usize, count: usize) g.Cubic {
    return self.piece(index, count).cubic();
}

/// For a tangent cubic Q on the unit circle, |Q|² - 1 equals
/// k² [t(1-t)(t-1/2)]². The bracket squared is at most 1/432.
/// A radial error bound follows by dividing by |Q| + 1 >= 2.
pub fn unitCubicError(h: f64) f64 {
    const k = 8 * h * h * h / (1 + h * h);
    return k * k / 864;
}

pub fn cubicCount(self: Arc, tolerance: f64) error{ InvalidTolerance, GeometryWorkLimit, NonFinite }!usize {
    if (!(tolerance > 0) or !std.math.isFinite(tolerance)) return error.InvalidTolerance;
    if (!self.isFinite()) return error.NonFinite;
    // The largest singular value equals half the sum of the lengths of
    // (a+d,b-c) and (a-d,b+c) for the linear part of a 2D affine map.
    const a = self.u.scale(0.5);
    const b = self.v.scale(0.5);
    const scale = std.math.hypot(a.x + b.y, a.y - b.x) + std.math.hypot(a.x - b.y, a.y + b.x);
    var h = self.sweep / 4;
    var count: usize = 1;
    while (unitCubicError(@tan(h)) * scale > tolerance) {
        if (count >= @import("Path.zig").max_segments) return error.GeometryWorkLimit;
        count *= 2;
        h *= 0.5;
    }
    return count;
}
