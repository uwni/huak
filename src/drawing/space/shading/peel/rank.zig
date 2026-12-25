//! Multi-layer smooth patch peeling (`self_ordinal > 0`): given a single-sided
//! `Sheet` and a sheet-continuous region `R` (whose interior is crossed by no
//! boundary edge or silhouette fold of that face side), extracts only the
//! patches belonging to the `r`-th depth sheet `S_r` over `R`.
//!
//! Combines UV-seed anchoring, in-region 2D Newton depth-rank verification
//! with shared-edge UV deduplication, adaptive de Casteljau subdivision for
//! mixed-rank patches (such as Whitney cusps), and 1-ring periodic UV-neighbor
//! closure for boundary-band slivers.
const std = @import("std");
const g = @import("../../../geometry.zig");
const space_shading = @import("../../shading.zig");
const Sheet = @import("../Sheet.zig");
const lattice_nodes = @import("../nodes.zig");
const patches_mod = @import("../patches.zig");
const depth_patch = @import("../depth/patch.zig");
const support = @import("support.zig");
const Shading = space_shading.Shading;
const Output = space_shading.Output;
const Field = space_shading.Field;
const Patch = space_shading.Patch;
const Error = space_shading.Error;
const RegionRequest = space_shading.RegionRequest;
const NodePatch = depth_patch.NodePatch;
const Candidate = support.Candidate;
const RegionMask = support.RegionMask;
const SpatialIndex = support.SpatialIndex;

const SubPatch = struct {
    np: NodePatch,
    uv: [4]g.Point,
    parent: u32,
};

const CandState = enum { pending, kept_whole, rejected, split, sliver };

