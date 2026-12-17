//! Cubics for the right-hand parallel of a regular curve. Interpolate the
//! unit normal and its first derivative at both ends (cubic Hermite); add
//! this displacement to the source Bezier. Test the entire interval with
//! Bernstein product coefficients before accepting the candidate.
const g = @import("../../geometry.zig");
const Direction = @import("../../path/Direction.zig");
const prep = @import("prepare.zig");
const Derivative = prep.Derivative;
const Builder = @import("Builder.zig");
const Error = @import("../envelope.zig").Error;
const Point = g.Point;
const Cubic = g.Cubic;

pub fn right(tangent: Point) Point {
    return .{ .x = tangent.y, .y = -tangent.x };
}

// As in the polygon tracer, split the direction field independently of
// position, so small changes survive subdivision at large translations.
// At an endpoint stop, cancel the common factor in the derivative first.
fn field(curve: Cubic) Error!?Derivative {
    if (!curve.p0.eql(curve.p1) and !curve.p2.eql(curve.p3)) return try Derivative.init(curve);
    const direction = Direction.init(curve, true) catch |err| switch (err) {
        error.UndefinedPathFrame => return null,
        error.NonFinite => return error.NonFinite,
    };
    var scale: f128 = 0;
    for (direction.controls) |v| scale = @max(scale, @abs(v[0]), @abs(v[1]));
    var result: Derivative = undefined;
    for (direction.controls, &result.controls) |v, *out| out.* = .{ .x = @floatCast(v[0] / scale), .y = @floatCast(v[1] / scale) };
    return result;
}

// Project the convex hull of T onto either coordinate axis. A positive
// lower bound on speed guarantees a single continuous normal on this span.
fn lowerSpeed(d: Derivative) f64 {
    const a, const b, const c = d.controls;
    return @max(@min(a.x, b.x, c.x), -@max(a.x, b.x, c.x), @min(a.y, b.y, c.y), -@max(a.y, b.y, c.y));
}
fn regular(d: Derivative, depth: usize) bool {
    if (lowerSpeed(d) > 0) return true;
    if (depth == 0 or prep.zero(d.controls[0]) or prep.zero(d.controls[2])) return false;
    const halves = d.split(0.5);
    return regular(halves.left, depth - 1) and regular(halves.right, depth - 1);
}
pub fn canTrace(curve: Cubic, depth: usize) Error!bool {
    if (prep.stationary(curve)) return true;
    return regular(try field(curve) orelse return false, depth);
}

// D is a cubic approximating the unit normal. A bound a on |D.T|/|T|
// controls its tangential component. A bound b on ||D|²-1| then gives
// |normal component - 1| <= b + a², provided b + a² < 1: the normal
// component starts at +1 and cannot cross zero. The triangle inequality
// gives a + b + a². No sampled maximum enters the acceptance test.
fn within(d: Derivative, speed: f64, n: Cubic, budget: f64) bool {
    const a, const b, const c = d.controls;
    const p, const q, const r, const s = .{ n.p0, n.p1, n.p2, n.p3 };
    // Coefficients of D.T (degree 5) and D.D - 1 (degree 6). The weights
    // are binom(m,i)*binom(n,j)/binom(m+n,i+j) for each product.
    const tangent = @max(
        @abs(p.dot(a)),
        @abs(2 * p.dot(b) + 3 * q.dot(a)) / 5,
        @abs(p.dot(c) + 6 * q.dot(b) + 3 * r.dot(a)) / 10,
        @abs(s.dot(a) + 6 * r.dot(b) + 3 * q.dot(c)) / 10,
        @abs(2 * s.dot(b) + 3 * r.dot(c)) / 5,
        @abs(s.dot(c)),
    ) / speed;
    if (!(tangent < budget)) return false;
    const length = @max(
        @abs(p.dot(p) - 1),
        @abs(p.dot(q) - 1),
        @abs((2 * p.dot(r) + 3 * q.dot(q)) / 5 - 1),
        @abs((p.dot(s) + 9 * q.dot(r)) / 10 - 1),
        @abs((2 * s.dot(q) + 3 * r.dot(r)) / 5 - 1),
        @abs(s.dot(r) - 1),
        @abs(s.dot(s) - 1),
    );
    const radial = length + tangent * tangent;
    return radial < 1 and tangent + radial <= budget;
}

