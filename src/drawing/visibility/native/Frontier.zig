//! Merge the two visible envelopes on a split in geometric order.
//! Pending parameter witnesses and half-edge heads have the same
//! lifetime. A matched vertex immediately returns its slot to the pool.
const std = @import("std");
const B = @import("../../algebra.zig").Bounds;
const Chart = @import("Chart.zig");
const Joint = @import("Joint.zig");
const Edge = @import("Edge.zig");
const Boundary = @import("Boundary.zig");
const Exit = Boundary.Exit;
const g = @import("../../geometry.zig");
const Frontier = @This();
const Allocator = std.mem.Allocator;

const none = std.math.maxInt(u32);
pub const Seam = struct {
    deferred: bool = false,
    reuse: bool = true,
    head: u32 = none,
    tail: u32 = none,

    pub fn empty(self: Seam) bool {
        return self.head == none;
    }
};

/// Sheet IDs identify proofs, not path IDs. Width and the orientation
/// of the clearance band are part of the equation. Visibility and the
/// two side labels belong to the receiving cell, never to this key.
const Key = struct {
    over: u32,
    under: u32,
    level: f64,
    band: @import("../../pen/Ribbon.zig").Band,
    fold: bool = false,

    fn from(j: *const Joint) ?Key {
        const x = j.over.chart.sheet;
        if (x == 0) return null;
        return switch (j.condition) {
            .fold => .{ .over = x, .under = 0, .level = 0, .band = .ink, .fold = true },
            .lateral => |u| .{ .over = x, .under = 0, .level = u, .band = .ink },
            .depth => |pair| if (pair.under.chart.sheet == 0) null else .{
                .over = x,
                .under = pair.under.chart.sheet,
                .level = if (pair.law.band == .ink) 0 else pair.law.outer,
                .band = pair.law.band,
            },
        };
    }
};
const Record = struct {
    key: Key,
    hit: Joint.Solution,

    /// Ink equality is symmetric. A clearance test depends on the
    /// acting material, side and width.
    fn oriented(self: *const Record, key: Key) ?Joint.Solution {
        if (std.meta.eql(key, self.key)) return self.hit;
        if (key.under == 0 or key.band != .ink or self.key.band != .ink or
            key.over != self.key.under or key.under != self.key.over) return null;
        return .{ .coordinate = self.hit.coordinate, .over = self.hit.under.?, .under = self.hit.over };
    }
};
const Node = struct { record: Record, ports: Boundary.Ports, next: u32 };

sides: [4]?*Seam = @splat(null),
nodes: std.ArrayList(Node) = .empty,
free: u32 = none,
/// Current arrangement only. An exit index stays valid through sorting.
pending: std.ArrayList(Record) = .empty,

pub fn deinit(self: *Frontier, a: Allocator) void {
    self.nodes.deinit(a);
    self.pending.deinit(a);
}

pub fn release(self: *Frontier, seam: *Seam) void {
    if (seam.head == none) return;
    self.nodes.items[seam.tail].next = self.free;
    self.free = seam.head;
    seam.* = .{};
}

pub fn begin(self: *Frontier) void {
    self.pending.clearRetainingCapacity();
}

pub fn remember(self: *Frontier, a: Allocator, j: *const Joint, hit: Joint.Solution) !?u32 {
    const key = Key.from(j) orelse return null;
    const at = self.pending.items.len;
    if (at >= none) return error.GeometryWorkLimit;
    try self.pending.append(a, .{ .key = key, .hit = hit });
    return @intCast(at);
}

pub fn solution(self: *const Frontier, e: Exit) ?Joint.Solution {
    return self.pending.items[e.witness orelse return null].hit;
}

/// Low child first on both axes gives two increasing streams, even for
/// nonconforming subdivisions. Each side has disjoint isolated exits.
/// Consequently their order-preserving bijection, if any, is unique.
/// Publish after all refinement decisions. Only visible changes count,
/// at most two outstanding endpoints per emitted half-edge.
pub fn publish(self: *Frontier, a: Allocator, exits: []const Exit, box: g.BBox, out: *Boundary, c: *Chart.Context) !void {
    for ([_]u2{ 0, 3, 1, 2 }) |side| {
        const seam = self.sides[side] orelse continue;
        for (0..exits.len) |i| {
            const e = exits[if (side < 2) i else exits.len - 1 - i];
            if (e.side != side or e.ports.empty()) continue;
            try c.debit(1);
            const record = if (e.witness) |id| self.pending.items[id] else Record{
                .key = .{ .over = 0, .under = 0, .band = .ink, .level = 0 },
                .hit = .{ .coordinate = e.root, .over = undefined, .under = null },
            };
            try self.accept(a, seam, side, box, out, c, record, e.ports);
        }
    }
    c.stats.peak_frontier = @max(c.stats.peak_frontier, self.nodes.items.len);
}

