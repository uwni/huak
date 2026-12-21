//! A signed lateral coordinate at a fixed limit. Material uses share
//! a sign only after their physical domains have been assembled.
const std = @import("std");
const Cell = @import("Cell.zig");
const Domain = @import("Domain.zig");
const Chart = @import("Chart.zig");
const Level = @This();
const Literal = Cell.Literal;

view: u32,
limit: f64,
guards: Domain.Guards,
domain: Domain = .{},
literal: Literal = 0,
reversed: bool = false,

pub fn sections(l: *const Level) *const Domain.Guards {
    return &l.guards;
}

fn field(l: *const Level, cell: *const Cell) Chart.Field {
    const f = cell.views.items[l.view].lateral;
    return .{ .value = f.value.sub(.point(l.limit)), .gradient = f.gradient };
}

pub fn transition(a: *const Level, b: *const Level, cell: *const Cell, face: Literal) !?bool {
    const x = &cell.views.items[a.view];
    const y = &cell.views.items[b.view];
    for (x.gates(), a.guards) |p, i| {
        if (i != face) continue;
        for (y.gates(), b.guards) |q, j| {
            if (j != -face) continue;
            const sign = p.?.transition(q.?) orelse continue;
            if (a.limit != sign * b.limit) continue;
            return sign < 0;
        }
    }
    return null;
}

/// The signed index lives only until publish. Coincident limits on
/// the same chart occur at both the ink and the halo boundary.
pub fn enter(cell: *Cell, view: usize, u: f64, guards: Domain.Guards) !Literal {
    const range = cell.views.items[view].lateral.value;
    if (!range.finite() or !std.math.isFinite(u)) return error.Refine;
    if (range.low > u) return 1;
    if (range.high < u) return -1;
    const levels = cell.levels.items;
    try cell.ctx.debit(levels.len);
    const x = &cell.views.items[view];
    const id = std.math.cast(u32, view) orelse return error.GeometryWorkLimit;
    for (levels, 0..) |*l, i| {
        if (@abs(u) != @abs(l.limit)) continue;
        // At this stage rows still participate in gluing across
        // section faces. Merging different trims would discard the
        // incidence needed to continue either row on its other side.
        if (!std.meta.eql(l.guards, guards) and !(l.guards[0] == guards[1] and l.guards[1] == guards[0])) continue;
        const y = &cell.views.items[l.view];
        const sign = if (l.view == id) @as(f64, 1) else x.alignment(y, cell.ctx.ribbon, cell.projection) orelse continue;
        if (u != sign * l.limit) continue;
        const flip = l.reversed != (sign < 0);
        const ref: Literal = @intCast(i + 2);
        if (x.chart.sheet != 0 and (y.chart.sheet == 0 or x.chart.sheet < y.chart.sheet)) {
            l.* = .{ .view = id, .limit = u, .guards = guards, .reversed = flip };
        }
        return if (flip) -ref else ref;
    }
    if (levels.len >= std.math.maxInt(Literal) - 1) return error.GeometryWorkLimit;
    if (levels.len == cell.levels.capacity and levels.ptr == &cell.initial_levels) {
        var owned = try std.ArrayList(Level).initCapacity(cell.a, std.ArrayList(Level).growCapacity(levels.len + 1));
        owned.appendSliceAssumeCapacity(levels);
        cell.levels = owned;
    }
    try cell.levels.append(cell.a, .{ .view = id, .limit = u, .guards = guards });
    return @intCast(levels.len + 2);
}

fn publishOne(cell: *Cell, id: u32) !Literal {
    const levels = cell.levels.items;
    const level = &levels[id];
    var f = level.field(cell);
    var j = level.domain.next;
    while (j != Domain.end) : (j = levels[j].domain.next) {
        const other = levels[j].field(cell);
        f = f.hull(if (levels[j].domain.reversed) other.neg() else other);
    }
    // A graph needs a single monotone coordinate over its entire
    // domain. Otherwise keep the constituent equations and faces.
    if (level.domain.next != Domain.end and !f.graph()) {
        Domain.separate(levels, id);
        f = level.field(cell);
    }
    if (try @import("locus.zig").shared(cell, id, f)) |lit| return lit;
    return cell.add(.{ .lateral = id }, f);
}

pub fn publish(cell: *Cell) !void {
    const levels = cell.levels.items;
    if (levels.len == 0) return;
    try Domain.coalesce(cell, levels);
    for (levels, 0..) |*l, i| {
        if (l.domain.first == i) l.literal = try publishOne(cell, @intCast(i));
    }
    for (cell.terms.items, 0..) |*t, i| {
        if (cell.views.items[t.view].chart.uncertain) continue;
        resolve(levels, t.gates[2..]);
        if (cell.stencil) |*s| if (i < cell.inks) resolve(levels, &s.targets.items[i].limits);
    }
}

fn resolve(levels: []const Level, gates: []Literal) void {
    for (gates) |*g| {
        if (@abs(g.*) == 1) continue;
        const row = &levels[@abs(g.*) - 2];
        const v = levels[row.domain.first].literal;
        std.debug.assert(v != 0);
        g.* = if (((g.* < 0) != row.reversed) != row.domain.reversed) -v else v;
    }
}