fn candidate(d: Derivative) Error!Cubic {
    const a, const b, const c = d.controls;
    const first = try a.normalized();
    const last = try c.normalized();
    const p = right(first);
    const s = right(last);
    // For N = right(T/|T|), N' = unit(T) * cross(unit(T),T')/|T|.
    return .{
        .p0 = p,
        .p1 = p.add(first.scale((2.0 / 3.0) * first.cross(b) / a.norm())),
        .p2 = s.add(last.scale((2.0 / 3.0) * last.cross(b) / c.norm())),
        .p3 = s,
    };
}

/// Fit both sides of a brush strip at once. Its center stays the original
/// cubic. A null result requests a finer parameter interval.
pub fn normalField(curve: Cubic, budget: f64) Error!?Cubic {
    const d = try field(curve) orelse return null;
    const speed = lowerSpeed(d);
    if (speed <= 0) return null;
    const normal = try candidate(d);
    if (!normal.isFinite() or !within(d, speed, normal, budget)) return null;
    return normal;
}

// The parallel's speed along the source tangent is
// |B'| + r cross(T,T') / |T|². Its sign can change even on a regular
// source. Fitting straight across such a cusp can produce a small loop
// well inside the spatial tolerance, which changes the winding.
fn fold(curve: Cubic, d: Derivative, radius: f64, negative: bool) f64 {
    const a, const b, const c = d.controls;
    var lo: f64 = 0;
    var hi: f64 = 1;
    while (true) {
        const t = (lo + hi) * 0.5;
        if (t == lo or t == hi) return t;
        const first = a.lerp(b, t);
        const last = b.lerp(c, t);
        const tangent = first.lerp(last, t);
        const velocity = curve.derivative(t).norm() * tangent.dot(tangent) + radius * tangent.cross(last.sub(first)) * 2;
        if (velocity == 0) return t;
        if ((velocity < 0) == negative) lo = t else hi = t;
    }
}

const Stops = struct { first: bool = false, last: bool = false };

fn append(builder: *Builder, curve: Cubic, d: Derivative, radius: f64, depth: usize, stops: Stops) Error!void {
    const speed = lowerSpeed(d);
    var cusp: ?f64 = null;
    if (speed > 0) {
        var n = try candidate(d);
        // The two pieces at a fold have a common zero handle. Test the
        // adjusted displacement too, so splitting does not spend extra error.
        if (stops.first) n.p1 = n.p0.add(curve.p0.sub(curve.p1).scale(1 / radius));
        if (stops.last) n.p2 = n.p3.add(curve.p3.sub(curve.p2).scale(1 / radius));
        // Match the support-polygon error allocation of the ellipse adapter.
        if (n.isFinite() and within(d, speed, n, builder.options.tolerance * 0.25 / radius)) {
            const first = curve.p1.sub(curve.p0).add(n.p1.sub(n.p0).scale(radius)).dot(d.controls[0]);
            const last = curve.p3.sub(curve.p2).add(n.p3.sub(n.p2).scale(radius)).dot(d.controls[2]);
            if (!stops.first and !stops.last and ((first > 0 and last < 0) or (first < 0 and last > 0))) {
                cusp = fold(curve, d, radius, first < 0);
            } else {
                const end = try builder.offsetPoint(curve.p3, n.p3.scale(radius));
                try builder.cubicTo(
                    if (stops.first) builder.result.current.? else try builder.offsetPoint(curve.p1, n.p1.scale(radius)),
                    if (stops.last) end else try builder.offsetPoint(curve.p2, n.p2.scale(radius)),
                    end,
                );
                return;
            }
        }
    }
    if (depth == 0) return error.StrokeWorkLimit;
    const t = cusp orelse 0.5;
    const halves = curve.split(t);
    const slopes = d.split(t);
    try append(builder, halves.left, slopes.left, radius, depth - 1, .{ .first = stops.first, .last = cusp != null });
    try append(builder, halves.right, slopes.right, radius, depth - 1, .{ .first = cusp != null, .last = stops.last });
}

pub fn trace(builder: *Builder, curve: Cubic, radius: f64) Error!void {
    const d = try field(curve) orelse return error.ZeroVector;
    try append(builder, curve, d, radius, builder.options.max_depth, .{});
}
