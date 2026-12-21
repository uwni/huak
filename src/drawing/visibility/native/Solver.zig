//! Ordered bisection of projected boxes. Each concurrent subtree owns
//! a workspace. All subtrees borrow the same immutable material data.
const std = @import("std");
const g = @import("../../geometry.zig");
const Ribbon = @import("../../pen/Ribbon.zig");
const Visibility = @import("../../Visibility.zig");
const Chart = @import("Chart.zig");
const Cell = @import("Cell.zig");
const Arrangement = @import("Arrangement.zig");
const Boundary = @import("Boundary.zig");
const Frontier = @import("Frontier.zig");
const Solver = @This();
cell: Cell,
options: Visibility.Options,
branches: *const Ribbon.Branches,
seeds: std.ArrayList(Chart) = .empty,
boundary: Boundary = .{},
arr: Arrangement = .{},

pub fn deinit(self: *Solver) void {
    const a = self.cell.a;
    self.arr.deinit(a);
    self.seeds.deinit(a);
    self.boundary.deinit(a);
    self.cell.deinit();
}

fn resolve(self: *Solver, box: g.BBox, candidates: []const Chart) !void {
    // Only assemble a joint arrangement of potentially coincident
    // patches. Once charts are transported, the inherited proofs
    // carry a tighter restriction than their original boxes.
    var common = box;
    for (candidates) |seed| {
        if (seed.sheet != 0) continue;
        const group = self.branches.forPatch(seed.patch);
        var xy = group[0].xy;
        for (group[1..]) |*b| xy = xy.unite(b.xy);
        common.min.x = @max(common.min.x, xy.min.x);
        common.min.y = @max(common.min.y, xy.min.y);
        common.max.x = @min(common.max.x, xy.max.x);
        common.max.y = @min(common.max.y, xy.max.y);
        if (common.min.x > common.max.x or common.min.y > common.max.y) {
            self.cell.views.clearRetainingCapacity();
            return error.Refine;
        }
    }
    try self.cell.build(box, candidates);
    self.cell.ctx.stats.candidates += self.cell.rules.items.len;
    try self.arr.resolve(&self.cell, box, self.options, &self.boundary);
}

/// A fold or subdivision is not a stroke end. Coalesce adjacent
/// closures before certifying the normal rows. Separate windows
/// only across a proven gap in the entire projected material.
pub fn retain(self: *Solver, seed: Chart, box: g.BBox) !void {
    const branches = self.branches.forPatch(seed.patch);
    try self.cell.ctx.debit(branches.len - 1);
    var window: ?Chart = null;
    for (branches) |*branch| {
        const t = branch.time();
        if (t.high < seed.t.low) continue;
        if (t.low > seed.t.high) break;
        if (!branch.xy.overlaps(box, 0)) continue;
        const r = self.cell.ctx.ribbon;
        if (r.patches[seed.patch].chord(r)) |d| {
            const interval = Chart.box(box).dot(d.direction().right());
            if (interval.high < d.slab.low or interval.low > d.slab.high) continue;
        }
        // Restricted charts carry the parent's physical stops.
        // A branch decomposition must not introduce another trim.
        if (seed.sheet != 0) return self.seeds.append(self.cell.a, seed);
        const lo = @max(t.low, seed.t.low);
        const hi = @min(t.high, seed.t.high);
        if (lo >= hi) continue;
        if (window) |*w| {
            if (w.t.high >= lo) {
                w.t.high = @max(w.t.high, hi);
                continue;
            }
            try self.seeds.append(self.cell.a, w.*);
        }
        window = .{ .patch = seed.patch, .t = .{ .low = lo, .high = hi } };
    }
    if (window) |w| try self.seeds.append(self.cell.a, w);
}

/// A tile owns all subcells smaller than the material footprint.
/// Partition boundaries are independent of the number of workers.
/// Keep shared witness streams and first-survivor searches together.
fn independent(self: *const Solver, box: g.BBox, seeds: []const Chart) bool {
    const sides = self.arr.frontier.sides;
    for ([_]u2{ 0, 3 }) |side| if (sides[side]) |s| {
        if (s.reuse) return false;
    };
    const r = self.cell.ctx.ribbon;
    for (seeds) |seed| {
        const patch = r.patches[seed.patch];
        if (@max(box.width(), box.height()) <= 2 * patch.width(r).outer) return false;
    }
    return true;
}

fn witnessed(self: *const Solver, seeds: []const Chart) bool {
    const stencil = self.cell.stencil orelse return true;
    const flags = stencil.seen orelse return true;
    for (seeds) |seed| if (!flags[self.cell.ctx.ribbon.patches[seed.patch].path]) return false;
    return true;
}

const Pair = struct {
    parts: [2]*Solver,
    boxes: [2]g.BBox,
    start: usize,
    n: usize,
    depth: usize,
    failure: [2]?anyerror = @splat(null),

    fn run(pair: *Pair, i: usize) bool {
        const first = if (i == 0) pair.start else 0;
        pair.parts[i].visit(pair.boxes[i], first, first + pair.n, pair.depth) catch |err| {
            pair.failure[i] = err;
        };
        return true;
    }
};

