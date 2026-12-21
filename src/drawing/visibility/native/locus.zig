//! Map each analytic restriction of a material field to its oriented
//! carrier. A shared sign needs the same carrier over the entire trim.
const std = @import("std");
const g = @import("../../geometry.zig");
const Cell = @import("Cell.zig");
const Chart = @import("Chart.zig");
const Domain = @import("Domain.zig");
const Q = @import("../../algebra.zig").Rational;
const Surd = @import("../../algebra.zig").Surd;
const Vec = @import("../../path/equation.zig").Vector(Q);
const Allocator = std.mem.Allocator;
const carrier = @import("carrier.zig");
const Line = carrier.Line;
const Equation = carrier.Equation;

fn straight(curve: @import("../../path/Path.zig").Curve) ?[2]g.Point {
    switch (curve) {
        .line => |l| return l,
        .cubic => |c| {
            const end = for ([_]g.Point{ c.p3, c.p2, c.p1 }) |p| {
                if (!p.eql(c.p0)) break p;
            } else return null;
            for ([_]g.Point{ c.p1, c.p2, c.p3 }) |p| {
                if (g.crossSign(c.p0, end, c.p0, p) != .eq) return null;
            }
            return .{ c.p0, end };
        },
        else => return null,
    }
}

const Ribbon = @import("../../pen/Ribbon.zig");
const B = @import("../../algebra.zig").Bounds;
const DD = @import("../../algebra.zig").DoubleDouble;
const wideSum = @import("../../predicates.zig").wideSum;

/// Reject rounding of the length, including underflow. The three
/// products of binary64 inputs are exact in the wide expansion.
fn exactLength(v: g.Point) ?f64 {
    const h = v.norm();
    if (!std.math.isFinite(h)) return null;
    const diff = wideSum(&.{ @as(f128, v.x) * v.x, @as(f128, v.y) * v.y, -@as(f128, h) * h });
    return if (diff == 0) h else null;
}

const Relation = enum {
    distinct,
    same,
    reversed,
    unknown,

    fn oriented(flip: bool) Relation {
        return if (flip) .reversed else .same;
    }
};

