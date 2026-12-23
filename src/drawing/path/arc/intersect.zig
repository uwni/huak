//! Intersections involving affine circular spans. The common conic equation
//! in frame (u,v) is cross(p-c,v)^2 + cross(u,p-c)^2 = cross(u,v)^2.
//! Both filtered and exact substitutions use the original affine frame.
const std = @import("std");
const g = @import("../../geometry.zig");
const Path = @import("../Path.zig");
const cubic = @import("../cubic/intersect.zig");
const equation = @import("../equation.zig");
const algebra = @import("../../algebra.zig");
const angular = @import("parameter.zig");
const Arc = Path.Arc;
const Span = Path.Curve;
const Point = g.Point;
const Hit = cubic.Intersection;
const Allocator = std.mem.Allocator;

const Vec = [2]f128;
fn wide(p: Point) Vec {
    return .{ p.x, p.y };
}
fn narrow(p: Vec) Point {
    return .{ .x = @floatCast(p[0]), .y = @floatCast(p[1]) };
}
fn scale(v: Vec, s: f128) Vec {
    return .{ v[0] * s, v[1] * s };
}
fn addPoints(v: Vec, w: Vec) Vec {
    return .{ v[0] + w[0], v[1] + w[1] };
}
fn sub(v: Vec, w: Vec) Vec {
    return .{ v[0] - w[0], v[1] - w[1] };
}
fn dot(a: Vec, b: Vec) f128 {
    return a[0] * b[0] + a[1] * b[1];
}
fn cross(a: Vec, b: Vec) f128 {
    return a[0] * b[1] - a[1] * b[0];
}
fn determinant(a: Arc) f128 {
    return cross(wide(a.u), wide(a.v));
}

