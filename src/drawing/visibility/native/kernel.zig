//! The star-shapedness test of Varadhan et al., CAGD 2007 §5.
//! The guard may be outside the box. For an oriented zero set every
//! ray from it must leave the positive side at every contact. Hence
//! a monotone Boolean combination has the same property. No internal
//! oval or branch point is possible, even at nonsmooth intersections.
const std = @import("std");
const Cell = @import("Cell.zig");
const Chart = @import("Chart.zig");
const g = @import("../../geometry.zig");
const Q = @import("../../algebra.zig").Rational;
const implicit = @import("implicit.zig");
const Line = @import("carrier.zig").Line;
const Surd = @import("../../algebra.zig").Surd;
const Exit = @import("Boundary.zig").Exit;
const Allocator = std.mem.Allocator;

/// Compare homogeneous bounds without constructing a rational quotient.
/// A positive denominator preserves the strictness of the inequality.
const Bound = struct {
    num: Surd,
    den: Q,

    fn less(x: Bound, y: Bound) !bool {
        if (x.den.equal(y.den)) return try x.num.order(y.num) == .lt;
        const a = try x.num.mul(.rational(y.den));
        const b = try y.num.mul(.rational(x.den));
        return try a.order(b) == .lt;
    }
};

/// Open interval of permissible y coordinates after eliminating x.
const Slice = struct {
    low: ?Bound = null,
    high: ?Bound = null,

    fn restrict(s: *Slice, y: Q, rhs: Surd) !bool {
        if (y.zero()) return try rhs.sign() == .lt;
        if (y.negative()) {
            const r = Bound{ .num = try rhs.neg(), .den = y.neg() };
            if (s.high != null and !try r.less(s.high.?)) return true;
            s.high = r;
        } else {
            const r = Bound{ .num = rhs, .den = y };
            if (s.low != null and !try s.low.?.less(r)) return true;
            s.low = r;
        }
        return s.low == null or s.high == null or try s.low.?.less(s.high.?);
    }
};

/// Fourier–Motzkin elimination for x a + y b + c > 0. Stream the
/// lower/upper pairs, retaining just the two extreme bounds.
fn feasible(ctx: *Chart.Context, constraints: []const Line) !bool {
    var slice = Slice{};
    for (constraints) |p| {
        if (p.n.x.zero()) {
            if (!try slice.restrict(p.n.y, try p.c.neg())) return false;
        } else if (!p.n.x.negative()) {
            try ctx.debit(constraints.len);
            for (constraints) |n| {
                if (!n.n.x.negative()) continue;
                const line = try p.eliminate(n);
                if (!try slice.restrict(line.den, line.num)) return false;
            }
        }
    }
    return true;
}

