//! A certified support with two exits and no intervening events is a
//! single graph. Subdivide that graph only. An offset has its own native
//! coordinate; on a depth graph both clocks continue along the same run.
const std = @import("std");
const g = @import("../../geometry.zig");
const B = @import("../../algebra.zig").Bounds;
const range = @import("../../pen/ribbon/range.zig");
const Chart = @import("Chart.zig");
const Joint = @import("Joint.zig");
const Boundary = @import("Boundary.zig");
const Cell = @import("Cell.zig");
const Frontier = @import("Frontier.zig");
const Arc = @This();
const Vec = Chart.Vec;

cell: *Cell,
box: g.BBox,
out: *Boundary,
tolerance: f64,
limit: usize,

fn coord(v: Vec, i: usize) B {
    return if (i == 0) v.x else v.y;
}
fn vector(i: usize, u: B, v: B) Vec {
    return if (i == 0) .{ .x = u, .y = v } else .{ .x = v, .y = u };
}
fn mid(b: B) f64 {
    return std.math.lerp(b.low, b.high, 0.5);
}
fn slope(gradient: Vec, axis: usize) ?B {
    const d = coord(gradient, 1 - axis);
    if (d.contains(0)) return null;
    const k = Chart.divide(coord(gradient, axis).neg(), d);
    return if (k.finite()) k else null;
}

/// Maximum deviation of a function from its secant over this run.
/// The endpoint errors consume the other half of the tolerance.
fn deviation(run: B, rate: B) f64 {
    const width = B.up(run.high - run.low);
    return B.up(B.up(width * B.up(rate.high - rate.low)) * 0.25);
}

fn fits(gradient: Vec, p: Vec, tol: f64) bool {
    for (0..2) |axis| {
        const k = slope(gradient, axis) orelse continue;
        if (deviation(coord(p, axis), k) <= tol * 0.5) return true;
    }
    return false;
}

const Sample = struct {
    p: Vec,
    t: B,
    s: ?B,

    fn endpoint(p: Vec, clocks: ?Joint.Parameters) !Sample {
        const root = clocks orelse return error.Refine;
        return .{ .p = p, .t = root.over, .s = root.under };
    }
};

fn append(self: *const Arc, p: Vec) !void {
    for (0..2) |axis| {
        const u = coord(p, axis);
        if (!u.finite() or u.low <= self.box.low(axis) or u.high >= self.box.high(axis) or B.up(u.high - u.low) > self.tolerance / 8) return error.Refine;
    }
    try self.out.append(self.cell.a, .{ .x = mid(p.x), .y = mid(p.y) }, self.limit);
    self.cell.ctx.stats.arc_splits += 1;
}

fn between(x: B, y: B) !f64 {
    const lo = @min(x.high, y.high);
    const hi = @max(x.low, y.low);
    const m = std.math.lerp(lo, hi, 0.5);
    if (!(lo < m and m < hi)) return error.Refine;
    return m;
}

/// For a regular parallel curve ds/dt = |J| and |curvature| =
/// |turn/J|. A fixed translation retains the source speed. Apply
/// the linear interpolation error K*length²/8 in arc length. The
/// resulting step is valid for every subinterval of the same span.
fn step(frame: range.Frame, level: ?f64, translated: bool, tol: f64) f64 {
    const u = level orelse return 0;
    const turn = frame.turn orelse return 0;
    const j = if (translated) frame.speed else frame.jacobian(B.point(u)) orelse return 0;
    if (!j.finite() or j.contains(0)) return 0;
    const k = Chart.divide(turn, j);
    const rate = B.up(@max(@abs(k.low), @abs(k.high)) * j.square().high);
    if (!std.math.isFinite(rate) or rate <= 0) return 0;
    const width2 = B.down(4 * tol / rate);
    return if (width2 > 0) B.down(@sqrt(width2)) else 0;
}

