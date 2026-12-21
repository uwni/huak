//! Coalesce adjacent polyhedra by retaining constraints valid for
//! both (Verdoolaege, Integer Set Coalescing, §4, valid constraints).
//! Only sign complements are used here, never integer adjacency.
//! Each list stores the original charts and their original guards.
const std = @import("std");
const Chart = @import("Chart.zig");
const Cell = @import("Cell.zig");
const Literal = Cell.Literal;
pub const end = std.math.maxInt(u32);

// A chart has a beginning and an end. Joining on a common face
// removes two constraints, so this bound is invariant under union.
// The number of charts in a domain is independent of this bound.
pub const Guards = [@typeInfo(@TypeOf(Chart.View.no_gates)).array.len]Literal;
const whole: Guards = @splat(1);
guards: Guards = whole,
first: u32 = end,
next: u32 = end,
reversed: bool = false,

/// Containment by inclusion of half-space constraints. A failed
/// inclusion is not a proof of non-containment.
pub fn covers(outer: @This(), inner: @This()) bool {
    return includes(outer.guards, inner.guards);
}

pub fn includes(outer: Guards, inner: Guards) bool {
    for (outer) |lit| {
        if (lit != 1 and std.mem.findScalar(Literal, &inner, lit) == null) return false;
    }
    return true;
}

pub fn disjoint(x: []const Literal, y: []const Literal) bool {
    for (x) |lit| if (lit != 1 and std.mem.findScalar(Literal, y, -lit) != null) return true;
    return false;
}

pub fn clip(cell: *const Cell, guards: []const Literal, box: Chart.Vec) ?Chart.Vec {
    var p = box;
    for (guards) |lit| {
        if (lit == 1) continue;
        p = cell.cuts.items[@abs(lit) - 2].support.section.restrict(p)[@intFromBool(lit < 0)] orelse return null;
    }
    return p;
}

/// An affine constraint attains its minimum at a vertex. All vertices
/// of a box cut by one plane lie on the original box edges. Restrict
/// them with outward bounds, exactly as in native boundary tracing.
fn valid(cell: *const Cell, lit: Literal, side: Literal) !bool {
    const p = cell.projection;
    const f = cell.cuts.items[@abs(lit) - 2].support.section;
    for ([_]Chart.Vec{
        .{ .x = p.x, .y = .point(p.y.low) }, .{ .x = p.x, .y = .point(p.y.high) },
        .{ .x = .point(p.x.low), .y = p.y }, .{ .x = .point(p.x.high), .y = p.y },
    }) |e| {
        const part = clip(cell, &.{side}, e) orelse continue;
        const b = f.field(part).value;
        if (!(if (lit > 0) b.low >= 0 else b.high <= 0)) return @import("kernel.zig").implies(cell, side, lit);
    }
    return true;
}

fn unionGuards(x: Guards, y: Guards, face: Literal, cell: *const Cell) !?Guards {
    var out = whole;
    var count: usize = 0;
    for ([_]Guards{ x, y }, [_]Guards{ y, x }, [_]Literal{ face, -face }) |a, b, side| {
        for (a) |lit| {
            if (lit == 1 or lit == side or std.mem.findScalar(Literal, &out, lit) != null) continue;
            if (std.mem.findScalar(Literal, &b, lit) == null and !try valid(cell, lit, -side)) return null;
            out[count] = lit;
            count += 1;
        }
    }
    return out;
}

/// C0 gluing requires matching restrictions of the functions on
/// every interface. Orientation is relative to the first member.
fn join(cell: *Cell, rows: anytype, x: u32, y: u32) !bool {
    const a = &rows[x].domain;
    const b = &rows[y].domain;
    const face = for (a.guards) |lit| {
        if (lit != 1 and std.mem.findScalar(Literal, &b.guards, -lit) != null) break lit;
    } else return false;
    const guards = try unionGuards(a.guards, b.guards, face, cell) orelse return false;
    var orientation: ?bool = null;
    var last = x;
    var i = x;
    while (i != end) : (i = rows[i].domain.next) {
        last = i;
        const left = &rows[i];
        if (std.mem.findScalar(Literal, left.sections(), face) == null) continue;
        var j = y;
        while (j != end) : (j = rows[j].domain.next) {
            try cell.ctx.debit(1);
            const right = &rows[j];
            if (std.mem.findScalar(Literal, right.sections(), -face) == null) continue;
            const sign = try left.transition(right, cell, face) orelse return false;
            const flip = (left.domain.reversed != right.domain.reversed) != sign;
            if (orientation != null and orientation.? != flip) return false;
            orientation = flip;
        }
    }
    const reverse = orientation orelse return false;
    a.guards = guards;
    rows[last].domain.next = y;
    i = y;
    while (i != end) : (i = rows[i].domain.next) {
        try cell.ctx.debit(1);
        rows[i].domain.first = x;
        rows[i].domain.reversed = rows[i].domain.reversed != reverse;
    }
    return true;
}

/// Every successful fusion removes one root. A scalar is available
/// on the entire cell only when no residual constraint remains.
pub fn coalesce(cell: *Cell, rows: anytype) !void {
    if (rows.len >= end) return error.GeometryWorkLimit;
    for (rows, 0..) |*row, i| row.domain = .{ .guards = row.sections().*, .first = @intCast(i) };
    if (rows.len < 2) return;
    var changed = true;
    while (changed) {
        changed = false;
        for (rows, 0..) |*a, i| {
            if (a.domain.first != i or std.meta.eql(a.domain.guards, whole)) continue;
            try cell.ctx.debit(rows.len - i - 1);
            for (rows[i + 1 ..], i + 1..) |*b, j| {
                if (b.domain.first != j or !try join(cell, rows, @intCast(i), @intCast(j))) continue;
                changed = true;
                if (std.meta.eql(a.domain.guards, whole)) break;
            }
        }
    }
    for (rows, 0..) |*row, k| {
        if (row.domain.first != k or row.domain.next == end or std.meta.eql(row.domain.guards, whole)) continue;
        separate(rows, @intCast(k));
    }
}

pub fn separate(rows: anytype, first: u32) void {
    var i = first;
    while (i != end) {
        const next = rows[i].domain.next;
        rows[i].domain = .{ .first = i, .guards = rows[i].sections().* };
        i = next;
    }
}
