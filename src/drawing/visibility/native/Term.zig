//! One authorized material contribution. Its own gates and painter
//! order survive even if an adjoining term shares a comparison field.
const Visibility = @import("../../Visibility.zig");
const std = @import("std");
const B = @import("../../algebra.zig").Bounds;
const DD = @import("../../algebra.zig").DoubleDouble;
const Level = @import("Level.zig");
const Guards = @import("Domain.zig").Guards;
const Ribbon = @import("../../pen/Ribbon.zig");
const Chart = @import("Chart.zig");
const Joint = @import("Joint.zig");
const Cell = @import("Cell.zig");
const Literal = Cell.Literal;
const Field = Chart.Field;
const Term = @This();

source: Visibility.Source,
view: u32,
gates: [4]Literal,
outer: f64,
visible: u64 = 0,
domain: @import("Domain.zig") = .{},
/// Intrusive list of comparison cuts, owned by the first term.
head: Literal = 1,

pub fn law(t: Term) Joint.Depth {
    return .{ .band = t.source.band, .outer = t.outer };
}

pub fn difference(t: Term, lateral: Field, height: Field, under: Field) Field {
    const delta = height.sub(under);
    return t.law().difference(delta, lateral, delta.value);
}

pub fn sections(t: *const Term) *const Guards {
    return t.gates[0..2];
}

fn trims(cell: *Cell, v: *const Chart.View) !?Guards {
    var guards: Guards = @splat(1);
    for (v.gates(), 0..) |*gate, i| if (gate.*) |*plane| {
        guards[i] = try cell.add(.{ .section = plane }, plane.field(cell.projection));
        if (guards[i] == -1) return null;
    };
    return guards;
}

/// All bands on the chart are restrictions of one transverse
/// coordinate. The two rays of a fan already impose u >= 0.
fn limits(t: *const Term, cell: *Cell, u: B) ![2]Literal {
    const v = &cell.views.items[t.view];
    var ends: [2]Literal = @splat(1);
    if (v.chart.uncertain) {
        const whole = v.lateral.value.low > u.low and v.lateral.value.high < u.high;
        ends[0] = switch (if (whole) v.chart.coverage else .unknown) {
            .full => 1,
            .minimum, .maximum => try cell.add(.{ .fold = t.view }, try v.domain.fold.field(cell.ctx, cell.projection)),
            .unknown => try cell.add(.uncertain, .{ .value = B.point(0), .gradient = .point(.zero) }),
        };
    } else {
        const patch = cell.ctx.ribbon.patches[v.chart.patch];
        if (t.source.band != .negative_halo and (patch.kind == .body or u.low != 0))
            ends[0] = try Level.enter(cell, t.view, u.low, t.sections().*);
        if (t.source.band != .positive_halo)
            ends[1] = -try Level.enter(cell, t.view, u.high, t.sections().*);
    }
    return ends;
}

/// Ink and its optional knockout target share one trim and one
/// material identity. Only the two outer limits belong to the clip.
/// A halo is created lazily, after the policy has authorized a pair.
pub fn project(cell: *Cell, view: usize, tile: Ribbon.Tile, prior: ?Guards) !?Term {
    const v = &cell.views.items[view];
    const r = cell.ctx.ribbon;
    const patch = r.patches[v.chart.patch];
    const w = patch.width(r);
    const clip = tile.band == .ink and cell.stencil != null;
    const extent = if (clip) w.footprint(patch.kind) else tile.u;
    if (tile.band == .ink and Chart.intersect(v.lateral.value, extent) == null) return null;
    const faces = prior orelse try trims(cell, v) orelse return null;
    var term = Term{
        .source = .{ .patch = v.chart.patch, .path = patch.path, .band = tile.band },
        .view = std.math.cast(u32, view) orelse return error.GeometryWorkLimit,
        .gates = .{ faces[0], faces[1], 1, 1 },
        .outer = w.outer,
    };
    const present = !clip or Chart.intersect(v.lateral.value, tile.u) != null;
    const inner = if (present) try term.limits(cell, tile.u) else [2]Literal{ -1, 1 };
    term.gates[2..].* = inner;
    if (clip) {
        const outer = if (w.outer == w.radius or
            (v.chart.uncertain and v.lateral.value.low > tile.u.low and v.lateral.value.high < tile.u.high))
            inner
        else
            try term.limits(cell, extent);
        if (outer[0] == -1) return null;
        try cell.stencil.?.targets.append(cell.a, .{ .limits = outer });
    } else if (inner[0] == -1) return null;
    return term;
}

/// A physical end is identified on the original contour clock.
/// A narrowed parameter window cannot create material adjacency.
fn endTime(r: *const Ribbon, v: *const Chart.View, end: usize) !?DD {
    const patch = r.patches[v.chart.patch];
    const t = if (end == 0) patch.t.low else patch.t.high;
    if (patch.kind == .body) {
        const original = v.domain.clipped.original;
        if ((if (end == 0) original.low else original.high) != t) return null;
    }
    const clock = patch.clock(r, t);
    return if (clock.lo != 0) clock else .{ .hi = (try patch.source(r, t)).time };
}

/// On the common ruling, equal source clocks give equal lift. For
/// clearance, signed u / outer must agree as well. A radial field
/// equals a signed coordinate only on its forward ray.
pub fn transition(a: *const Term, b: *const Term, cell: *const Cell, face: Literal) !?bool {
    if (a.source.path != b.source.path or (a.source.band == .ink) != (b.source.band == .ink)) return null;
    const x = &cell.views.items[a.view];
    const y = &cell.views.items[b.view];
    const r = cell.ctx.ribbon;
    if (x.chart.uncertain or y.chart.uncertain or r.patches[x.chart.patch].contour != r.patches[y.chart.patch].contour) return null;
    for (x.gates(), 0..) |px, i| {
        if (a.gates[i] != face) continue;
        for (y.gates(), 0..) |py, j| {
            if (b.gates[j] != -face) continue;
            const p = px.?;
            const q = py.?;
            const orientation = p.transition(q) orelse continue;
            if (a.source.band != .ink) {
                // On a common oblique ruling the projected width also
                // depends on the tangent line of the original curve.
                const u = r.patches[x.chart.patch];
                const v = r.patches[y.chart.patch];
                if (u.ruling != 0 or v.ruling != 0) {
                    if (u.ruling == 0 or v.ruling == 0) continue;
                    const frames = @import("../../pen/ribbon/frame.zig");
                    const m = &r.layout.measures[u.path];
                    const d = try frames.direction(m.curve(u.index), if (i == 0) u.t.low else u.t.high);
                    const e = try frames.direction(m.curve(v.index), if (j == 0) v.t.low else v.t.high);
                    if (@import("../../geometry.zig").crossSign(.zero, d, .zero, e) != .eq) continue;
                }
                if (a.outer != b.outer or (a.source.band == b.source.band) != (orientation > 0)) continue;
                if (!x.transverseOn(r, p, cell.projection) or !y.transverseOn(r, q, cell.projection)) continue;
            }
            const left = try endTime(r, x, i) orelse continue;
            const right = try endTime(r, y, j) orelse continue;
            if (left.hi == right.hi and left.lo == right.lo) return false;
        }
    }
    return null;
}
