//! Projection coincidence and depth equality on native parameter slabs.
//! For a common projected point p and each regular body, eliminate u
//! with F(t,p) = (p-C(t))·T(t) = 0, u(t,p) = (p-C(t))·N(t).
//! The two rows have separate time pivots -J, including for parallel
//! rulings. A simple fold instead pairs G_t=0 and G=0. Regular
//! supports use either an equality of materials or u = limit.
//! Eliminate both times together, keeping the residual intervals. Only
//! the current support and its two source intervals live on the stack.
const std = @import("std");
const g = @import("../../geometry.zig");
const B = @import("../../algebra.zig").Bounds;
const Ribbon = @import("../../pen/Ribbon.zig");
const Chart = @import("Chart.zig");
const Vec = Chart.Vec;
const Field = Chart.Field;
const Joint = @This();

/// Evaluate the same clearance law on actual fields and on the
/// eliminated affine rows. The cap fixes the outer radius when the
/// height difference reaches one. A straddling slab takes all secants.
pub const Depth = struct {
    band: Ribbon.Band,
    outer: f64,

    pub fn difference(self: Depth, delta: Field, lateral: Field, span: B) Field {
        var d = delta;
        if (self.band == .ink) return d;
        if (span.low >= 1) {
            d = .{ .value = B.point(1), .gradient = .point(.zero) };
        } else if (span.high >= 1) {
            d.value.low = @min(d.value.low, 1);
            d.value.high = @min(d.value.high, 1);
            d.gradient = d.gradient.hull(.point(.zero));
        }
        const k = B.point(if (self.band == .negative_halo) -1 else 1).divPositive(B.point(self.outer));
        return d.sub(.{ .value = lateral.value.mul(k), .gradient = lateral.gradient.scale(k) });
    }
};

pub const Condition = union(enum) {
    fold,
    lateral: f64,
    depth: struct {
        law: Depth,
        under: *const Chart.View,
        /// A restricted piece satisfies the normal equation even
        /// on its ruling. An unrestricted trim may clamp instead.
        interior: [2]bool = @splat(false),
    },
};

over: *const Chart.View,
condition: Condition,
center: Vec,
rows: [2]Row = undefined,
/// value + gradient·(p-center) encloses the defining equation.
/// The coefficients are secants. Topology uses the independently
/// certified derivatives of the original fields, never these slopes.
equation: Field = undefined,

const Row = struct {
    domain: B,
    normal: Field,

    fn restrict(self: *const Row, view: *const Chart.View, dp: Vec, extended: bool) ?B {
        if (view.domain == .trim) return self.domain; // fixed fan height
        const residual = self.normal.value.add(self.normal.gradient.dot(dp));
        if (view.domain == .fold) return view.domain.fold.restrict(self.domain, residual);
        return view.motion().?.restrict(self.domain, residual, extended);
    }

    /// Project a restricted clock back onto the common edge. For
    /// an interior material point F(m,p)=[J](t-m). A fold obeys
    /// the same relation with F replaced by G_t. A physical end,
    /// in contrast, permits a nonzero outward residual.
    fn project(self: *const Row, view: *const Chart.View, center: Vec, edge: Edge, span: B, extended: bool) ?B {
        if (view.domain == .trim) return span;
        const stops = view.chart.stops;
        if (extended and stops[0] and stops[1]) return span;
        const pivot = if (view.domain == .fold) view.domain.fold.pivot else view.motion().?.det;
        const t = self.domain;
        const dt = t.sub(B.point(std.math.lerp(t.low, t.high, 0.5)));
        const f = Field{ .value = self.normal.value.sub(pivot.mul(dt)), .gradient = self.normal.gradient };
        var bound = edge.linear(center, f) orelse return span;
        if (extended) {
            // F/J can extend below the lower stop or above the
            // upper one. Preserve exactly that outward half-line.
            const increasing = (f.component(edge.axis).low > 0) == (pivot.low > 0);
            if (stops[0] == increasing) bound.low = span.low else bound.high = span.high;
        }
        return Chart.intersect(span, bound);
    }
};

const Material = struct { height: Field, lateral: Field };

fn extends(self: *const Joint, view: *const Chart.View, i: usize) bool {
    return view.chart.clipped() and (self.condition != .depth or !self.condition.depth.interior[i]);
}