/// Implication over an open cell is infeasibility of its negation.
/// The strict interior determines the closures of positive-area
/// pieces, including when the separating lines round to one point.
pub noinline fn implies(cell: *const Cell, side: Cell.Literal, lit: Cell.Literal) !bool {
    const p = cell.projection;
    if (p.x.low >= p.x.high or p.y.low >= p.y.high) return true;
    const claims = [_]Cell.Literal{ side, -lit };
    // A strict witness at a vertex extends into the open box by
    // continuity. Absence of such a witness proves nothing: the
    // intersection may be a strip with no box vertex.
    for ([_]f64{ p.x.low, p.x.high }) |x| {
        for ([_]f64{ p.y.low, p.y.high }) |y| {
            for (claims) |id| {
                const plane = cell.cuts.items[@abs(id) - 2].support.section;
                const order = g.projectionOrder(.{ .x = x, .y = y }, plane.origin, plane.normal);
                if (order != @as(std.math.Order, if (id > 0) .gt else .lt)) break;
            } else return false;
        }
    }
    var scratch = std.heap.ArenaAllocator.init(cell.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    const zero = try Q.fromInt(a, 0);
    const one = try Q.fromInt(a, 1);
    var rows = [_]Line{
        .raw(one, zero, try Q.from(a, -p.x.low)),
        .raw(one.neg(), zero, try Q.from(a, p.x.high)),
        .raw(zero, one, try Q.from(a, -p.y.low)),
        .raw(zero, one.neg(), try Q.from(a, p.y.high)),
        undefined,
        undefined,
    };
    for (claims, rows[4..]) |id, *row| {
        const plane = cell.cuts.items[@abs(id) - 2].support.section;
        const n = if (id > 0) plane.normal else plane.normal.scale(-1);
        row.* = try Line.atOrigin(try Q.from(a, n.x), try Q.from(a, n.y), plane.origin);
    }
    return !try feasible(cell.ctx, &rows);
}

const Axis = struct {
    id: usize,
    initial: u64,
    increasing: ?bool = null,

    fn observe(self: *Axis, off: u64, on: u64) !void {
        if (off == on) return;
        const rising = on & ~off != 0;
        if ((rising and off & ~on != 0) or (self.increasing orelse rising) != rising) return error.Refine;
        self.increasing = rising;
    }
};

/// A single interface may change the labels of several paths at
/// once. All nonconstant path truth tables must be the same up to
/// complementation. Test unateness on sign cofactors, without making
/// any independence assumption about the underlying equations.
fn polarity(a: Allocator, cell: *Cell, axes: []Axis, owners: []const u32) !void {
    const cuts = cell.cuts.items;
    defer for (axes) |v| {
        cuts[v.id].positive = v.initial;
    };
    const high = axes.len -| Cell.patterns.len;
    if (high >= @bitSizeOf(usize)) return error.Refine;
    const words = @as(usize, 1) << @intCast(high);
    // A clip has two consumers of the same arrangement. Until a
    // positive-area survivor is known, physical ink coverage is also
    // an observable label. A constant knockout alone cannot certify it.
    var labels = owners.len;
    if (cell.stencil) |s| for (owners) |path| {
        labels += @intFromBool(!s.witnessed(path));
    };
    const cost = words *| (axes.len +| labels *| cell.inks +| cell.terms.items.len +| cell.rules.items.len);
    if (cost > cell.ctx.remaining) return error.Refine;
    try cell.ctx.debit(words * (axes.len + labels * cell.inks));
    const table = try a.alloc(u64, words * labels);
    for (0..words) |j| {
        for (axes, 0..) |v, i| cuts[v.id].positive = if (i < Cell.patterns.len) Cell.patterns[i] else 0 -% ((j >> @intCast(i - Cell.patterns.len)) & 1);
        try cell.label();
        var k: usize = 0;
        for (owners) |path| {
            const ink = cell.coverage(path);
            if (cell.stencil) |*s| {
                table[k * words + j] = s.removed(cell, path, ink, false);
                k += 1;
                if (s.witnessed(path)) continue;
            }
            table[k * words + j] = ink;
            k += 1;
        }
    }
    var reference: ?[]const u64 = null;
    for (0..labels) |k| {
        const t = table[k * words ..][0..words];
        if (t[0] & 1 != 0) for (t) |*bits| {
            bits.* = ~bits.*;
        };
        if (std.mem.allEqual(u64, t, 0)) continue;
        if (reference) |r| if (!std.mem.eql(u64, r, t)) return error.Refine;
        reference = t;
    }
    const bits = reference orelse return;
    for (axes, 0..) |*axis, i| {
        if (i < Cell.patterns.len) {
            const mask = ~Cell.patterns[i];
            const stride: u6 = @intCast(@as(usize, 1) << @intCast(i));
            for (bits) |word| try axis.observe(word & mask, (word >> stride) & mask);
        } else {
            const step = @as(usize, 1) << @intCast(i - Cell.patterns.len);
            for (bits, 0..) |word, j| if (j & step == 0) try axis.observe(word, bits[j + step]);
        }
    }
}

/// For a gradient rectangle check all its extreme normals. Maximizing
/// their support function over the box encloses every possible point
/// of tangency. For a linear field the tangent is known exactly.
fn halfspaces(a: Allocator, cell: *Cell, box: g.BBox, axes: []const Axis, reverse: bool) ![]const Line {
    var rows: std.ArrayList(Line) = .empty;
    for (axes) |v| {
        const positive = (v.increasing orelse continue) != reverse;
        const cut = &cell.cuts.items[v.id];
        const grad = cut.enclosure.gradient;
        if (!grad.x.finite() or !grad.y.finite()) return error.Refine;
        if (try implicit.equation(a, cell, cut.support)) |f| {
            const sign = if (!grad.x.contains(0)) f.n.x.negative() == (grad.x.low < 0) else f.n.y.negative() == (grad.y.low < 0);
            try rows.append(a, if (sign == positive) f else try f.neg());
            continue;
        }
        const s: f64 = if (positive) 1 else -1;
        for ([_]f64{ grad.x.low, grad.x.high }) |dx| {
            for ([_]f64{ grad.y.low, grad.y.high }) |dy| {
                const p = g.Point{ .x = if (s * dx < 0) box.min.x else box.max.x, .y = if (s * dy < 0) box.min.y else box.max.y };
                try rows.append(a, try Line.atOrigin(try Q.from(a, s * dx), try Q.from(a, s * dy), p));
            }
        }
    }
    return rows.items;
}

/// Orient the graph variables once for the entire box. Exits that
/// cannot be individually ordered must all move the oriented Boolean
/// function in the same direction. The order within them is immaterial.
pub noinline fn prove(a: Allocator, cell: *Cell, box: g.BBox, exits: []const Exit, owners: []const u32) !void {
    const axes = try a.alloc(Axis, exits.len / 2);
    const cuts = cell.cuts.items;
    var n: usize = 0;
    for (exits, 0..) |e, i| {
        const cut = &cuts[e.cut];
        if (cut.last == i) continue;
        axes[n] = .{ .id = e.cut, .initial = cut.positive };
        n += 1;
    }
    try polarity(a, cell, axes, owners);
    for ([_]bool{ false, true }) |reverse| {
        if (try feasible(cell.ctx, try halfspaces(a, cell, box, axes, reverse))) break;
    } else return error.Refine;
    var direction: ?bool = null;
    for (exits, 0..) |e, i| {
        if (!e.grouped) direction = null;
        if (e.simultaneous) continue;
        const cut = &cuts[e.cut];
        if (!e.grouped and (i + 1 == exits.len or !exits[i + 1].grouped or exits[i + 1].simultaneous)) continue;
        try cell.ctx.debit(axes.len);
        for (axes) |axis| {
            if (axis.id != e.cut) continue;
            const positive = (axis.initial == 0) != (cut.last == i);
            const growing = (axis.increasing orelse break) == positive;
            if ((direction orelse growing) != growing) return error.Refine;
            direction = growing;
            break;
        }
    }
}