fn split(self: *Solver, boxes: [2]g.BBox, begin: [2]usize, n: usize, depth: usize, side: u2, seam: *Frontier.Seam) !void {
    const a = self.cell.a;
    const ctx = self.cell.ctx;
    const work = ctx.remaining;
    const inherited = ctx.sheets;
    var local = ctx.*;
    local.stats = .{};
    const workers = self.options.workers;
    self.options.workers = workers.nested(2);
    defer self.options.workers = workers;
    var other = Solver{ .cell = .{ .a = a, .ctx = &local, .policy = self.cell.policy }, .options = self.options, .branches = self.branches };
    defer other.deinit();
    if (self.cell.stencil != null) other.cell.stencil = .{};
    try other.seeds.appendSlice(a, self.seeds.items[begin[1]..][0..n]);
    const sides = &self.arr.frontier.sides;
    const saved = sides.*;
    defer sides.* = saved;
    var external: [4]Frontier.Seam = @splat(.{ .deferred = true, .reuse = false });
    sides[side ^ 2] = seam;
    for (sides, &external, &other.arr.frontier.sides) |target, *storage, *dest| {
        if (target != null) dest.* = storage;
    }
    sides.* = saved;
    sides[side] = seam;
    var pair = Pair{ .parts = .{ self, &other }, .boxes = boxes, .start = begin[0], .n = n, .depth = depth };
    try workers.run(2, &pair, Pair.run);
    for (pair.failure) |fail| if (fail) |err| return err;
    try ctx.debit(work - local.remaining);
    inline for (@typeInfo(Visibility.Stats).@"struct".field_names) |name| {
        const dst = &@field(ctx.stats, name);
        const x = @field(local.stats, name);
        if (comptime std.mem.eql(u8, name, "peak_frontier")) dst.* = @max(dst.*, x) else dst.* += x;
    }
    sides.* = saved;
    sides[side ^ 2] = seam;
    const base = try self.boundary.merge(a, &other.boundary, self.options.max_vertices);
    try self.arr.frontier.merge(a, &other.arr.frontier, base, inherited, boxes[1], &self.boundary, ctx);
}

pub fn visit(self: *Solver, box: g.BBox, first: usize, last: usize, depth: usize) anyerror!void {
    const ctx = self.cell.ctx;
    try ctx.debit(1 + last - first);
    ctx.stats.intervals += 1;
    const start = self.seeds.items.len;
    defer self.seeds.shrinkRetainingCapacity(start);
    for (first..last) |i| try self.retain(self.seeds.items[i], box);
    if (start == self.seeds.items.len) return;
    self.resolve(box, self.seeds.items[start..]) catch |err| {
        if (err != error.Refine) return err;
        if (depth >= 2 * self.options.max_depth) return error.UnresolvedTopology;
        // Stagger axes so common grid-aligned inputs are not forced
        // onto subdivision vertices. No decision uses this fraction.
        var left = box;
        var right = box;
        if (box.width() > box.height()) {
            const m = std.math.lerp(box.min.x, box.max.x, @sqrt(2.0) / 3.0);
            if (!(box.min.x < m and m < box.max.x)) return error.PrecisionRange;
            left.max.x = m;
            right.min.x = m;
        } else {
            const m = std.math.lerp(box.min.y, box.max.y, 1 - @sqrt(2.0) / 3.0);
            if (!(box.min.y < m and m < box.max.y)) return error.PrecisionRange;
            left.max.y = m;
            right.min.y = m;
        }
        const children = [_]g.BBox{ left, right };
        var begin = [_]usize{ start, start };
        var n = self.seeds.items.len - start;
        if (self.cell.views.items.len != 0) {
            self.seeds.shrinkRetainingCapacity(start);
            n = self.cell.views.items.len;
            try self.seeds.ensureUnusedCapacity(self.cell.a, 2 * n);
            for (children, &begin) |child, *first_seed| {
                first_seed.* = self.seeds.items.len;
                const p = Chart.box(child);
                for (self.cell.views.items) |*v| self.seeds.appendAssumeCapacity(v.child(p));
            }
        } else {
            for (self.seeds.items[start..]) |*seed| seed.transported = false;
        }
        const side: u2 = if (left.max.x != box.max.x) 1 else 2;
        const independent_split = self.independent(box, self.seeds.items[begin[0]..][0..n]);
        var seam: Frontier.Seam = .{ .reuse = !independent_split };
        defer self.arr.frontier.release(&seam);
        const sides = &self.arr.frontier.sides;
        if (independent_split and self.options.workers.limit(2) > 1 and self.witnessed(self.seeds.items[begin[0]..][0..n])) {
            try self.split(children, begin, n, depth + 1, side, &seam);
        } else for (children, [_]u2{ side, side ^ 2 }, begin) |child, edge, offset| {
            const saved = sides[edge];
            sides[edge] = &seam;
            defer sides[edge] = saved;
            try self.visit(child, offset, offset + n, depth + 1);
        }
        if (!seam.empty()) return error.UnresolvedTopology;
    };
}
