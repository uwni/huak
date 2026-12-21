//! Trace one support on all four sides of a cell. The sign and
//! monotonicity proofs are independent of the root enclosures.
const std = @import("std");
const g = @import("../../geometry.zig");
const B = @import("../../algebra.zig").Bounds;
const Chart = @import("Chart.zig");
const Joint = @import("Joint.zig");
const Cell = @import("Cell.zig");
const Boundary = @import("Boundary.zig");
const Frontier = @import("Frontier.zig");
const Edge = @import("Edge.zig");
const Cut = @import("Cut.zig");
const Exit = Boundary.Exit;
const Trace = @This();
cell: *Cell,
id: usize,
box: g.BBox,
joint: ?Joint,
exits: *std.ArrayList(Exit),
frontier: *Frontier,

fn edge(self: *const Trace, side: u2) Edge {
    return .{ .axis = side % 2, .fixed = Exit.fixedCoordinate(self.box, side) };
}

fn material(self: *const Trace) bool {
    return switch (self.cell.cuts.items[self.id].support) {
        .lateral, .depth, .fold => true,
        else => false,
    };
}

fn bound(self: *const Trace, p: Chart.Vec) !B {
    return (try self.cell.fieldAt(self.id, p, .bound)).value;
}

fn signBound(self: *const Trace, p: Chart.Vec) !B {
    const v = try self.bound(p);
    if (!v.contains(0) or !self.material()) return v;
    const local = try self.cell.fieldAt(self.id, p, .differential);
    return Chart.intersect(local.value, v) orelse error.Refine;
}

const Root = struct { x: B, witness: ?u32 = null, deferred: bool = false };

/// The entire edge already has one simple zero. A seam may
/// restrict the feasible part of it to either closed halfspace.
/// Only proof of exclusion may remove one of those alternatives.
const Crossing = struct {
    trace: *const Trace,
    side: u2,
    line: Edge,
    span: B,
    tolerance: f64,

    fn native(self: Crossing, j: *const Joint, part: B, cached: ?Joint.Solution) !?Root {
        const c = self.trace.cell;
        const hit = cached orelse try j.enclose(c.ctx, self.line, part, self.span, self.tolerance) orelse return null;
        return .{ .x = hit.coordinate, .witness = try self.trace.frontier.remember(c.a, j, hit) };
    }

    /// A fixed-time fan has either affine lateral coordinate or
    /// radius divided by a constant. Both admit a direct section.
    fn fan(self: Crossing, index: u32, part: B, positive: bool) !?Root {
        const c = self.trace.cell;
        const level = &c.levels.items[index];
        const v = &c.views.items[level.view];
        if (v.domain != .trim or v.chart.uncertain) return error.Refine;
        try c.ctx.debit(1);
        const origin = Chart.Vec.point(v.gates()[0].?.origin);
        const x = if (v.domain.trim.radial)
            try self.line.circle(origin, B.point(level.limit), positive) orelse return null
        else
            self.line.linear(origin, .{ .value = B.point(-level.limit), .gradient = v.lateral.gradient }) orelse return error.Refine;
        return .{ .x = Chart.intersect(part, x) orelse return null };
    }

    fn piece(self: Crossing, item: Cut.Piece, positive: bool, whole: bool) !?Root {
        const c = self.trace.cell;
        const part = self.line.coordinate(item.domain);
        const p = self.line.point(B.point(std.math.lerp(part.low, part.high, 0.5)));
        const center = g.Point{ .x = p.x.low, .y = p.y.low };
        const j = switch (item.support) {
            .lateral => |level| try c.offset(level, center) orelse return self.fan(level, part, positive != item.flip),
            .depth => |pair| try c.depthJoint(pair, center),
        };
        const cached = if (whole) try self.trace.frontier.lookup(c.ctx, &j, self.side, part, self.tolerance) else null;
        return self.native(&j, part, cached);
    }

    fn root(self: Crossing, positive: bool, known: ?Joint.Solution) !Root {
        const c = self.trace.cell;
        const cut = &c.cuts.items[self.trace.id];
        if (self.trace.joint) |*j| {
            const sub = cut.enclosure.component(self.line.axis).contains(0);
            const cached = if (sub) try self.trace.frontier.lookup(c.ctx, j, self.side, self.span, self.tolerance) else known;
            // Strict monotonicity and opposite corner signs prove a
            // unique interior solution on this entire side. Carry the
            // contracted slab until comparison or drawing requires it.
            if (!sub and cached == null) {
                const hit = try j.project(c.ctx, self.line, self.span) orelse return error.Refine;
                if (try self.trace.frontier.remember(c.a, j, hit)) |id|
                    return .{ .x = hit.coordinate, .witness = id, .deferred = true };
                const solved = try j.narrow(c.ctx, self.line, hit, self.span, self.tolerance) orelse return error.Refine;
                return .{ .x = solved.coordinate };
            }
            return try self.native(j, self.span, cached) orelse error.Refine;
        }
        if (cut.divided(c)) {
            var parts = Cut.pieces(cut.support, c, self.line.point(self.span));
            var candidate = try parts.next();
            var result: ?Root = null;
            var first = true;
            while (candidate) |item| {
                candidate = try parts.next();
                const only = first and candidate == null;
                first = false;
                const hit = try self.piece(item, positive, only) orelse continue;
                // Monotonicity proved uniqueness for the continuous
                // field. Multiple feasible rows give one projected
                // enclosure but no transferable native parameters.
                result = if (result) |prev| .{ .x = prev.x.hull(hit.x) } else hit;
            }
            return result orelse error.Refine;
        }
        switch (cut.support) {
            .section => |plane| return .{ .x = self.line.section(plane.*) orelse return error.Refine },
            .lateral => |s| return try self.fan(s, self.span, positive) orelse error.Refine,
            .depth, .fold, .uncertain => return error.Refine,
        }
    }
};

