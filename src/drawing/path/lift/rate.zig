//! The lift is composed with a monotone, piecewise affine clock.
//! Enclose both factors, including one-sided rates at internal knots.
const algebra = @import("../../algebra.zig");
const B = algebra.Bounds;
const Lift = @import("../Lift.zig");
const Measure = @import("../Measure.zig");

const Piece = struct {
    profile: @import("Profile.zig"),
    u: B,
    length: B,
    z0: B,
    z1: B,

    fn slope(self: Piece, domain: B) B {
        return self.z1.sub(self.z0).mul(self.profile.slopeRange(domain));
    }
};

fn piece(lift: *const Lift, track: Lift.Track, metric: *const Measure, next: usize, s: B) Piece {
    const contour = metric.contours[track.contour];
    const nodes = lift.layout.knots[track.first..track.end];
    const i = track.previous(nodes.len, next);
    const span = track.span(nodes, i, contour.begin, contour.end);
    const offset = if (track.closed and next == 0)
        s.sub(B.point(contour.begin)).add(B.point(contour.end).sub(B.point(nodes[i].distance)))
    else
        s.sub(B.point(nodes[i].distance));
    const length = B.point(span.length);
    return .{
        .profile = span.profile,
        .u = offset.divPositive(length),
        .length = length,
        .z0 = B.point(lift.levels[nodes[i].slot]),
        .z1 = B.point(lift.levels[span.next.slot]),
    };
}

/// Mean value enclosure about a known knot. Unlike an absolute
/// roundoff allowance its width scales with distance to that knot.
/// Include both the real affine clock and its rounded sample.
pub fn anchor(lift: *const Lift, track: Lift.Track, metric: *const Measure, t: f64, at: Measure.Location, next: usize) ?B {
    var distance = B.point(at.distance);
    const index = at.index;
    if (index < metric.edges.len) {
        const edge = metric.edges[index];
        if (t != edge.end_time and t != edge.start_time) {
            const dt = B.point(edge.end_time).sub(B.point(edge.start_time));
            if (dt.low <= 0) return null;
            const u = B.point(t).sub(B.point(edge.start_time)).divPositive(dt);
            distance = distance.hull(B.point(edge.begin).add(u.mul(B.point(edge.end).sub(B.point(edge.begin)))));
        }
    }
    const nodes = lift.layout.knots[track.first..track.end];
    if ((next != 0 and distance.low < nodes[next - 1].distance) or
        (next < nodes.len and distance.high > nodes[next].distance)) return null;
    const p = piece(lift, track, metric, next, distance);
    const back = p.u.low > 0.5;
    const base = B.point(if (back) 1 else 0);
    const z = if (back) p.z1 else p.z0;
    const bound = z.add(p.u.sub(base).mul(p.slope(base.hull(p.u))));
    return if (bound.finite()) bound else null;
}

pub fn range(lift: *const Lift, track: Lift.Track, metric: *const Measure, start: f64, end: f64, at: Measure.Location, hi: f64, first: usize, last: usize, work: *usize) !B {
    const nodes = lift.layout.knots[track.first..track.end];
    var clock: ?B = null;
    for (metric.edges[at.index..]) |edge| {
        if (edge.start_time > end) break;
        if (edge.end_time <= start and start != end) continue;
        if (!algebra.takeWork(work, 1)) return error.GeometryWorkLimit;
        const duration = B.point(edge.end_time).sub(B.point(edge.start_time));
        if (duration.low <= 0) return error.PrecisionRange;
        const speed = B.point(edge.end).sub(B.point(edge.begin)).divPositive(duration);
        clock = if (clock) |prev| prev.hull(speed) else speed;
    }
    var rate: ?B = null;
    var left = at.distance;
    for (first..last + 1) |next| {
        if (!algebra.takeWork(work, 1)) return error.GeometryWorkLimit;
        const right = if (next == last) hi else nodes[next].distance;
        const p = piece(lift, track, metric, next, .{ .low = left, .high = right });
        const dz = p.slope(p.u).divPositive(p.length);
        rate = if (rate) |prev| prev.hull(dz) else dz;
        left = right;
    }
    const result = rate.?.mul(clock orelse return error.ResolutionLimit);
    if (!result.finite()) return error.PrecisionRange;
    return result;
}
