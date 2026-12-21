//! Finite-width material before projection and occlusion. A patch is a
//! ruled map P(t,u) = origin(t) + u * ray(t). Body patches retain native
//! local segment time, even for dashes. End and corner fans use t in [0,1].
//! The layout outlives the ribbon. Pens and height solutions are not retained.
const std = @import("std");
const g = @import("../geometry.zig");
const Bounds = @import("../algebra.zig").Bounds;
const DD = @import("../algebra.zig").DoubleDouble;
const Lift = @import("../path/Lift.zig");
const Pen = @import("../style.zig").Pen;
const Options = @import("envelope.zig").Options;
const frames = @import("ribbon/frame.zig");
const ranges = @import("ribbon/range.zig");
const Ribbon = @This();

allocator: std.mem.Allocator,
layout: *const Lift.Layout,
widths: []const Width,
patches: []const Patch,
fans: []const Fan,
chords: []const Chord = &.{},

/// Between two support events of a convex nib each side is a
/// translation of the native curve. Use the chord between those
/// translations as ruling. Its clock is still the source clock.
pub const Chord = @import("ribbon/Chord.zig");

pub const Kind = enum { body, cap, join, dot };
pub const Band = enum { ink, negative_halo, positive_halo };
pub const Projection = ranges.Projection;
pub const Branches = @import("ribbon/Branches.zig");
pub const Width = struct {
    radius: f64,
    outer: f64,

    pub fn footprint(self: Width, kind: Kind) Bounds {
        return .{ .low = if (kind == .body) -self.outer else 0, .high = self.outer };
    }

    fn interval(self: Width, kind: Kind, band: Band) ?Bounds {
        const r = self.radius;
        const signed = kind == .body;
        return switch (band) {
            .ink => .{ .low = if (signed) -r else 0, .high = r },
            .negative_halo => if (signed and self.outer > r) .{ .low = -self.outer, .high = -r } else null,
            .positive_halo => if (self.outer > r) .{ .low = r, .high = self.outer } else null,
        };
    }
};

/// Index into the borrowed measure's curves for bodies or the compact
/// fan array otherwise. No copies of control points or measured chords.
pub const Patch = struct {
    path: u32,
    contour: u32,
    index: u32,
    kind: Kind,
    t: Bounds,
    ruling: u32 = 0,
    fan_basis: Fan.Basis = .unit,

    pub fn fanRadius(self: Patch, r: *const Ribbon) f64 {
        return if (self.fan_basis == .ink) r.widths[self.path].radius else 1;
    }

    pub fn chord(self: Patch, r: *const Ribbon) ?*const Chord {
        return if (self.ruling == 0) null else &r.chords[self.ruling - 1];
    }

    pub fn width(self: Patch, r: *const Ribbon) Width {
        return if (self.chord(r)) |d| d.width else r.widths[self.path];
    }

    pub fn clock(self: Patch, ribbon: *const Ribbon, t: f64) DD {
        if (self.kind != .body) {
            const fan = ribbon.fans[self.index];
            return .{ .hi = fan.time, .lo = fan.residual };
        }
        return DD.sum(@floatFromInt(self.index), t);
    }

    pub fn branch(self: Patch, ribbon: *const Ribbon, t: f64) !Lift.Branch {
        const time = self.clock(ribbon, t).hi;
        const base: f64 = @floatFromInt(self.index);
        if (self.kind == .body and t > 0 and t < 1 and (time == base or time == base + 1)) return error.PrecisionRange;
        return .{ .path = self.path, .contour = self.contour, .time = time };
    }

    /// A closed contour has a single material visit at its seam.
    pub fn source(self: Patch, ribbon: *const Ribbon, t: f64) !Lift.Branch {
        var b = try self.branch(ribbon, t);
        const domain = try ribbon.layout.measures[self.path].contourRange(self.contour);
        if (domain.closed and b.time == domain.end) b.time = domain.begin;
        return b;
    }

    /// Enclose the whole source clock, including the residual when
    /// adding a small local time to a large integral command index.
    pub fn clockRange(self: Patch, ribbon: *const Ribbon, t: Bounds) struct { from: Lift.Branch, end: f64 } {
        const lo = self.clock(ribbon, t.low);
        const hi = if (t.low == t.high) lo else self.clock(ribbon, t.high);
        return .{
            .from = .{ .path = self.path, .contour = self.contour, .time = if (lo.lo < 0) Bounds.down(lo.hi) else lo.hi },
            .end = if (hi.lo > 0) Bounds.up(hi.hi) else hi.hi,
        };
    }
};

