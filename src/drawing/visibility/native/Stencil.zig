//! A stroke clip is defined only on the original ink. Extend the
//! knockout into the surrounding clearance band to avoid two coincident
//! antialiased edges. The expansion can never cover a surviving sheet.
//! For every real ink point, either another path won or a permitted
//! halo defeated its sheet, or the point survives. Thus the intersection
//! of the original stroke with this clip is exactly its visible region.
const std = @import("std");
const Cell = @import("Cell.zig");
const B = @import("../../algebra.zig").Bounds;
const Ribbon = @import("../../pen/Ribbon.zig");
const Stencil = @This();
const Allocator = std.mem.Allocator;

const Target = struct {
    limits: [2]Cell.Literal,
    erased: u64 = 0,
};

/// Only the root search needs witnesses. A parallel task starts
/// after all its sources have survivors and owns no per-path table.
seen: ?[]bool = null,
targets: std.ArrayList(Target) = .empty,

pub fn deinit(self: *Stencil, a: Allocator) void {
    self.targets.deinit(a);
    if (self.seen) |flags| a.free(flags);
}

pub fn witnessed(self: *const Stencil, path: u32) bool {
    return if (self.seen) |flags| flags[path] else true;
}

/// Strictly interior, regular material points project to open sets.
/// Keep the entire outward-rounded image for all visibility tests.
fn interior(r: *const Ribbon, id: usize, t: f64) !?Ribbon.Projection {
    var tile = (try r.tile(id, .ink)) orelse return null;
    const u = std.math.lerp(tile.u.low, tile.u.high, 0.5);
    if (!(t > tile.t.low and t < tile.t.high and u > tile.u.low and u < tile.u.high)) return null;
    tile.t = .point(t);
    tile.u = .point(u);
    const p = try r.projection(tile);
    const j = p.jacobian orelse return null;
    return if (j.finite() and !j.contains(0)) p else null;
}

/// Prove positive-area visibility before partitioning. Overlapping
/// boxes on other paths must lie strictly below the witness. On its
/// own path only a halo can remove it. Ignore authorizations here:
/// even the unrestricted set of competitors must be harmless.
///
/// Cap speculative comparisons at the cost of a balanced hierarchy
/// walk per branch (one level per index bit). An inconclusive path
/// retains its full visibility label in the arrangement.
pub fn discover(self: *Stencil, cell: *Cell, branches: *const Ribbon.Branches) !void {
    const count = branches.items.items.len;
    if (count == 0) return;
    const ctx = cell.ctx;
    const r = ctx.ribbon;
    var remaining = count *| (1 + @as(usize, std.math.log2_int(usize, count)));
    for (r.patches, 0..) |patch, id| {
        if (self.witnessed(patch.path)) continue;
        candidate: for (branches.forPatch(id)) |*b| {
            try ctx.debit(1);
            const time = b.time();
            const t = std.math.lerp(time.low, time.high, 0.5);
            const p = try interior(r, id, t) orelse continue;
            const src = patch.clockRange(r, .point(t));
            const z = try ctx.lift.heightRange(src.from, src.end);
            for (r.patches, 0..) |q, k| for (branches.forPatch(k)) |*other| {
                if (remaining == 0) return;
                remaining -= 1;
                try ctx.debit(1);
                if (!p.xy.overlaps(other.xy, 0)) continue;
                const span = q.clockRange(r, other.time());
                const h = try ctx.lift.heightRange(span.from, span.end);
                const allowance = if (q.path == patch.path) margin(q.width(r)) else 0;
                if (B.up(h.high - z.low) >= allowance) continue :candidate;
            };
            self.seen.?[patch.path] = true;
            break;
        }
    }
}

/// A sheet can only hide itself via another preimage. When all
/// sheets are from one owner, an upper bound on the height spread
/// excludes all halo comparisons at once.
pub fn irrelevant(self: *Stencil, cell: *const Cell) !bool {
    const views = cell.views.items;
    if (views.len == 0) return true;
    const r = cell.ctx.ribbon;
    const path = r.patches[views[0].chart.patch].path;
    const single = views.len == 1 and !views[0].chart.uncertain;
    var z = views[0].height.value;
    var threshold = margin(r.patches[views[0].chart.patch].width(r));
    for (views[1..]) |*v| {
        if (r.patches[v.chart.patch].path != path) return false;
        threshold = @min(threshold, margin(r.patches[v.chart.patch].width(r)));
        z = z.hull(v.height.value);
    }
    if (!single and B.up(z.high - z.low) > threshold) return false;
    if (!self.witnessed(path)) {
        // A regular interior patch point in this cell proves a
        // positive-area survivor by the inverse function theorem.
        // Only forward evaluation is needed. Failure to witness
        // says nothing about coverage.
        const xy = cell.projection;
        for (views) |*v| {
            try cell.ctx.debit(1);
            const p = try interior(r, v.chart.patch, std.math.lerp(v.chart.t.low, v.chart.t.high, 0.5)) orelse continue;
            if (xy.x.low < p.xy.min.x and xy.y.low < p.xy.min.y and xy.x.high > p.xy.max.x and xy.y.high > p.xy.max.y) {
                self.seen.?[path] = true;
                break;
            }
        }
    }
    return self.witnessed(path);
}

fn margin(w: Ribbon.Width) f64 {
    return if (w.radius == w.outer) std.math.inf(f64) else B.point(w.radius).divPositive(.point(w.outer)).low;
}

/// Record only facts about open sectors, never temporary changes
/// inside a simultaneous event.
pub fn witness(self: *Stencil, cell: *const Cell, sectors: u64) void {
    const flags = self.seen orelse return;
    for (cell.terms.items[0..cell.inks]) |*t| {
        if (t.visible & sectors != 0) flags[t.source.path] = true;
    }
}

pub fn removed(self: *const Stencil, cell: *const Cell, path: u32, visible: u64, comptime cube: bool) u64 {
    var erased: u64 = 0;
    for (cell.terms.items[0..cell.inks], self.targets.items) |*t, *target| {
        if (t.source.path == path) {
            const footprint = cell.presence(t.sections().* ++ target.limits, cube);
            erased |= footprint & target.erased;
        }
    }
    return erased & ~visible;
}