/// Unnormalized source data. Direction, center and radius enclosures
/// can disprove equality before any multiprecision operand is created.
const Source = union(enum) {
    radial: struct {
        origin: g.Point,
        axis: g.Point,
        offset: f64,
        negative: bool,
        inward: bool,
        chord: ?*const Ribbon.Chord = null,
        u: f64 = 0,

        fn range(self: @This()) B {
            const d = Chart.Vec.point(self.axis).norm().add(.point(self.offset));
            return if (self.negative) d.neg() else d;
        }

        fn distance(self: @This()) ?DD {
            const h = exactLength(self.axis) orelse return null;
            const s = DD.sum(h, self.offset);
            if (!std.math.isFinite(s.hi) or s.hi == 0 or (s.hi < 0) != self.negative) return null;
            return if (self.negative) .{ .hi = -s.hi, .lo = -s.lo } else s;
        }
    },
    rail: struct { points: [2]g.Point, chord: ?*const Ribbon.Chord, u: f64, left: bool },
    facet: struct { origin: g.Point, fan: *const Ribbon.Fan, u: f64, radius: f64 },
    section: *const Chart.Plane,

    fn init(cell: *const Cell, i: u32) ?Source {
        const l = &cell.levels.items[i];
        const v = &cell.views.items[l.view];
        const r = cell.ctx.ribbon;
        const patch = r.patches[v.chart.patch];
        if (patch.kind != .body) {
            const f = &r.fans[patch.index];
            const p = v.gates()[0].?.origin;
            if (f.sweep == 0) return .{ .facet = .{ .origin = p, .fan = f, .u = l.limit, .radius = patch.fanRadius(r) } };
            if (l.limit <= 0) return null;
            return .{ .radial = .{ .origin = p, .axis = .{ .x = l.limit, .y = 0 }, .offset = 0, .negative = false, .inward = false } };
        }
        const c = cell.ctx.curve(v.chart.patch);
        const chord = patch.chord(r);
        if (c == .arc and c.arc.radius() != null) {
            const z = c.arc;
            const ccw = z.circleCCW();
            return .{ .radial = .{
                .origin = z.center,
                .axis = if (z.circle_radius > 0) .{ .x = z.circle_radius, .y = 0 } else z.u,
                .offset = if (chord != null) 0 else if (ccw) -l.limit else l.limit,
                .negative = chord == null and v.chart.reversed,
                .inward = ccw != v.chart.reversed,
                .chord = chord,
                .u = l.limit,
            } };
        }
        const line = straight(c) orelse return null;
        // Collinear higher-degree curves can reverse. The derivative
        // cone selects the oriented sheet on this parameter window.
        const dir = Chart.Vec.point(line[1]).sub(.point(line[0]));
        const side = dir.cross(v.lateral.gradient);
        if (side.contains(0)) return null;
        return .{ .rail = .{ .points = line, .chord = chord, .u = l.limit, .left = side.low > 0 } };
    }

    fn direction(self: Source) [2]g.Point {
        return switch (self) {
            .rail => |v| v.points,
            .section => |p| .{ .zero, .{ .x = p.normal.y, .y = -p.normal.x } },
            .facet => |v| .{ v.fan.from, v.fan.to },
            .radial => unreachable,
        };
    }

    const Offset = struct { origin: g.Point, u: f64, left: bool };

    fn offset(self: Source) ?Offset {
        return switch (self) {
            .rail => |v| if (v.chord == null) .{ .origin = v.points[0], .u = v.u, .left = v.left } else null,
            .section => |p| .{ .origin = p.origin, .u = 0, .left = true },
            else => null,
        };
    }

    /// Filter the defining metric equality, not the distance between
    /// rounded endpoints. An inconclusive expansion uses Equation.
    fn compare(x: Source, y: Source) Relation {
        if (x == .radial or y == .radial) {
            if (x != .radial or y != .radial) return .distinct;
            const a = x.radial;
            const b = y.radial;
            if (a.chord == null and b.chord == null and !a.origin.eql(b.origin)) return .distinct;
            if (Chart.intersect(a.range(), b.range()) == null) return .distinct;
            if (a.chord != null or b.chord != null) return .unknown;
            const p = a.distance() orelse return .unknown;
            const q = b.distance() orelse return .unknown;
            return if (p.hi == q.hi and p.lo == q.lo) .oriented(a.inward != b.inward) else .distinct;
        }
        const a = x.direction();
        const b = y.direction();
        if (g.crossSign(a[0], a[1], b[0], b[1]) != .eq) return .distinct;
        const p = x.offset() orelse return .unknown;
        const q = y.offset() orelse return .unknown;
        const reverse = if (a[1].x != a[0].x) (a[1].x < a[0].x) != (b[1].x < b[0].x) else (a[1].y < a[0].y) != (b[1].y < b[0].y);
        const flip = (p.left != q.left) != reverse;
        const r = if (p.left) p.u else -p.u;
        const s = if (q.left != reverse) q.u else -q.u;
        const d = Chart.Vec.point(a[1]).sub(.point(a[0]));
        const c = d.cross(Chart.Vec.point(q.origin).sub(.point(p.origin)));
        const interval = c.sub(B.point(r).sub(.point(s)).mul(d.norm()));
        if (interval.finite() and !interval.contains(0)) return .distinct;
        const dx = DD.difference(a[1].x, a[0].x);
        const dy = DD.difference(a[1].y, a[0].y);
        if (dx.lo != 0 or dy.lo != 0) return .unknown;
        const h = exactLength(.{ .x = dx.hi, .y = dy.hi }) orelse return .unknown;
        const gap = wideSum(&.{
            @as(f128, dx.hi) * q.origin.y,  -@as(f128, dy.hi) * q.origin.x,
            -@as(f128, dx.hi) * p.origin.y, @as(f128, dy.hi) * p.origin.x,
            -@as(f128, r) * h,              @as(f128, s) * h,
        });
        return if (gap == 0) .oriented(flip) else .distinct;
    }

    fn orientation(x: Source, y: Source, backing: Allocator) !?bool {
        switch (x.compare(y)) {
            .distinct => return null,
            .same => return false,
            .reversed => return true,
            .unknown => return x.compareExact(y, backing),
        }
    }

    noinline fn compareExact(x: Source, y: Source, backing: Allocator) !?bool {
        var scratch = std.heap.ArenaAllocator.init(backing);
        defer scratch.deinit();
        const a = scratch.allocator();
        const l = try x.exact(a) orelse return null;
        const r = try y.exact(a) orelse return null;
        return l.orientation(r);
    }

    fn exact(self: Source, a: Allocator) !?Equation {
        switch (self) {
            .radial => |v| {
                const p = try Vec.from(a, v.origin);
                const b = try Vec.from(a, v.axis);
                const sq = try b.dot(b);
                const d = try Q.from(a, v.offset);
                if (d.negative()) {
                    const d2 = try d.square();
                    if (d2.equal(sq) or (try sq.less(d2)) != v.negative) return null;
                } else if (v.negative) return null;
                const radius = try Surd.offset(d, try Q.fromInt(a, 1), sq);
                return .{ .radial = .{
                    .center = if (v.chord) |ch| try p.add(try ch.exact(a, v.u)) else p,
                    .radius = if (v.negative) try radius.neg() else radius,
                    .inward = v.inward,
                } };
            },
            .facet => |v| {
                const origin = try Vec.from(a, v.fan.offset);
                const b = try (try Vec.from(a, v.fan.from)).sub(origin);
                const e = try (try Vec.from(a, v.fan.to)).sub(origin);
                const det = try b.cross(e);
                if (det.zero()) return null;
                const edge = if (det.negative()) try b.sub(e) else try e.sub(b);
                var form = try Line.atOrigin(edge.y, edge.x.neg(), v.origin);
                const t = try (try Q.from(a, v.u)).div(try Q.from(a, v.radius));
                form.c = try form.c.sub(.rational(try (if (det.negative()) det.neg() else det).mul(t)));
                return .{ .line = form };
            },
            .section => |p| return .{ .line = try Line.atOrigin(try Q.from(a, p.normal.x), try Q.from(a, p.normal.y), p.origin) },
            .rail => |v| {
                const line = v.points;
                const origin = try Vec.from(a, line[0]);
                const t = try (try Vec.from(a, line[1])).sub(origin);
                const n = if (v.left) Vec{ .x = t.y.neg(), .y = t.x } else Vec{ .x = t.y, .y = t.x.neg() };
                const u = try Q.from(a, v.u);
                const p = if (v.chord) |ch| try origin.add(try ch.exact(a, v.u)) else origin;
                const h = (try n.dot(p)).neg();
                const c = if (v.chord != null) Surd.rational(h) else try Surd.offset(h, u.neg(), try n.dot(n));
                return .{ .line = .{ .n = n, .c = c } };
            },
        }
    }
};

