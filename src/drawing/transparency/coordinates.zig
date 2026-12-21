//! Paint coordinates pulled back to the local frame of the output path.
//! A linear gradient is an affine scalar field, not a vector. The inverse
//! transpose acting on its normal also handles shear and nonuniform scale.
const std = @import("std");
const g = @import("../geometry.zig");
const Ramp = @import("../style.zig").Gradient.Ramp;
const Q = @import("../algebra.zig").Rational;
const Allocator = std.mem.Allocator;
const Transform = g.Transform;
const Point = g.Point;

pub const Vec = struct {
    x: Q,
    y: Q,
    pub fn from(a: Allocator, p: Point) !Vec {
        return .{ .x = try Q.from(a, p.x), .y = try Q.from(a, p.y) };
    }
    pub fn add(u: Vec, v: Vec) !Vec {
        return .{ .x = try u.x.add(v.x), .y = try u.y.add(v.y) };
    }
    pub fn sub(u: Vec, v: Vec) !Vec {
        return .{ .x = try u.x.sub(v.x), .y = try u.y.sub(v.y) };
    }
    pub fn scale(u: Vec, k: Q) !Vec {
        return .{ .x = try u.x.mul(k), .y = try u.y.mul(k) };
    }
    pub fn dot(u: Vec, v: Vec) !Q {
        return (try u.x.mul(v.x)).add(try u.y.mul(v.y));
    }
    pub fn cross(u: Vec, v: Vec) !Q {
        return (try u.x.mul(v.y)).sub(try u.y.mul(v.x));
    }
    pub fn point(u: Vec) !Point {
        const p = Point{ .x = u.x.float(), .y = u.y.float() };
        if (!p.isFinite()) return error.PrecisionRange;
        return p;
    }
};

const Frame = struct {
    i: Vec,
    j: Vec,
    o: Vec,
    fn from(a: Allocator, t: Transform) !Frame {
        return .{ .i = try Vec.from(a, .{ .x = t.a, .y = t.b }), .j = try Vec.from(a, .{ .x = t.c, .y = t.d }), .o = try Vec.from(a, .{ .x = t.e, .y = t.f }) };
    }
    fn apply(f: Frame, p: Vec) !Vec {
        return f.o.add(try (try f.i.scale(p.x)).add(try f.j.scale(p.y)));
    }
    fn solve(f: Frame, p: Vec) !Vec {
        const det = try f.i.cross(f.j);
        if (det.zero()) return error.SingularTransform;
        const v = try p.sub(f.o);
        return .{ .x = try (try v.cross(f.j)).div(det), .y = try (try f.i.cross(v)).div(det) };
    }
};

pub const Range = struct {
    low: Q,
    high: Q,
    pub fn include(r: *Range, v: Q) !void {
        if (try v.less(r.low)) r.low = v;
        if (try r.high.less(v)) r.high = v;
    }
};

pub const Field = struct {
    origin: Vec,
    direction: Vec,
    radial: bool,
    pub fn init(a: Allocator, r: Ramp, radial: bool, src: Transform, dst: Transform) !Field {
        const start = try Vec.from(a, r.start);
        const end = try Vec.from(a, r.end);
        const d = try end.sub(start);
        if (std.meta.eql(src, dst)) return .{ .origin = start, .direction = d, .radial = radial };
        const source = try Frame.from(a, src);
        const target = try Frame.from(a, dst);
        const origin = try target.solve(try source.apply(start));
        if (radial) {
            // A circle stays a circle iff the relative linear map is
            // a similarity, including a reflection.
            const i = try (try target.solve(try source.o.add(source.i))).sub(try target.solve(source.o));
            const j = try (try target.solve(try source.o.add(source.j))).sub(try target.solve(source.o));
            if (!(try i.dot(j)).zero() or !(try i.dot(i)).equal(try j.dot(j))) return error.OverlappingVaryingPaints;
            return .{ .origin = origin, .direction = try (try target.solve(try source.apply(end))).sub(origin), .radial = true };
        }
        const det = try source.i.cross(source.j);
        if (det.zero()) return error.SingularTransform;
        const denominator = try det.mul(try d.dot(d));
        const normal = Vec{
            .x = try (try (try d.x.mul(source.j.y)).sub(try d.y.mul(source.i.y))).div(denominator),
            .y = try (try (try source.i.x.mul(d.y)).sub(try source.j.x.mul(d.x))).div(denominator),
        };
        const v = Vec{ .x = try normal.dot(target.i), .y = try normal.dot(target.j) };
        return fromNormal(origin, v);
    }

    pub fn fromNormal(origin: Vec, v: Vec) !Field {
        const length2 = try v.dot(v);
        if (length2.zero()) return error.SingularTransform;
        return .{ .origin = origin, .direction = try v.scale(try (try Q.from(v.x.arena(), 1)).div(length2)), .radial = false };
    }

    pub fn position(f: Field, t: Q) !Vec {
        return f.origin.add(try f.direction.scale(t));
    }
    pub fn parameter(f: Field, p: Vec) !Q {
        const delta = try p.sub(f.origin);
        const v = if (f.radial) delta else f.direction;
        return (try delta.dot(v)).div(try f.direction.dot(f.direction));
    }
    // Extrema of a linear coordinate are at corners. For a radial
    // coordinate use squared distances and the nearest point of the box.
    pub fn bounds(f: Field, box: g.BBox) !Range {
        const a = f.origin.x.arena();
        const lo = try Vec.from(a, box.min);
        const hi = try Vec.from(a, box.max);
        const first = try f.parameter(lo);
        var r = Range{ .low = first, .high = first };
        try r.include(try f.parameter(hi));
        try r.include(try f.parameter(.{ .x = lo.x, .y = hi.y }));
        try r.include(try f.parameter(.{ .x = hi.x, .y = lo.y }));
        if (f.radial) {
            var p = f.origin;
            inline for (.{ "x", "y" }) |name| {
                const v = &@field(p, name);
                if (try v.less(@field(lo, name))) v.* = @field(lo, name);
                if (try @field(hi, name).less(v.*)) v.* = @field(hi, name);
            }
            r.low = try f.parameter(p);
        }
        return r;
    }

    pub fn compatible(f: Field, other: Field) !bool {
        if (f.radial != other.radial) return false;
        if (f.radial) return f.origin.x.equal(other.origin.x) and f.origin.y.equal(other.origin.y);
        return (try f.direction.cross(other.direction)).zero();
    }
};
