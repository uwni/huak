//! A box is accepted only after every active support has either no
//! zero or two isolated exits and a monotone coordinate. Two independent
//! gradients with determinant bounded away from zero give an injective
//! pair of fields on the convex box (apply the mean value theorem to
//! each row). Alternating exits then prove a unique intersection.
const std = @import("std");
const g = @import("../../geometry.zig");
const B = @import("../../algebra.zig").Bounds;
const Cell = @import("Cell.zig");
const Boundary = @import("Boundary.zig");
const Frontier = @import("Frontier.zig");
const Trace = @import("Trace.zig");
const events = @import("events.zig");
const Arc = @import("Arc.zig");
const Vertex = @import("topology.zig").Vertex;
const Exit = Boundary.Exit;
const Visibility = @import("../../Visibility.zig");
const Arr = @This();

exits: std.ArrayList(Exit) = .empty,
changes: std.ArrayList(usize) = .empty,
owners: std.ArrayList(u32) = .empty,
labels: std.ArrayList(u64) = .empty,
frontier: Frontier = .{},

pub fn deinit(self: *Arr, a: std.mem.Allocator) void {
    self.exits.deinit(a);
    self.changes.deinit(a);
    self.owners.deinit(a);
    self.labels.deinit(a);
    self.frontier.deinit(a);
}

fn ownersFor(self: *Arr, cell: *Cell) !void {
    self.owners.clearRetainingCapacity();
    for (cell.terms.items[0..cell.inks]) |t| {
        try cell.ctx.debit(self.owners.items.len);
        if (std.mem.findScalar(u32, self.owners.items, t.source.path) == null)
            try self.owners.append(cell.a, t.source.path);
    }
    std.mem.sortUnstable(u32, self.owners.items, {}, std.sort.asc(u32));
}

/// One bit per sector in counterclockwise order. Evaluate all owners
/// together. The last sector must agree with the initial corner.
fn sectors(self: *Arr, cell: *Cell) !?usize {
    const exits = self.exits.items;
    const words = exits.len / 64 + 1;
    const count = std.math.mul(usize, words, self.owners.items.len) catch return error.GeometryWorkLimit;
    try cell.ctx.debit(count);
    try self.labels.resize(cell.a, count);
    var visible = false;
    for (0..words) |word| {
        const base = word * 64;
        const begin = base -| 1;
        const batch = exits[begin..@min(base + 63, exits.len)];
        for (batch, begin..) |e, i| {
            const shift: u6 = @intCast(i + 1 - base);
            cell.cuts.items[e.cut].positive ^= @as(u64, std.math.maxInt(u64)) << shift;
        }
        try cell.label();
        if (cell.stencil) |*s| {
            var actual: u64 = std.math.maxInt(u64);
            for (exits[base..@min(base + 64, exits.len)], 0..) |e, i| {
                if (e.grouped) actual &= ~(@as(u64, 1) << @intCast(i));
            }
            s.witness(cell, actual);
        }
        for (self.owners.items, 0..) |path, i| {
            try cell.ctx.debit(cell.inks);
            const bits = cell.output(path);
            self.labels.items[i * words + word] = bits;
            // A transition can fall exactly between two uniform
            // words. Compare every sector with the initial one.
            const initial = self.labels.items[i * words] & 1;
            visible = visible or bits != 0 -% initial;
        }
        for (batch) |e| {
            const cut = &cell.cuts.items[e.cut];
            cut.positive = 0 -% (cut.positive >> 63);
        }
    }
    return if (visible) words else null;
}

fn sector(labels: []const u64, i: usize) bool {
    return (labels[i / 64] >> @as(u6, @truncate(i))) & 1 != 0;
}

fn exposed(self: *const Arr, cell: *const Cell, words: usize, i: usize) !bool {
    try cell.ctx.debit(self.owners.items.len);
    for (0..self.owners.items.len) |k| {
        const bits = self.labels.items[k * words ..][0..words];
        if (sector(bits, i) != sector(bits, i + 1)) return true;
    }
    return false;
}

/// All arcs pass through the same certified vertex. Its entire
/// link is on the perimeter. When every label change belongs to
/// one support, the vertex has degree two in the output and both
/// sides of that support have constant labels all the way across.
fn junction(self: *const Arr, cell: *const Cell, words: usize) !bool {
    var first: ?usize = null;
    for (self.exits.items, 0..) |e, i| {
        if (!try self.exposed(cell, words, i)) continue;
        if (first != null and first.? != e.cut) return true;
        first = e.cut;
    }
    return false;
}