/// F' = -J, u' = -turn F. For d=t-m, F(t,p)=0 gives
///   F(m,p) = [J] d,     h(t) = h(m) + [h'] d,
///   u(t,p) = u(m,p) - [turn] [J] d²/2.
/// The last bound follows by integrating F backwards from its zero.
/// All intervals cover the whole intervening parameter segment.
fn eliminate(self: *Joint, c: *Chart.Context, view: *const Chart.View, i: usize) !?Material {
    const chart = view.chart;
    const r = c.ribbon;
    const patch = r.patches[chart.patch];
    const height = self.condition == .depth;
    const lateral = i == 0 and (!height or self.condition.depth.law.band != .ink);
    try c.debit(1);
    if (patch.kind != .body) {
        var u = view.lateral;
        if (lateral) u.value = view.fanField(self.center, false).value;
        return .{ .height = view.height, .lateral = u };
    }
    const motion = view.motion() orelse return null;
    const extended = self.extends(view, i);
    const row = &self.rows[i];
    const t = row.domain;
    const mid = std.math.lerp(t.low, t.high, 0.5);
    const same = t.low == chart.t.low and t.high == chart.t.high;
    const f = if (same) null else chart.rulingAt(r, c.curve(chart.patch), mid);
    const delta = self.center.sub(if (f) |frame| frame.origin else motion.origin);
    const ray = if (f) |frame| frame.ray else motion.ray;
    const tangent = ray.right();
    row.normal = .{ .value = delta.dot(tangent), .gradient = tangent };
    var h = view.height;
    // A collapsed time has no height variation, including when its
    // outward-rounded height interval has positive width. In particular
    // a clamped endpoint can have nonzero tangent residual everywhere.
    if (height and (t.low == t.high or h.value.low == h.value.high)) {
        h.gradient = .point(.zero);
    } else if (height) {
        const span = patch.clockRange(r, B.point(mid));
        const anchor = try c.lift.heightRange(span.from, span.end);
        const k = Chart.divide(motion.heightRate(extended), motion.det);
        h = .{ .value = anchor.add(k.mul(row.normal.value)), .gradient = tangent.scale(k) };
        // A clipped rate already includes zero. Project the affine
        // intercept onto the attainable heights H. For z in H,
        // z - clamp(b,H) = lambda (z-b), 0 <= lambda <= 1, so the
        // same slope interval still encloses every feasible point.
        if (extended) h.value = Chart.clamp(h.value, view.height.value);
    }
    const gradient = if (motion.shear != null) motion.transverseGradient() else ray;
    var u = if (lateral) Field{
        .value = if (motion.shear != null) motion.transverseValue(delta, row.normal.value) else delta.dot(ray),
        .gradient = gradient,
    } else view.lateral;
    if (lateral and !Chart.constantNormal(motion.turn)) {
        const d = t.sub(B.point(mid));
        const bend = motion.turn.mul(motion.det).mul(d.square()).mul(B.point(0.5));
        if (extended) {
            // At a physical end F(t,p) need not vanish. Integrate
            // forward from m instead: ∫ F = d F(m,p) - [J] d²/2.
            // F keeps one sign until the first root or the end stop.
            const k = motion.turn.mul(d);
            u.value = u.value.add(bend).sub(k.mul(row.normal.value));
            u.gradient = ray.sub(tangent.scale(k));
        } else u.value = u.value.sub(bend);
    }
    if (height and lateral) u = view.clearance(u, false);
    return .{ .height = h, .lateral = u };
}

fn reduce(self: *Joint, c: *Chart.Context) !bool {
    const a = if (self.condition == .fold) undefined else try self.eliminate(c, self.over, 0) orelse return false;
    self.equation = switch (self.condition) {
        .fold => try self.over.domain.fold.equation(c, self.over.chart.patch, self.rows[0].domain, self.center, &self.rows[0].normal),
        .lateral => |limit| .{ .value = a.lateral.value.sub(B.point(limit)), .gradient = a.lateral.gradient },
        .depth => |pair| blk: {
            const b = try self.eliminate(c, pair.under, 1) orelse return false;
            const span = self.over.height.value.sub(pair.under.height.value);
            break :blk pair.law.difference(a.height.sub(b.height), a.lateral, span);
        },
    };
    const f = self.equation;
    return f.value.finite() and f.gradient.x.finite() and f.gradient.y.finite();
}

pub fn init(c: *Chart.Context, over: *const Chart.View, condition: Condition, center: g.Point) !?Joint {
    return onSlab(c, over, condition, .point(center), .{
        .over = if (condition == .fold) over.domain.fold.t else over.chart.t,
        .under = if (condition == .depth) condition.depth.under.chart.t else null,
    });
}

