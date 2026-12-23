//! An oriented arc of an affine image of the unit circle. At segment time t
//! the angle in the (u,v) frame is t*sweep. Keeping both axes also preserves
//! an ellipse under shear, reflection, and even singular transforms.
const std = @import("std");
const g = @import("../../geometry.zig");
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

// A stored quarter turn has an exact axis-aligned end in the local
// frame. Other sweeps are binary64 radian values.
pub fn extent(self: Arc) f128 {
    return if (@abs(self.sweep) == quarter) std.math.pi / 2.0 else @abs(self.sweep);
}

/// Ratio of the positive directed angle to the sweep. Keep binary128
/// through the division, even if the input is below binary64 range.
pub fn direction(self: Arc, x: f128, y: f128) ?f128 {
    if (self.sweep == 0 or x < 0 or y < 0 or (x == 0 and y == 0)) return null;
    if (y == 0) return 0;
    const angle = if (y <= x) std.math.atan(y / x) else @as(f128, std.math.pi / 2.0) - std.math.atan(x / y);
    return angle / self.extent();
}

pub fn halfTime(self: Arc, z: f128) f128 {
    return 2 * std.math.atan(z) / self.extent();
}

/// Invert just the angular coordinate. Use the same determinant
/// expansion as orientation so a large center cannot erase a small
/// transverse component before the subtraction.
pub fn timeOf(self: Arc, point: Point) ?f64 {
    if (point.eql(self.start)) return 0;
    if (point.eql(self.end)) return 1;
    const cross = @import("../../predicates.zig").wideCross;
    const s = g.crossSign(.zero, self.u, .zero, self.v);
    if (s == .eq) return null;
    const x = cross(self.center, point, .zero, self.v);
    const y = cross(.zero, self.u, self.center, point);
    const t = self.direction(if (s == .lt) -x else x, if ((s == .lt) != (self.sweep < 0)) -y else y) orelse return null;
    return if (t <= 1) @floatCast(t) else null;
}

/// (h+a) z² - 2 b z + h-a = 0 in z=tan(|angle|/2). Use the
/// large numerator for one root and the product for the other. No
/// subtraction of almost equal angles at a short span or a seam.
pub fn axisTimes(self: Arc, comptime axis: []const u8, boundary: f64, out: *[2]f64) usize {
    if (self.sweep == 0) return 0;
    const a = @field(self.u, axis);
    const b = if (self.sweep > 0) @field(self.v, axis) else -@field(self.v, axis);
    if (a == 0 and b == 0) return 0;
    const c = @field(self.center, axis);
    const radius_value = self.radius();
    // A single sine or cosine is monotone on a quadrant. Invert it
    // directly if the subtraction and the domain comparisons are safe.
    if (a == 0 or b == 0) {
        const span = if (a == 0) b else a;
        const r = radius_value orelse @abs(span);
        const offset = @import("../../algebra.zig").DoubleDouble.difference(boundary, c);
        const h = if (span < 0) -offset.hi else offset.hi;
        if (offset.lo == 0 and std.math.isFinite(h) and @abs(self.sweep) >= std.math.floatMin(f64)) {
            if (h < 0 or h > r) return 0;
            if (h == 0 or h == r) {
                const start = (h == 0) == (a == 0);
                if (!start and @abs(self.sweep) != quarter) return 0;
                out[0] = if (start) 0 else 1;
                return 1;
            }
            // Near the extremum, preserve r-h before division. The
            // rounded quotient alone can move a cut onto the tangent.
            const q = h / r;
            if (q >= std.math.floatMin(f64) and q < 1 - 0x1p-10) {
                const angle = if (a == 0) std.math.asin(q) else std.math.acos(q);
                const t = angle / @abs(self.sweep);
                if (@abs(t - 1) > 0x1p-40) {
                    if (t > 1) return 0;
                    out[0] = t;
                    return 1;
                }
            }
        }
    }
    return self.axisSolve(f64, a, b, c, boundary, radius_value, out) orelse
        self.axisSolve(f128, a, b, c, boundary, radius_value, out).?;
}

