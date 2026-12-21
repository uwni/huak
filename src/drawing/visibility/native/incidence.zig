//! Certify the link of a vertex from the analytic pieces of every
//! graph. The domain union already proves continuity and full coverage.
//! A continuous branch can switch to a different carrier only at an
//! intersection of the two. If all distinct carriers meet only at p,
//! every open spoke therefore has exactly the incidences of its exit.
//! An exposed trim contributes a line in its own right.
const std = @import("std");
const g = @import("../../geometry.zig");
const Cell = @import("Cell.zig");
const Cut = @import("Cut.zig");
const locus = @import("locus.zig");
const carrier = @import("carrier.zig");
const implicit = @import("implicit.zig");
const Domain = @import("Domain.zig");
const Exit = @import("Boundary.zig").Exit;
const Support = carrier.Equation;
const Point = carrier.Point;
const pb = @import("pullback.zig");
const fiber = @import("fiber.zig");
const Root = @import("../../algebra.zig").RootValue;

/// All incident carriers must agree on one interior vertex. The
/// ordinary disjoint case must have no shared or trimmed pieces.
pub noinline fn classify(cell: *Cell, exits: []const Exit, box: g.BBox) !?bool {
    var arena = std.heap.ArenaAllocator.init(cell.a);
    defer arena.deinit();
    const a = arena.allocator();
    var supports: std.ArrayList(Support) = .empty;
    var rails: std.ArrayList(u32) = .empty;
    var divided = false;
    var tied = false;
    for (exits, 0..) |e, i| {
        if (e.grouped and !e.simultaneous) return null;
        tied = tied or e.grouped;
        const cut = &cell.cuts.items[e.cut];
        if (i == cut.last) continue;
        if (!cut.divided(cell)) {
            const s = try implicit.piece(a, cell, cut.support);
            if (cut.support == .lateral and (s == null or s.? == .radial)) {
                const v = &cell.views.items[cell.levels.items[cut.support.lateral].view];
                if (v.domain == .clipped) return null;
            }
            if (s) |eq| try supports.append(a, eq) else if (cut.support == .lateral) try rails.append(a, cut.support.lateral) else return null;
            continue;
        }
        if (cut.support != .lateral) return null;
        divided = true;
        var parts = Cut.pieces(cut.support, cell, cell.projection);
        while (try parts.next()) |part| {
            const j = part.support.lateral;
            if (try locus.level(a, cell, j)) |eq| try supports.append(a, eq) else try rails.append(a, j);
        }
    }
    var vertex: ?Point = null;
    var apart = false;
    var shared = false;
    // The pair count is quadratic. Only the input coefficients and
    // one vertex belong to the cell, all pair arithmetic expires here.
    var pair = std.heap.ArenaAllocator.init(cell.a);
    defer pair.deinit();
    const tmp = pair.allocator();
    for (supports.items, 0..) |x, i| {
        try cell.ctx.debit(i);
        // Once two distinct supports select a vertex, test membership
        // once per additional support. No expression then involves two
        // independent intersection constructions. All pairs still have
        // to exclude a second point in the open box.
        if (vertex) |p| {
            defer _ = pair.reset(.retain_capacity);
            if (!try (try x.copy(tmp)).contains(try p.copy(tmp))) return null;
        }
        for (supports.items[0..i]) |y| {
            defer _ = pair.reset(.retain_capacity);
            const roots = try (try x.copy(tmp)).intersect(try y.copy(tmp));
            if (roots == .same) {
                shared = true;
            } else {
                var found = false;
                for (roots.points()) |p| {
                    if (!try p.inside(box)) continue;
                    if (found) return null;
                    if (vertex == null) vertex = try p.copy(a);
                    found = true;
                }
                apart = apart or !found;
            }
            if (apart and (vertex != null or shared or tied or divided)) return null;
        }
    }
    // The same regular parameter branch may supply several trimmed
    // pieces. A representative need only cover every active piece of
    // the common carrier. Compare their physical guards, not the union
    // of a graph with its adjacent (possibly unrelated) carriers.
    if (rails.items.len > 0) {
        const rows = cell.levels.items;
        var n: usize = 0;
        next: for (rails.items) |j| {
            var k: usize = 0;
            while (k < n) {
                const i = rails.items[k];
                try cell.ctx.debit(1);
                if (i == j) continue :next;
                const covers = Domain.includes(rows[i].guards, rows[j].guards);
                const covered = Domain.includes(rows[j].guards, rows[i].guards);
                if ((covers or covered) and try @import("correspondence.zig").orientation(cell, &rows[i], &rows[j]) != null) {
                    shared = true;
                    if (covers) continue :next;
                    n -= 1;
                    rails.items[k] = rails.items[n];
                } else k += 1;
            }
            rails.items[n] = j;
            n += 1;
        }
        if (n + supports.items.len < 2) return null;
        // A common root on one regular parameter branch certifies
        // incidence of the whole star. Check all remaining pairs for
        // uniqueness. Only this one root outlives a pair transaction.
        var contact = vertex != null;
        var witness: ?Root = null;
        var anchor = std.heap.ArenaAllocator.init(cell.a);
        defer anchor.deinit();
        for (rails.items[0..n], 0..) |id, i| {
            const rest = rails.items[i + 1 .. n];
            const count = supports.items.len + rest.len;
            try cell.ctx.debit(count);
            for (0..count) |j| {
                defer _ = pair.reset(.retain_capacity);
                const save = vertex == null and i == 0 and count > 1 and j == 0;
                const mem = if (save) anchor.allocator() else tmp;
                const rail = try pb.Rail.init(mem, cell, id) orelse return null;
                const other: fiber.Support = if (j < supports.items.len)
                    .{ .equation = try supports.items[j].copy(mem) }
                else
                    .{ .rail = pb.Source.read(cell, rest[j - supports.items.len]) orelse return null };
                const result = try fiber.restrict(cell, rail, other, .{ .interior = box });
                if ((result orelse return null).root) |root| {
                    var t = root;
                    if (vertex) |v| {
                        if (!try rail.contains(&t, try v.copy(tmp))) return null;
                    } else if (save) {
                        witness = t;
                    } else if (i == 0 and witness != null) {
                        if (try t.order(&witness.?) != .eq) return null;
                    }
                    contact = true;
                } else apart = true;
                if (apart and (contact or shared or tied or divided)) return null;
            }
        }
        return contact;
    }
    if (vertex != null) return true;
    return if (apart) false else null;
}