/// A pair of derivative bounds may already have restricted the
/// clocks. The enclosing graph's Jacobian is valid on that subset.
pub fn onSlab(c: *Chart.Context, over: *const Chart.View, condition: Condition, center: Vec, clocks: Parameters) !?Joint {
    var self = Joint{ .over = over, .condition = condition, .center = center };
    self.rows[0].domain = clocks.over;
    if (condition == .depth) self.rows[1].domain = clocks.under.?;
    return if (try self.reduce(c)) self else null;
}

pub fn value(self: *const Joint, p: Vec) B {
    return self.equation.value.add(self.equation.gradient.dot(p.sub(self.center)));
}

/// Parameter enclosures in support order. A fan has a fixed clock
/// and keeps its entire angular interval. Lateral cuts have one source.
pub const Solution = struct {
    coordinate: B,
    over: B,
    under: ?B,
};

const Edge = @import("Edge.zig");

/// One elimination step. A disjoint image excludes this slab.
/// A singular slope still admits contraction of both native clocks.
fn contract(self: *const Joint, edge: Edge, span: B, partitioned: bool) ?Solution {
    // A restricted pair can be ordered in material space even when
    // almost equal projected rates make its eliminated row inconclusive.
    if (self.condition == .depth) {
        const pair = self.condition.depth;
        const delta = self.over.height.sub(pair.under.height);
        const gap = pair.law.difference(delta, self.over.clearance(self.over.lateral, false), delta.value).value;
        if (gap.finite() and !gap.contains(0)) return null;
    }
    var next = span;
    if (edge.linear(self.center, self.equation)) |root| {
        next = Chart.intersect(root, span) orelse return null;
    } else {
        const f = self.value(edge.point(span));
        if (f.finite() and !f.contains(0)) return null;
    }
    const under = if (self.condition == .depth) self.condition.depth.under else null;
    const x = self.extends(self.over, 0);
    const y = if (under) |v| self.extends(v, 1) else false;
    if (partitioned) {
        next = self.rows[0].project(self.over, self.center, edge, next, x) orelse return null;
        if (under) |v| next = self.rows[1].project(v, self.center, edge, next, y) orelse return null;
    }
    const clocks = self.parameters(edge.point(next)) orelse return null;
    return .{ .coordinate = next, .over = clocks.over, .under = clocks.under };
}

pub const Parameters = struct { over: B, under: ?B };

/// The projection and both native intervals are coordinates of one
/// box. Intersect all of them before eliminating the next pair of rows.
pub fn parameters(self: *const Joint, p: Vec) ?Parameters {
    const dp = p.sub(self.center);
    const over = self.rows[0].restrict(self.over, dp, self.extends(self.over, 0)) orelse return null;
    const under = if (self.condition == .depth) blk: {
        const v = self.condition.depth.under;
        break :blk self.rows[1].restrict(v, dp, self.extends(v, 1)) orelse return null;
    } else null;
    return .{ .over = over, .under = under };
}

/// Recompute the secants on a common projected and material box.
/// The two local views borrow the original charts' proofs. No trim
/// or independent sheet is introduced by a parameter subdivision.
pub fn reanchor(self: *const Joint, c: *Chart.Context, p: Vec, center: Vec, s: Parameters, local: *[2]Chart.View, tighten: bool) !?Joint {
    var j = self.*;
    j.rows[0].domain = s.over;
    if (s.under) |t| j.rows[1].domain = t;
    j.center = center;
    // Lateral and critical rows already have a quadratic remainder.
    // Depth additionally depends on both height rates.
    if (tighten or s.under != null) {
        for (0..if (s.under != null) @as(usize, 2) else 1) |i| {
            const slot = if (i == 0) &j.over else &j.condition.depth.under;
            if (slot.*.motion() == null) {
                if (i == 0 and j.condition == .depth and j.condition.depth.law.band != .ink) {
                    local[i] = slot.*.onFan(p);
                    slot.* = &local[i];
                }
                continue;
            }
            const sub = slot.*.window(j.rows[i].domain);
            local[i] = (if (s.under != null) sub.fields(c, p, .anchored) else sub.fields(c, p, .anchored_lateral)) catch |err| switch (err) {
                error.Refine => return null,
                else => return err,
            };
            slot.* = &local[i];
        }
    }
    return if (try j.reduce(c)) j else null;
}

fn shrank(a: B, b: B) bool {
    return b.high - b.low < (a.high - a.low) * 0.5;
}

