//! Exact predicates for affine and circular zero sets. Reconstruct the
//! defining equations from the inputs only when interval signs do not
//! settle the incidence. All temporaries share an event-local arena.
const std = @import("std");
const Q = @import("../../algebra.zig").Rational;
const Cell = @import("Cell.zig");
const Exit = @import("Boundary.zig").Exit;
const Allocator = std.mem.Allocator;
const Vector = @import("../../path/equation.zig").Vector(Q);
const locus = @import("locus.zig");
const carrier = @import("carrier.zig");
const Line = carrier.Line;
const Surd = @import("../../algebra.zig").Surd;

fn height(a: Allocator, cell: *const Cell, view: usize) !?Line {
    const v = cell.views.items[view];
    const r = cell.ctx.ribbon;
    const patch = r.patches[v.chart.patch];
    const measure = &r.layout.measures[patch.path];
    if (v.height.value.low == v.height.value.high) {
        const zero = try Q.fromInt(a, 0);
        return Line.raw(zero, zero, try Q.from(a, v.height.value.low));
    }
    if (patch.kind != .body or patch.ruling != 0) return null;
    const curve = measure.curve(patch.index);
    if (curve != .line) return null;
    const p = curve.line[0];
    const q = curve.line[1];
    const direction = try (try Vector.from(a, q)).sub(try Vector.from(a, p));
    const x = direction.x;
    const y = direction.y;
    const d = try direction.dot(direction);
    if (d.zero()) return null;
    const lift = cell.ctx.lift;
    const track = r.layout.find(try patch.branch(r, v.chart.t.low)) orelse return null;
    const nodes = r.layout.knots[track.first..track.end];
    if (nodes.len < 2) return null;
    const contour = measure.contours[track.contour];
    const t: f64 = @floatFromInt(patch.index);
    const index = measure.firstEdgeAt(t + 1);
    if (index >= measure.edges.len) return null;
    const e = measure.edges[index];
    if (e.start_time != t or e.end_time != t + 1) return null;
    // A single affine equation is valid only if every traversed
    // profile has identical slope and zero curvature. A constant
    // track is affine even with internal knots and periodic wrap.
    try cell.ctx.debit(nodes.len);
    const z0 = try Q.from(a, lift.levels[nodes[0].slot]);
    var constant = true;
    for (nodes[1..]) |node| if (lift.levels[node.slot] != lift.levels[nodes[0].slot]) {
        constant = false;
        break;
    };
    if (constant) {
        const zero = try Q.fromInt(a, 0);
        return Line.raw(zero, zero, z0);
    }
    // With continuous slopes, zero curvature throughout implies
    // one slope on the entire track, including its open tails.
    for (0..nodes.len - @intFromBool(!track.closed)) |i| {
        if (track.span(nodes, i, contour.begin, contour.end).profile.curvatureBound() != 0) return null;
    }
    const span = track.span(nodes, 0, contour.begin, contour.end);
    const z1 = try Q.from(a, lift.levels[span.next.slot]);
    const rate = try (try z1.sub(z0)).div(try Q.from(a, span.length));
    const begin = try Q.from(a, e.begin);
    const scale = try (try rate.mul(try (try Q.from(a, e.end)).sub(begin))).div(d);
    var f = try Line.atOrigin(try x.mul(scale), try y.mul(scale), p);
    const offset = try begin.sub(try Q.from(a, nodes[0].distance));
    f.c = try f.c.add(.rational(try z0.add(try rate.mul(offset))));
    return f;
}