/// Emits the patches of `sheet` belonging to `req.self_ordinal` over `req`.
pub fn emitRegion(shading: *Shading, sheet: *const Sheet, scratch: std.mem.Allocator, out: *Output, req: RegionRequest) Error!Field {
    const target_rank = req.self_ordinal;
    std.debug.assert(target_rank > 0);

    var candidates: std.ArrayList(Candidate) = .empty;
    var scale: f64 = 1.0;
    for (sheet.cells) |cell| {
        const bounds = cell.bounds orelse continue;
        if (!cell.front or !req.bounds.overlaps(bounds, 0)) continue;
        var cur = cell.patch_head;
        while (cur != Sheet.no_patch) {
            const node = sheet.patch_nodes.items[cur];
            const dp = node.dp;
            if (req.bounds.overlaps(g.BBox.fromSlice(&dp.patch.points), 0)) {
                const cand = try candidates.addOne(scratch);
                cand.dp = dp;
                cand.np.fromDepthInto(dp);
                scale = @max(scale, @abs(cand.np.x_min), @abs(cand.np.x_max), @abs(cand.np.y_min), @abs(cand.np.y_max), @abs(cand.np.z_min), @abs(cand.np.z_max));
            }
            cur = node.next;
        }
    }
    if (candidates.items.len == 0) return .none;

    const index = try SpatialIndex.build(scratch, candidates.items);
    const mask = try RegionMask.init(scratch, req, shading.tolerance);

    const anchored = try scratch.alloc(bool, candidates.items.len);
    @memset(anchored, false);
    try support.anchorSeeds(sheet, candidates.items, &mask, req.seeds, anchored);

    const states = try scratch.alloc(CandState, candidates.items.len);
    @memset(states, .pending);
    var subdiv_stack: std.ArrayList(SubPatch) = .empty;
    var split_kept: std.ArrayList(SubPatch) = .empty;
    var ctx: PeelCtx = .{
        .scratch = scratch,
        .sheet = sheet,
        .candidates = candidates.items,
        .index = &index,
        .mask = &mask,
        .target_rank = target_rank,
        .scale = scale,
    };

    for (candidates.items, 0..) |*cand, ci| {
        const counts = try ctx.sampleRanks(&cand.np, cand.dp.uv, cand.dp.cell);
        if (counts.well_match > 0 and counts.well_miss == 0) {
            states[ci] = .kept_whole;
        } else if (counts.well_miss > 0 and counts.well_match == 0) {
            if (anchored[ci]) {
                states[ci] = .split;
                try subdiv_stack.append(scratch, .{ .np = cand.np, .uv = cand.dp.uv, .parent = @intCast(ci) });
            } else {
                states[ci] = .rejected;
            }
        } else if (counts.well_match > 0 and counts.well_miss > 0) {
            states[ci] = .split;
            try subdiv_stack.append(scratch, .{ .np = cand.np, .uv = cand.dp.uv, .parent = @intCast(ci) });
        } else if (anchored[ci]) {
            states[ci] = .kept_whole;
        } else {
            states[ci] = .sliver;
        }
    }

    const min_size = 0.5 * shading.tolerance;
    while (subdiv_stack.pop()) |item| {
        var child_np: [2]NodePatch = undefined;
        const along_s = item.np.subdivideInto(&child_np);
        const child_uv = support.splitUv(item.uv, along_s);
        for (0..2) |k| {
            const c_box: g.BBox = .{
                .min = .{ .x = child_np[k].x_min, .y = child_np[k].y_min },
                .max = .{ .x = child_np[k].x_max, .y = child_np[k].y_max },
            };
            if (!req.bounds.overlaps(c_box, 0)) continue;
            const counts = try ctx.sampleRanks(&child_np[k], child_uv[k], candidates.items[item.parent].dp.cell);
            if (counts.well_match > 0 and counts.well_miss == 0) {
                try split_kept.append(scratch, .{ .np = child_np[k], .uv = child_uv[k], .parent = item.parent });
            } else if (counts.well_miss > 0 and counts.well_match == 0) {
                continue;
            } else if (counts.well_match > 0 and counts.well_miss > 0) {
                if (child_np[k].canSubdivide(min_size)) {
                    if (split_kept.items.len + subdiv_stack.items.len >= shading.budget) return error.ShadingLimit;
                    try subdiv_stack.append(scratch, .{ .np = child_np[k], .uv = child_uv[k], .parent = item.parent });
                } else if (counts.well_match >= counts.well_miss) {
                    // Sub-tolerance (`<= 0.5 * tolerance`) mixed-rank patch at a
                    // Whitney cusp or silhouette fold: resolve by interior majority.
                    try split_kept.append(scratch, .{ .np = child_np[k], .uv = child_uv[k], .parent = item.parent });
                }
            } else if (counts.near_match > 0 and counts.near_match >= counts.near_miss) {
                try split_kept.append(scratch, .{ .np = child_np[k], .uv = child_uv[k], .parent = item.parent });
            }
        }
    }

    // 1-ring periodic UV adjacency closure for pure boundary-band slivers:
    // accept a sliver if its cell borders a `.kept_whole` cell OR its UV quad
    // adjoins a kept `.split` child (avoiding holes near Whitney cusps without
    // pulling in slivers adjacent to rejected split branches).
    const kept_cell = try scratch.alloc(bool, sheet.cells.len);
    @memset(kept_cell, false);
    for (candidates.items, states) |cand, st| {
        if (st == .kept_whole) kept_cell[cand.dp.cell] = true;
    }
    for (candidates.items, states) |cand, *st| {
        if (st.* != .sliver) continue;
        const ci: i64 = @intCast(cand.dp.cell % sheet.cu);
        const cj: i64 = @intCast(cand.dp.cell / sheet.cu);
        var adjacent = false;
        outer: for ([3]i64{ -1, 0, 1 }) |dj| for ([3]i64{ -1, 0, 1 }) |di| {
            const nb = sheet.cellAt(ci + di, cj + dj) orelse continue;
            if (kept_cell[nb]) {
                adjacent = true;
                break :outer;
            }
        };
        if (!adjacent) {
            for (split_kept.items) |kept| {
                const kept_cell_id = candidates.items[kept.parent].dp.cell;
                if (support.uvQuadsAdjoin(sheet, cand.dp.cell, cand.dp.uv, kept_cell_id, kept.uv)) {
                    adjacent = true;
                    break;
                }
            }
        }
        st.* = if (adjacent) .kept_whole else .rejected;
    }

    // Gather skirts of kept patches and kept split parents.
    var emitted_skirts: std.ArrayList(Patch) = .empty;
    var kept_whole_count: usize = 0;
    for (candidates.items, states, 0..) |cand, st, ci| {
        if (st == .kept_whole) {
            kept_whole_count += 1;
            for (sheet.skirts.items[cand.dp.skirt_start..][0..cand.dp.skirt_len]) |sp| {
                if (req.bounds.overlaps(g.BBox.fromSlice(&sp.patch.points), 0)) try emitted_skirts.append(scratch, sp.patch);
            }
        } else if (st == .split and cand.dp.skirt_len > 0) {
            for (sheet.skirts.items[cand.dp.skirt_start..][0..cand.dp.skirt_len]) |sp| {
                const sbox = g.BBox.fromSlice(&sp.patch.points);
                if (!req.bounds.overlaps(sbox, 0)) continue;
                const matches_kept = for (split_kept.items) |kept| {
                    if (kept.parent != ci) continue;
                    const kbox: g.BBox = .{
                        .min = .{ .x = kept.np.x_min, .y = kept.np.y_min },
                        .max = .{ .x = kept.np.x_max, .y = kept.np.y_max },
                    };
                    if (sbox.overlaps(kbox, 0)) break true;
                } else false;
                if (matches_kept) try emitted_skirts.append(scratch, sp.patch);
            }
        }
    }

    const total = emitted_skirts.items.len + kept_whole_count + split_kept.items.len;
    if (total == 0) return .none;
    if (total > shading.budget) return error.ShadingLimit;
    const start = out.patches.items.len;
    try out.patches.ensureUnusedCapacity(shading.allocator, total);
    for (emitted_skirts.items) |sp| out.patches.appendAssumeCapacity(sp);
    for (candidates.items, states) |cand, st| {
        if (st == .kept_whole) out.patches.appendAssumeCapacity(cand.dp.patch);
    }
    for (split_kept.items) |*kept| kept.np.toPatchInto(out.patches.addOneAssumeCapacity());
    shading.budget -= total;
    return .{ .patches = .{ .start = start, .count = total } };
}