fn exit(self: *const Trace, side: u2, span: B, rate: B, tolerance: f64, known: ?Joint.Solution) !void {
    const cross = Crossing{ .trace = self, .side = side, .line = self.edge(side), .span = span, .tolerance = tolerance };
    const hit = try cross.root(rate.low > 0, known);
    if (!hit.x.finite()) return error.Refine;
    const deferred = !Edge.resolved(hit.x, span, tolerance);
    if (deferred and !hit.deferred) return error.Refine;
    const c = self.cell;
    const stats = &c.ctx.stats;
    switch (c.cuts.items[self.id].support) {
        .section => stats.section_exits += 1,
        .lateral => {
            if (c.cuts.items[self.id].divided(c)) stats.seam_exits += 1 else stats.lateral_exits += 1;
        },
        .depth => {
            stats.depth_exits += 1;
            if (hit.witness != null) stats.joint_exits += 1;
        },
        .fold => {
            stats.fold_exits += 1;
            if (hit.witness != null) stats.joint_fold_exits += 1;
        },
        .uncertain => unreachable,
    }
    try self.exits.append(c.a, .{ .side = side, .cut = self.id, .root = hit.x, .witness = hit.witness, .deferred = deferred });
}

pub fn tighten(cell: *Cell, e: *Exit, box: g.BBox, tol: f64, frontier: *Frontier) !void {
    if (!e.deferred) return;
    const axis = e.side % 2;
    const span = B{ .low = box.low(axis), .high = box.high(axis) };
    const line = Edge{ .axis = axis, .fixed = Exit.fixedCoordinate(box, e.side) };
    const j = (try cell.joint(e.cut, box.min.lerp(box.max, 0.5))).?;
    const hit = &frontier.pending.items[e.witness.?].hit;
    hit.* = try j.narrow(cell.ctx, line, hit.*, span, precision(box, axis, tol)) orelse return error.Refine;
    e.root = hit.coordinate;
    e.deferred = false;
}

fn precision(box: g.BBox, axis: usize, tol: f64) f64 {
    return @min(tol, if (axis == 0) box.width() else box.height()) / 16;
}