/// For a round sector from and to encode directions only. Rotation
/// preserves unit length and u is the radius. A straight fan interpolates
/// the two boundary vertices at the patch's reference radius. The
/// origin and both vertices share a frame, so subtraction and division
/// are deferred until evaluation, including at fixed-nib caps and joins.
pub const Fan = struct {
    pub const Basis = enum { unit, ink };
    time: f64,
    from: g.Point,
    to: g.Point,
    sweep: f64 = 0,
    offset: g.Point = .zero,
    residual: f64 = 0,

    pub fn spans(f: Fan) [2]g.Point {
        return if (f.offset.eql(.zero)) .{ f.from, f.to } else .{ f.from.sub(f.offset), f.to.sub(f.offset) };
    }

    pub fn directions(f: Fan, radius: f64) [2]g.Point {
        const ends = f.spans();
        if (radius == 1) return ends;
        const k = 1 / radius;
        return .{ ends[0].scale(k), ends[1].scale(k) };
    }

    /// A support event belongs to the original primitive. Adding its
    /// index can round away low bits of local time, even on a short
    /// path. Recover them before constructing the common ruling.
    pub fn center(f: Fan, metric: *const @import("../path/Measure.zig"), contour: u32) !g.Point {
        if (f.residual == 0) return metric.pointAtTime(contour, f.time);
        const base = @floor(f.time) - @as(f64, if (f.residual < 0 and f.time == @floor(f.time)) 1 else 0);
        return metric.curve(@intFromFloat(base)).at((f.time - base) + f.residual);
    }
};

/// The intervals bound the closure. The inner halo edge belongs only to
/// the ink. Subdivision is performed in the original patch coordinates.
pub const Tile = struct {
    patch: usize,
    band: Band,
    t: Bounds,
    u: Bounds,
};
pub const Enclosure = struct {
    xy: g.BBox,
    depth: Bounds,
    /// Null when a regular frame cannot be established over the box.
    jacobian: ?Bounds,
};

pub const Sample = struct {
    patch: usize,
    t: f64,
    u: f64,
    source: Lift.Branch,
    band: Band,
    point: g.Point,
    depth: f64,
    /// Signed det(dP/dt, dP/du). Keep both sheets at a fold.
    jacobian: f64,

    /// For an outer band z is an auxiliary depth, not pigment.
    pub fn position(self: Sample, unit: f64) ![3]f64 {
        const value: Lift.Sample = .{ .point = self.point, .height = .{ .value = self.depth } };
        return value.position(unit);
    }
};

/// Reuse the native frame and height lookup for all transverse queries.
pub const Section = struct {
    patch: usize,
    t: f64,
    source: Lift.Branch,
    width: Width,
    kind: Kind,
    frame: frames.Frame,
    height: Lift.Jet,

    pub fn at(self: Section, u: f64) !Sample {
        if (!(@abs(u) <= self.width.outer) or (self.kind != .body and u < 0)) return error.InvalidParameter;
        const band: Band = if (@abs(u) <= self.width.radius) .ink else if (u < 0) .negative_halo else .positive_halo;
        return self.limit(band, u);
    }

    /// Evaluate the closure for tracing. In particular an inner halo
    /// vertex needs the one-sided depth, even though ink owns the edge.
    pub fn limit(self: Section, band: Band, u: f64) !Sample {
        const interval = self.width.interval(self.kind, band) orelse return error.InvalidParameter;
        if (!interval.contains(u)) return error.InvalidParameter;
        const point = self.frame.origin.add(self.frame.ray.scale(u));
        const depth = self.height.value - if (band == .ink) 0 else @abs(u) / self.width.outer;
        const jacobian = self.frame.speed - u * self.frame.turn;
        if (!point.isFinite() or !std.math.isFinite(depth) or !std.math.isFinite(jacobian)) return error.ResolutionLimit;
        return .{ .patch = self.patch, .t = self.t, .u = u, .source = self.source, .band = band, .point = point, .depth = depth, .jacobian = jacobian };
    }
};

/// One fixed, centred disk per measured path. Width changes on non-round
/// joins and caps use the same pen style at the new radius. Numerical
/// budgets come from options, geometric choices from each pen.
pub fn init(allocator: std.mem.Allocator, layout: *const Lift.Layout, pens: []const Pen, gap: f64, options: Options) !Ribbon {
    return @import("ribbon/build.zig").build(allocator, layout, pens, gap, options, .normal);
}

/// Construct native support charts for the full fixed-nib contract.
pub fn fromStrokes(allocator: std.mem.Allocator, layout: *const Lift.Layout, pens: []const Pen, gap: f64, options: Options) !Ribbon {
    return @import("ribbon/build.zig").build(allocator, layout, pens, gap, options, .support);
}