pub fn level(a: Allocator, cell: *const Cell, i: u32) !?Equation {
    const source = Source.init(cell, i) orelse return null;
    return source.exact(a);
}

pub fn affine(a: Allocator, cell: *const Cell, i: u32) !?Line {
    const s = Source.init(cell, i) orelse return null;
    if (s == .radial or !try coherent(cell, i, s)) return null;
    const eq = try s.exact(a) orelse return null;
    return eq.line;
}

/// A piecewise field represents one oriented carrier only if every
/// signed restriction is the same. Its physical trims stay on the
/// original terms, independently of the choice of representative.
fn coherent(cell: *const Cell, id: u32, first: Source) !bool {
    const rows = cell.levels.items;
    var i = rows[id].domain.next;
    while (i != Domain.end) : (i = rows[i].domain.next) {
        try cell.ctx.debit(1);
        const other = Source.init(cell, i) orelse return false;
        const flip = try first.orientation(other, cell.a) orelse return false;
        if (flip != rows[i].domain.reversed) return false;
    }
    return true;
}

/// A patch and a signed level identify an immutable equation for
/// the lifetime of the borrowed ribbon. A sheet fixes its orientation.
/// Reuse only the last proved pair, never a cell-local cut or trim.
const Key = struct {
    patch: u32,
    limit: f64,
    side: bool,

    fn of(cell: *const Cell, id: u32, source: Source) Key {
        const l = &cell.levels.items[id];
        const v = &cell.views.items[l.view];
        return .{ .patch = v.chart.patch, .limit = l.limit, .side = if (source == .rail) source.rail.left else v.chart.reversed };
    }
};

pub const Match = struct {
    x: Key,
    y: Key,
    flip: bool,

    fn applies(m: Match, x: Key, y: Key) bool {
        return (std.meta.eql(m.x, x) and std.meta.eql(m.y, y)) or (std.meta.eql(m.x, y) and std.meta.eql(m.y, x));
    }
};

