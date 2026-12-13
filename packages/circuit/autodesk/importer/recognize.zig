//! Recognise closed constructions from DXF topology. The tolerance only
//! compares source coordinates. It never supplies a dimension or snaps a pin.
const std = @import("std");
const Point = @import("dxf.zig").Point;
const Vertex = @import("geometry.zig").Vertex;

// Coordinates that should coincide can differ after DXF placement. Bound
// floating-point residuals in model space by the geometry kernel's tolerance.
extern fn circuit_confusion() f64;
extern fn circuit_line_circle(a: *const Point, b: *const Point, center: *const Point, radius: f64, points: *[2]Point) c_int;
pub fn same(a: Point, b: Point) bool {
    return distance(a, b) <= circuit_confusion();
}
pub fn delta(a: Point, b: Point) Point {
    return .{ a[0] - b[0], a[1] - b[1] };
}
pub fn midpoint(a: Point, b: Point) Point {
    return .{ (a[0] + b[0]) / 2, (a[1] + b[1]) / 2 };
}
pub fn distance(a: Point, b: Point) f64 {
    const d = delta(a, b);
    return @sqrt(d[0] * d[0] + d[1] * d[1]);
}
pub fn degrees(d: Point) f64 {
    return std.math.radiansToDegrees(std.math.atan2(d[1], d[0]));
}

pub const Box = struct { at: Point, width: f64, height: f64, angle: f64 };
pub fn rectangle(p: [4]Point) ?Box {
    // A parallelogram with equal diagonals is a rectangle. Retain the
    // axes of rotated frames instead of aligning them to a bounding box.
    if (!same(midpoint(p[0], p[2]), midpoint(p[1], p[3]))) return null;
    if (@abs(distance(p[0], p[2]) - distance(p[1], p[3])) > circuit_confusion()) return null;
    const u = delta(p[1], p[0]);
    const v = delta(p[3], p[0]);
    const w = distance(p[0], p[1]);
    const h = distance(p[0], p[3]);
    if (w <= circuit_confusion() or h <= circuit_confusion()) return null;
    if (@abs(u[0] * v[0] + u[1] * v[1]) > circuit_confusion() * @min(w, h)) return null;
    // Exact horizontal and vertical edges share one definition independent
    // of start corner and traversal order.
    if ((u[0] == 0 and v[1] == 0) or (u[1] == 0 and v[0] == 0)) {
        return .{ .at = .{ @min(p[0][0], p[2][0]), @min(p[0][1], p[2][1]) }, .width = @abs(p[0][0] - p[2][0]), .height = @abs(p[0][1] - p[2][1]), .angle = 0 };
    }
    const ccw = u[0] * v[1] - u[1] * v[0] > 0;
    return .{ .at = p[0], .width = if (ccw) w else h, .height = if (ccw) h else w, .angle = degrees(if (ccw) u else v) };
}

pub const Arc = struct {
    center: Point,
    radius: f64,
    start: f64,
    sweep: f64,

    pub fn point(self: Arc, offset: f64) Point {
        const t = std.math.degreesToRadians(self.start + offset);
        return .{ self.center[0] + self.radius * @cos(t), self.center[1] + self.radius * @sin(t) };
    }
};

pub const Head = struct {
    tip: Point,
    a: Point,
    b: Point,
    pub fn base(self: Head) Point {
        return midpoint(self.a, self.b);
    }
    pub fn edge(self: Head, p: Point, q: Point) bool {
        return (same(self.tip, p) and (same(q, self.a) or same(q, self.b))) or
            (same(self.a, p) and (same(q, self.tip) or same(q, self.b))) or
            (same(self.b, p) and (same(q, self.tip) or same(q, self.a)));
    }
    // DXF arcs run counterclockwise. Either end may meet a tip. Keep the
    // original circle and the opposite endpoint, cutting at the finite base
    // only when the arc leaves the tip in the direction of the head's back.
    pub fn arcShaft(self: Head, arc: *Arc) !void {
        const first = same(arc.point(0), self.tip);
        if (!first and !same(arc.point(arc.sweep), self.tip)) return;
        const radial = delta(self.tip, arc.center);
        const back = delta(self.base(), self.tip);
        const along = radial[0] * back[1] - radial[1] * back[0];
        if (if (first) along <= 0 else along >= 0) return;

        var points: [2]Point = undefined;
        const count = circuit_line_circle(&self.a, &self.b, &arc.center, arc.radius, &points);
        if (count < 0) return error.ArcIntersectionFailed;
        var trim = arc.sweep;
        for (points[0..@intCast(count)]) |p| {
            if (!between(self.a, p, self.b)) continue;
            const angle = degrees(delta(p, arc.center));
            const turn = if (first) angle - arc.start else arc.start + arc.sweep - angle;
            trim = @min(trim, @mod(turn, 360));
        }
        if (trim >= arc.sweep) return;
        if (first) arc.start += trim;
        arc.sweep -= trim;
    }
    // A shaft enters through the back of the head and ends between the
    // base and tip planes. In the source its centreline can miss the apex.
    // Keep leads extending out past the tip and lines crossing the sides.
    pub fn shaft(self: Head, end: *Point, other: Point) void {
        const axis = delta(self.base(), self.tip);
        const len = distance(self.base(), self.tip);
        const half = distance(self.a, self.b) / 2;
        const p = delta(end.*, self.tip);
        const depth = (axis[0] * p[0] + axis[1] * p[1]) / len;
        if (depth < -circuit_confusion() or depth >= len) return;
        if (@abs(axis[0] * p[1] - axis[1] * p[0]) >= half * len) return;
        const d = delta(other, end.*);
        const projected = (axis[0] * d[0] + axis[1] * d[1]) / len;
        if (projected <= len - depth) return;
        const t = (len - depth) / projected;
        const hit = Point{ end.*[0] + d[0] * t, end.*[1] + d[1] * t };
        if (distance(hit, self.base()) < half) end.* = hit;
    }
};

