//! Substitute a native rail into an equation before eliminating its
//! radicals. The only unknown is the original curve parameter. Norms
//! give a superset of roots, never an incidence certificate on their own.
//! See Alcázar et al., https://arxiv.org/abs/1509.01036 .
const std = @import("std");
const algebra = @import("../../algebra.zig");
const Q = algebra.Rational;
const B = algebra.Bounds;
const Root = algebra.RootValue;
const Real = algebra.Surd;
const sturm = algebra.sturm;
const g = @import("../../geometry.zig");
const Cell = @import("Cell.zig");
const Exit = @import("Boundary.zig").Exit;
const carrier = @import("carrier.zig");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const cubic = @import("../../path/cubic/eliminate.zig");
const Chord = @import("../../pen/Ribbon.zig").Chord;

// For a degree d source, a homogeneous offset coordinate has
// degree <= 2d-1. A comparison against the intersection of two
// carriers can include both offset lengths, their discriminant and
// the source speed. Each conjugation at most doubles the degree.
const d_max = 3;
const analytic_degree = (1 << 4) * (2 * d_max - 1);
// For a second rail the squared distance and its derivative in
// the other parameter have weighted degrees <= 3d-1, 2d-1 in t
// (weight d-1 for speed). The Bézout matrix has order <= 2d.
// One norm removes the source speed.
const pair_degree = 2 * (2 * d_max) * (5 * d_max - 2);
const Poly = algebra.power.Polynomial(@max(analytic_degree, pair_degree) + 1);
pub const Z = algebra.quadratic.Extension(Poly);
pub const Vec = @import("../../path/equation.zig").Vector(Z);

fn polynomial(a: Allocator, data: []const Q) !Z {
    var n = data.len;
    while (n > 1 and data[n - 1].zero()) n -= 1;
    const p = try Poly.init(a, n, 1);
    @memcpy(p.c, data[0..n]);
    return .rational(p);
}

pub fn scalar(q: Q) !Z {
    return .rational(try Poly.scalar(q));
}

/// Polynomial part of a projected material boundary. For a fixed
/// ruling the entire offset is a translation. Keep the translation
/// exact even when no binary64 control polygon represents the result.
pub fn coefficients(a: Allocator, curve: g.Cubic, chord: ?*const Chord, limit: f64) !cubic.Coefficients {
    var c = try cubic.coefficients(a, curve);
    if (chord) |d| c[0] = try c[0].add(try d.exact(a, limit));
    return c;
}

pub const Source = struct {
    curve: g.Cubic,
    chord: ?*const Chord,
    limit: f64,
    window: B,

    pub fn read(cell: *Cell, id: u32) ?Source {
        const level = &cell.levels.items[id];
        const v = &cell.views.items[level.view];
        if (v.motion() == null) return null;
        const patch = cell.ctx.ribbon.patches[v.chart.patch];
        const curve = cell.ctx.curve(v.chart.patch);
        if (curve != .cubic) return null;
        return .{ .curve = curve.cubic, .chord = patch.chord(cell.ctx.ribbon), .limit = level.limit, .window = v.chart.t };
    }
};

pub const Hit = struct { root: ?Root = null };