/// For a fixed offset and for the evolute (J=0, u=speed/turn),
/// t determines one projected point. On a certified simple graph
/// its continuous clock is therefore injective. The respective
/// implicit normals are N and C', up to nonzero scale.
fn offset(self: *const Arc, curve: @import("../../path/Path.zig").Curve, level: ?f64, shift: ?Vec, a: Sample, b: Sample, inherited: f64, left: usize) anyerror!void {
    try self.cell.ctx.debit(1);
    const span = a.t.hull(b.t);
    const width = B.up(span.high - span.low);
    if (width <= inherited) return;
    const frame = range.frame(curve, span);
    if (fits(if (level != null) frame.ray else frame.ray.right(), a.p.hull(b.p), self.tolerance)) return;
    const h = @max(inherited, step(frame, level, shift != null, self.tolerance));
    if (width <= h) return;
    if (left == 0) return error.Refine;
    const t = B.point(try between(a.t, b.t));
    const f = range.frame(curve, t);
    const u = if (level) |v| B.point(v) else f.signedRadius() orelse return error.Refine;
    const m = Sample{ .p = f.origin.add(shift orelse f.ray.scale(u)), .t = t, .s = null };
    try self.offset(curve, level, shift, a, m, h, left - 1);
    try self.append(m.p);
    try self.offset(curve, level, shift, m, b, h, left - 1);
}

/// A monotone coordinate needs no padding. Otherwise its departure
/// from the chord is controlled by the range of its derivative.
fn envelope(x: B, y: B, run: B, k: B, parent: B) !B {
    var span = x.hull(y);
    if (k.contains(0)) {
        const delta = deviation(run, k);
        span = span.add(.{ .low = -delta, .high = delta });
    }
    return Chart.intersect(span, parent) orelse error.Refine;
}

/// Forward and backward derivative bounds on the same graph
/// (Codac CtcDeriv). Either orientation of the source is valid.
const Slice = struct {
    left: B,
    right: B,
    q: B,

    fn at(s: Slice, a: B, b: B, rate: B, domain: B) !B {
        const x = a.add(rate.mul(s.q.sub(s.left)));
        const y = b.add(rate.mul(s.q.sub(s.right)));
        const both = Chart.intersect(x, y) orelse return error.Refine;
        return Chart.intersect(both, domain) orelse error.Refine;
    }

    fn clock(s: Slice, v: *const Chart.View, a: B, b: B, tangent: Vec) !B {
        if (v.motion() == null) return v.chart.t;
        const dt = try clockRate(v, tangent);
        return s.at(a, b, dt, v.chart.t);
    }
};

fn clockRate(v: *const Chart.View, tangent: Vec) !B {
    const motion = v.motion() orelse return error.Refine;
    const normal = if (motion.shear == null) v.lateral.gradient else motion.ray;
    var k = Chart.divide(normal.right().dot(tangent), motion.det);
    if (v.chart.clipped()) k = k.hull(B.point(0));
    if (!k.finite()) return error.Refine;
    return k;
}

test "visibility derivative propagation encloses turning clocks in both directions" {
    // A quadratic clock can reverse between endpoints of equal time.
    const outer = B{ .low = -1, .high = 1 };
    for ([_]f64{ -1, 1 }) |sign| {
        const first = B.point(sign);
        const last = first.neg();
        for (1..32) |i| {
            const q = @as(f64, @floatFromInt(i)) / 16 - 1;
            const slice = Slice{ .left = first, .right = last, .q = .point(q) };
            const t = try slice.at(.point(1), .point(1), .{ .low = -2, .high = 2 }, outer);
            try std.testing.expect(t.contains(q * q));
            const affine = try slice.at(first, last, .point(1), outer);
            try std.testing.expect(affine.contains(q));
            try std.testing.expectError(error.Refine, slice.at(.point(0), .point(1), .point(0), outer));
        }
    }
}

fn restrict(self: *const Arc, v: *const Chart.View, t0: B, t1: B, run: B, tangent: Vec, p: Vec) !Chart.View {
    if (v.domain == .trim and !v.chart.uncertain) return v.onFan(p);
    const k = try clockRate(v, tangent);
    const chart = v.window(try envelope(t0, t1, run, k, v.chart.t));
    return chart.fields(self.cell.ctx, p, .anchored);
}

