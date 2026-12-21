//! Oriented section of a material patch. The line is homogeneous,
//! as in https://doc.cgal.org/latest/Kernel_23/index.html. The signed
//! scale additionally identifies the transverse material coordinate.
const g = @import("../../geometry.zig");
const Point = g.Point;
const Chart = @import("Chart.zig");
const Field = Chart.Field;
const Vec = Chart.Vec;
const Plane = @This();

origin: Point,
normal: Point,
/// The signed reference coordinate of the left normal. Keep the
/// transverse direction homogeneous: dividing by the radius before
/// testing incidence could move the ruling off its own endpoints.
scale: f64,

pub fn init(origin: Point, span: Point, radius: f64, negative: bool) Plane {
    return .{
        .origin = origin,
        .normal = if (negative) .{ .x = -span.y, .y = span.x } else .{ .x = span.y, .y = -span.x },
        .scale = if (negative) -radius else radius,
    };
}

pub fn direction(p: Plane) Point {
    const d = Point{ .x = -p.normal.y, .y = p.normal.x };
    return if (p.scale < 0) d.scale(-1) else d;
}

pub fn sameLine(p: Plane, q: Plane) bool {
    return g.crossSign(.zero, p.normal, .zero, q.normal) == .eq and
        g.crossSign(p.origin, q.origin, .zero, .{ .x = p.normal.y, .y = -p.normal.x }) == .eq;
}

pub fn field(self: Plane, p: Vec) Field {
    const n = Vec.point(self.normal);
    return .{ .value = p.sub(.point(self.origin)).dot(n), .gradient = n };
}

/// Complementary sections through the same origin. The sign
/// transports a signed material radius from q to p.
pub fn transition(p: Plane, q: Plane) ?f64 {
    if (!p.origin.eql(q.origin)) return null;
    const a = @abs(p.scale);
    const b = @abs(q.scale);
    if (a == b) {
        if (!p.normal.eql(q.normal.scale(-1))) return null;
    } else inline for (.{ "x", "y" }) |axis| {
        const x = Point{ .x = @field(p.normal, axis), .y = a };
        const y = Point{ .x = -@field(q.normal, axis), .y = b };
        if (g.crossSign(.zero, x, .zero, y) != .eq) return null;
    }
    return if ((p.scale < 0) == (q.scale < 0)) -1 else 1;
}

/// Closed half spaces. A point on the ruling belongs to both.
pub fn restrict(self: Plane, p: Vec) [2]?Vec {
    const d = self.field(p).value;
    if (d.low > 0) return .{ p, null };
    if (d.high < 0) return .{ null, p };
    const halves = self.split(p);
    return .{ halves.positive, halves.negative };
}

const Halves = struct { positive: Vec, negative: Vec };

/// Outward halfspace clipping of an axis-aligned edge. If the
/// crossing cannot be bounded, keep the whole candidate interval.
pub fn split(self: Plane, p: Vec) Halves {
    const both = Halves{ .positive = p, .negative = p };
    const horizontal = p.y.low == p.y.high;
    if (!horizontal and p.x.low != p.x.high) return both;
    const u = if (horizontal) p.x else p.y;
    const n = if (horizontal) self.normal.x else self.normal.y;
    if (n == 0 or u.low == u.high) return both;
    const edge = @import("Edge.zig"){ .axis = if (horizontal) 0 else 1, .fixed = if (horizontal) p.y.low else p.x.low };
    const root = edge.section(self) orelse return both;
    const cross = Chart.intersect(u, root) orelse return both;
    var lo = p;
    var hi = p;
    if (horizontal) {
        lo.x.high = cross.high;
        hi.x.low = cross.low;
    } else {
        lo.y.high = cross.high;
        hi.y.low = cross.low;
    }
    return if (n > 0) .{ .positive = hi, .negative = lo } else .{ .positive = lo, .negative = hi };
}
