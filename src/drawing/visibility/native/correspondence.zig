//! Two regular material charts can use different clocks on one
//! supporting curve. Compare polynomial identities in the source
//! parameters before using the local certificates of injectivity.
const std = @import("std");
const g = @import("../../geometry.zig");
const B = @import("../../algebra.zig").Bounds;
const cubic = @import("../../path/cubic/eliminate.zig");
const Cell = @import("Cell.zig");
const Chart = @import("Chart.zig");
const Domain = @import("Domain.zig");
const Level = @import("Level.zig");
const pullback = @import("pullback.zig");

/// One sparse slot per participating patch, valid for this solver's
/// borrowed ribbon. A relation can live at either endpoint. This
/// keeps a long primitive matched to its individual restrictions
/// without a quadratic table. Windows are always checked afresh.
pub const Cache = std.AutoHashMapUnmanaged(u32, struct {
    other: u32,
    translations: [2]f64,
    map: ?Map,
});

const Map = struct {
    start: B,
    slope: B,

    fn at(m: Map, t: f64) B {
        return m.start.add(m.slope.mul(.point(t)));
    }

    /// Both intervals have a certified nonsingular normal equation
    /// throughout this cell. An actual common parameter joins them
    /// into a single monotone interval. Use inner endpoint bounds:
    /// overlapping outer enclosures alone are insufficient.
    fn overlaps(m: Map, x: B, y: B) bool {
        const lo = m.at(if (m.slope.low > 0) x.low else x.high);
        const hi = m.at(if (m.slope.low > 0) x.high else x.low);
        return lo.high <= y.high and hi.low >= y.low;
    }
};

noinline fn change(cell: *Cell, first: u32, second: u32, translations: [2]f64) !?Map {
    const r = cell.ctx.ribbon;
    var scratch = std.heap.ArenaAllocator.init(cell.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    const x = try pullback.coefficients(a, cell.ctx.curve(first).cubic, r.patches[first].chord(r), translations[0]);
    const y = try pullback.coefficients(a, cell.ctx.curve(second).cubic, r.patches[second].chord(r), translations[1]);
    const relation = try cubic.correspondence(x, y) orelse return null;
    const slope = B.rational(relation.slope);
    const start = B.rational(relation.start);
    if (!slope.finite() or slope.contains(0) or !start.finite()) return null;
    return .{ .start = start, .slope = slope };
}

fn transport(cell: *Cell, x: *const Chart.View, y: *const Chart.View, u: f64, v: f64) !?bool {
    const l = x.chart.patch;
    const h = y.chart.patch;
    // Two windows of one native primitive already use the same clock.
    // Disjoint windows may refer to different visits to a double point.
    if (l == h) return if (u == v and Chart.intersect(x.chart.t, y.chart.t) != null) false else null;
    const first = @min(l, h);
    const second = @max(l, h);
    const translations: [2]f64 = if (first == l) .{ u, v } else .{ v, u };
    const cache = &cell.correspondence;
    const m = find: {
        const f = cache.get(first);
        const s = cache.get(second);
        if (f != null and f.?.other == second and std.meta.eql(f.?.translations, translations)) break :find f.?.map orelse return null;
        if (s != null and s.?.other == first and std.meta.eql(s.?.translations, translations)) break :find s.?.map orelse return null;
        const a = cell.ctx.curve(first);
        const b = cell.ctx.curve(second);
        if (a != .cubic or b != .cubic) return null;
        // Under t -> k*t + h the leading coefficient scales by k³.
        // A certified nonzero determinant rejects distinct supports.
        const det = leading(a.cubic).cross(leading(b.cubic));
        if (det.finite() and !det.contains(0)) return null;
        const map = try change(cell, first, second, translations);
        const slot = if (f != null and s == null) second else first;
        try cache.put(cell.a, slot, .{ .other = if (slot == first) second else first, .translations = translations, .map = map });
        break :find map orelse return null;
    };
    const shared_window = if (first == l) m.overlaps(x.chart.t, y.chart.t) else m.overlaps(y.chart.t, x.chart.t);
    return if (shared_window) m.slope.high < 0 else null;
}

fn leading(c: g.Cubic) Chart.Vec {
    return Chart.Vec.point(c.p3).sub(.point(c.p0)).add(Chart.Vec.point(c.p1).sub(.point(c.p2)).scale(.point(3)));
}

pub fn orientation(cell: *Cell, p: *const Level, q: *const Level) !?bool {
    const x = &cell.views.items[p.view];
    const y = &cell.views.items[q.view];
    if (x.motion() == null or y.motion() == null) return null;
    const r = cell.ctx.ribbon;
    const a = r.patches[x.chart.patch].chord(r);
    const b = r.patches[y.chart.patch].chord(r);
    // The polynomial part absorbs all constant translations.
    // A residual normal offset changes sign with the parameter.
    const m = if (a == null) p.limit else 0;
    const n = if (b == null) q.limit else 0;
    if (@abs(m) != @abs(n)) return null;
    const reversed = try transport(cell, x, y, if (a != null) p.limit else 0, if (b != null) q.limit else 0) orelse return null;
    if (m != (if (reversed) -n else n)) return null;
    if (a == null and b == null) return reversed;
    // If rulings differ, a common monotone projection identifies one
    // graph throughout the joined windows. Its transverse derivatives
    // give the relative signs of the two local defining functions.
    for (0..2) |axis| {
        const i = x.lateral.component(axis);
        const j = y.lateral.component(axis);
        if (!i.contains(0) and !j.contains(0)) return (i.low > 0) != (j.low > 0);
    }
    return null;
}

/// For a glued support check every pair that can coexist on an open
/// sector. The caller checks domain containment for a global alias.
/// A comparison on an edge requires both fields on the entire interval.
pub fn shared(cell: *Cell, x: u32, y: u32, edge: ?Chart.Vec) !?bool {
    const rows = cell.levels.items;
    if (edge) |box| {
        for (rows[x].domain.guards ++ rows[y].domain.guards) |lit| {
            if (lit != 1 and Domain.clip(cell, &.{-lit}, box) != null) return null;
        }
    }
    var result: ?bool = null;
    var i = x;
    while (i != Domain.end) : (i = rows[i].domain.next) {
        const p = &rows[i];
        if (edge) |box| if (Domain.clip(cell, p.sections(), box) == null) continue;
        var j = y;
        while (j != Domain.end) : (j = rows[j].domain.next) {
            try cell.ctx.debit(1);
            const q = &rows[j];
            if (Domain.disjoint(p.sections(), q.sections())) continue;
            if (edge) |box| if (Domain.clip(cell, q.sections(), box) == null) continue;
            const sign = try orientation(cell, p, q) orelse return null;
            const flip = (p.domain.reversed != q.domain.reversed) != sign;
            if (result != null and result.? != flip) return null;
            result = flip;
        }
    }
    return result;
}