// In this library closed narrow isosceles SOLIDs and tapered segments
// encode arrowheads. Do not turn arbitrary three-point areas into marks.
pub fn head(points: [3]Point) ?Head {
    for (points, 0..) |tip, i| {
        const a = points[(i + 1) % 3];
        const b = points[(i + 2) % 3];
        if (@abs(distance(a, tip) - distance(b, tip)) > circuit_confusion()) continue;
        if (distance(a, b) <= circuit_confusion() or distance(tip, midpoint(a, b)) <= distance(a, b)) continue;
        return .{ .tip = tip, .a = a, .b = b };
    }
    return null;
}

pub const Round = struct { center: Point, radius: f64 };

pub fn between(a: Point, p: Point, b: Point) bool {
    const u = delta(p, a);
    const v = delta(b, p);
    if (u[0] * v[0] + u[1] * v[1] <= 0) return false;
    return @abs(u[0] * v[1] - u[1] * v[0]) <= circuit_confusion() * distance(a, b);
}

pub const Ellipse = struct { center: Point, major: f64, minor: f64, angle: f64 };

// Old POLYLINE exports of ellipses use one constant parameter step.
// The neighbours of p0 determine the entire construction analytically:
// p(t) = c + u cos(t) + v sin(t). Validate every vertex, without fitting.
pub fn ellipse(vertices: []const Vertex) ?Ellipse {
    // Five points can always specify a conic. Require independent checks.
    const n = vertices.len;
    if (n <= 5) return null;
    for (vertices) |v| if (v.bulge != 0) return null;
    const step = 2 * std.math.pi / @as(f64, @floatFromInt(n));
    const p = vertices[0].p;
    const prev = vertices[n - 1].p;
    const next = vertices[1].p;
    var c: Point = undefined;
    var u: Point = undefined;
    var v: Point = undefined;
    for (0..2) |i| {
        u[i] = ((p[i] - prev[i]) + (p[i] - next[i])) / (2 * (1 - @cos(step)));
        c[i] = p[i] - u[i];
        v[i] = (next[i] - prev[i]) / (2 * @sin(step));
    }
    // Rotate the parameter origin so the two radius vectors are orthogonal.
    const phase = std.math.atan2(2 * (u[0] * v[0] + u[1] * v[1]), u[0] * u[0] + u[1] * u[1] - v[0] * v[0] - v[1] * v[1]) / 2;
    var a: Point = undefined;
    var b: Point = undefined;
    for (0..2) |i| {
        a[i] = u[i] * @cos(phase) + v[i] * @sin(phase);
        b[i] = v[i] * @cos(phase) - u[i] * @sin(phase);
    }
    const major = distance(a, .{ 0, 0 });
    const minor = distance(b, .{ 0, 0 });
    // Regular polygons (notably the hexagons) have no distinguished axis.
    if (minor <= circuit_confusion() or major - minor <= circuit_confusion()) return null;
    for (vertices, 0..) |vertex, i| {
        const t = step * @as(f64, @floatFromInt(i)) - phase;
        var q: Point = undefined;
        for (0..2) |j| q[j] = c[j] + a[j] * @cos(t) + b[j] * @sin(t);
        if (!same(vertex.p, q)) return null;
    }
    return .{ .center = c, .major = major, .minor = minor, .angle = degrees(a) };
}

pub fn boxOutline(v: []const Vertex) ?Box {
    if (v.len != 4) return null;
    for (v) |vertex| if (vertex.bulge != 0) return null;
    return rectangle(.{ v[0].p, v[1].p, v[2].p, v[3].p });
}

// Solid faces and hatch masks share the same boundary representation.
pub const Boundary = struct {
    vertices: []const Vertex,
    pub fn jsonStringify(self: Boundary, out: *std.json.Stringify) !void {
        if (disk(self.vertices)) |d| return out.write(.{ "disk", d.center, d.radius });
        if (boxOutline(self.vertices)) |b| return out.write(.{ "box", b.at, b.width, b.height, b.angle });
        try out.write(.{ "solid", self.vertices });
    }
};

pub fn disk(vertices: []const Vertex) ?Round {
    // Two signed semicircles sharing a diameter form a full circle.
    if (vertices.len != 2 or @abs(@abs(vertices[0].bulge) - 1) > std.math.floatEps(f64) * 4 or
        @abs(vertices[0].bulge - vertices[1].bulge) > std.math.floatEps(f64) * 4) return null;
    const a = vertices[0].p;
    const b = vertices[1].p;
    if (same(a, b)) return null;
    return .{ .center = midpoint(a, b), .radius = distance(a, b) / 2 };
}