const Query = struct {
    allocator: Allocator,
    tolerance: f64,
    hits: std.ArrayList(Hit) = .empty,

    const Contact = struct { point: Point, multiplicity: u8 };

    fn add(self: *Query, a: Arc, b: Span, x: f64, y: f64, contact: ?Contact) !void {
        if (x < 0 or x > 1 or y < 0 or y > 1) return;
        const p = a.at(x);
        const q = b.at(y);
        if (!p.isFinite() or !q.isFinite() or p.distance(q) > self.tolerance) return error.ResolutionLimit;
        if (contact == null) for (self.hits.items) |hit| {
            if (hit.a == x and hit.b == y) return;
        };
        // The same shared endpoint must carry bit-identical coordinates
        // on adjacent spans, including at the start/end of a closed path.
        const point = if (x == 0 or x == 1) p else if (y == 0 or y == 1) q else if (contact) |v| v.point else p.lerp(q, 0.5);
        if (!point.isFinite() or point.distance(p) > self.tolerance or point.distance(q) > self.tolerance) return error.ResolutionLimit;
        try self.hits.append(self.allocator, .{ .a = x, .b = y, .point = point, .multiplicity = if (contact != null and x > 0 and x < 1 and y > 0 and y < 1) contact.?.multiplicity else null });
    }

    fn circles(self: *Query, a: Arc, b: Span, ra: f128, rb: f128) !void {
        self.fastCircles(a, b, ra, rb) catch |err| switch (err) {
            error.ResolutionLimit => {
                self.hits.clearRetainingCapacity();
                var proof: equation.Proof = undefined;
                proof.init(self.allocator);
                defer proof.deinit();
                self.exactCircles(&proof, a, b, @floatCast(ra), @floatCast(rb)) catch |failure| return proof.failure(failure);
            },
            else => return err,
        };
    }

    fn fastCircles(self: *Query, a: Arc, b: Span, ra: f128, rb: f128) !void {
        const other = b.arc;
        const d = sub(wide(other.center), wide(a.center));
        const distance2 = dot(d, d);
        if (distance2 == 0) {
            if (ra == rb) try self.coaxial(a, b);
            return;
        }
        const sum2 = (ra + rb) * (ra + rb);
        const diff2 = (ra - rb) * (ra - rb);
        const outside = sum2 - distance2;
        const inside = distance2 - diff2;
        // The wide products lose at most 16 unit roundoffs. Keep another
        // significand for recovering directions, including the chord height.
        const bound = 0x1p-48 * (sum2 + distance2);
        if (outside < -bound or inside < -bound) return;
        if (outside <= bound or inside <= bound) return error.ResolutionLimit;
        const foot = scale(d, (distance2 + (ra - rb) * (ra + rb)) / (2 * distance2));
        const delta = scale(.{ -d[1], d[0] }, @sqrt(outside * inside) / (2 * distance2));
        const points = [_]Vec{ sub(foot, delta), addPoints(foot, delta) };

        for (points) |position| {
            const ta = try circleTime(a, position) orelse continue;
            const tb = try circleTime(other, sub(position, d)) orelse continue;
            const p = narrow(addPoints(wide(a.center), position));
            try self.add(a, b, ta, tb, .{ .point = p, .multiplicity = 1 });
        }
    }

    /// On identical ellipses an interval overlap contains an endpoint
    /// inside the other span, or both spans have the same two ends.
    fn coaxial(self: *Query, a: Arc, b: Span) !void {
        const other = b.arc;
        for ([_]f64{ 0, 1 }) |t| {
            if (a.timeOf(other.at(t))) |x| {
                if (x > 0 and x < 1) return error.CoincidentCurves;
                try self.add(a, b, x, t, null);
            }
            if (other.timeOf(a.at(t))) |y| {
                if (y > 0 and y < 1) return error.CoincidentCurves;
                try self.add(a, b, t, y, null);
            }
        }
        if (self.hits.items.len > 1) return error.CoincidentCurves;
    }

    fn regular(self: *Query, a: Arc, b: Span) !void {
        if (b == .arc) {
            const other = b.arc;
            if (a.radius()) |ra| {
                if (other.radius()) |rb| return self.circles(a, b, ra, rb);
            } else if (sameEllipse(a, other)) return self.coaxial(a, b);
            return self.implicit(a, b, 2);
        }
        if (b == .line) return self.implicit(a, b, 1);
        return self.implicit(a, b, 3);
    }

    fn circleTime(arc: Arc, relative: Vec) !?f64 {
        const x = dot(wide(arc.u), relative);
        const y = cross(wide(arc.u), relative);
        if (@min(@abs(x), @abs(y)) <= 0x1p-24 * @max(@abs(x), @abs(y))) return error.ResolutionLimit;
        const t = arc.direction(x, if (arc.circleCCW()) y else -y) orelse return null;
        if (@abs(t - 1) < 0x1p-24) return error.ResolutionLimit;
        if (t > 1) return null;
        return @floatCast(t);
    }

    // Let d=B-A, k=|d|²-ra²-rb² and w=2 ra rb. Parametrize
    // the common chord by a perpendicular offset (2t-1)w.
    // Its two solutions satisfy 4w²t(1-t)=k². This chart retains the
    // constructor radii even when a rounded phase changes |u|².
    noinline fn exactCircles(self: *Query, proof: *equation.Proof, a: Arc, b: Span, ra: f64, rb: f64) !void {
        const Q = algebra.Rational;
        const V = equation.Vector(Q);
        const arena = proof.arena.allocator();
        const d = try (try V.from(arena, b.arc.center)).sub(try V.from(arena, a.center));
        const r = try Q.from(arena, ra);
        const s = try Q.from(arena, rb);
        const rr = try r.square();
        const ss = try s.square();
        const k = try (try d.dot(d)).sub(try rr.add(ss));
        const w = try (try r.add(r)).mul(s);
        const twice = try w.add(w);
        const c = try twice.square();
        var buffer: [2]algebra.sturm.Root = undefined;
        const roots = (try proof.powerRoots(&.{ try k.square(), c.neg(), c }, &buffer)).?;
        if (roots.len == 0) return;
        const h = V{ .x = try d.y.neg().mul(w), .y = try d.x.mul(w) };
        const first = try k.add(try rr.add(rr));
        const second = (try k.add(try ss.add(ss))).neg();
        const u = V{ .x = try d.x.mul(first), .y = try d.y.mul(first) };
        const v = V{ .x = try d.x.mul(second), .y = try d.y.mul(second) };
        var left = [_]V{ try u.sub(h), try u.add(h) };
        var right = [_]V{ try v.sub(h), try v.add(h) };
        _ = try equation.frame(Q, arena, a, &left);
        _ = try equation.frame(Q, arena, b.arc, &right);
        const x = try angular.Frame(Q, 1).init(a, &left);
        const y = try angular.Frame(Q, 1).init(b.arc, &right);
        for (roots) |root| {
            var t = try algebra.RootValue.init(proof.isolation, root);
            const ta = try x.exact(a, &t) orelse continue;
            const tb = try y.exact(b.arc, &t) orelse continue;
            try self.add(a, b, ta, tb, .{ .point = a.at(ta).lerp(b.at(tb), 0.5), .multiplicity = @intCast(root.multiplicity.?) });
        }
    }

    fn implicit(self: *Query, a: Arc, b: Span, comptime n: usize) !void {
        var p: [n + 1]equation.Vector(algebra.Ball) = undefined;
        const controls = try equation.conic(algebra.Ball, self.allocator, a, b, n, &p);
        var buffer: [2 * n]algebra.filtered_roots.Estimate = undefined;
        if (algebra.filtered_roots.solve(2 * n, controls, &buffer)) |roots| {
            if (roots.len == 0) return;
            const frame = try angular.Frame(algebra.Ball, n).init(a, &p);
            for (roots) |r| {
                const u = if (n == 2) (angular.halfFiltered(b.arc, r) catch break) orelse continue else r.t;
                const x = (frame.filtered(a, r) catch break) orelse continue;
                self.add(a, b, x, u, .{ .point = b.at(u), .multiplicity = r.multiplicity }) catch |err| switch (err) {
                    error.ResolutionLimit => break,
                    else => return err,
                };
            } else return;
            self.hits.clearRetainingCapacity();
        }
        var proof: equation.Proof = undefined;
        proof.init(self.allocator);
        defer proof.deinit();
        self.exact(&proof, a, b, n) catch |err| switch (err) {
            error.CoincidentCurves => return error.CoincidentCurves,
            else => return proof.failure(err),
        };
    }

    noinline fn exact(self: *Query, proof: *equation.Proof, a: Arc, b: Span, comptime n: usize) !void {
        const arena = proof.arena.allocator();
        var p: [n + 1]equation.Vector(algebra.Rational) = undefined;
        const values = try equation.conic(algebra.Rational, arena, a, b, n, &p);
        var buffer: [2 * n]algebra.sturm.Root = undefined;
        const roots = try proof.roots(2 * n, values, &buffer) orelse {
            if (b == .arc) return self.coaxial(a, b);
            const x = a.timeOf(b.at(0)) orelse return;
            return self.add(a, b, x, 0, null);
        };
        if (roots.len == 0) return;
        const frame = try angular.Frame(algebra.Rational, n).init(a, &p);
        for (roots) |r| {
            var t = try algebra.RootValue.init(proof.isolation, r);
            const x = try frame.exact(a, &t) orelse continue;
            const u = if (n == 2) try angular.halfExact(b.arc, &t) orelse continue else blk: {
                try t.refine(if (r.local != null) 64 else 1);
                break :blk try equation.narrow(try t.sample());
            };
            const image = try equation.position(b, try t.sample());
            try self.add(a, b, x, u, .{ .point = image, .multiplicity = @intCast(r.multiplicity.?) });
        }
    }
};