/// Along p(q)=(q,w(q)), dt/dq = T·p'/J. Enclose both parameter
/// ranges from the two end witnesses. Their hull alone would miss
/// interior time reversals. Only the common midpoint needs a new root.
fn depth(self: *const Arc, law: Joint.Depth, x: *const Chart.View, y: *const Chart.View, a: Sample, b: Sample, axis: usize, k: B, left: usize) anyerror!void {
    const first = coord(a.p, axis);
    const last = coord(b.p, axis);
    const run = first.hull(last);
    if (deviation(run, k) <= self.tolerance * 0.5) return;
    const c = self.cell.ctx;
    try c.debit(1);
    const domain = B{ .low = self.box.low(1 - axis), .high = self.box.high(1 - axis) };
    const w = try envelope(coord(a.p, 1 - axis), coord(b.p, 1 - axis), run, k, domain);
    const p = vector(axis, run, w);
    const tangent = vector(axis, B.point(1), k);
    const u = try self.restrict(x, a.t, b.t, run, tangent, p);
    const v = try self.restrict(y, a.s.?, b.s.?, run, tangent, p);
    const delta = u.height.sub(v.height);
    const field = law.difference(delta, u.clearance(u.lateral, true), delta.value);
    const rate = if (slope(field.gradient, axis)) |h| Chart.intersect(k, h) orelse return error.Refine else k;
    if (deviation(run, rate) <= self.tolerance * 0.5) return;
    if (left == 0) return error.Refine;
    const q = try between(first, last);
    const slice = Slice{ .left = first, .right = last, .q = B.point(q) };
    const at = try slice.at(coord(a.p, 1 - axis), coord(b.p, 1 - axis), rate, w);
    const slope_box = vector(axis, B.point(1), rate);
    const center = vector(axis, B.point(q), B.point(mid(at)));
    const clocks = Joint.Parameters{
        .over = try slice.clock(&u, a.t, b.t, slope_box),
        .under = try slice.clock(&v, a.s.?, b.s.?, slope_box),
    };
    const j = try Joint.onSlab(c, &u, .{ .depth = .{ .law = law, .under = &v } }, center, clocks) orelse return error.Refine;
    const hit = try j.enclose(c, .{ .axis = 1 - axis, .fixed = q }, at, domain, self.tolerance / 16) orelse return error.Refine;
    const m = Sample{ .p = vector(axis, B.point(q), hit.coordinate), .t = hit.over, .s = hit.under };
    try self.depth(law, &u, &v, a, m, axis, rate, left - 1);
    try self.append(m.p);
    try self.depth(law, &u, &v, m, b, axis, rate, left - 1);
}

/// Choose a coordinate with certified ordering and bounded slope.
fn direction(g0: Vec, a: Vec, b: Vec) !usize {
    var best: f64 = std.math.inf(f64);
    var axis: usize = 0;
    for (0..2) |i| {
        const k = slope(g0, i) orelse continue;
        _ = between(coord(a, i), coord(b, i)) catch continue;
        const magnitude = @max(@abs(k.low), @abs(k.high));
        if (magnitude >= best) continue;
        best = magnitude;
        axis = i;
    }
    if (!std.math.isFinite(best)) return error.Refine;
    return axis;
}

/// On a radial level set, strict monotonicity of the transverse field
/// selects a single semicircle. Its sagitta is <= chord²/(4 radius).
const Circle = struct {
    center: Vec,
    radius: B,
    axis: usize,
    positive: bool,
    fn split(circle: Circle, self: *const Arc, a: Vec, b: Vec, left: usize) anyerror!void {
        try self.cell.ctx.debit(1);
        const d = a.sub(b);
        if (d.dot(d).high <= B.down(2 * circle.radius.low * self.tolerance)) return;
        if (left == 0) return error.Refine;
        const i = circle.axis;
        const u = B.point(try between(coord(a, i), coord(b, i)));
        const edge = @import("Edge.zig"){ .axis = 1 - i, .fixed = u.low };
        const p = edge.point(try edge.circle(circle.center, circle.radius, circle.positive) orelse return error.Refine);
        try circle.split(self, a, p, left - 1);
        try self.append(p);
        try circle.split(self, p, b, left - 1);
    }
};

/// Projection of the convex hull of one emitted chain. The seam
/// may later choose any point in the end intervals. A separating
/// axis certifies disjointness for all those choices simultaneously.
fn extent(self: *const Arc, a: Boundary.Exit, b: Boundary.Exit, axis: Vec) B {
    var span = a.position(self.box).dot(axis).hull(b.position(self.box).dot(axis));
    for (self.out.interior.items[a.offset..b.offset]) |p| span = span.hull(Vec.point(p).dot(axis));
    return span;
}

pub fn separate(self: *const Arc, a: Boundary.Exit, b: Boundary.Exit, c: Boundary.Exit, d: Boundary.Exit) !void {
    try self.cell.ctx.debit(2 * (4 + @as(usize, b.offset - a.offset) + (d.offset - c.offset)));
    // The chord normals are candidate axes. Failure to separate
    // does not imply intersection. Subdivide the cell in that case.
    for ([_]Vec{ b.position(self.box).sub(a.position(self.box)), d.position(self.box).sub(c.position(self.box)) }) |chord| {
        const axis = Vec.point(.{ .x = mid(chord.y), .y = -mid(chord.x) });
        const x = self.extent(a, b, axis);
        const y = self.extent(c, d, axis);
        if (x.finite() and y.finite() and (x.high < y.low or y.high < x.low)) return;
    }
    return error.Refine;
}