pub fn shared(cell: *Cell, id: u32, f: Chart.Field) !?Cell.Literal {
    if (cell.cuts.items.len == 0) return null;
    const rows = cell.levels.items;
    const x = &rows[id];
    try cell.ctx.debit(cell.cuts.items.len);
    var source: ?Source = null;
    var checked = false;
    for (cell.cuts.items, 0..) |*cut, i| {
        if (cut.support != .lateral and cut.support != .section) continue;
        if (cut.support == .lateral and rows[cut.support.lateral].view == x.view) continue;
        if (!f.gradient.cross(cut.enclosure.gradient).contains(0)) continue;
        const ref: Cell.Literal = @intCast(i + 2);
        if (source == null) {
            source = Source.init(cell, id);
            if (source == null) {
                if (cut.support != .lateral) continue;
                const j = cut.support.lateral;
                const replace = !rows[j].domain.covers(x.domain);
                if (replace and !x.domain.covers(rows[j].domain)) continue;
                const flip = try @import("correspondence.zig").shared(cell, id, j, null) orelse continue;
                if (!replace) return if (flip) -ref else ref;
                // No term has consumed the sign yet. Move the equation
                // with the larger domain into its existing slot, keeping
                // all previous uses oriented to the new representative.
                cut.support = .{ .lateral = id };
                cut.enclosure = f;
                if (flip) {
                    try cell.ctx.debit(id);
                    for (rows[0..id]) |*row| {
                        if (@abs(row.literal) == ref) row.literal = -row.literal;
                    }
                }
                return ref;
            }
        }
        const other = if (cut.support == .section) Source{ .section = cut.support.section } else Source.init(cell, cut.support.lateral) orelse continue;
        if (other == .radial) {
            const j = cut.support.lateral;
            const y = &rows[j];
            if (y.domain.next == Domain.end and cell.views.items[y.view].chart.clipped()) {
                // The representative's extension outside a trim need not
                // agree. Its actual domain must contain every use.
                if (!y.domain.covers(x.domain)) continue;
            }
        }
        const pair = cut.support == .lateral and x.domain.next == Domain.end and !cut.divided(cell);
        if (pair) if (cell.match) |m| {
            if (m.applies(Key.of(cell, id, source.?), Key.of(cell, cut.support.lateral, other))) return if (m.flip) -ref else ref;
        };
        const flip = try source.?.orientation(other, cell.a) orelse continue;
        if (!checked and !try coherent(cell, id, source.?)) return null;
        checked = true;
        if (cut.support == .lateral and !try coherent(cell, cut.support.lateral, other)) continue;
        if (pair) cell.match = .{ .x = Key.of(cell, id, source.?), .y = Key.of(cell, cut.support.lateral, other), .flip = flip };
        return if (flip) -ref else ref;
    }
    return null;
}

fn checkFilter(x: Source, y: Source) !void {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const l = (try x.exact(a)).?;
    const r = (try y.exact(a)).?;
    const expected = try l.orientation(r);
    try std.testing.expectEqual(expected, try x.orientation(y, std.testing.allocator));
    try std.testing.expectEqual(expected, try y.orientation(x, std.testing.allocator));
}

test "metric filters agree with exact oriented equations under reversal, scaling and cancellation" {
    const directions = [_]g.Point{ .{ .x = 3, .y = 4 }, .{ .x = 5, .y = -2 }, .{ .x = 0, .y = 1 } };
    for (directions) |d| {
        for ([_]f64{ 0x1p-500, 1, 0x1p500 }) |k| {
            const v = d.scale(k);
            const n = g.Point{ .x = -v.y, .y = v.x };
            const h = v.norm();
            const x = Source{ .rail = .{ .points = .{ .zero, v }, .chord = null, .u = h, .left = true } };
            const u = Source{ .radial = .{ .origin = v, .axis = v, .offset = h, .negative = false, .inward = true } };
            for ([_]f64{ 0, std.math.nextAfter(f64, h, 0) - h, std.math.nextAfter(f64, h, std.math.inf(f64)) - h }) |shift| {
                for ([_]bool{ false, true }) |side| {
                    const y = Source{ .rail = .{ .points = .{ n, n.sub(v) }, .chord = null, .u = shift, .left = side } };
                    const w = Source{ .radial = .{ .origin = v, .axis = n.scale(2), .offset = shift, .negative = false, .inward = side } };
                    try checkFilter(x, y);
                    try checkFilter(u, w);
                }
            }
        }
    }
}