/// Only the final interfaces need geometric approximation. Once
/// nonintersection is proved, a hidden support imposes no chord
/// condition on an exposed one. Several visible strands can refine
/// independently if the output chains preserve this separation.
fn curves(self: *Arr, cell: *Cell, words: usize, arc: Arc) !void {
    const exits = self.exits.items;
    for (exits, 0..) |*e, i| {
        const cut = &cell.cuts.items[e.cut];
        if (cut.last == i) continue;
        if (!try self.exposed(cell, words, i)) continue;
        const end = &exits[cut.last];
        e.offset = @intCast(arc.out.interior.items.len);
        try arc.refine(e.*, .{ .exit = end.* }, &self.frontier);
        end.offset = @intCast(arc.out.interior.items.len);
        if (exits.len == 2) continue;
        for (exits[0..i], 0..) |p, j| {
            const last = cell.cuts.items[p.cut].last;
            if (last <= j) continue;
            if (e.offset == end.offset and p.offset == exits[last].offset) continue;
            if (!try self.exposed(cell, words, j)) continue;
            try arc.separate(e.*, end.*, p, exits[last]);
        }
    }
}

fn spoke(self: *const Arr, i: usize, end: u32) Boundary.Span {
    const exits = self.exits.items;
    return .{ .first = exits[i].offset, .end = if (i + 1 < exits.len) exits[i + 1].offset else end };
}

/// A star of straight chords is embedded by cyclic order alone.
/// For refined spokes certify monotone radial projection and mutually
/// disjoint direction cones, including the entire seam intervals.
fn junctionArcs(self: *Arr, cell: *Cell, words: usize, arc: Arc, v: *const Vertex) !void {
    const exits = self.exits.items;
    const start = arc.out.interior.items.len;
    for (exits, 0..) |*e, i| {
        e.offset = @intCast(arc.out.interior.items.len);
        if (try self.exposed(cell, words, i)) try arc.refine(e.*, .{ .vertex = v }, &self.frontier);
    }
    const end: u32 = @intCast(arc.out.interior.items.len);
    if (start == end) return;
    for (exits, 0..) |e, i| {
        if (!try self.exposed(cell, words, i)) continue;
        const u = try arc.cone(v.point, e, self.spoke(i, end));
        for (exits[0..i], 0..) |other, j| {
            if (!try self.exposed(cell, words, j)) continue;
            const w = try arc.cone(v.point, other, self.spoke(j, end));
            if (u.cross(w).contains(0) and !(u.dot(w).high < 0)) return error.Refine;
        }
    }
}

fn emit(self: *Arr, cell: *const Cell, path: u32, labels: []const u64, star: bool, center: ?g.Point, span: Boundary.Span, out: *Boundary, max: usize) !void {
    self.changes.clearRetainingCapacity();
    const initial = sector(labels, 0);
    var prev = initial;
    for (self.exits.items, 1..) |*e, bit| {
        if (bit < self.exits.items.len and self.exits.items[bit].grouped) continue;
        const visible = sector(labels, bit);
        if (star) {
            if (visible != prev) try self.changes.append(cell.a, bit - 1);
        } else {
            // Independent arcs can nest arbitrarily. Both ends
            // separate the same faces with opposite orientation.
            const last = cell.cuts.items[e.cut].last;
            if (bit - 1 < last) {
                if (sector(labels, last) != visible or sector(labels, last + 1) != prev) return error.UnresolvedTopology;
                if (visible != prev) {
                    const other = &self.exits.items[last];
                    const run = Boundary.Span{ .first = e.offset, .end = other.offset };
                    if (visible) try out.add(cell.a, path, &other.ports, &e.ports, run.reversed(), max) else try out.add(cell.a, path, &e.ports, &other.ports, run, max);
                }
            }
        }
        prev = visible;
    }
    if (prev != initial) return error.UnresolvedTopology;
    const list = self.changes.items;
    // Exits are CCW. Trace with the positive face on the left,
    // connecting only adjacent sides of the same positive sector.
    var i: usize = if (initial) 0 else 1;
    while (i < list.len) : (i += 2) {
        const j = if (i == 0) list.len - 1 else i - 1;
        const from = &self.exits.items[list[i]].ports;
        const to = &self.exits.items[list[j]].ports;
        if (center) |point| {
            var x = Boundary.Ports{};
            var y = Boundary.Ports{};
            try out.add(cell.a, path, from, &x, self.spoke(list[i], span.end), max);
            try out.add(cell.a, path, &y, to, self.spoke(list[j], span.end).reversed(), max);
            try out.join(x, y, point);
        } else try out.add(cell.a, path, from, to, if (i == 0) span else span.reversed(), max);
    }
}

