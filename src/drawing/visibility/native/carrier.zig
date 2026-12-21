//! An oriented zero set independent of the charts and trims that use
//! its sign. One intersection supplies both boundary events and links
//! of interior vertices. Offsets keep the exact length of the normal.
const std = @import("std");
const g = @import("../../geometry.zig");
const algebra = @import("../../algebra.zig");
const Q = algebra.Rational;
const Surd = algebra.Surd;
const Exit = @import("Boundary.zig").Exit;
const vectors = @import("../../path/equation.zig");
const Vec = vectors.Vector(Q);
const Allocator = std.mem.Allocator;

pub const Point = struct {
    x: Surd,
    y: Surd,

    pub fn copy(p: Point, a: Allocator) !Point {
        return .{ .x = try p.x.copy(a), .y = try p.y.copy(a) };
    }

    pub fn inside(p: Point, b: g.BBox) !bool {
        inline for (.{ "x", "y" }) |i| {
            const t = @field(p, i);
            if (try t.order(.rational(try Q.from(t.arena(), @field(b.min, i)))) != .gt or
                try t.order(.rational(try Q.from(t.arena(), @field(b.max, i)))) != .lt) return false;
        }
        return true;
    }
};

/// n.p + c = 0. A rational normal suffices even when the offset or
/// the constant of the radical axis involves several square roots.
pub const Line = struct {
    n: Vec,
    c: Surd,

    pub fn raw(x: Q, y: Q, c: Q) Line {
        return .{ .n = .{ .x = x, .y = y }, .c = .rational(c) };
    }

    pub fn atOrigin(x: Q, y: Q, p: g.Point) !Line {
        const n = Vec{ .x = x, .y = y };
        return raw(x, y, (try n.dot(try Vec.from(x.arena(), p))).neg());
    }

    pub fn copy(l: Line, a: Allocator) !Line {
        return .{ .n = try copyVec(l.n, a), .c = try l.c.copy(a) };
    }

    pub fn neg(l: Line) !Line {
        return .{ .n = .{ .x = l.n.x.neg(), .y = l.n.y.neg() }, .c = try l.c.neg() };
    }

    pub fn orientation(x: Line, y: Line) !?bool {
        if (!(try x.n.cross(y.n)).zero()) return null;
        const k = if (x.n.x.zero()) try y.n.y.div(x.n.y) else try y.n.x.div(x.n.x);
        const c = try x.c.mul(.rational(k));
        return if (try c.order(y.c) == .eq) k.negative() else null;
    }

    pub fn contains(l: Line, p: Point) !bool {
        const x = try p.x.mul(.rational(l.n.x));
        const y = try p.y.mul(.rational(l.n.y));
        return try (try (try x.add(y)).add(l.c)).sign() == .eq;
    }

    /// Eliminate x without division. The residual is y*den - num.
    pub fn eliminate(x: Line, y: Line) !struct { den: Q, num: Surd } {
        return .{ .den = try x.n.cross(y.n), .num = try determinant(x.c, y.n.x, y.c, x.n.x) };
    }

    fn determinant(a: Surd, b: Q, c: Surd, d: Q) !Surd {
        return (try a.mul(.rational(b))).sub(try c.mul(.rational(d)));
    }

    pub fn meet(x: Line, y: Line) !?Point {
        const row = try x.eliminate(y);
        if (row.den.zero()) return null;
        const inv = Surd.rational(try row.den.reciprocal());
        const u = try determinant(y.c, x.n.y, x.c, y.n.y);
        return .{ .x = try u.mul(inv), .y = try row.num.mul(inv) };
    }
};

fn copyVec(p: Vec, a: Allocator) !Vec {
    return .{ .x = try p.x.copy(a), .y = try p.y.copy(a) };
}

pub const Radial = struct {
    center: Vec,
    radius: Surd,
    inward: bool,

    fn orientation(x: Radial, y: Radial) !?bool {
        if (!x.center.x.equal(y.center.x) or !x.center.y.equal(y.center.y)) return null;
        if (try x.radius.order(y.radius) != .eq) return null;
        return x.inward != y.inward;
    }
};

/// A non-discrete intersection has a shared support. Otherwise a
/// repeated root occurs once and distinct branches occur separately.
pub const Roots = union(enum) {
    same,
    apart,
    one: [1]Point,
    two: [2]Point,

    pub fn points(r: *const Roots) []const Point {
        return switch (r.*) {
            .same, .apart => &.{},
            .one => |*p| p,
            .two => |*v| v,
        };
    }
};

