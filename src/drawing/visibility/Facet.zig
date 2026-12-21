//! A projected triangle with an affine depth field. Keep the original
//! vertices through clipping so repeated cuts never redefine the plane.
const std = @import("std");
const g = @import("../geometry.zig");
const Ball = @import("../algebra.zig").Ball;
const Ribbon = @import("../pen/Ribbon.zig");
const Point = g.Point;
const Facet = @This();

pub const Triangle = [3]Point;
pub const Vertex = struct {
    p: Point,
    z: f64,
    inner: bool,
};

p: Triangle,
z: [3]f64,
patch: u32,
path: u32,
band: Ribbon.Band,
inner: u3,

pub fn init(patch: u32, path: u32, band: Ribbon.Band, vertices: [3]Vertex) ?Facet {
    var v = vertices;
    switch (g.orientation(v[0].p, v[1].p, v[2].p)) {
        .eq => return null,
        .lt => std.mem.swap(Vertex, &v[1], &v[2]),
        .gt => {},
    }
    var inner: u3 = 0;
    inline for (0..3) |i| {
        if (v[i].inner) inner |= 1 << i;
    }
    return .{
        .p = .{ v[0].p, v[1].p, v[2].p },
        .z = .{ v[0].z, v[1].z, v[2].z },
        .patch = patch,
        .path = path,
        .band = band,
        .inner = inner,
    };
}

pub fn contains(self: *const Facet, q: Point) bool {
    inline for (0..3) |i| {
        const next = (i + 1) % 3;
        const side = g.orientation(self.p[i], self.p[next], q);
        if (side == .lt) return false;
        if (side == .eq and self.inner & (1 << i) != 0 and
            (self.inner & (1 << next) != 0 or self.p[i].eql(q))) return false;
    }
    return true;
}

pub fn above(self: *const Facet, other: *const Facet, p: Point) !bool {
    if (self.high() < other.low()) return false;
    if (self.low() > other.high()) return true;
    const d = try self.difference(other, p);
    return d > 0 or (d == 0 and self.winsTie(other));
}

pub fn low(self: *const Facet) f64 {
    return @min(self.z[0], self.z[1], self.z[2]);
}
pub fn high(self: *const Facet) f64 {
    return @max(self.z[0], self.z[1], self.z[2]);
}

// Sign of this plane minus z at q, even outside the triangle. Use
// homogeneous barycentric coordinates so the error filter needs no
// division by the projected area. Facet.init guarantees positive area.
fn planeSide(self: *const Facet, q: Point, z: f64) !?std.math.Order {
    if (self.low() == self.high()) return std.math.order(self.z[0], z);
    var x: [3]Ball = undefined;
    var y: [3]Ball = undefined;
    for (self.p, 0..) |p, i| {
        x[i] = try (Ball{ .value = p.x }).sub(.{ .value = q.x });
        y[i] = try (Ball{ .value = p.y }).sub(.{ .value = q.y });
    }
    var sum: Ball = .{ .value = 0 };
    inline for (0..3) |i| {
        const b = (i + 1) % 3;
        const c = (i + 2) % 3;
        const det = try (try x[b].mul(y[c])).sub(try x[c].mul(y[b]));
        const delta = try (Ball{ .value = self.z[i] }).sub(.{ .value = z });
        sum = try sum.add(try det.mul(delta));
    }
    return sum.sign();
}

fn across(self: *const Facet, other: *const Facet) !?std.math.Order {
    const first = try self.planeSide(other.p[0], other.z[0]) orelse return null;
    for (1..3) |i| if (try self.planeSide(other.p[i], other.z[i]) != first) return null;
    return first;
}

/// An affine difference with the same sign at all three corners of
/// either parent has that sign on every fragment of their intersection.
/// An uncertain sign falls through to clipping the actual overlap.
pub fn dominates(self: *const Facet, other: *const Facet) !?bool {
    const tie = self.winsTie(other);
    if (self.high() < other.low() or (self.high() == other.low() and !tie)) return false;
    if (self.low() > other.high() or (self.low() == other.high() and tie)) return true;
    if (try self.across(other)) |order| return if (order == .eq) tie else order == .gt;
    if (try other.across(self)) |order| return if (order == .eq) tie else order == .lt;
    return null;
}

pub fn determinant(o: Point, a: Point, b: Point) f128 {
    const x = @as(f128, a.x) - o.x;
    const y = @as(f128, a.y) - o.y;
    const left = x * (@as(f128, b.y) - o.y);
    const right = y * (@as(f128, b.x) - o.x);
    const delta = left - right;
    if (@abs(delta) > 8 * std.math.floatEps(f128) * (@abs(left) + @abs(right))) return delta;
    return @import("../predicates.zig").wideCross(o, a, o, b);
}

fn interpolate(self: *const Facet, q: Point) f128 {
    if (self.low() == self.high()) return self.z[0];
    inline for (0..3) |i| if (q.eql(self.p[i])) return self.z[i];
    const a, const b, const c = self.p;
    const det = determinant(a, b, c);
    const u = determinant(a, q, c);
    const v = determinant(a, b, q);
    const z0: f128 = self.z[0];
    return z0 + (u * (@as(f128, self.z[1]) - z0) + v * (@as(f128, self.z[2]) - z0)) / det;
}

pub fn depth(self: *const Facet, q: Point) !f64 {
    const z: f64 = @floatCast(self.interpolate(q));
    if (!std.math.isFinite(z)) return error.PrecisionRange;
    return z;
}

/// Compare a pair only inside the intersection of their projected domains.
/// Retain the extra precision through the equal-depth intersection.
pub fn difference(self: *const Facet, other: *const Facet, q: Point) !f128 {
    const dz = self.interpolate(q) - other.interpolate(q);
    if (!std.math.isFinite(dz)) return error.PrecisionRange;
    return dz;
}

pub fn source(self: *const Facet) @import("../Visibility.zig").Source {
    return .{ .path = self.path, .patch = self.patch, .band = self.band };
}

pub fn winsTie(self: *const Facet, other: *const Facet) bool {
    return self.source().winsTie(other.source());
}
