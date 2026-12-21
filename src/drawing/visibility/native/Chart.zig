//! One inverse branch of a native material map in a projected box.
//! F(t,p) = (p-C(t)) . T(t) has derivative -J = -speed + u*turn.
//! Never identify two roots by projected position or winding.
const std = @import("std");
const g = @import("../../geometry.zig");
const algebra = @import("../../algebra.zig");
const Ribbon = @import("../../pen/Ribbon.zig");
const range = @import("../../pen/ribbon/range.zig");
const Path = @import("../../path/Path.zig");
const Lift = @import("../../path/Lift.zig");
const Chart = @This();
const B = algebra.Bounds;
pub const Vec = range.Vec;
pub const Field = struct {
    value: B,
    gradient: Vec,

    pub fn sub(x: Field, y: Field) Field {
        return .{ .value = x.value.sub(y.value), .gradient = x.gradient.sub(y.gradient) };
    }

    pub fn neg(x: Field) Field {
        return .{ .value = x.value.neg(), .gradient = x.gradient.scale(B.point(-1)) };
    }

    pub fn hull(x: Field, y: Field) Field {
        return .{ .value = x.value.hull(y.value), .gradient = x.gradient.hull(y.gradient) };
    }

    pub fn component(f: Field, axis: usize) B {
        return if (axis == 0) f.gradient.x else f.gradient.y;
    }

    pub fn graph(f: Field) bool {
        return !f.gradient.x.contains(0) or !f.gradient.y.contains(0);
    }
};

pub const Context = struct {
    ribbon: *const Ribbon,
    lift: *const Lift,
    remaining: usize,
    max_depth: usize,
    stats: @import("../../Visibility.zig").Stats = .{},
    sheets: u32 = 0,
    // One native equation has at most two original curves. Their
    // commands are immutable for this solve. Keep decoded commands
    // here, never copies in the subdivision stack or frontier.
    sources: [2]Source = @splat(.{}),
    recent: u1 = 0,

    const Source = struct { patch: ?u32 = null, curve: Path.Curve = undefined };

    pub fn curve(c: *Context, id: u32) Path.Curve {
        if (c.sources[c.recent].patch != id) {
            c.recent ^= 1;
            const slot = &c.sources[c.recent];
            if (slot.patch != id) {
                const src = c.ribbon.patches[id];
                std.debug.assert(src.kind == .body);
                slot.* = .{ .patch = id, .curve = c.ribbon.layout.measures[src.path].curve(src.index) };
            }
        }
        return c.sources[c.recent].curve;
    }

    pub fn debit(c: *Context, units: usize) !void {
        if (!algebra.takeWork(&c.remaining, units)) return error.GeometryWorkLimit;
    }
};

pub const Plane = @import("Plane.zig");

pub const View = @import("View.zig");

pub fn clamp(x: B, domain: B) B {
    return .{ .low = std.math.clamp(x.low, domain.low, domain.high), .high = std.math.clamp(x.high, domain.low, domain.high) };
}

patch: u32,
t: B,
uncertain: bool = false,
coverage: enum { unknown, full, minimum, maximum } = .unknown,
/// Identity of a unique normal coordinate or a unique stationary
/// normal on a parent box. Never transfer one proof to the other.
sheet: u32 = 0,
transported: bool = false,
stops: [2]bool = .{ false, false },
reversed: bool = false,

pub fn clipped(self: Chart) bool {
    return self.stops[0] or self.stops[1];
}

pub fn box(xy: g.BBox) Vec {
    return Vec.point(xy.min).hull(Vec.point(xy.max));
}

pub fn divide(n: B, d: B) B {
    return if (d.low > 0) n.divPositive(d) else n.neg().divPositive(d.neg());
}

pub fn intersect(a: B, b: B) ?B {
    const result = B{ .low = @max(a.low, b.low), .high = @min(a.high, b.high) };
    return if (result.finite()) result else null;
}

fn residual(frame: range.Frame, p: Vec) B {
    return p.sub(frame.origin).dot(frame.ray.right());
}

pub fn derivative(frame: range.Frame, p: Vec) ?B {
    return frame.jacobian(p.sub(frame.origin).dot(frame.ray));
}

