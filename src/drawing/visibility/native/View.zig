//! A chart restricted to one cell, with the fields, original trim
//! planes and normal row used by all of its supports and children.
const std = @import("std");
const g = @import("../../geometry.zig");
const B = @import("../../algebra.zig").Bounds;
const Ribbon = @import("../../pen/Ribbon.zig");
const DD = @import("../../algebra.zig").DoubleDouble;
const range = @import("../../pen/ribbon/range.zig");
const Chart = @import("Chart.zig");
const Context = Chart.Context;
const Plane = Chart.Plane;
const Field = Chart.Field;
const Vec = Chart.Vec;
const View = @This();

/// Interior queries are conditional on the physical half-space.
/// Only there can the derivative of the flat extension be omitted.
pub const Query = enum { bound, differential, interior };
pub const Sample = struct { lateral: Field, height: Field };

chart: Chart,
lateral: Field,
height: Field,
/// Keep the original trim separate from the contracted clock. The
/// latter bounds the projected solution, including its flat extension.
domain: Domain = .{ .trim = .{} },

pub const no_gates = [2]?Plane{ null, null };
pub const Domain = union(enum) {
    regular: Motion,
    fold: @import("Fold.zig"),
    clipped: struct { motion: Motion, original: B, planes: [2]?Plane },
    trim: struct { planes: [2]?Plane = no_gates, radial: bool = false },
};

pub fn gates(self: *const View) *const [2]?Plane {
    return switch (self.domain) {
        .regular, .fold => &no_gates,
        .clipped => &self.domain.clipped.planes,
        .trim => &self.domain.trim.planes,
    };
}

pub fn motion(self: *const View) ?*const Motion {
    return switch (self.domain) {
        .regular => &self.domain.regular,
        .clipped => &self.domain.clipped.motion,
        .trim, .fold => null,
    };
}

fn original(self: *const View) B {
    return if (self.domain == .clipped) self.domain.clipped.original else self.chart.t;
}

/// One application of the parent's normal row. For a clipped
/// inverse replace the image by its metric projection onto the
/// clock interval. At a saturated end, the missing residual has
/// the outward sign, so the projected image still contains it.
pub fn restrict(self: *const View, p: Vec) ?Chart {
    const m = self.motion() orelse return null;
    const f = p.sub(m.origin).dot(m.ray.right());
    return self.window(m.restrict(self.chart.t, f, self.chart.clipped()) orelse return null);
}

/// A clamped root outside a physical trim maps exactly to that
/// endpoint. Once excluded, the trim never returns in this subtree.
pub fn window(self: *const View, t: B) Chart {
    var out = self.chart;
    out.t = t;
    const prior = self.original();
    if (t.low > prior.low) out.stops[0] = false;
    if (t.high < prior.high) out.stops[1] = false;
    return out;
}

/// A fan has a fixed source clock. All restrictions share its height,
/// center, two rays and either the affine covector or the metric radius.
pub fn fanField(self: *const View, p: Vec, comptime gradient: bool) Field {
    const fan = &self.domain.trim;
    const q = p.sub(.point(fan.planes[0].?.origin));
    if (!fan.radial) return .{ .value = q.dot(self.lateral.gradient), .gradient = self.lateral.gradient };
    const length = q.norm();
    const unit = B{ .low = -1, .high = 1 };
    const grad = if (!gradient) self.lateral.gradient else if (length.low > 0)
        q.scale(B.point(1).divPositive(length))
    else
        Vec{ .x = unit, .y = unit };
    return .{ .value = length, .gradient = grad };
}

pub fn onFan(self: *const View, p: Vec) View {
    var v = self.*;
    v.lateral = self.fanField(p, true);
    return v;
}