const SampleCounts = struct {
    well_match: usize = 0,
    well_miss: usize = 0,
    near_match: usize = 0,
    near_miss: usize = 0,
};

const DepthHit = struct { uv: g.Point, z: f64, cell: u32 };

const PeelCtx = struct {
    scratch: std.mem.Allocator,
    sheet: *const Sheet,
    candidates: []const Candidate,
    index: *const SpatialIndex,
    mask: *const RegionMask,
    target_rank: usize,
    scale: f64,
    cuts: std.ArrayList(f64) = .empty,
    hits: std.ArrayList(DepthHit) = .empty,

    fn sampleRanks(self: *PeelCtx, np: *const NodePatch, uv_corners: [4]g.Point, self_cell: u32) Error!SampleCounts {
        const probes = [4]f64{ 0.05, 0.35, 0.65, 0.95 };
        var counts: SampleCounts = .{};
        for (probes) |s| for (probes) |t| {
            if (try self.probeParam(np, uv_corners, self_cell, s, t, &counts)) return counts;
        };
        if (counts.well_match > 0 or counts.well_miss > 0) return counts;

        // When a slanted or high-aspect-ratio patch clips a thin corner/strip of R,
        // coarse 4x4 probes can step over R ∩ np. Intersect isoparametric curves
        // of `np` directly with R's boundary chords so every interior sub-interval
        // midpoint lands strictly on `np` inside `R`.
        for ([2]bool{ true, false }) |along_s| {
            for ([3]f64{ 0.15, 0.5, 0.85 }) |fixed| {
                try support.isocurveCrossings(self.scratch, np, self.mask.band.pieces, along_s, fixed, &self.cuts);
                const cuts = self.cuts.items;
                if (cuts.len <= 2) continue;
                for (0..cuts.len - 1) |k| {
                    if (cuts[k + 1] - cuts[k] <= 1e-9) continue;
                    const mid = 0.5 * (cuts[k] + cuts[k + 1]);
                    const s = if (along_s) mid else fixed;
                    const t = if (along_s) fixed else mid;
                    if (try self.probeParam(np, uv_corners, self_cell, s, t, &counts)) return counts;
                }
            }
        }
        return counts;
    }

    fn probeParam(self: *PeelCtx, np: *const NodePatch, uv_corners: [4]g.Point, self_cell: u32, s: f64, t: f64, counts: *SampleCounts) Error!bool {
        const pt = depth_patch.evalPoint(np, s, t);
        const class = try self.mask.classify(.{ .x = pt[0], .y = pt[1] });
        if (class == .outside) return false;
        const uv_self = patches_mod.bilinear(uv_corners, s, t);
        const matched = (try self.rankAt(pt[0], pt[1], pt[2], uv_self, self_cell)) == self.target_rank;
        if (class == .well_interior) {
            if (matched) counts.well_match += 1 else counts.well_miss += 1;
        } else {
            if (matched) counts.near_match += 1 else counts.near_miss += 1;
        }
        return counts.well_match > 0 and counts.well_miss > 0;
    }

    /// Counts distinct sheets strictly in front of `(x, y, z)`, early-exiting
    /// as soon as the count exceeds `self.target_rank`.
    fn rankAt(self: *PeelCtx, x: f64, y: f64, z: f64, uv_self: g.Point, self_cell: u32) error{OutOfMemory}!usize {
        const eps = 1e-9 * self.scale;
        const eps_z = 1e-9 * self.scale;
        var lo: usize = 0;
        var hi: usize = self.index.by_x.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.candidates[self.index.by_x[mid]].np.x_min <= x + eps) lo = mid + 1 else hi = mid;
        }

        self.hits.clearRetainingCapacity();
        var k = lo;
        while (k > 0) {
            k -= 1;
            if (self.index.prefix_xmax[k] < x - eps) break;
            const q = &self.candidates[self.index.by_x[k]];
            if (q.np.x_max < x - eps or y < q.np.y_min - eps or y > q.np.y_max + eps) continue;
            if (q.np.z_max <= z + eps_z) continue;
            const hit = depth_patch.invertPatchHit(&q.np, x, y, self.scale) orelse continue;
            if (hit.z <= z + eps_z) continue;
            const uv_q = patches_mod.bilinear(q.dp.uv, hit.s, hit.t);
            if (sameSheetHit(self.sheet, q.dp.cell, uv_q, hit.z, self_cell, uv_self, z, self.scale)) continue;
            var dup = false;
            for (self.hits.items) |prev| {
                if (sameSheetHit(self.sheet, q.dp.cell, uv_q, hit.z, prev.cell, prev.uv, prev.z, self.scale)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            try self.hits.append(self.scratch, .{ .uv = uv_q, .z = hit.z, .cell = q.dp.cell });
            if (self.hits.items.len > self.target_rank) return self.hits.items.len;
        }
        return self.hits.items.len;
    }
};

