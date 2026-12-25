//! Support structures for multi-layer patch peeling (`rank_peel.zig`):
//! 2D region interior/boundary classification, x-sweep candidate index, and
//! arrangement-cell UV-seed anchoring.
const std = @import("std");
const g = @import("../../../geometry.zig");
const Path = @import("../../../path/Path.zig");
const patch_mesh = @import("../../../patches.zig");
const windingAt = @import("../../../region/root.zig").windingAt;
const space_shading = @import("../../shading.zig");
const Sheet = @import("../Sheet.zig");
const lattice_nodes = @import("../nodes.zig");
const patches_mod = @import("../patches.zig");
const depth_patch = @import("../depth/patch.zig");
const RegionRequest = space_shading.RegionRequest;
const Error = space_shading.Error;
const DepthPatch = patches_mod.DepthPatch;
const NodePatch = depth_patch.NodePatch;

pub const Candidate = struct {
    dp: *const DepthPatch,
    np: NodePatch,
};

pub const PointClass = enum { outside, near_boundary, well_interior };

pub const RegionMask = struct {
    bounds: g.BBox,
    path: Path,
    band: patch_mesh.Outline,
    margin: f64,

    pub fn init(scratch: std.mem.Allocator, req: RegionRequest, tolerance: f64) Error!RegionMask {
        const outline = req.outline orelse return error.InvalidOutline;
        const margin = 2 * tolerance;
        const band = patch_mesh.Outline.init(scratch, outline.segments.view(), margin) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.GeometryWorkLimit => error.ShadingLimit,
            else => error.InvalidOutline,
        };
        return .{
            .bounds = req.bounds,
            .path = outline,
            .band = band,
            .margin = margin,
        };
    }

    pub fn classify(self: *const RegionMask, p: g.Point) Error!PointClass {
        if (!self.bounds.contains(p)) return .outside;
        const w = windingAt(self.path, p) catch return error.InvalidOutline;
        if (w == 0) return .outside;
        return if (self.band.near(p)) .near_boundary else .well_interior;
    }
};

pub const SpatialIndex = struct {
    by_x: []u32,
    prefix_xmax: []f64,

    pub fn build(scratch: std.mem.Allocator, candidates: []const Candidate) !SpatialIndex {
        const n = candidates.len;
        const by_x = try scratch.alloc(u32, n);
        for (by_x, 0..) |*slot, i| slot.* = @intCast(i);
        std.mem.sort(u32, by_x, candidates, struct {
            fn less(all: []const Candidate, a: u32, b: u32) bool {
                return all[a].np.x_min < all[b].np.x_min;
            }
        }.less);
        const prefix_xmax = try scratch.alloc(f64, n);
        var running = -std.math.inf(f64);
        for (by_x, prefix_xmax) |idx, *dst| {
            running = @max(running, candidates[idx].np.x_max);
            dst.* = running;
        }
        return .{ .by_x = by_x, .prefix_xmax = prefix_xmax };
    }
};

pub fn splitUv(c: [4]g.Point, along_s: bool) [2][4]g.Point {
    if (along_s) {
        const m01 = c[0].add(c[1]).scale(0.5);
        const m32 = c[3].add(c[2]).scale(0.5);
        return .{ .{ c[0], m01, m32, c[3] }, .{ m01, c[1], c[2], m32 } };
    }
    const m03 = c[0].add(c[3]).scale(0.5);
    const m12 = c[1].add(c[2]).scale(0.5);
    return .{ .{ c[0], c[1], m12, m03 }, .{ m03, m12, c[2], c[3] } };
}