/// This comparison is used only where both domains are enabled.
/// Extensions past their end sections play no part in it.
pub noinline fn constantOrder(cell: *const Cell, left: usize, right: usize) !?std.math.Order {
    try cell.ctx.debit(2);
    var scratch = std.heap.ArenaAllocator.init(cell.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    const x = try height(a, cell, left) orelse return null;
    const y = try height(a, cell, right) orelse return null;
    if (!x.n.x.equal(y.n.x) or !x.n.y.equal(y.n.y)) return null;
    return try x.c.order(y.c);
}

pub fn equation(a: Allocator, cell: *const Cell, support: Cell.Support) !?Line {
    try cell.ctx.debit(1);
    switch (support) {
        .section => |p| return try Line.atOrigin(try Q.from(a, p.normal.x), try Q.from(a, p.normal.y), p.origin),
        .lateral => |i| return locus.affine(a, cell, i),
        .depth => |pair| {
            if (pair.over >= cell.inks or pair.interior[0] or pair.interior[1]) return null;
            for ([_]usize{ pair.over, pair.under }) |id| {
                if (cell.views.items[cell.terms.items[id].view].chart.clipped()) return null;
            }
            const x = try height(a, cell, cell.terms.items[pair.over].view) orelse return null;
            const y = try height(a, cell, cell.terms.items[pair.under].view) orelse return null;
            return .{ .n = try x.n.sub(y.n), .c = try x.c.sub(y.c) };
        },
        else => return null,
    }
}

/// One analytic piece. Its caller owns the restriction to this
/// piece's validity domain, including the section of a glued graph.
pub fn piece(a: Allocator, cell: *const Cell, s: Cell.Support) !?carrier.Equation {
    if (s == .lateral) return locus.level(a, cell, s.lateral);
    return .{ .line = try equation(a, cell, s) orelse return null };
}

/// On an incident section the material clock is fixed. A lateral
/// equation at u determines the point directly, with no second
/// planar equation. Only the forward half of a radial ruling counts.
fn onSection(a: Allocator, cell: *const Cell, s: Cell.Support, section: ?usize) !?carrier.Point {
    if (section == null or s != .lateral) return null;
    const level = &cell.levels.items[s.lateral];
    if (level.domain.next != @import("Domain.zig").end) return null;
    const v = &cell.views.items[level.view];
    const line = cell.cuts.items[section.?].support.section;
    const r = cell.ctx.ribbon;
    const patch = r.patches[v.chart.patch];
    for (v.gates(), 0..) |gate, i| {
        const face = gate orelse continue;
        if (!line.sameLine(face) or !v.transverseOn(r, face, cell.projection)) continue;
        const origin = try Vector.from(a, face.origin);
        const u = level.limit;
        if (patch.chord(r)) |d| {
            const off = try (try d.exact(a, u)).sub(try d.exact(a, 0));
            const p = try origin.add(off);
            return .{ .x = .rational(p.x), .y = .rational(p.y) };
        }
        if (patch.kind != .body and !v.domain.trim.radial) {
            const f = r.fans[patch.index];
            const end = try Vector.from(a, if (i == 0) f.from else f.to);
            const ray = try end.sub(try Vector.from(a, f.offset));
            const unit = patch.fanRadius(r);
            const p = if (unit == u) try origin.add(ray) else blk: {
                const t = try (try Q.from(a, u)).div(try Q.from(a, unit));
                break :blk try origin.add(.{ .x = try ray.x.mul(t), .y = try ray.y.mul(t) });
            };
            return .{ .x = .rational(p.x), .y = .rational(p.y) };
        }
        const ray = try Vector.from(a, face.direction());
        const norm = try ray.dot(ray);
        if (norm.zero()) return null;
        const inv = try norm.reciprocal();
        const radius = try Surd.offset(try Q.fromInt(a, 0), try Q.from(a, u), inv);
        return .{ .x = try radius.affine(ray.x, origin.x), .y = try radius.affine(ray.y, origin.y) };
    }
    return null;
}

pub noinline fn concurrent(cell: *const Cell, exits: []const Exit) !bool {
    var scratch = std.heap.ArenaAllocator.init(cell.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    const cuts = cell.cuts.items;
    const section: ?usize = for (exits) |e| {
        if (cuts[e.cut].support == .section) break e.cut;
    } else null;
    const first = section orelse exits[0].cut;
    const second = if (first == exits[0].cut) exits[1].cut else exits[0].cut;
    const x = try equation(a, cell, cuts[first].support) orelse return false;
    const support = cuts[second].support;
    const p = if (try onSection(a, cell, support, section)) |q| blk: {
        if (!try x.contains(q)) return false;
        break :blk q;
    } else try x.meet(try equation(a, cell, support) orelse return false) orelse return false;
    var row = std.heap.ArenaAllocator.init(cell.a);
    defer row.deinit();
    const tmp = row.allocator();
    for (exits) |e| {
        if (e.cut == first or e.cut == second) continue;
        defer _ = row.reset(.retain_capacity);
        const z = cuts[e.cut].support;
        if (try onSection(tmp, cell, z, section)) |q| {
            if (try q.x.order(p.x) != .eq or try q.y.order(p.y) != .eq) return false;
        } else {
            const form = try equation(tmp, cell, z) orelse return false;
            if (!try form.contains(try p.copy(tmp))) return false;
        }
    }
    return true;
}