/// Two hits at the same screen `(x, y)` represent the same sheet intersection
/// (e.g., on a shared patch edge or T-junction) only if they lie in the same
/// or 1-ring adjacent UV cells and coincide in unwrapped `(u, v)` and depth.
fn sameSheetHit(sheet: *const Sheet, cell_a: u32, uv_a: g.Point, za: f64, cell_b: u32, uv_b: g.Point, zb: f64, scale: f64) bool {
    const ai: i64 = @intCast(cell_a % sheet.cu);
    const aj: i64 = @intCast(cell_a / sheet.cu);
    const bi: i64 = @intCast(cell_b % sheet.cu);
    const bj: i64 = @intCast(cell_b / sheet.cu);
    if (!support.cellNear(sheet, ai, aj, bi, bj)) return false;
    if (@abs(za - zb) > 1e-4 * scale) return false;
    const hu = @max(support.cellSpan(sheet.edges[0], ai), support.cellSpan(sheet.edges[0], bi));
    const hv = @max(support.cellSpan(sheet.edges[1], aj), support.cellSpan(sheet.edges[1], bj));
    const near_b = lattice_nodes.near(sheet, uv_a, uv_b);
    return @abs(near_b.x - uv_a.x) <= 2e-2 * hu and @abs(near_b.y - uv_a.y) <= 2e-2 * hv;
}