fn sameEllipse(a: Arc, b: Arc) bool {
    if (!a.center.eql(b.center)) return false;
    // Rotating or reversing the phase of an ellipse leaves A*A^T unchanged.
    const rows = struct {
        fn matrix(span: Arc) [3]f128 {
            const x = Vec{ span.u.x, span.v.x };
            const y = Vec{ span.u.y, span.v.y };
            return .{ dot(x, x), dot(x, y), dot(y, y) };
        }
    }.matrix;
    const x = rows(a);
    const y = rows(b);
    if (std.meta.eql(x, y)) return true;
    // Subdivision rotates the frame with sin/cos and two products per
    // component. Only allow that roundoff when the phase actually changed.
    // Compare each row product at its own scale, independently of translation
    // and of the caller's spatial tolerance.
    if (cross(wide(a.u), wide(b.u)) == 0 or cross(wide(a.u), wide(b.v)) == 0) return false;
    const roundoff = 8 * std.math.floatEps(f64);
    const xx = @max(x[0], y[0]);
    const yy = @max(x[2], y[2]);
    return @abs(x[0] - y[0]) <= roundoff * xx and
        @abs(x[2] - y[2]) <= roundoff * yy and
        @abs(x[1] - y[1]) <= roundoff * @sqrt(xx * yy);
}