pub fn sample(self: *const View, c: *Context, p: Vec, comptime height: bool, comptime query: Query) !Sample {
    if (self.motion()) |m| {
        try c.debit(1);
        // For a fixed transverse direction the normal residual drops
        // out of u entirely. The same row is valid on both extensions.
        if (!height and m.shear == null and Chart.constantNormal(m.turn)) {
            const u = p.sub(m.origin).dot(self.lateral.gradient);
            if (!u.finite()) return error.Refine;
            return .{ .lateral = .{ .value = u, .gradient = self.lateral.gradient }, .height = self.height };
        }
        c.stats.row_queries += 1;
        if (query == .bound) {
            const delta = p.sub(m.origin);
            const f = delta.dot(m.ray.right());
            const clipped = self.chart.clipped();
            const t = self.chart.t;
            const variable = height and self.height.value.low != self.height.value.high;
            var u = self.lateral;
            u.value = m.transverse(delta, f, clipped);
            var h = self.height;
            if (variable) {
                if (m.restrict(t, f, clipped)) |clock| {
                    const span = c.ribbon.patches[self.chart.patch].clockRange(c.ribbon, clock);
                    h.value = try c.lift.heightRange(span.from, span.end);
                }
            }
            if (u.value.finite()) return .{ .lateral = u, .height = h };
        } else if (self.restrict(p)) |sub| {
            const v = try sub.fields(c, p, if (!height) .anchored_lateral else if (query == .interior) .interior else .anchored);
            // The restricted time gives the true gradient cone. Use
            // the same local row for the value instead of multiplying
            // two unrelated position and direction intervals.
            var u = v.lateral;
            const tight = try v.sample(c, p, height, .bound);
            u.value = Chart.intersect(u.value, tight.lateral.value) orelse return error.Refine;
            return .{ .lateral = u, .height = tight.height };
        }
        return error.Refine;
    }
    if (c.ribbon.patches[self.chart.patch].kind == .body) return error.Refine;
    return .{ .lateral = self.fanField(p, query != .bound), .height = self.height };
}

/// Both children and all active supports use the same affine row.
pub fn child(self: *const View, p: Vec) Chart {
    var out = self.window(self.chart.t);
    out.transported = false;
    if (self.restrict(p)) |sub| {
        out = sub;
        out.transported = true;
    }
    return out;
}

/// For an angular sector the transverse coordinate agrees with
/// the adjacent sheet only on the forward ray.
pub fn transverseOn(self: *const View, r: *const Ribbon, plane: Plane, box: Vec) bool {
    const patch = r.patches[self.chart.patch];
    if (patch.kind == .body) return true;
    const fan = r.fans[patch.index];
    if (fan.sweep == 0) return true;
    return box.sub(.point(plane.origin)).dot(.point(plane.direction())).low >= 0;
}

/// Orientation of a shared transverse coordinate. For curved maps
/// equality of primitives alone cannot identify two inverse branches.
pub fn alignment(x: *const View, y: *const View, r: *const Ribbon, p: Vec) ?f64 {
    const a = r.patches[x.chart.patch];
    const b = r.patches[y.chart.patch];
    if (a.ruling != b.ruling) return null;
    if (a.kind != .body or b.kind != .body) {
        if (a.kind == .body or b.kind == .body) return null;
        if (!x.gates()[0].?.origin.eql(y.gates()[0].?.origin)) return null;
        const f = r.fans[a.index];
        const h = r.fans[b.index];
        if (a.fanRadius(r) == b.fanRadius(r) and f.offset.eql(h.offset) and
            f.from.eql(h.from) and f.to.eql(h.to) and f.sweep == h.sweep) return 1;
        return null;
    }
    const c = r.layout.measures[a.path].curve(a.index);
    const d = r.layout.measures[b.path].curve(b.index);
    if (c == .line and d == .line) {
        const l = c.line;
        const m = d.line;
        if (g.crossSign(l[0], l[1], m[0], m[1]) != .eq or g.crossSign(l[0], l[1], l[0], m[0]) != .eq) return null;
        const forward = if (l[1].x != l[0].x) (l[1].x > l[0].x) == (m[1].x > m[0].x) else (l[1].y > l[0].y) == (m[1].y > m[0].y);
        return if (forward) 1 else -1;
    }
    const same = std.meta.eql(c, d);
    if (!same) {
        if (std.meta.activeTag(c) != std.meta.activeTag(d)) return null;
        // Reversing an affine angular frame must be an exact change
        // of basis. A rounded rotation is not an identity witness.
        if (d == .arc) {
            const phase = g.Transform.rotation(d.arc.sweep);
            if (phase.a != 0 and phase.b != 0) return null;
        }
        if (!std.meta.eql(c, d.subsegment(1, 0))) return null;
    }
    const tx = x.original();
    const reverse = y.original();
    var identical = true;
    for (x.gates(), 0..) |gate, i| {
        const other = y.gates()[if (same) i else 1 - i];
        const t = if (i == 0) tx.low else tx.high;
        const u = if ((i == 0) == same) reverse.low else reverse.high;
        // Only physical trims must agree. Test reversal on the
        // original clocks including the residual of their sum.
        const equal = if (same) t == u else blk: {
            const sum = DD.sum(t, u);
            break :blk sum.hi == 1 and sum.lo == 0;
        };
        if (gate != null or other != null) {
            if (!equal or gate == null or other == null) return null;
        }
        identical = identical and equal;
    }
    if (identical) return if (same) 1 else -1;
    const ty = if (same) reverse else B.point(1).sub(reverse);
    if (tx.high < ty.low or ty.high < tx.low) return null;
    const j = Chart.derivative(range.frame(c, tx.hull(ty)), p) orelse return null;
    if (!j.finite() or j.contains(0)) return null;
    return if (same) 1 else -1;
}

