//! The two operands refer to complete scalar domains. A grant still
//! refers to two individual terms, never to the domain product.
const std = @import("std");
const Cell = @import("Cell.zig");
const Chart = @import("Chart.zig");
const Domain = @import("Domain.zig");
const Literal = Cell.Literal;
const Field = Chart.Field;
const Comparison = @This();

over: u32,
under: u32,
next: Literal = 1,
interior: [2]bool = @splat(false),

pub const Rows = struct { over: u32, under: u32, interior: [2]bool };

/// An unrestricted chart and a field glued across chart boundaries
/// have different extensions. Only identical extensions imply order.
pub fn identities(self: Comparison, count: usize) [2]usize {
    return .{ self.over + (if (self.interior[0]) count else 0), self.under + (if (self.interior[1]) count else 0) };
}

pub fn rows(self: Comparison) Rows {
    return .{ .over = self.over, .under = self.under, .interior = self.interior };
}

/// One word represents all sign assignments of a small arrangement.
/// Orient each ink comparison from winner to loser. After k rounds,
/// reach[v] contains the assignments admitting a length-k walk to v.
/// A walk as long as the vertex count exists exactly for a cycle.
/// Clearance is directed permission, never an edge in the ink order.
pub fn orderMask(cell: *const Cell, comptime capacity: usize) !u64 {
    const all = std.math.maxInt(u64);
    // A simple order cycle needs three distinct materials and
    // comparisons. Only a further gate could use the resulting mask.
    const min_cycle = 3;
    if (cell.inks < min_cycle or cell.cuts.items.len <= min_cycle) return all;
    const Edge = struct { from: usize, to: usize, above: u64 };
    var edges: [capacity]Edge = undefined;
    var nodes: [2 * capacity]usize = undefined;
    var n: usize = 0;
    var m: usize = 0;
    for (cell.cuts.items) |*cut| {
        if (cut.support != .depth or cut.support.depth.over >= cell.inks) continue;
        const d = cut.support.depth;
        const pair = d.identities(cell.inks);
        var ids: [2]usize = undefined;
        for (pair, &ids) |id, *slot| {
            try cell.ctx.debit(n);
            for (nodes[0..n], 0..) |node, i| {
                if (node == id) {
                    slot.* = i;
                    break;
                }
            } else {
                nodes[n] = id;
                slot.* = n;
                n += 1;
            }
        }
        edges[m] = .{ .from = ids[0], .to = ids[1], .above = cut.positive };
        m += 1;
    }
    if (m < min_cycle or m == cell.cuts.items.len) return all;
    try cell.ctx.debit(n * (n + m));
    var reach: [2 * capacity]u64 = @splat(all);
    for (0..n) |_| {
        var next: [2 * capacity]u64 = @splat(0);
        for (edges[0..m]) |e| {
            next[e.to] |= reach[e.from] & e.above;
            next[e.from] |= reach[e.to] & ~e.above;
        }
        reach = next;
    }
    var cycles: u64 = 0;
    for (reach[0..n]) |mask| cycles |= mask;
    return ~cycles;
}

/// Do not enlarge an operand until the rules actually refer to
/// distinct members. Once enlarged, its whole domain is required:
/// grants themselves need not form a Cartesian product.
fn include(self: *Comparison, cell: *Cell, field: *Field, x: usize, y: usize) !void {
    const terms = cell.terms.items;
    const extend = [2]bool{ !self.interior[0] and self.over != x, !self.interior[1] and self.under != y };
    if (!extend[0] and !extend[1]) return;
    const old = self.*;
    if (extend[0]) self.over = terms[x].domain.first;
    if (extend[1]) self.under = terms[y].domain.first;
    for (&self.interior, extend) |*active, extra| active.* = active.* or extra;
    var product = @import("Cut.zig").pieces(.{ .depth = self.* }, cell, cell.projection);
    while (try product.next()) |part| {
        const p = part.support.depth;
        if ((old.interior[0] or old.over == p.over) and (old.interior[1] or old.under == p.under)) continue;
        const a = terms[p.over];
        const v = &cell.views.items[a.view];
        field.* = field.hull(a.difference(v.clearance(v.lateral, true), v.height, cell.views.items[terms[p.under].view].height));
    }
}

/// One comparison per pair of fields. A height difference changes
/// sign when exchanged. A clearance inequality is directed.
pub fn add(cell: *Cell, over: usize, under: usize, field: Field) !Literal {
    if (!field.value.finite()) return error.Refine;
    if (field.value.low > 0) return 1;
    if (field.value.high < 0) return -1;
    const terms = cell.terms.items;
    // All term guards are final here. A strict order needs no
    // equation, so assemble the domains on the first live comparison.
    if (terms[over].domain.first == Domain.end) try Domain.coalesce(cell, terms);
    const x = terms[over].domain.first;
    const y = terms[under].domain.first;
    var pair = Comparison{ .over = @intCast(over), .under = @intCast(under) };
    if (terms[x].domain.next == Domain.end and terms[y].domain.next == Domain.end) return cell.add(.{ .depth = pair }, field);
    const ink = over < cell.inks;
    const head = &terms[if (ink) @min(x, y) else x].head;
    var ref = head.*;
    while (ref != 1) {
        try cell.ctx.debit(1);
        const cut = &cell.cuts.items[@abs(ref) - 2];
        const prev = &cut.support.depth;
        const u = terms[prev.over].domain.first;
        const v = terms[prev.under].domain.first;
        if (x == u and y == v) {
            try prev.include(cell, &cut.enclosure, over, under);
            return ref;
        }
        if (ink and x == v and y == u) {
            try prev.include(cell, &cut.enclosure, under, over);
            return -ref;
        }
        ref = prev.next;
    }
    pair.next = head.*;
    head.* = try cell.add(.{ .depth = pair }, field);
    return head.*;
}
