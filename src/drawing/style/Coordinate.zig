//! One finite input to a color scale. Resolve only the requested coordinate,
//! in the path's local space or from the caller's existing measure or trace.
//! Clamping belongs to the scale, whose levels need not be in [0, 1].
const std = @import("std");
const Point = @import("../geometry.zig").Point;
const Measure = @import("../path/Measure.zig");
const Span = @import("../path/Source.zig").Span;
const Coordinate = @This();
const Error = error{ InvalidParameter, NonFinite };

value: f64,

pub fn scalar(value: f64) Error!Coordinate {
    if (!std.math.isFinite(value)) return error.NonFinite;
    return .{ .value = value };
}

/// Project onto the axis from start (0) to end (1), or measure the
/// distance from start in units of the radius |end - start|.
pub fn spatial(kind: enum { linear, radial }, start: Point, end: Point, point: Point) Error!Coordinate {
    if (!start.isFinite() or !end.isFinite() or !point.isFinite()) return error.NonFinite;
    if (start.eql(end)) return error.InvalidParameter;
    const axis = end.sub(start);
    const offset = point.sub(start);
    switch (kind) {
        .linear => {
            const denominator = axis.dot(axis);
            const numerator = offset.dot(axis);
            if (denominator >= std.math.floatMin(f64) and std.math.isFinite(denominator) and std.math.isFinite(numerator))
                return scalar(numerator / denominator);
        },
        .radial => {
            const radius = axis.norm();
            const distance = offset.norm();
            if (radius >= std.math.floatMin(f64) and std.math.isFinite(radius) and std.math.isFinite(distance)) return scalar(distance / radius);
        },
    }
    // Finite endpoints can have a difference or squared length outside f64.
    const x = @as(f128, end.x) - start.x;
    const y = @as(f128, end.y) - start.y;
    const dx = @as(f128, point.x) - start.x;
    const dy = @as(f128, point.y) - start.y;
    const squared = x * x + y * y;
    return scalar(@floatCast(switch (kind) {
        .linear => (dx * x + dy * y) / squared,
        .radial => @sqrt((dx * dx + dy * dy) / squared),
    }));
}

pub const Scope = enum { path, contour };

/// Choose the extent before cutting dashes. The sample's contour disambiguates
/// the two sides of a pen lift, even at identical cumulative distances.
pub fn arcLength(measure: *const Measure, sample: Measure.Sample, scope: Scope) Error!Coordinate {
    return arcLengthAt(measure, sample.contour, sample.distance, scope);
}

/// Resolve an already measured distance without reconstructing a point and tangent.
pub fn arcLengthAt(measure: *const Measure, index: usize, length: f64, scope: Scope) Error!Coordinate {
    if (index >= measure.contours.len) return error.InvalidParameter;
    if (!std.math.isFinite(length)) return error.NonFinite;
    const contour = measure.contours[index];
    if (length < contour.begin or length > contour.end) return error.InvalidParameter;
    const begin = if (scope == .path) 0 else contour.begin;
    const end = if (scope == .path) measure.length else contour.end;
    return .{ .value = if (begin == end) 0 else (length - begin) / (end - begin) };
}

/// Parameter on one output primitive, resolved through its own original
/// interval. Adjacent commands can jump in time across a closed dash seam.
pub fn source(span: Span, local: f64) Error!Coordinate {
    if (!std.math.isFinite(local) or !std.math.isFinite(span.begin) or !std.math.isFinite(span.end)) return error.NonFinite;
    if (local < 0 or local > 1 or span.begin > span.end) return error.InvalidParameter;
    return scalar(span.at(local));
}

/// Map a known time interval to its mathematical parameter or scalar domain.
/// The caller supplies the correspondence, including any reversed direction.
pub fn remap(self: Coordinate, from: [2]f64, to: [2]f64) Error!Coordinate {
    for (from ++ to) |v| if (!std.math.isFinite(v)) return error.NonFinite;
    if (from[0] == from[1] or self.value < @min(from[0], from[1]) or self.value > @max(from[0], from[1])) return error.InvalidParameter;
    if (self.value == from[0]) return .{ .value = to[0] };
    if (self.value == from[1]) return .{ .value = to[1] };
    const u = fraction(self.value, from[0], from[1]);
    if (std.math.isFinite(to[1] - to[0])) return scalar(std.math.lerp(to[0], to[1], u));
    return scalar(to[0] * (1 - u) + to[1] * u);
}

/// Fraction between distinct finite endpoints, including opposite extremes.
pub fn fraction(v: f64, low: f64, high: f64) f64 {
    if (std.math.isFinite(high - low)) return (v - low) / (high - low);
    return (v / 2 - low / 2) / (high / 2 - low / 2);
}