/// A derivative bound over the entire cell may straddle zero at
/// a junction. Certify the smaller edge intervals independently.
fn scan(self: *const Trace, side: u2, interval: B, first: bool, last: bool, rate: B, target: f64, left: usize, known: ?Joint.Solution) anyerror!void {
    const cell = self.cell;
    var d = rate;
    if (d.contains(0)) {
        const p = self.edge(side).point(interval);
        if (self.joint) |*j| {
            const bounds = j.value(p);
            if (bounds.finite() and !bounds.contains(0) and first == last) return;
        }
        if (first == last and self.material() and !(try self.bound(p)).contains(0)) return;
        const f = try cell.fieldAt(self.id, p, .differential);
        if (!f.value.contains(0)) {
            if (first != last) return error.Refine;
            return;
        }
        d = f.component(side % 2);
        // A derivative interval spanning zero cannot certify
        // monotonicity. A centered mean-value bound can still
        // exclude a zero. Otherwise subdivide this edge alone.
        if (first == last and d.contains(0)) {
            const m = B.point(std.math.lerp(interval.low, interval.high, 0.5));
            const anchor = try self.bound(self.edge(side).point(m));
            const b = anchor.add(d.mul(interval.sub(m)));
            if (b.finite() and !b.contains(0)) return;
        }
    }
    if (!d.finite()) return error.Refine;
    if (!d.contains(0)) {
        if (first == last) return;
        return self.exit(side, interval, d, target, known);
    }
    if (left == 0) return error.Refine;
    try cell.ctx.debit(1);
    const m = std.math.lerp(interval.low, interval.high, 0.5);
    if (!(m > interval.low and m < interval.high)) return error.Refine;
    const mid = try self.isPositive(self.edge(side).point(B.point(m)));
    try self.scan(side, .{ .low = interval.low, .high = m }, first, mid, d, target, left - 1, null);
    try self.scan(side, .{ .low = m, .high = interval.high }, mid, last, d, target, left - 1, null);
}

fn isPositive(self: *const Trace, point: Chart.Vec) !bool {
    if (self.joint) |*j| {
        const b = j.value(point);
        if (b.finite() and !b.contains(0)) return b.low > 0;
    }
    const v = try self.signBound(point);
    if (v.contains(0)) return error.Refine;
    return v.low > 0;
}
pub fn collect(cell: *Cell, id: usize, box: g.BBox, tol: f64, exits: *std.ArrayList(Exit), frontier: *Frontier) !void {
    const cut = &cell.cuts.items[id];
    // The initial cone covers the whole native slab. Only an active
    // support without a graph direction needs a restriction to this
    // projection before testing its differential.
    if (!cut.enclosure.graph()) {
        cut.enclosure = try cell.fieldAt(id, cell.projection, .differential);
        if (!cut.enclosure.graph()) return error.Refine;
    }
    const field = cut.enclosure;
    const corners = [_]g.Point{ box.min, .{ .x = box.max.x, .y = box.min.y }, box.max, .{ .x = box.min.x, .y = box.max.y } };
    var signs: [4]?bool = @splat(null);
    var roots: [2]?Joint.Solution = @splat(null);
    const targets = [2]f64{ precision(box, 0, tol), precision(box, 1, tol) };
    const support = Trace{ .cell = cell, .id = id, .box = box, .joint = try cell.joint(id, box.min.lerp(box.max, 0.5)), .exits = exits, .frontier = frontier };
    // A shared native row proves existence on this side. Strict
    // monotonicity then gives both signs without evaluating the corners.
    if (support.joint) |*j| {
        for ([_]u2{ 0, 3 }, 0..) |side, axis| {
            const d = field.component(axis);
            if (!d.finite() or d.contains(0)) continue;
            const span = B{ .low = box.low(axis), .high = box.high(axis) };
            const hit = try frontier.lookup(cell.ctx, j, side, span, targets[axis]) orelse continue;
            if (signs[0]) |prev| if (prev != (d.high < 0)) return error.Refine;
            signs[0] = d.high < 0;
            signs[if (side == 0) @as(usize, 1) else 3] = d.low > 0;
            roots[axis] = hit;
        }
    }
    for (corners, &signs) |p, *s| if (s.* == null) {
        s.* = try support.isPositive(.point(p));
    };
    cut.positive = if (signs[0].?) std.math.maxInt(u64) else 0;
    const start = exits.items.len;
    for (signs, 0..) |sign, i| {
        const side: u2 = @intCast(i);
        const axis = side % 2;
        const interval = B{ .low = box.low(axis), .high = box.high(axis) };
        const s = sign.?;
        const next = signs[side +% 1].?;
        try support.scan(side, interval, if (side < 2) s else next, if (side < 2) next else s, field.component(axis), targets[axis], cell.ctx.max_depth, if (side == 0 or side == 3) roots[axis] else null);
    }
    const n = exits.items.len - start;
    if (n == 0) return;
    if (n != 2 or exits.items[start].side == exits.items[start + 1].side) return error.Refine;
}
