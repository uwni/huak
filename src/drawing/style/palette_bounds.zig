//! Compose a scalar coordinate with a validated table. Stop boundaries
//! partition its image, independently of the shape of their preimages.
const Color = @import("Color.zig");
const Scale = @import("sampling.zig").Scale;
const boxes = @import("color_bounds.zig");
const Bound = @import("../expr/scalar_bound.zig").Bound;
const Range = Bound(1).Range;
const Pair = Scale.Pair;
const Chord = boxes.Interpolant(1);

pub const Selection = union(enum) { fixed: Color, pair: Pair, crossing: Scale.Cuts };

/// The image is closed. At its left end use only the departing side.
/// At its right end include the arriving side AND the actual stop.
pub fn select(scale: Scale, space: Color.Space, image: Range) Selection {
    if (image.lo == image.hi) return .{ .fixed = scale.sample(.{ .value = image.lo }, space) };
    const cuts = scale.cuts(image.lo, image.hi);
    const jump = cuts.limit + 1 < scale.colors.len and scale.position(cuts.limit + 1) == image.hi;
    if (cuts.cursor != cuts.limit or jump) return .{ .crossing = cuts };
    const i, const j = cuts.span();
    return if (i == j) .{ .fixed = scale.colors[i] } else .{ .pair = .from(scale, i) };
}

/// A direct scale has the identity coordinate. Its single-pair case uses
/// the same restriction as each span of a crossing.
pub fn bounds(scale: Scale, space: Color.Space, image: Range, remaining: *usize) !Color.Bounds(1).Channels {
    return switch (select(scale, space, image)) {
        .fixed => |c| Color.Bounds(1).fixed(c),
        .pair => |pair| restrict(pair, space, image.lo, image.hi),
        .crossing => |cuts| crossing(1, cuts, space, &Bound(1).variable(0, image.lo, image.hi), remaining),
    };
}

/// Each restriction uses the original pair, not interpolated colors.
/// Its independent variable is the scale coordinate, even for a 2D field.
fn restrict(pair: Pair, space: Color.Space, lo: f64, hi: f64) !Color.Bounds(1).Channels {
    const Math = Color.Bounds(1);
    if (space == .oklab) {
        const ramp = try boxes.LabRamp(1).init(pair);
        return ramp.evaluate(.{ .lo = lo, .hi = hi });
    }
    const t = try boxes.fraction(Bound(1).variable(0, lo, hi), pair.positions);
    return Math.mix(Math.fixed(pair.colors[0]), Math.fixed(pair.colors[1]), t, .rgb);
}

/// Compare every piece to the SAME chord through the two actual samples.
/// The largest residual is uniform on the whole image. Pulling it back
/// through q preserves correlation with other channels even across stops.
/// No smoothness, monotonicity or connected preimage is required.
pub fn crossing(comptime dim: usize, stops: Scale.Cuts, space: Color.Space, q: *const Bound(dim), remaining: *usize) !Color.Bounds(dim).Channels {
    var cuts = stops;
    const scale = cuts.scale;
    // Charge before the scan, including skipped runs of equal stops.
    const cost = cuts.limit - cuts.cursor + 1;
    if (remaining.* < cost) return error.ExpressionLimit;
    remaining.* -= cost;
    const lo = q.range.lo;
    const hi = q.range.hi;
    const chord: Chord = .{
        .domain = q.range,
        .colors = .{ scale.sample(.{ .value = lo }, space), scale.sample(.{ .value = hi }, space) },
    };
    const first = chord.colors[0].values();
    const last = chord.colors[1].values();
    var hull: [4]Range = undefined;
    for (&hull, first, last) |*r, a, b| r.* = .hull(a, b);
    var residual: [4]f64 = @splat(0);
    var estimated = false;
    var left = lo;
    var a = first;
    while (true) {
        const i, const j = cuts.span();
        const right = if (cuts.next()) |cut| scale.position(cut[0]) else hi;
        const values = if (i == j)
            Color.Bounds(1).fixed(scale.colors[i])
        else
            try restrict(Pair.from(scale, i), space, left, right);
        const b = chord.at(right).values();
        for (&values, &hull, &residual, a, b) |*v, *r, *e, l, h| {
            r.lo = @min(r.lo, v.range.lo);
            r.hi = @max(r.hi, v.range.hi);
            e.* = @max(e.*, v.deviation(.{ l, h }, e.*));
            estimated = estimated or v.estimated;
        }
        if (right == hi) break;
        left = right;
        a = b;
    }
    var result: Color.Bounds(dim).Channels = undefined;
    for (&result, hull, first, last, residual) |*dest, r, l, h, e| {
        dest.* = q.withResidual(r, l, h, .{ .lo = -e, .hi = e }, Chord.rounding, estimated);
    }
    return result;
}