pub fn resolve(self: *Arr, cell: *Cell, box: g.BBox, options: Visibility.Options, out: *Boundary) !void {
    const stats = &cell.ctx.stats;
    if (cell.inks == 0) return;
    self.exits.clearRetainingCapacity();
    self.frontier.begin();
    const small = B.up(box.width() + box.height()) < options.tolerance;
    var possible: u64 = std.math.maxInt(u64);
    for (cell.cuts.items, 0..) |cut, i| {
        if (!cut.active) continue;
        if (cut.support == .depth) stats.comparisons += 1;
        const before = self.exits.items.len;
        try Trace.collect(cell, i, box, options.tolerance, &self.exits, &self.frontier);
        if (self.exits.items.len == before) try cell.fix(i, &possible);
    }
    if (possible != std.math.maxInt(u64)) {
        var kept: usize = 0;
        for (self.exits.items) |e| if (cell.cuts.items[e.cut].active) {
            self.exits.items[kept] = e;
            kept += 1;
        };
        self.exits.shrinkRetainingCapacity(kept);
    }
    const exits = self.exits.items;
    if (exits.len == 0) {
        if (cell.stencil) |*s| {
            try cell.label();
            s.witness(cell, 1);
        }
        return;
    }
    try self.ownersFor(cell);
    var meet = false;
    var simple = false;
    if (exits.len == 2) {
        cell.cuts.items[exits[0].cut].last = 1;
    } else {
        std.mem.sortUnstable(Exit, exits, {}, Exit.before);
        var begin: usize = 0;
        while (begin < exits.len) {
            const end = begin + events.extentOf(exits[begin..]);
            if (end > begin + 1) {
                for (exits[begin..end]) |*e| try Trace.tighten(cell, e, box, options.tolerance, &self.frontier);
                std.mem.sortUnstable(Exit, exits[begin..end], {}, Exit.before);
            }
            begin = end;
        }
        const grouped = try events.order(cell, exits, box);
        for (exits, 0..) |e, i| cell.cuts.items[e.cut].last = @intCast(i);
        const crossing = try @import("topology.zig").intersects(cell, exits, box, small, grouped);
        if (crossing == null) {
            if (!small) return error.Refine;
            var scratch = std.heap.ArenaAllocator.init(cell.a);
            defer scratch.deinit();
            try @import("kernel.zig").prove(scratch.allocator(), cell, box, exits, self.owners.items);
            simple = true;
        } else meet = crossing.?;
    }
    const words = try self.sectors(cell) orelse return;
    const vertex = meet and try self.junction(cell, words);
    for (exits, 0..) |*e, i| {
        if (e.deferred and (vertex or try self.exposed(cell, words, i)))
            try Trace.tighten(cell, e, box, options.tolerance, &self.frontier);
    }
    const via = if (vertex)
        try @import("topology.zig").vertex(cell, exits, box, options.tolerance)
    else
        null;
    if (simple) {
        for (0..self.owners.items.len) |k| {
            const bits = self.labels.items[k * words ..][0..words];
            var prev = sector(bits, 0);
            var changes: usize = 0;
            for (1..exits.len + 1) |i| {
                if (i < exits.len and exits[i].grouped) continue;
                const next = sector(bits, i);
                changes += @intFromBool(next != prev);
                prev = next;
            }
            if (changes > 2) return error.Refine;
        }
    }
    const start = out.interior.items.len;
    errdefer out.interior.shrinkRetainingCapacity(start);
    if (!small) {
        const arc = Arc{ .cell = cell, .box = box, .out = out, .tolerance = options.tolerance, .limit = options.max_vertices };
        if (via) |*v| try self.junctionArcs(cell, words, arc, v) else try self.curves(cell, words, arc);
    }
    // A straight star shares its central point across all paths.
    const bent = via != null and start != out.interior.items.len;
    if (via != null and !bent) try out.append(cell.a, via.?.point, options.max_vertices);
    const span = Boundary.Span{ .first = @intCast(start), .end = @intCast(out.interior.items.len) };
    for (self.owners.items, 0..) |path, i| {
        try self.emit(cell, path, self.labels.items[i * words ..][0..words], meet or simple, if (bent) via.?.point else null, span, out, options.max_vertices);
    }
    try self.frontier.publish(cell.a, exits, box, out, cell.ctx);
    stats.cuts += exits.len / 2;
}