fn axisSolve(self: Arc, comptime F: type, a: F, b: F, c: F, boundary: F, circle: ?f64, out: *[2]f64) ?usize {
    @setFloatMode(.strict);
    const DD = @import("../../algebra.zig").DoubleDouble;
    const offset = DD.twoSum(F, boundary, -c);
    const h = offset.hi;
    const span2 = if (circle) |r| @as(F, r) * r else a * a + b * b;
    var disc = span2 - h * h;
    if (F == f64) {
        // A generous separation also protects the square root and
        // ensuing angle from relative loss. Otherwise reevaluate wide.
        if (!std.math.isFinite(disc) or offset.lo != 0 or span2 < std.math.floatMin(f64) or
            @abs(disc) < (span2 + h * h) * 0x1p-5) return null;
    } else if (@abs(disc) < 0x1p-48 * (span2 + h * h)) {
        const sum = @import("../../predicates.zig").wideSum;
        const aa = if (circle != null) span2 else a * a;
        const bb = if (circle != null) 0 else b * b;
        disc = sum(&.{ aa, bb, -boundary * boundary, 2 * boundary * c, -c * c });
    }
    if (disc < 0) return 0;
    if (disc == 0) {
        const t = self.direction(if (h < 0) -a else a, if (h < 0) -b else b) orelse return 0;
        if (t > 1) return 0;
        out[0] = @floatCast(t);
        return 1;
    }
    const k = b + std.math.copysign(@sqrt(disc), b);
    var n: usize = 0;
    for ([_]F{ ((h - a) + offset.lo) / k, k / ((h + a) + offset.lo) }) |z| {
        if (F == f64 and (@abs(z - 1) < 0x1p-40 or (z >= 0 and z < std.math.floatMin(f64) and h != a))) return null;
        if (!(z >= 0 and z <= 1)) continue;
        const t = if (F == f64) 2 * std.math.atan(z) / @abs(self.sweep) else self.halfTime(z);
        if (F == f64 and (@abs(t - 1) < 0x1p-40 or @abs(self.sweep) < std.math.floatMin(f64))) return null;
        if (t > 1) continue;
        const u: f64 = @floatCast(t);
        if (n != 0 and u == out[0]) continue;
        out[n] = u;
        n += 1;
    }
    if (n == 2 and out[1] < out[0]) std.mem.swap(f64, &out[0], &out[1]);
    return n;
}

/// Map a directed angle to a native span without extending either end.
pub fn angleTime(self: Arc, angle: f64) ?f64 {
    if (self.sweep == 0 or !std.math.isFinite(angle)) return null;
    var a = @rem(angle, std.math.tau);
    if (a > std.math.pi) a -= std.math.tau;
    if (a < -std.math.pi) a += std.math.tau;
    if (@abs(a) > @abs(self.sweep) or (a != 0 and (a < 0) != (self.sweep < 0))) return null;
    return a / self.sweep;
}

fn covers(self: Arc, a: f64, b: f64) bool {
    if (a < 0 or (if (self.sweep > 0) b < 0 else b > 0)) return false;
    if (@abs(self.sweep) == quarter) return true;
    return self.angleTime(std.math.atan2(b, a)) != null;
}

pub fn bounds(self: Arc) g.BBox {
    var box = g.BBox.fromPoints(self.start, self.end);
    inline for (.{ "x", "y" }) |axis| {
        const a = @field(self.u, axis);
        const b = @field(self.v, axis);
        if (a != 0 or b != 0) {
            const span = self.radius() orelse std.math.hypot(a, b);
            const c = @field(self.center, axis);
            if (self.covers(a, b)) @field(box.max, axis) = @max(@field(box.max, axis), c + span);
            if (self.covers(-a, -b)) @field(box.min, axis) = @min(@field(box.min, axis), c - span);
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
        if (count >= @import("../Path.zig").max_segments) return error.GeometryWorkLimit;
        count *= 2;
        h *= 0.5;
    }
    return count;
}