fn fan(self: Chart, c: *Context, p: Vec) !View {
    const r = c.ribbon;
    const patch = r.patches[self.patch];
    const f = r.fans[patch.index];
    const sec = try r.section(c.lift, self.patch, patch.t.low);
    const center = sec.frame.origin;
    const radius = patch.fanRadius(r);
    const from, const to = f.spans();
    const positive = sec.frame.turn > 0;
    var view = View{
        .chart = self,
        .lateral = undefined,
        .height = .{ .value = B.point(sec.height.value), .gradient = .point(.zero) },
        .domain = .{ .trim = .{ .planes = .{
            Plane.init(center, from, radius, positive),
            Plane.init(center, to, radius, !positive),
        } } },
    };
    if (f.sweep == 0) {
        const a, const b = range.directions(f, radius);
        const det = a.cross(b);
        if (det.contains(0)) return error.Refine;
        view.lateral.gradient = b.sub(a).right().scale(divide(B.point(1), det));
    } else {
        view.domain.trim.radial = true;
    }
    view.lateral = view.fanField(p, true);
    return view;
}

const Detail = enum { anchored_lateral, anchored, interior };

/// Projection derivatives at a regular material time: du/dp=N,
/// dt/dp=T/J. Carry the entire certified time window into the row.
pub fn fields(self: Chart, c: *Context, p: Vec, comptime detail: Detail) !View {
    const curve = c.curve(self.patch);
    return self.anchored(c, p, curve, self.frameAt(c.ribbon, curve, self.t), detail);
}

pub fn frameAt(self: Chart, r: *const Ribbon, curve: Path.Curve, t: B) range.Frame {
    if (r.patches[self.patch].chord(r)) |d| return range.directed(curve, t, d);
    return range.frame(curve, t);
}

/// A point ruling is only used for its position and direction. The
/// enclosing chart already bounds the Jacobian and angular velocity.
pub fn rulingAt(self: Chart, r: *const Ribbon, curve: Path.Curve, t: f64) range.Ruling {
    const d = r.patches[self.patch].chord(r) orelse return range.ruling(curve, .point(t));
    const f = range.directed(curve, .point(t), d);
    return .{ .origin = f.origin, .ray = f.ray };
}

fn transverse(self: Chart, r: *const Ribbon, frame: range.Frame, p: Vec) !B {
    const q = p.sub(frame.origin).dot(frame.ray);
    if (r.patches[self.patch].ruling == 0) return q;
    const length = frame.ray.dot(frame.ray);
    if (length.low <= 0) return error.Refine;
    return q.divPositive(length);
}

/// For a fixed normal the transverse field is affine everywhere,
/// including on the clamped extension. No curvature remainder occurs.
pub const constantNormal = range.constantNormal;

fn anchored(self: Chart, c: *Context, p: Vec, curve: Path.Curve, frame: range.Frame, comptime detail: Detail) !View {
    const r = c.ribbon;
    const patch = r.patches[self.patch];
    const t = self.t;
    const turn = frame.turn orelse return error.Refine;
    const anchor = self.rulingAt(r, curve, std.math.lerp(t.low, t.high, 0.5));
    // With zero turn, (p-C(t)) dot N is independent of t. A single
    // origin preserves that identity even for an oblique, long slab.
    var u = if (patch.ruling == 0 and constantNormal(turn)) p.sub(anchor.origin).dot(anchor.ray) else try self.transverse(r, frame, p);
    const j = frame.jacobian(u) orelse return error.Refine;
    if (j.contains(0) or !j.finite() or !u.finite()) return error.Refine;
    var h: Field = undefined;
    var motion = View.Motion{ .det = j, .turn = turn, .rate = undefined, .origin = anchor.origin, .ray = anchor.ray };
    var gradient = frame.ray;
    if (patch.chord(r)) |d| {
        const basis = range.sample(curve, t);
        const velocity = basis.velocity;
        const scale = d.scaleAt(basis.frame, frame.ray);
        if (!scale.rate.finite() or !scale.value.finite()) return error.Refine;
        motion.shear = .{ .value = divide(velocity.dot(frame.ray), j), .scale = scale };
        gradient = motion.transverseGradient();
        const delta = p.sub(anchor.origin);
        const local = intersect(delta.dot(gradient), motion.transverseValue(delta, delta.dot(anchor.ray.right()))) orelse return error.Refine;
        u = if (self.clipped() and detail != .interior) local else intersect(u, local) orelse return error.Refine;
    }
    if (detail != .anchored_lateral) {
        const span = patch.clockRange(r, t);
        const jet = try c.lift.jetRange(span.from, span.end, &c.remaining);
        h.value = jet.height;
        motion.rate = jet.rate;
        const slope = motion.heightRate(self.clipped() and detail != .interior);
        h.gradient = frame.ray.right().scale(divide(slope, j));
    }
    const domain = View.Domain{ .regular = motion };
    return .{ .chart = self, .lateral = .{ .value = u, .gradient = gradient }, .height = h, .domain = domain };
}