/// An independently evaluated subtree preserves both inputs and
/// outputs. Replay its exterior streams in their original order.
pub fn merge(self: *Frontier, a: Allocator, part: *const Frontier, base: u32, inherited: u32, box: g.BBox, out: *Boundary, c: *Chart.Context) !void {
    for ([_]u2{ 0, 3, 1, 2 }) |side| {
        const seam = self.sides[side] orelse continue;
        var i = part.sides[side].?.head;
        while (i != none) {
            const node = &part.nodes.items[i];
            var r = node.record;
            // Identities minted after a fork are private to that subtree.
            if (r.key.over > inherited or r.key.under > inherited) r.key.over = 0;
            try self.accept(a, seam, side, box, out, c, r, node.ports.shifted(base));
            i = node.next;
        }
    }
}

fn accept(self: *Frontier, a: Allocator, seam: *Seam, side: u2, box: g.BBox, out: *Boundary, c: *Chart.Context, record: Record, ports: Boundary.Ports) !void {
    if ((side == 0 or side == 3) and !seam.deferred) {
        if (seam.empty()) return error.UnresolvedTopology;
        const index = seam.head;
        const node = &self.nodes.items[index];
        const root = Chart.intersect(record.hit.coordinate, node.record.hit.coordinate) orelse return error.UnresolvedTopology;
        if (record.key.over != 0 and node.record.key.over != 0) {
            if (node.record.oriented(record.key)) |prior| {
                if (Chart.intersect(prior.over, record.hit.over) == null) return error.UnresolvedTopology;
                if (prior.under) |t| if (Chart.intersect(t, record.hit.under.?) == null) return error.UnresolvedTopology;
                c.stats.native_joins += 1;
            }
        }
        const u = std.math.lerp(root.low, root.high, 0.5);
        const v = Exit.fixedCoordinate(box, side);
        try out.join(node.ports, ports, if (side == 0) .{ .x = u, .y = v } else .{ .x = v, .y = u });
        seam.head = node.next;
        node.next = self.free;
        self.free = index;
        c.stats.joins += 1;
        return;
    }
    var index = self.free;
    if (index == none) {
        if (self.nodes.items.len >= none) return error.GeometryWorkLimit;
        index = @intCast(self.nodes.items.len);
        try self.nodes.append(a, undefined);
    } else self.free = self.nodes.items[index].next;
    self.nodes.items[index] = .{ .record = record, .ports = ports, .next = none };
    if (seam.empty()) seam.head = index else self.nodes.items[seam.tail].next = index;
    seam.tail = index;
}

/// A restriction of one parent sheet agrees pointwise on the split.
/// The caller proves strict monotonicity on the entire receiving edge.
/// Only a strictly interior root of that very equation can supply signs.
pub fn lookup(self: *const Frontier, c: *Chart.Context, j: *const Joint, side: u2, span: B, tol: f64) !?Joint.Solution {
    if (side != 0 and side != 3) return null;
    const seam = self.sides[side] orelse return null;
    if (!seam.reuse) return null;
    const key = Key.from(j) orelse return null;
    var i = seam.head;
    while (i != none) {
        try c.debit(1);
        const n = &self.nodes.items[i];
        i = n.next;
        const root = n.record.hit.coordinate;
        if (root.low >= span.high) break;
        if (!Edge.resolved(root, span, tol)) continue;
        const hit = n.record.oriented(key) orelse continue;
        const a = Chart.intersect(hit.over, j.rows[0].domain) orelse continue;
        const b = if (hit.under) |u| Chart.intersect(u, j.rows[1].domain) orelse continue else null;
        c.stats.reused_exits += 1;
        return .{ .coordinate = root, .over = a, .under = b };
    }
    return null;
}