pub fn deinit(self: *Ribbon) void {
    self.allocator.free(self.widths);
    self.allocator.free(self.patches);
    self.allocator.free(self.fans);
    self.allocator.free(self.chords);
    self.* = undefined;
}

pub fn tile(self: *const Ribbon, index: usize, band: Band) !?Tile {
    if (index >= self.patches.len) return error.InvalidParameter;
    const p = self.patches[index];
    const u = p.width(self).interval(p.kind, band) orelse return null;
    return .{ .patch = index, .band = band, .t = p.t, .u = u };
}

pub fn section(self: *const Ribbon, lift: *const Lift, index: usize, t: f64) !Section {
    if (lift.layout != self.layout or index >= self.patches.len) return error.InvalidParameter;
    const p = self.patches[index];
    if (!p.t.contains(t)) return error.InvalidParameter;
    const metric = &self.layout.measures[p.path];
    const source = try p.source(self, t);
    const frame = if (p.chord(self)) |d|
        frames.chord(metric.curve(p.index), t, d)
    else if (p.kind == .body)
        try frames.body(metric.curve(p.index), t)
    else
        frames.fan(self.fans[p.index], p.fanRadius(self), try self.fans[p.index].center(metric, p.contour), t);
    var w = p.width(self);
    if (p.chord(self)) |d| w.outer = d.reach(try frames.direction(metric.curve(p.index), t));
    return .{ .patch = index, .t = t, .source = source, .kind = p.kind, .width = w, .frame = frame, .height = try lift.heightAt(source) };
}

pub fn sample(self: *const Ribbon, lift: *const Lift, index: usize, t: f64, u: f64) !Sample {
    return (try self.section(lift, index, t)).at(u);
}

fn subset(inner: Bounds, outer: Bounds) bool {
    return outer.low <= inner.low and inner.low <= inner.high and inner.high <= outer.high;
}

fn checked(self: *const Ribbon, part: Tile) !Patch {
    const full = try self.tile(part.patch, part.band) orelse return error.InvalidParameter;
    if (!subset(part.t, full.t) or !subset(part.u, full.u)) return error.InvalidParameter;
    const p = self.patches[part.patch];
    if (part.band != .ink and part.u.low == part.u.high and @abs(part.u.low) == p.width(self).radius) return error.InvalidParameter;
    return p;
}

/// The projected domain is invariant under any reordering of a layout.
pub fn projection(self: *const Ribbon, part: Tile) !Projection {
    return self.project(try self.checked(part), part);
}

fn project(self: *const Ribbon, p: Patch, part: Tile) !Projection {
    const m = &self.layout.measures[p.path];
    if (p.chord(self)) |d| return ranges.directed(m.curve(p.index), part.t, d).projection(part.u);
    if (p.kind == .body) return ranges.body(m.curve(p.index), part.t, part.u);
    const f = self.fans[p.index];
    return ranges.fan(f, p.fanRadius(self), try f.center(m, p.contour), part.t, part.u);
}

/// A halo uses the limiting depth at its open edge, never the depth of
/// the adjoining ink. A support chord uses its projected normal width.
pub fn depthRange(self: *const Ribbon, lift: *const Lift, part: Tile) !Bounds {
    return self.depthBounds(lift, try self.checked(part), part);
}

fn depthBounds(self: *const Ribbon, lift: *const Lift, p: Patch, part: Tile) !Bounds {
    if (lift.layout != self.layout) return error.InvalidParameter;
    const span = p.clockRange(self, part.t);
    var depth = try lift.heightRange(span.from, span.end);
    if (part.band != .ink) {
        var lateral = if (part.band == .negative_halo) part.u.neg() else part.u;
        if (p.chord(self)) |d| lateral = lateral.mul(d.scale(self.layout.measures[p.path].curve(p.index), part.t).value);
        depth = depth.sub(lateral.divPositive(Bounds.point(p.width(self).outer)));
    }
    if (!depth.finite()) return error.ResolutionLimit;
    return depth;
}

pub fn bounds(self: *const Ribbon, lift: *const Lift, part: Tile) !Enclosure {
    const p = try self.checked(part);
    const depth = try self.depthBounds(lift, p, part);
    const map = try self.project(p, part);
    return .{ .xy = map.xy, .depth = depth, .jacobian = map.jacobian };
}

test {
    _ = @import("ribbon/test.zig");
    _ = @import("ribbon/branches_test.zig");
    _ = @import("ribbon/range_test.zig");
}