/// A non-singular quarter is injective. A rank-one projection retraces
/// an interval exactly when its tangent reverses along the support line.
pub fn retraces(a: Arc) bool {
    return determinant(a) == 0 and dot(wide(a.derivative(0)), wide(a.derivative(1))) < 0;
}

fn collapsed(span: Span) Span {
    if (span != .arc) return span;
    const a = span.arc;
    if (determinant(a) != 0 and a.sweep != 0) return span;
    var box = a.bounds();
    const axis = if (a.u.norm() > a.v.norm()) a.u else a.v;
    if ((axis.x < 0) != (axis.y < 0)) std.mem.swap(f64, &box.min.y, &box.max.y);
    return .{ .line = .{ box.min, box.max } };
}

fn times(input: Span, support: Span, t: f64, point: Point, result: *[2]f64) []const f64 {
    if (input != .arc or support == .arc) {
        result[0] = t;
        return result[0..1];
    }
    const arc = input.arc;
    const size = support.line[1].sub(support.line[0]);
    if (size.eql(.zero)) {
        result[0] = 0;
        return result[0..1];
    }
    const count = if (@abs(size.x) >= @abs(size.y)) arc.axisTimes("x", point.x, result) else arc.axisTimes("y", point.y, result);
    return result[0..count];
}

pub fn intersections(allocator: Allocator, first: Span, second: Span, tolerance: f64) ![]Hit {
    const a = collapsed(first);
    const b = collapsed(second);
    const box_a = if (a == .arc) a.arc.bounds() else a.toCubic().controlBounds();
    const box_b = if (b == .arc) b.arc.bounds() else b.toCubic().controlBounds();
    if (!box_a.overlaps(box_b, tolerance)) return allocator.alloc(Hit, 0);
    var query: Query = .{ .allocator = allocator, .tolerance = tolerance };
    defer query.hits.deinit(allocator);
    // For a circle against an ellipse, put the known radius on the
    // implicit side regardless of the order of the two paths.
    if (b == .arc and (a != .arc or (a.arc.radius() == null and b.arc.radius() != null))) {
        try query.regular(b.arc, a);
        for (query.hits.items) |*hit| std.mem.swap(f64, &hit.a, &hit.b);
    } else if (a == .arc) {
        try query.regular(a.arc, b);
    } else {
        const hits = try Path.intersect.polynomial(allocator, a, b, tolerance);
        defer allocator.free(hits);
        try query.hits.appendSlice(allocator, hits);
    }
    if ((first == .arc and a != .arc) or (second == .arc and b != .arc)) {
        var mapped: std.ArrayList(Hit) = .empty;
        defer mapped.deinit(allocator);
        for (query.hits.items) |hit| {
            var first_times: [2]f64 = undefined;
            var second_times: [2]f64 = undefined;
            for (times(first, a, hit.a, hit.point, &first_times)) |x| {
                for (times(second, b, hit.b, hit.point, &second_times)) |y| {
                    if (first.at(x).distance(second.at(y)) > tolerance) return error.ResolutionLimit;
                    try mapped.append(allocator, .{ .a = x, .b = y, .point = hit.point });
                }
            }
        }
        std.mem.swap(std.ArrayList(Hit), &mapped, &query.hits);
    }
    return query.hits.toOwnedSlice(allocator);
}