fn bounded(u: B, extent: f64) bool {
    return u.high >= -extent and u.low <= extent;
}

pub fn collect(seed: Chart, c: *Context, a: std.mem.Allocator, views: *std.ArrayList(View), p: Vec) !void {
    const entry = c.ribbon.patches[seed.patch];
    var chart = Chart{ .patch = seed.patch, .t = seed.t };
    const extent = entry.width(c.ribbon).outer;
    if (entry.kind != .body) {
        var v = try chart.fan(c, p);
        if (v.lateral.value.low > extent) return;
        for (v.gates()) |gate| if (gate.?.field(p).value.high < 0) return;
        // A sector has one fixed source time. Its radial field and
        // full angular interval agree on both sides of every split.
        v.chart.sheet = seed.sheet;
        try v.chart.identify(c);
        return views.append(a, v);
    }
    const curve = c.curve(seed.patch);
    if (seed.sheet != 0) {
        if (!seed.uncertain) return seed.material(c, a, views, curve, p, extent, null);
        // Within a stationary bracket only one subwindow can still
        // contain its critical point. Isolate the physical roots again.
        chart.sheet = seed.sheet;
    }
    return chart.isolate(c, a, views, curve, p, extent, 0);
}

fn isolate(self: Chart, c: *Context, a: std.mem.Allocator, views: *std.ArrayList(View), curve: Path.Curve, p: Vec, extent: f64, level: usize) !void {
    try c.debit(1);
    const frame = self.frameAt(c.ribbon, curve, self.t);
    const sheet = frame.origin.add(frame.ray.scale(.{ .low = -extent, .high = extent }));
    if (sheet.x.high < p.x.low or sheet.x.low > p.x.high or sheet.y.high < p.y.low or sheet.y.low > p.y.high) return;
    const u = try self.transverse(c.ribbon, frame, p);
    const res = residual(frame, p);
    if (!u.finite() or !res.finite()) return error.Refine;
    if (!bounded(u, extent) or !res.contains(0)) return;
    const det = frame.jacobian(u);
    if (det == null or !det.?.finite() or det.?.contains(0)) {
        const width = @max(p.x.high - p.x.low, p.y.high - p.y.low);
        const travel = (self.t.high - self.t.low) * @max(@abs(frame.speed.high), @abs(frame.speed.low));
        if (level >= c.max_depth or travel <= width) return self.enclose(c, a, views, u, p, curve, frame.speed.low > 0);
        // Only cut at a ruling known not to contain an inverse root.
        // Otherwise shrink the projected box before cutting native time.
        for ([_]f64{ 0.5, 0.25, 0.75 }) |fraction| {
            const t = std.math.lerp(self.t.low, self.t.high, fraction);
            if (!(self.t.low < t and t < self.t.high)) continue;
            const mid = self.frameAt(c.ribbon, curve, B.point(t));
            const at = residual(mid, p);
            const distance = try self.transverse(c.ribbon, mid, p);
            if (!at.finite() or !distance.finite() or (at.contains(0) and bounded(distance, extent))) continue;
            var part = self;
            part.t.high = t;
            try part.isolate(c, a, views, curve, p, extent, level + 1);
            part.t = .{ .low = t, .high = self.t.high };
            return part.isolate(c, a, views, curve, p, extent, level + 1);
        }
        return self.enclose(c, a, views, u, p, curve, frame.speed.low > 0);
    }
    var branch = self;
    branch.sheet = 0;
    branch.reversed = det.?.high < 0;
    branch.stops = .{ true, true };
    return branch.material(c, a, views, curve, p, extent, frame);
}

