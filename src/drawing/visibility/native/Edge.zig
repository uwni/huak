//! Axis-aligned section of a projected cell. All material equations
//! on it have the same one-dimensional projection coordinate.
const B = @import("../../algebra.zig").Bounds;
const Chart = @import("Chart.zig");
const Vec = Chart.Vec;
const Edge = @This();

axis: usize,
fixed: f64,

pub fn point(e: Edge, u: B) Vec {
    const v = B.point(e.fixed);
    return if (e.axis == 0) .{ .x = u, .y = v } else .{ .x = v, .y = u };
}

pub fn coordinate(e: Edge, p: Vec) B {
    return if (e.axis == 0) p.x else p.y;
}

pub fn resolved(root: B, span: B, tolerance: f64) bool {
    return root.low > span.low and root.high < span.high and B.up(root.high - root.low) <= tolerance;
}

/// Intersect value + gradient·(p-center) = 0 with this edge.
/// The coefficients may be interval secants instead of constants.
pub fn linear(e: Edge, center: Vec, equation: Chart.Field) ?B {
    const d = equation.component(e.axis);
    if (d.contains(0)) return null;
    const y = if (e.axis == 0) center.y else center.x;
    const intercept = equation.value.add(equation.component(1 - e.axis).mul(B.point(e.fixed).sub(y)));
    const root = e.coordinate(center).sub(Chart.divide(intercept, d));
    return if (root.finite()) root else null;
}

pub fn section(e: Edge, plane: Chart.Plane) ?B {
    return e.linear(.point(plane.origin), .{ .value = B.point(0), .gradient = .point(plane.normal) });
}

/// The sign of the derivative selects one semicircle. An empty
/// discriminant proves exclusion; a zero interval retains tangency.
pub fn circle(e: Edge, center: Vec, radius: B, positive: bool) !?B {
    const y = if (e.axis == 0) center.y else center.x;
    const square = radius.square().sub(B.point(e.fixed).sub(y).square());
    if (!square.finite()) return error.Refine;
    if (square.high < 0) return null;
    const v = B{ .low = if (square.low <= 0) 0 else B.down(@sqrt(square.low)), .high = B.up(@sqrt(square.high)) };
    return e.coordinate(center).add(if (positive) v else v.neg());
}