/// Collects sorted parameter values `t in [0, 1]` where an isoparametric curve
/// of `np` (`along_s == true`: `(t, fixed)`, else `(fixed, t)`) crosses `pieces`,
/// bracketed by `0` and `1`, so every sub-interval midpoint probes `R ∩ np`
/// directly in patch parameter space regardless of patch aspect ratio or slant.
pub fn isocurveCrossings(scratch: std.mem.Allocator, np: *const NodePatch, pieces: []const [2]g.Point, along_s: bool, fixed: f64, out: *std.ArrayList(f64)) error{OutOfMemory}!void {
    const segs = 4;
    var pts: [segs + 1]g.Point = undefined;
    for (0..segs + 1) |k| {
        const u = @as(f64, @floatFromInt(k)) / segs;
        const p = depth_patch.evalPoint(np, if (along_s) u else fixed, if (along_s) fixed else u);
        pts[k] = .{ .x = p[0], .y = p[1] };
    }
    out.clearRetainingCapacity();
    try out.appendSlice(scratch, &.{ 0, 1 });
    for (0..segs) |k| {
        const a = pts[k];
        const b = pts[k + 1];
        const ab = b.sub(a);
        const x_lo = @min(a.x, b.x);
        const x_hi = @max(a.x, b.x);
        const y_lo = @min(a.y, b.y);
        const y_hi = @max(a.y, b.y);
        const param0 = @as(f64, @floatFromInt(k)) / segs;
        const du = 1.0 / @as(f64, segs);
        for (pieces) |seg| {
            const c0 = seg[0];
            const c1 = seg[1];
            if (@max(c0.x, c1.x) < x_lo or @min(c0.x, c1.x) > x_hi) continue;
            if (@max(c0.y, c1.y) < y_lo or @min(c0.y, c1.y) > y_hi) continue;
            const cd = c1.sub(c0);
            const den = ab.cross(cd);
            if (!(@abs(den) > 1e-18)) continue;
            const ac = c0.sub(a);
            const t_ab = ac.cross(cd) / den;
            const t_cd = ac.cross(ab) / den;
            if (t_ab < 0 or t_ab > 1 or t_cd < 0 or t_cd > 1) continue;
            try out.append(scratch, param0 + du * t_ab);
        }
    }
    std.mem.sort(f64, out.items, {}, std.sort.asc(f64));
}

pub fn cellSpan(edges: []const f64, idx: i64) f64 {
    const u: usize = @intCast(idx);
    return @max(edges[u + 1] - edges[u], 1e-12);
}

/// Whether two UV quads lie in the same or 1-ring periodic adjacent cells and
/// touch or overlap in unwrapped `(u, v)` within cell-scaled tolerance.
pub fn uvQuadsAdjoin(sheet: *const Sheet, a_cell: u32, a_uv: [4]g.Point, b_cell: u32, b_uv: [4]g.Point) bool {
    const ai: i64 = @intCast(a_cell % sheet.cu);
    const aj: i64 = @intCast(a_cell / sheet.cu);
    const bi: i64 = @intCast(b_cell % sheet.cu);
    const bj: i64 = @intCast(b_cell / sheet.cu);
    if (!cellNear(sheet, ai, aj, bi, bj)) return false;
    const base = a_uv[0];
    var a_box = g.BBox.fromPoint(base);
    for (a_uv[1..]) |p| a_box = a_box.include(p);
    var b_box = g.BBox.fromPoint(lattice_nodes.near(sheet, base, b_uv[0]));
    for (b_uv[1..]) |p| b_box = b_box.include(lattice_nodes.near(sheet, base, p));
    const tol_u = 1e-3 * @max(cellSpan(sheet.edges[0], ai), cellSpan(sheet.edges[0], bi));
    const tol_v = 1e-3 * @max(cellSpan(sheet.edges[1], aj), cellSpan(sheet.edges[1], bj));
    return a_box.max.x + tol_u >= b_box.min.x and b_box.max.x + tol_u >= a_box.min.x and
        a_box.max.y + tol_v >= b_box.min.y and b_box.max.y + tol_v >= a_box.min.y;
}

pub fn anchorSeeds(sheet: *const Sheet, candidates: []const Candidate, mask: *const RegionMask, seeds: []const g.Point, anchored: []bool) !void {
    // Maximum allowed normalized UV distance from a seed to its anchored
    // patch's straight UV quad (accommodates curved contour-chord bow while
    // rejecting unrelated neighbor patches at pinched region vertices).
    const max_norm_dist: f64 = 0.15;
    for (seeds) |raw_seed| {
        const seed = wrapToDomain(sheet, raw_seed);
        const ci = findSpan(sheet.edges[0], seed.x);
        const cj = findSpan(sheet.edges[1], seed.y);
        var best_idx: ?usize = null;
        var best_dist = max_norm_dist;
        for (candidates, 0..) |*cand, idx| {
            const p_ci: i64 = @intCast(cand.dp.cell % sheet.cu);
            const p_cj: i64 = @intCast(cand.dp.cell / sheet.cu);
            if (!cellNear(sheet, p_ci, p_cj, @intCast(ci), @intCast(cj))) continue;
            const hu = cellSpan(sheet.edges[0], p_ci);
            const hv = cellSpan(sheet.edges[1], p_cj);
            const base = cand.dp.uv[0];
            const local = lattice_nodes.near(sheet, base, seed);
            var norm_uv: [4]g.Point = undefined;
            for (cand.dp.uv, &norm_uv) |c_pt, *dst| {
                dst.* = .{ .x = (c_pt.x - base.x) / hu, .y = (c_pt.y - base.y) / hv };
            }
            const norm_p: g.Point = .{ .x = (local.x - base.x) / hu, .y = (local.y - base.y) / hv };
            const res = uvQuadLocate(norm_uv, norm_p);
            if (res.dist <= best_dist) {
                const pt = depth_patch.evalPoint(&cand.np, res.s, res.t);
                if (try mask.classify(.{ .x = pt[0], .y = pt[1] }) != .outside) {
                    best_dist = res.dist;
                    best_idx = idx;
                }
            }
        }
        if (best_idx) |idx| anchored[idx] = true;
    }
}

