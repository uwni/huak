//! A simple fold has one stationary time s(p) even where it has no
//! material preimage. The bracket for s must never replace the material
//! interval, which may contain two different preimages.
const std = @import("std");
const range = @import("../../pen/ribbon/range.zig");
const Curve = @import("../../path/Path.zig").Curve;
const B = @import("../../algebra.zig").Bounds;
const Chart = @import("Chart.zig");
const Vec = Chart.Vec;
const Field = Chart.Field;
const Fold = @This();

t: B,
pivot: B,
gradient: Vec,
origin: Vec,
anchor: Rows,

/// At m=mid(t) both G=(p-C)·C' and H=G_t are affine in p.
const Rows = struct {
    g: Field,
    h: Field,

    fn at(curve: Curve, t: B, p: Vec) !Rows {
        const f = range.normalEquation(curve, middle(t), p) orelse return error.Refine;
        return .{ .g = .{ .value = f.f, .gradient = f.gradient }, .h = .{ .value = f.dt, .gradient = f.dt_gradient } };
    }

    fn shifted(self: Rows, dp: Vec) Rows {
        var r = self;
        r.g.value = r.g.value.add(r.g.gradient.dot(dp));
        r.h.value = r.h.value.add(r.h.gradient.dot(dp));
        return r;
    }
};

fn middle(t: B) B {
    return B.point(std.math.lerp(t.low, t.high, 0.5));
}

/// H has opposite endpoint signs and -H_t is separated from zero.
/// Restrict once over the whole cell, retaining the affine rows for
/// all four sides and for every subsequent restriction within them.
pub fn init(c: *Chart.Context, curve: Curve, window: B, p: Vec, pivot: B) !Fold {
    try c.debit(1);
    c.stats.row_queries += 1;
    const f = range.normalEquation(curve, middle(window), p) orelse return error.Refine;
    const t = Chart.intersect(window, middle(window).add(Chart.divide(f.dt, pivot))) orelse return error.Refine;
    const sub = range.normalEquation(curve, t, p) orelse return error.Refine;
    const center = Vec{ .x = middle(p.x), .y = middle(p.y) };
    return .{
        .t = t,
        .pivot = Chart.intersect(pivot, sub.dtt.neg()) orelse return error.Refine,
        .gradient = sub.gradient,
        .origin = center,
        .anchor = try Rows.at(curve, t, center),
    };
}

/// Integrate H from m to s using H(s)=0. With J=-H_t of one sign,
/// G(s)-G(m) lies in H(m)^2/(2[J]) and in [J](s-m)^2/2.
/// Only the true differential at s, C'(s), certifies topology.
pub fn field(self: *const Fold, c: *Chart.Context, p: Vec) !Field {
    try c.debit(1);
    c.stats.row_queries += 1;
    const r = self.anchor.shifted(p.sub(self.origin));
    const correction = Chart.divide(r.h.value.square().mul(B.point(0.5)), self.pivot);
    const f = Field{ .value = r.g.value.add(correction), .gradient = self.gradient };
    return if (self.pivot.low > 0) f else f.neg();
}

pub fn equation(self: *const Fold, c: *Chart.Context, patch_id: u32, t: B, p: Vec, normal: *Field) !Field {
    try c.debit(1);
    const r = if (t.low == self.t.low and t.high == self.t.high)
        self.anchor.shifted(p.sub(self.origin))
    else blk: {
        const patch = c.ribbon.patches[patch_id];
        break :blk try Rows.at(c.ribbon.layout.measures[patch.path].curve(patch.index), t, p);
    };
    normal.* = r.h;
    const correction = self.pivot.mul(t.sub(middle(t)).square()).mul(B.point(0.5));
    const f = Field{ .value = r.g.value.add(correction), .gradient = r.g.gradient };
    return if (self.pivot.low > 0) f else f.neg();
}

pub fn restrict(self: *const Fold, t: B, h: B) ?B {
    const image = middle(t).add(Chart.divide(h, self.pivot));
    return if (image.finite()) Chart.intersect(t, image) else t;
}