/// Normalize the directions at a shared vertex on one positive
/// affine section of the cone. The section is convex, so bounding
/// its slopes at the nodes encloses every chord between them.
pub fn cone(self: *const Arc, p: g.Point, e: Boundary.Exit, span: Boundary.Span) !Vec {
    const chain = self.out.interior.items[span.first..span.end];
    try self.cell.ctx.debit(chain.len + 1);
    const center = Vec.point(p);
    const ray = e.position(self.box).sub(center);
    const i: usize = @intFromBool(@abs(mid(ray.y)) > @abs(mid(ray.x)));
    const positive = coord(ray, i).low > 0;
    var distance = if (positive) coord(ray, i) else coord(ray, i).neg();
    if (distance.low <= 0) return error.Refine;
    var k = coord(ray, 1 - i).divPositive(distance);
    for (chain) |node| {
        const r = Vec.point(node).sub(center);
        const next = if (positive) coord(r, i) else coord(r, i).neg();
        if (next.low <= 0 or next.high >= distance.low) return error.Refine;
        distance = next;
        k = k.hull(coord(r, 1 - i).divPositive(distance));
    }
    if (!k.finite()) return error.Refine;
    return vector(i, B.point(if (positive) 1 else -1), k);
}

fn parameters(e: Boundary.Exit, f: *const Frontier) ?Joint.Parameters {
    const root = f.solution(e) orelse return null;
    return .{ .over = root.over, .under = root.under };
}

pub const End = union(enum) { exit: Boundary.Exit, vertex: *const @import("topology.zig").Vertex };

/// Both a transverse vertex and an edge exit are joint boxes. The
/// same error and ordering tests apply to any run between two boxes.
pub fn refine(self: *const Arc, e: Boundary.Exit, last: End, f: *const Frontier) !void {
    const p = e.position(self.box);
    const q = switch (last) {
        .vertex => |v| v.region,
        .exit => |x| x.position(self.box),
    };
    const c = self.cell.ctx;
    const cut = self.cell.cuts.items[e.cut];
    const g0 = cut.enclosure.gradient;
    if (fits(g0, p.hull(q), self.tolerance)) return;
    const start = parameters(e, f);
    const finish = switch (last) {
        .vertex => |v| v.clocksFor(e.cut),
        .exit => |x| parameters(x, f),
    };
    switch (cut.support) {
        .fold => |i| {
            const patch = c.ribbon.patches[self.cell.views.items[i].chart.patch];
            const curve = c.ribbon.layout.measures[patch.path].curve(patch.index);
            try self.offset(curve, null, null, try Sample.endpoint(p, start), try Sample.endpoint(q, finish), 0, c.max_depth);
        },
        .lateral => |id| {
            if (cut.divided(self.cell)) return error.Refine;
            const s = &self.cell.levels.items[id];
            const v = &self.cell.views.items[s.view];
            const patch = c.ribbon.patches[v.chart.patch];
            if (patch.kind == .body) {
                // On the flat extension a single t represents a whole
                // ruling. Only the untrimmed graph admits t as a clock.
                if (v.chart.clipped()) return error.Refine;
                const curve = c.ribbon.layout.measures[patch.path].curve(patch.index);
                const shift = if (patch.chord(c.ribbon)) |d| d.shift(s.limit) else null;
                try self.offset(curve, s.limit, shift, try Sample.endpoint(p, start), try Sample.endpoint(q, finish), 0, c.max_depth);
            } else {
                if (!v.domain.trim.radial or s.limit <= 0) return error.Refine;
                const i = try direction(g0, p, q);
                const circle = Circle{ .center = .point(v.gates()[0].?.origin), .radius = B.point(s.limit), .axis = i, .positive = coord(g0, 1 - i).low > 0 };
                try circle.split(self, p, q, c.max_depth);
            }
        },
        .depth => {
            const a = try Sample.endpoint(p, start);
            const b = try Sample.endpoint(q, finish);
            const j = try self.cell.joint(e.cut, self.box.min.lerp(self.box.max, 0.5)) orelse return error.Refine;
            const pair = j.condition.depth;
            const axis = try direction(g0, p, q);
            try self.depth(pair.law, j.over, pair.under, a, b, axis, slope(g0, axis).?, c.max_depth);
        },
        else => return error.Refine,
    }
    c.stats.native_arcs += 1;
}