/// The same physical width is used by the gradient of a projected
/// field and the secants of a joint equation. For a secant the whole
/// interval multiplier applies to both its intercept and slope. Only
/// the actual differential needs the additional product-rule term.
pub fn clearance(self: *const View, u: Field, comptime differential: bool) Field {
    const m = self.motion() orelse return u;
    const skew = m.shear orelse return u;
    const k = skew.scale;
    var g0 = u.gradient.scale(k.value);
    if (differential) {
        const rate = if (self.chart.clipped()) k.rate.hull(.point(0)) else k.rate;
        g0 = g0.add(m.ray.right().scale(Chart.divide(rate.mul(u.value), m.det)));
    }
    return .{ .value = u.value.mul(k.value), .gradient = g0 };
}

pub const Motion = struct {
    det: B,
    turn: B,
    rate: B,
    origin: Vec,
    ray: Vec,
    shear: ?struct { value: B, scale: Ribbon.Chord.Scale } = null,

    /// For P(t,u)=C(t)+uD with fixed D, use the reciprocal
    /// basis of (C',D). Continue the support rails linearly at
    /// their end tangents. The residual past a stop is therefore
    /// multiplied by the endpoint shear, already in this interval.
    /// The height clock still stops at the physical section.
    pub fn transverseGradient(self: *const Motion) Vec {
        const k = (self.shear orelse return self.ray).value;
        const d = B.point(1).divPositive(self.ray.dot(self.ray));
        return self.ray.sub(self.ray.right().scale(k)).scale(d);
    }

    /// Apply the reciprocal basis before expanding its two components.
    /// The same shear multiplies both components of the normal row.
    /// Its uncertainty therefore scales with the normal residual F,
    /// which tends to zero on the ruling, not with the nib width.
    pub fn transverseValue(self: *const Motion, delta: Vec, f: B) B {
        const projection = delta.dot(self.ray);
        const k = (self.shear orelse return projection).value;
        return projection.sub(k.mul(f)).divPositive(self.ray.dot(self.ray));
    }

    /// The native rate is shared by the interior and the constant
    /// extension. Only the latter also admits zero as a secant.
    pub fn heightRate(self: *const Motion, extended: bool) B {
        return if (extended) self.rate.hull(B.point(0)) else self.rate;
    }

    /// F'=-J, u'=-turn F. Integrate F using F itself as
    /// coordinate. A physical stop can truncate this integral
    /// but cannot reverse its sign, even on negative-J sheets.
    fn transverse(self: *const Motion, delta: Vec, f: B, clipped: bool) B {
        const u = self.transverseValue(delta, f);
        if (Chart.constantNormal(self.turn)) return u;
        var integral = Chart.divide(f.square().mul(B.point(0.5)), self.det);
        if (clipped) integral = integral.hull(B.point(0));
        return u.sub(self.turn.mul(integral));
    }

    fn image(self: *const Motion, t: B, f: B) B {
        return B.point(std.math.lerp(t.low, t.high, 0.5)).add(Chart.divide(f, self.det));
    }

    fn trim(t: B, y: B, clamp: bool) ?B {
        // Only a finite, disjoint image can exclude a parameter slab.
        if (!y.finite()) return t;
        return if (clamp) Chart.clamp(y, t) else Chart.intersect(t, y);
    }

    /// On the certified interior F(m,p) = [J](t-m).
    pub fn restrict(self: *const Motion, t: B, f: B, clamp: bool) ?B {
        return trim(t, self.image(t, f), clamp);
    }
};