/// Only the two ends of the original sheet are possible gates. A
/// subsequent contraction cannot introduce a new section or identity.
fn material(self: Chart, c: *Context, a: std.mem.Allocator, views: *std.ArrayList(View), curve: Path.Curve, p: Vec, extent: f64, known: ?range.Frame) !void {
    var branch = self;
    var gates: [2]?Plane = .{ null, null };
    for ([_]f64{ self.t.low, self.t.high }, 0..) |t, i| {
        if (!self.stops[i]) continue;
        const endpoint = self.rulingAt(c.ribbon, curve, t);
        const negative = (i == 1) != self.reversed;
        const f = p.sub(endpoint.origin).dot(endpoint.ray.right());
        const sign = if (negative) f.neg() else f;
        if (sign.high < 0) return;
        if (sign.low > 0) {
            branch.stops[i] = false;
            continue;
        }
        // Clipping uses only the native frame. The surviving chart
        // evaluates the lift over its full time interval below.
        const frames = @import("../../pen/ribbon/frame.zig");
        gates[i] = if (c.ribbon.patches[self.patch].chord(c.ribbon)) |d|
            Plane.init(curve.at(t).add(d.offset()), d.halfSpan(), d.width.radius, negative)
        else blk: {
            const frame = try frames.body(curve, t);
            break :blk Plane.init(frame.origin, frame.ray, 1, negative);
        };
    }
    if (branch.sheet == 0) c.stats.initial_charts += 1;
    try branch.identify(c);
    try c.debit(1);
    if (branch.transported) c.stats.transported += 1;
    var v = try branch.anchored(c, p, curve, known orelse self.frameAt(c.ribbon, curve, self.t), .anchored);
    if (!bounded(v.lateral.value, extent)) return;
    // The raw position and normal boxes lose their correlation.
    // Tighten the shared lateral enclosure before creating any gates.
    if (!constantNormal(v.domain.regular.turn)) {
        const row = try v.sample(c, p, false, .bound);
        v.lateral.value = intersect(v.lateral.value, row.lateral.value) orelse return error.Refine;
        if (!bounded(v.lateral.value, extent)) return;
    }
    if (branch.clipped()) {
        const motion = v.domain.regular;
        v.domain = .{ .clipped = .{ .motion = motion, .original = self.t, .planes = gates } };
    }
    try views.append(a, v);
}

fn identify(self: *Chart, c: *Context) !void {
    if (self.sheet != 0) return;
    c.sheets = std.math.add(u32, c.sheets, 1) catch return error.GeometryWorkLimit;
    self.sheet = c.sheets;
}

/// A non-regular parameter interval can contain zero, one or many
/// preimages. Keep independent possible contributions. Only a constant
/// output under every admissible choice may ignore that uncertainty.
fn enclose(self: Chart, c: *Context, a: std.mem.Allocator, views: *std.ArrayList(View), u: B, p: Vec, curve: Path.Curve, continuous: bool) !void {
    const patch = c.ribbon.patches[self.patch];
    const span = patch.clockRange(c.ribbon, self.t);
    var part = self;
    part.uncertain = true;
    var domain = View.Domain{ .trim = .{} };
    // An odd crossing guarantees coverage even when the number of
    // inverse points changes. No uniqueness or orientation is inferred.
    if (continuous and patch.ruling == 0) {
        const lo = residual(range.frame(curve, B.point(self.t.low)), p);
        const hi = residual(range.frame(curve, B.point(self.t.high)), p);
        if ((lo.low > 0 and hi.high < 0) or (lo.high < 0 and hi.low > 0)) {
            part.coverage = .full;
        } else if ((lo.low > 0 and hi.low > 0) or (lo.high < 0 and hi.high < 0)) {
            // Equal signs and a unique interior extremum. The sign at
            // that extremum decides whether a pair of preimages exists.
            if (range.normalEquation(curve, self.t, p)) |f| {
                if (!f.dtt.contains(0)) {
                    const l = range.normalEquation(curve, B.point(self.t.low), p) orelse return error.Refine;
                    const h = range.normalEquation(curve, B.point(self.t.high), p) orelse return error.Refine;
                    if (lo.low > 0 and f.dtt.low > 0 and l.dt.high < 0 and h.dt.low > 0) part.coverage = .minimum;
                    if (lo.high < 0 and f.dtt.high < 0 and l.dt.low > 0 and h.dt.high < 0) part.coverage = .maximum;
                    if (part.coverage != .unknown) {
                        try part.identify(c);
                        domain = .{ .fold = try @import("Fold.zig").init(c, curve, self.t, p, f.dtt.neg()) };
                    }
                }
            }
        }
    }
    if (domain != .fold) part.sheet = 0;
    try views.append(a, .{
        .chart = part,
        .domain = domain,
        .lateral = .{ .value = u, .gradient = .point(.zero) },
        .height = .{ .value = try c.lift.heightRange(span.from, span.end), .gradient = .point(.zero) },
    });
}