pub const Equation = union(enum) {
    line: Line,
    radial: Radial,

    pub fn copy(x: Equation, a: Allocator) !Equation {
        return switch (x) {
            .line => |l| .{ .line = try l.copy(a) },
            .radial => |r| .{ .radial = .{ .center = try copyVec(r.center, a), .radius = try r.radius.copy(a), .inward = r.inward } },
        };
    }

    pub fn orientation(x: Equation, y: Equation) !?bool {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return null;
        return switch (x) {
            .line => |l| l.orientation(y.line),
            .radial => |r| r.orientation(y.radial),
        };
    }

    pub fn contains(x: Equation, p: Point) !bool {
        switch (x) {
            .line => |l| return l.contains(p),
            .radial => |r| {
                const dx = try p.x.sub(.rational(r.center.x));
                const dy = try p.y.sub(.rational(r.center.y));
                const d2 = try (try dx.squared()).add(try dy.squared());
                return try d2.order(try r.radius.squared()) == .eq;
            },
        }
    }

    pub fn intersect(x: Equation, y: Equation) !Roots {
        if (x == .line and y == .line) {
            if (try x.line.meet(y.line)) |p| return .{ .one = .{p} };
            return if (try x.orientation(y) != null) .same else .apart;
        }
        const disk = if (x == .radial) x.radial else y.radial;
        const p = disk.center;
        const a = p.x.arena();
        const r2 = try disk.radius.squared();
        const line = if (x == .line) x.line else if (y == .line) y.line else blk: {
            // Subtract the two powers, eliminating the quadratic part.
            const delta = try y.radial.center.sub(p);
            if (delta.x.zero() and delta.y.zero()) return if (try disk.radius.order(y.radial.radius) == .eq) .same else .apart;
            const diff = try (try y.radial.radius.squared()).sub(r2);
            const half = try Q.from(a, 0.5);
            const c = try (try delta.dot(p)).add(try (try delta.dot(delta)).mul(half));
            break :blk Line{ .n = delta, .c = try diff.affine(half, c.neg()) };
        };
        const n = line.n;
        const d = try n.dot(n);
        const h = try line.c.add(.rational(try n.dot(p)));
        const gap = try (try r2.mul(.rational(d))).sub(try h.squared());
        const root = try gap.sqrt() orelse return .apart;
        const u = try n.x.neg().div(d);
        const v = try n.y.neg().div(d);
        const m = Point{ .x = try h.affine(u, p.x), .y = try h.affine(v, p.y) };
        if (try root.sign() == .eq) return .{ .one = .{m} };
        const dx = try root.mul(.rational(v.neg()));
        const dy = try root.mul(.rational(u));
        return .{ .two = .{
            .{ .x = try m.x.add(dx), .y = try m.y.add(dy) },
            .{ .x = try m.x.sub(dx), .y = try m.y.sub(dy) },
        } };
    }

    /// Intersect with the actual cell side. The isolating interval
    /// must contain exactly one root, never a nearest rounded value.
    pub fn restrict(self: Equation, fixed: Q, e: Exit) !?Surd {
        const horizontal = e.side % 2 == 0;
        const a = fixed.arena();
        const axis = Line.raw(try Q.fromInt(a, @intFromBool(!horizontal)), try Q.fromInt(a, @intFromBool(horizontal)), fixed.neg());
        const low = Surd.rational(try Q.from(a, e.root.low));
        const high = Surd.rational(try Q.from(a, e.root.high));
        const roots = try self.intersect(.{ .line = axis });
        var key: ?Surd = null;
        for (roots.points()) |p| {
            const t = if (horizontal) p.x else p.y;
            if (try t.order(low) == .lt or try t.order(high) == .gt) continue;
            if (key != null) return null;
            key = t;
        }
        return key;
    }
};

test "visibility real intersections preserve incidence across unrelated offsets" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const zero = try Q.fromInt(a, 0);
    const one = try Q.fromInt(a, 1);
    const two = try Q.fromInt(a, 2);
    const five = try Q.fromInt(a, 5);
    const s = try Surd.offset(zero, one.neg(), two);
    const h = try Surd.offset(zero, one.neg(), five);
    const lines = [_]Equation{
        .{ .line = .{ .n = .{ .x = one, .y = one }, .c = s } },
        .{ .line = .{ .n = .{ .x = one, .y = two.neg() }, .c = h } },
    };
    const disks = [_]Equation{
        .{ .radial = .{ .center = .{ .x = zero, .y = zero }, .radius = try Surd.offset(one, one, two), .inward = false } },
        .{ .radial = .{ .center = .{ .x = two, .y = zero }, .radius = try Surd.offset(one, one, five), .inward = true } },
    };
    for ([_][2]Equation{ lines, disks, .{ lines[1], disks[0] } }) |pair| {
        const x = pair[0];
        const y = pair[1];
        const xy = try x.intersect(y);
        const yx = try y.intersect(x);
        const n: usize = if (x == .line and y == .line) 1 else 2;
        try t.expectEqual(n, xy.points().len);
        try t.expectEqual(n, yx.points().len);
        for (xy.points()) |p| {
            try t.expect(try x.contains(p));
            try t.expect(try y.contains(p));
            var matches: usize = 0;
            for (yx.points()) |v| {
                if (try p.x.order(v.x) == .eq and try p.y.order(v.y) == .eq) matches += 1;
            }
            try t.expectEqual(1, matches);
        }
    }
    // x²+y²=(1+√2)² restricted to x=1. The two signed roots have
    // the same square. An interval containing both must not select one.
    for ([_]u2{ 0, 1, 2, 3 }) |side| {
        var e = Exit{ .side = side, .cut = 0, .root = .{ .low = -3, .high = 3 } };
        try t.expect(try disks[0].restrict(one, e) == null);
        e.root.low = 0;
        const u = (try disks[0].restrict(one, e)).?;
        try t.expectEqual(.gt, try u.sign());
        try t.expectEqual(.eq, try (try u.squared()).order(try Surd.offset(two, two, two)));
        e.root = .{ .low = -3, .high = 0 };
        const v = (try disks[0].restrict(one, e)).?;
        try t.expectEqual(.eq, try (try v.add(u)).sign());
    }
    // n·p = |n| is tangent to the unit circle. Isolate multiplicity
    // by moving the constant to both sides below binary64 resolution.
    const eps = Surd.rational(try Q.from(a, 0x1p-160));
    const unit = Equation{ .radial = .{ .center = .{ .x = zero, .y = zero }, .radius = .rational(one), .inward = false } };
    var l = lines[0];
    for ([_]Surd{ try s.sub(eps), s, try s.add(eps) }, 0..) |c, n| {
        l.line.c = c;
        const roots = try unit.intersect(l);
        try t.expectEqual(n, roots.points().len);
    }
}