fn wrapToDomain(sheet: *const Sheet, uv: g.Point) g.Point {
    var x = uv.x;
    var y = uv.y;
    if (sheet.period[0] > 0) x = sheet.u[0] + @mod(x - sheet.u[0], sheet.period[0]);
    if (sheet.period[1] > 0) y = sheet.v[0] + @mod(y - sheet.v[0], sheet.period[1]);
    return .{ .x = x, .y = y };
}

fn findSpan(edges: []const f64, val: f64) usize {
    const count = edges.len - 1;
    if (val <= edges[0]) return 0;
    if (val >= edges[count]) return count - 1;
    var lo: usize = 0;
    var hi: usize = count;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (edges[mid] <= val) lo = mid else hi = mid;
    }
    return lo;
}

pub fn cellNear(sheet: *const Sheet, a_i: i64, a_j: i64, b_i: i64, b_j: i64) bool {
    const cu: i64 = @intCast(sheet.cu);
    const cv: i64 = @intCast(sheet.cv);
    var di = @abs(a_i - b_i);
    if (sheet.period[0] > 0) di = @min(di, @as(u64, @intCast(cu)) - di);
    var dj = @abs(a_j - b_j);
    if (sheet.period[1] > 0) dj = @min(dj, @as(u64, @intCast(cv)) - dj);
    return di <= 1 and dj <= 1;
}

const QuadLoc = struct { s: f64, t: f64, dist: f64 };

fn uvQuadLocate(uv: [4]g.Point, p: g.Point) QuadLoc {
    const t0 = triLocate(uv[0], uv[1], uv[2], .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, p);
    const t1 = triLocate(uv[0], uv[2], uv[3], .{ 0, 0 }, .{ 1, 1 }, .{ 0, 1 }, p);
    return if (t0.dist <= t1.dist) t0 else t1;
}

fn triLocate(a: g.Point, b: g.Point, c: g.Point, st_a: [2]f64, st_b: [2]f64, st_c: [2]f64, p: g.Point) QuadLoc {
    const ab = b.sub(a);
    const ac = c.sub(a);
    const area = ab.cross(ac);
    if (!(@abs(area) > 1e-24)) {
        return .{ .s = st_a[0], .t = st_a[1], .dist = p.sub(a).norm() };
    }
    const wa = b.sub(p).cross(c.sub(p)) / area;
    const wb = c.sub(p).cross(a.sub(p)) / area;
    const wc = 1 - wa - wb;
    if (wa >= -1e-6 and wb >= -1e-6 and wc >= -1e-6) {
        return .{
            .s = std.math.clamp(wa * st_a[0] + wb * st_b[0] + wc * st_c[0], 0, 1),
            .t = std.math.clamp(wa * st_a[1] + wb * st_b[1] + wc * st_c[1], 0, 1),
            .dist = 0,
        };
    }
    const ca = std.math.clamp(wa, 0, 1);
    const cb = std.math.clamp(wb, 0, 1);
    const cc = std.math.clamp(wc, 0, 1);
    const sum = ca + cb + cc;
    const na = if (sum > 0) ca / sum else 1.0 / 3.0;
    const nb = if (sum > 0) cb / sum else 1.0 / 3.0;
    const nc = if (sum > 0) cc / sum else 1.0 / 3.0;
    const closest = a.scale(na).add(b.scale(nb)).add(c.scale(nc));
    return .{
        .s = na * st_a[0] + nb * st_b[0] + nc * st_c[0],
        .t = na * st_a[1] + nb * st_b[1] + nc * st_c[1],
        .dist = p.sub(closest).norm(),
    };
}