/// P(t) = C(t) + N(t)/W(t), where W is positive on the certified
/// regular window. A directed ruling is simply a translation of C.
pub const Rail = struct {
    c: Vec,
    n: Vec,
    w: Z,
    offset2: Z,
    window: B,

    pub fn init(a: Allocator, cell: *Cell, id: u32) !?Rail {
        return try from(a, Source.read(cell, id) orelse return null);
    }

    pub fn from(a: Allocator, source: Source) !Rail {
        const chord = source.chord;
        const coeff = try coefficients(a, source.curve, chord, source.limit);
        const u = try Q.from(a, source.limit);
        const zero = try Q.fromInt(a, 0);
        const one = try Q.fromInt(a, 1);
        var c: Vec = undefined;
        var n: Vec = undefined;
        const unit = try scalar(one);
        var d = try scalar(zero);
        inline for (.{ "x", "y" }, .{ "y", "x" }) |axis, perp| {
            var p: [4]Q = undefined;
            for (coeff, &p) |b, *q| q.* = @field(b, axis);
            if (chord != null) {
                @field(n, axis) = try scalar(zero);
            } else {
                const velocity = try polynomial(a, try sturm.derivative(a, &p));
                d = try d.add(try velocity.squared());
                @field(n, perp) = try velocity.mul(try scalar(if (axis[0] == 'x') u else u.neg()));
            }
            @field(c, axis) = try polynomial(a, &p);
        }
        const w = if (chord != null or u.zero()) unit else try Z.extend(try scalar(zero), unit, d);
        return .{ .c = c, .n = n, .w = w, .offset2 = try scalar(if (chord != null) zero else try u.square()), .window = source.window };
    }

    /// Map the full cell edge to one common parameter in [0,1].
    pub fn section(a: Allocator, box: g.BBox, side: u2) !Rail {
        const axis = side % 2;
        const lo = try Q.from(a, box.low(axis));
        const hi = try Q.from(a, box.high(axis));
        const z = try scalar(try Q.fromInt(a, 0));
        const x = try polynomial(a, &.{ lo, try hi.sub(lo) });
        const y = try scalar(try Q.from(a, Exit.fixedCoordinate(box, side)));
        return .{
            .c = if (axis == 0) .{ .x = x, .y = y } else .{ .x = y, .y = x },
            .n = .{ .x = z, .y = z },
            .w = try scalar(try Q.fromInt(a, 1)),
            .offset2 = z,
            .window = .{ .low = 0, .high = 1 },
        };
    }

    fn coordinate(r: Rail, axis: usize, k: Real) !Z {
        const c = if (axis == 0) r.c.x else r.c.y;
        const n = if (axis == 0) r.n.x else r.n.y;
        return (try (try c.sub(try Z.constant(k))).mul(r.w)).add(n);
    }

    pub fn equation(r: Rail, eq: carrier.Equation) !Z {
        switch (eq) {
            .line => |l| {
                const v = Vec{ .x = try scalar(l.n.x), .y = try scalar(l.n.y) };
                const k = try (try v.dot(r.c)).add(try Z.constant(l.c));
                return (try k.mul(r.w)).add(try v.dot(r.n));
            },
            .radial => |disk| {
                // N·N = W²u². Clear only one factor of W, avoiding
                // an extraneous speed factor in the eliminant.
                const d = try r.c.sub(.{ .x = try scalar(disk.center.x), .y = try scalar(disk.center.y) });
                const reach2 = try Z.constant(try disk.radius.squared());
                const power = try (try (try d.dot(d)).add(r.offset2)).sub(reach2);
                const h = try d.dot(r.n);
                return (try power.mul(r.w)).add(try h.add(h));
            },
        }
    }

    pub fn compare(r: Rail, t: *Root, axis: usize, value: f64) !Order {
        const k = try Q.from(t.isolation.arena, value);
        return (try r.coordinate(axis, .rational(k))).signAt(t);
    }

    pub fn onExit(r: Rail, t: *Root, e: Exit) !bool {
        const axis = e.side % 2;
        return try r.compare(t, axis, e.root.low) != .lt and try r.compare(t, axis, e.root.high) != .gt;
    }

    pub fn contains(r: Rail, t: *Root, p: carrier.Point) !bool {
        return try (try r.coordinate(0, p.x)).signAt(t) == .eq and try (try r.coordinate(1, p.y)).signAt(t) == .eq;
    }

    pub fn boundaryOrder(r: Rail, cell: *Cell, e: Exit, box: g.BBox, key: Real) !?Order {
        const axis = e.side % 2;
        const f = try Q.from(r.w.arena(), Exit.fixedCoordinate(box, e.side));
        const cut = try r.coordinate(1 - axis, .rational(f));
        var roots = try Roots.init(cell, cut, r.window) orelse return null;
        var result: ?Order = null;
        while (try roots.next()) |v| {
            var t = v;
            if (!try r.onExit(&t, e)) continue;
            if (result != null) return null;
            result = try (try r.coordinate(axis, key)).signAt(&t);
        }
        return result;
    }
};

pub const Roots = struct {
    equation: Z.Elimination,
    isolation: sturm.Isolation,
    candidates: []const sturm.Root,

    pub fn init(cell: *Cell, expression: Z, window: B) !?Roots {
        const equation = try expression.eliminate();
        const p = equation.polynomial;
        if (p.c.len == 1 and p.c[0].zero()) return null;
        const a = p.arena();
        const result = try sturm.Isolation.window(a, cell.a, p.c, &cell.ctx.remaining, window.low, window.high, try a.alloc(sturm.Root, p.c.len - 1));
        return .{ .equation = equation, .isolation = result.isolation, .candidates = result.roots };
    }

    pub fn next(r: *Roots) !?Root {
        while (r.candidates.len != 0) {
            const x = r.candidates[0];
            r.candidates = r.candidates[1..];
            var t = try Root.init(r.isolation, x);
            if (try r.equation.acceptsRoot(&t)) return t;
        }
        return null;
    }
};