fn progress(old: Solution, next: Solution) bool {
    return shrank(old.coordinate, next.coordinate) or shrank(old.over, next.over) or
        (old.under != null and shrank(old.under.?, next.under.?));
}

/// A slab contains a projected coordinate and one or two native
/// clocks. Subdivision must retain their correlations: taking a hull
/// before solving both children can reproduce the stalled parent.
const Search = struct {
    support: *const Joint,
    ctx: *Chart.Context,
    edge: Edge,
    interior: B,
    tolerance: f64,
    local: [2]Chart.View = undefined,
    found: ?Solution = null,

    fn include(self: *Search, hit: Solution) !void {
        if (self.found) |*u| {
            u.coordinate = u.coordinate.hull(hit.coordinate);
            if (B.up(u.coordinate.high - u.coordinate.low) > self.tolerance) return error.Refine;
            u.over = u.over.hull(hit.over);
            if (hit.under) |b| u.under = u.under.?.hull(b);
        } else self.found = hit;
    }

    /// Fair bisection in normalized parameter widths. A fan carries
    /// a fixed clock. With no varying clock only the projection can
    /// be narrowed. An artificial cut never becomes an end stop.
    fn bisect(self: *Search, slab: Solution, depth: usize) anyerror!void {
        const j = self.support;
        var index: usize = 2;
        var best: f64 = 0;
        for (0..if (slab.under != null) @as(usize, 2) else 1) |i| {
            const v = if (i == 0) j.over else j.condition.depth.under;
            if (v.domain == .trim) continue;
            const whole = j.rows[i].domain;
            const part = if (i == 0) slab.over else slab.under.?;
            if (part.low >= part.high) continue;
            const size = (part.high - part.low) / (whole.high - whole.low);
            if (size > best) {
                index = i;
                best = size;
            }
        }
        var left = slab;
        var right = slab;
        const lo = switch (index) {
            0 => &left.over,
            1 => &left.under.?,
            else => &left.coordinate,
        };
        const hi = switch (index) {
            0 => &right.over,
            1 => &right.under.?,
            else => &right.coordinate,
        };
        const m = std.math.lerp(lo.low, lo.high, 0.5);
        if (!(lo.low < m and m < lo.high)) return error.Refine;
        lo.high = m;
        hi.low = m;
        self.ctx.stats.slab_splits += 1;
        try self.visit(left, depth);
        try self.visit(right, depth);
    }

    /// The scratch views are shared across the traversal. No pointer
    /// into them survives a split. Only intervals live on the DFS path.
    fn visit(self: *Search, seed: Solution, depth: usize) anyerror!void {
        var slab = seed;
        const j = self.support;
        for (@max(1, depth)..self.ctx.max_depth) |i| {
            try self.ctx.debit(1);
            const center = self.edge.point(B.point(std.math.lerp(slab.coordinate.low, slab.coordinate.high, 0.5)));
            const current = try j.reanchor(self.ctx, self.edge.point(slab.coordinate), center, .{ .over = slab.over, .under = slab.under }, &self.local, i == depth) orelse return error.Refine;
            self.ctx.stats.joint_steps += 1;
            const hit = current.contract(self.edge, slab.coordinate, depth != 0) orelse return;
            if (Edge.resolved(hit.coordinate, self.interior, self.tolerance)) return self.include(hit);
            if (!progress(slab, hit)) return self.bisect(hit, i + 1);
            slab = hit;
        }
        return error.Refine;
    }
};

/// The first contraction uses the already assembled cell rows. The
/// three intervals are indivisible when a caller defers construction.
pub fn project(self: *const Joint, c: *Chart.Context, edge: Edge, domain: B) !?Solution {
    if (c.max_depth == 0) return error.Refine;
    try c.debit(1);
    c.stats.joint_steps += 1;
    return self.contract(edge, domain, false);
}

pub fn narrow(self: *const Joint, c: *Chart.Context, edge: Edge, seed: Solution, interior: B, tolerance: f64) !?Solution {
    if (Edge.resolved(seed.coordinate, interior, tolerance)) return seed;
    var search = Search{ .support = self, .ctx = c, .edge = edge, .interior = interior, .tolerance = tolerance };
    try search.visit(seed, 0);
    return search.found;
}

/// Enclose every candidate, including roots on a piece boundary.
/// Null proves exclusion. Failure to certify a piece is an error.
pub fn enclose(self: *const Joint, c: *Chart.Context, edge: Edge, domain: B, interior: B, tolerance: f64) !?Solution {
    return self.narrow(c, edge, try self.project(c, edge, domain) orelse return null, interior, tolerance);
}
