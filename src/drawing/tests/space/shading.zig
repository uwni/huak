//! Unit tests for multi-layer smooth shading: depth-rank peeling (`rank_peel`),
//! support utilities (`peel_support`), and shared two-sided `pair.build`.
const std = @import("std");
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const shading = @import("../../space/shading.zig");
const Sheet = @import("../../space/shading/Sheet.zig");
const pair = @import("../../space/shading/pair.zig");
const patches = @import("../../space/shading/patches.zig");
const depth_patch = @import("../../space/shading/depth_patch.zig");
const rank_peel = @import("../../space/shading/rank_peel.zig");
const support = @import("../../space/shading/peel_support.zig");
const DepthPatch = patches.DepthPatch;
const Shading = shading.Shading;
const Output = shading.Output;
const t = std.testing;

fn rectPath(a: std.mem.Allocator, x0: f64, y0: f64, x1: f64, y1: f64) !Path {
    var p = Path.init(a);
    try p.moveTo(.{ .x = x0, .y = y0 });
    try p.lineTo(.{ .x = x1, .y = y0 });
    try p.lineTo(.{ .x = x1, .y = y1 });
    try p.lineTo(.{ .x = x0, .y = y1 });
    try p.close();
    return p;
}

fn quadPatch(x0: f64, y0: f64, w: f64, h: f64, z00: f64, z10: f64, z11: f64, z01: f64, uv_u: f64, uv_v: f64, cell: u32, tag: f64) DepthPatch {
    var pts: [16]g.Point = undefined;
    var pz: [16]f64 = undefined;
    for (0..4) |i| for (0..4) |j| {
        const u = @as(f64, @floatFromInt(i)) / 3.0;
        const v = @as(f64, @floatFromInt(j)) / 3.0;
        pts[i * 4 + j] = .{ .x = x0 + w * u, .y = y0 + h * v };
        pz[i * 4 + j] = (1 - u) * (1 - v) * z00 + u * (1 - v) * z10 + u * v * z11 + (1 - u) * v * z01;
    };
    return .{
        .patch = .{ .points = pts, .diffuse = @splat(tag), .glint = @splat(0), .values = @splat(tag) },
        .pz = pz,
        .uv = .{
            .{ .x = uv_u, .y = uv_v },
            .{ .x = uv_u + 1, .y = uv_v },
            .{ .x = uv_u + 1, .y = uv_v + 1 },
            .{ .x = uv_u, .y = uv_v + 1 },
        },
        .cell = cell,
    };
}

fn dummyShading(a: std.mem.Allocator) !Shading {
    const vtable: shading.Surfaces.VTable = .{
        .info = undefined,
        .look = undefined,
        .turns = undefined,
        .roots = undefined,
    };
    const S = struct {
        var ctx: u8 = 0;
        const vt = vtable;
    };
    return Shading.init(
        a,
        .{ .ptr = &S.ctx, .vtable = &S.vt },
        .{ .sun = .{ 0, 0, 1 }, .accuracy = 1.0 / 256.0 },
        .{ .x = .{ 1, 0, 0 }, .y = .{ 0, 1, 0 }, .eye = .{ 0, 0, 1 } },
        0.01,
        null,
    );
}

fn makeSheet(sh: *const Shading, a: std.mem.Allocator, u_edges: []const f64, v_edges: []const f64, cells: []Sheet.Cell, period_u: f64) Sheet {
    const cu = u_edges.len - 1;
    const cv = v_edges.len - 1;
    return .{
        .shading = sh,
        .allocator = a,
        .face = .{ .source = 0, .index = 0 },
        .u = .{ u_edges[0], u_edges[cu] },
        .v = .{ v_edges[0], v_edges[cv] },
        .period = .{ period_u, 0 },
        .edges = .{ u_edges, v_edges },
        .cu = cu,
        .cv = cv,
        .turn = 0.1,
        .m = 1,
        .n = 768,
        .nu = @as(i64, @intCast(cu)) * 768,
        .nv = @as(i64, @intCast(cv)) * 768,
        .cells = cells,
    };
}

test "rank_peel isolates middle and bottom sheets of 3 overlapping sheets" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sh = try dummyShading(a);
    defer sh.deinit();

    const u_edges = [_]f64{ 0, 1, 2, 3 };
    const v_edges = [_]f64{ 0, 1 };
    var cells: [3]Sheet.Cell = .{ .{}, .{}, .{} };
    var sheet = makeSheet(&sh, a, &u_edges, &v_edges, &cells, 0);
    var dps = [_]DepthPatch{
        quadPatch(0, 0, 10, 10, 20, 22, 22, 20, 0, 0, 0, 1),
        quadPatch(0, 0, 10, 10, 10, 12, 12, 10, 1, 0, 1, 2),
        quadPatch(0, 0, 10, 10, 0, 2, 2, 0, 2, 0, 2, 3),
    };
    try sheet.patch_nodes.ensureTotalCapacity(a, dps.len);
    for (&dps, 0..) |*dp, idx| {
        sheet.cells[idx].front = true;
        sheet.addPatch(&sheet.cells[idx], dp);
    }

    var out: Output = .{};
    defer out.deinit(a);
    const box: g.BBox = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 10, .y = 10 } };
    const outline = try rectPath(a, 0, 0, 10, 10);

    const middle = try rank_peel.emitRegion(&sh, &sheet, a, &out, .{
        .bounds = box,
        .outline = outline,
        .seeds = &.{.{ .x = 1.5, .y = 0.5 }},
        .self_ordinal = 1,
    });
    try t.expectEqual(@as(usize, 1), middle.patches.count);
    try t.expectEqual(@as(f64, 2), out.patches.items[middle.patches.start].diffuse[0]);

    const bottom = try rank_peel.emitRegion(&sh, &sheet, a, &out, .{
        .bounds = box,
        .outline = outline,
        .seeds = &.{.{ .x = 2.5, .y = 0.5 }},
        .self_ordinal = 2,
    });
    try t.expectEqual(@as(usize, 1), bottom.patches.count);
    try t.expectEqual(@as(f64, 3), out.patches.items[bottom.patches.start].diffuse[0]);
}

test "rank_peel isocurveCrossings captures thin strip missed by 4x4 probes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sh = try dummyShading(a);
    defer sh.deinit();

    const u_edges = [_]f64{ 0, 1, 2 };
    const v_edges = [_]f64{ 0, 1 };
    var cells: [2]Sheet.Cell = .{ .{}, .{} };
    var sheet = makeSheet(&sh, a, &u_edges, &v_edges, &cells, 0);
    // Two tall patches spanning [0, 10] x [0, 10]; region R is a thin strip
    // y in [4.5, 5.5] between the 4x4 probe rows at t = 0.35 (3.5) and 0.65 (6.5).
    var dps = [_]DepthPatch{
        quadPatch(0, 0, 10, 10, 20, 20, 20, 20, 0, 0, 0, 1),
        quadPatch(0, 0, 10, 10, 10, 10, 10, 10, 1, 0, 1, 2),
    };
    try sheet.patch_nodes.ensureTotalCapacity(a, dps.len);
    for (&dps, 0..) |*dp, idx| {
        sheet.cells[idx].front = true;
        sheet.addPatch(&sheet.cells[idx], dp);
    }

    var out: Output = .{};
    defer out.deinit(a);
    const box: g.BBox = .{ .min = .{ .x = 0, .y = 4.5 }, .max = .{ .x = 10, .y = 5.5 } };
    const strip = try rectPath(a, 0, 4.5, 10, 5.5);
    const field = try rank_peel.emitRegion(&sh, &sheet, a, &out, .{
        .bounds = box,
        .outline = strip,
        .seeds = &.{},
        .self_ordinal = 1,
    });
    try t.expectEqual(@as(usize, 1), field.patches.count);
    try t.expectEqual(@as(f64, 2), out.patches.items[field.patches.start].diffuse[0]);
}

test "rank_peel splits crossing sheets and closes sliver adjacent only to kept split child" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sh = try dummyShading(a);
    defer sh.deinit();

    // 3 cells along u: cell 0 is a left sliver [0, 0.015] (inside R's 2*tol = 0.02
    // boundary band, touching the KEPT left half of cell 1), cell 1 crosses in depth
    // (rank 1 on x < 5, rank 0 on x > 5), cell 2 is a right sliver [9.985, 10]
    // touching only the REJECTED right half of cell 1. Cell 3 is the crossing occluder.
    const u_edges = [_]f64{ 0, 1, 2, 3, 4 };
    const v_edges = [_]f64{ 0, 1 };
    var cells: [4]Sheet.Cell = .{ .{}, .{}, .{}, .{} };
    var sheet = makeSheet(&sh, a, &u_edges, &v_edges, &cells, 0);
    var dps = [_]DepthPatch{
        // Cell 0: left boundary-band sliver (u in [0, 1]), touches kept left half of cell 1 (u in [1, 1.5]).
        quadPatch(0, 0, 0.015, 10, 0, 0, 0, 0, 0, 0, 0, 10),
        // Cell 1: mixed-rank patch (u in [1, 2]), z rises from 0 at x=0 to 20 at x=10.
        quadPatch(0, 0, 10, 10, 0, 20, 20, 0, 1, 0, 1, 20),
        // Cell 2: right boundary-band sliver (u in [2, 3]), touches ONLY rejected right half of cell 1 (u in [1.5, 2]).
        quadPatch(9.985, 0, 0.015, 10, 20, 20, 20, 20, 2, 0, 2, 30),
        // Cell 3: flat crossing sheet at z = 10.
        quadPatch(0, 0, 10, 10, 10, 10, 10, 10, 3, 0, 3, 40),
    };
    try sheet.patch_nodes.ensureTotalCapacity(a, dps.len);
    for (&dps, 0..) |*dp, idx| {
        sheet.cells[idx].front = true;
        sheet.addPatch(&sheet.cells[idx], dp);
    }

    var out: Output = .{};
    defer out.deinit(a);
    const box: g.BBox = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 10, .y = 10 } };
    const outline = try rectPath(a, 0, 0, 10, 10);
    const field = try rank_peel.emitRegion(&sh, &sheet, a, &out, .{
        .bounds = box,
        .outline = outline,
        .seeds = &.{.{ .x = 1.2, .y = 0.5 }},
        .self_ordinal = 1,
    });
    const emitted = out.patches.items[field.patches.start..][0..field.patches.count];
    var saw_left_sliver = false;
    var saw_right_sliver = false;
    var saw_left_half = false;
    var saw_right_half = false;
    for (emitted) |p| {
        const tag = p.diffuse[0];
        if (tag == 10) saw_left_sliver = true;
        if (tag == 30) saw_right_sliver = true;
        if (tag == 20) {
            // Kept children of cell 1 must all lie in x <= 5.05.
            try t.expect(p.points[15].x <= 5.05);
            saw_left_half = true;
        }
        if (tag == 40) {
            // Kept children of cell 3 must all lie in x >= 4.95.
            try t.expect(p.points[0].x >= 4.95);
            saw_right_half = true;
        }
    }
    try t.expect(saw_left_sliver);
    try t.expect(!saw_right_sliver);
    try t.expect(saw_left_half and saw_right_half);
}

test "peel_support periodic UV seam adjacency and bounded anchorSeeds distance" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sh = try dummyShading(a);
    defer sh.deinit();

    const u_edges = [_]f64{ 0, 1, 2, 3, 4 };
    const v_edges = [_]f64{ 0, 1 };
    var cells: [4]Sheet.Cell = .{ .{}, .{}, .{}, .{} };
    var sheet = makeSheet(&sh, a, &u_edges, &v_edges, &cells, 4.0);

    // Cell 0 (u in [0, 1]) and cell 3 (u in [3, 4]) adjoin across periodic seam u = 0 == 4.
    const uv0 = [4]g.Point{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 1 }, .{ .x = 0, .y = 1 } };
    const uv3 = [4]g.Point{ .{ .x = 3, .y = 0 }, .{ .x = 4, .y = 0 }, .{ .x = 4, .y = 1 }, .{ .x = 3, .y = 1 } };
    const uv2 = [4]g.Point{ .{ .x = 2, .y = 0 }, .{ .x = 3, .y = 0 }, .{ .x = 3, .y = 1 }, .{ .x = 2, .y = 1 } };
    try t.expect(support.uvQuadsAdjoin(&sheet, 0, uv0, 3, uv3));
    try t.expect(!support.uvQuadsAdjoin(&sheet, 0, uv0, 2, uv2));

    // anchorSeeds must reject a seed that is far (> 0.15 cell width) from the candidate's UV quad.
    var dp_far = quadPatch(0, 0, 10, 10, 5, 5, 5, 5, 0, 0, 0, 1);
    var np_far: depth_patch.NodePatch = undefined;
    np_far.fromDepthInto(&dp_far);
    const cands = [_]support.Candidate{.{ .dp = &dp_far, .np = np_far }};
    const outline = try rectPath(a, 0, 0, 10, 10);
    const mask = try support.RegionMask.init(a, .{
        .bounds = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 10, .y = 10 } },
        .outline = outline,
        .self_ordinal = 1,
    }, 0.01);

    var anchored = [_]bool{false};
    try support.anchorSeeds(&sheet, &cands, &mask, &.{.{ .x = 1.6, .y = 0.5 }}, &anchored);
    try t.expect(!anchored[0]);

    // Seed wrapped across periodic seam (u = 4.02 -> 0.02 inside cell 0) DOES anchor.
    try support.anchorSeeds(&sheet, &cands, &mask, &.{.{ .x = 4.02, .y = 0.5 }}, &anchored);
    try t.expect(anchored[0]);
}

/// Analytic folded wave surface `x = u + 1.5*sin(u), y = v, z = 0.6*cos(u)`
/// with both front (`n·eye > 0`) and back (`n·eye < 0`) regions visible under
/// eye = (0, 0, 1), used to verify `pair.build` == two independent `Sheet.build`s.
const WaveSurface = struct {
    const vtable: shading.Surfaces.VTable = .{
        .info = info,
        .look = look,
        .turns = turns,
        .roots = roots,
    };

    fn surfaces(self: *WaveSurface) shading.Surfaces {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn eval(u: f64, v: f64, back: bool) struct { pt: shading.Vec3, n: shading.Vec3 } {
        const x = u + 1.5 * @sin(u);
        const y = v;
        const z = 0.6 * @cos(u);
        const dx_du = 1.0 + 1.5 * @cos(u);
        const dz_du = -0.6 * @sin(u);
        // Tangent du = (dx_du, 0, dz_du), dv = (0, 1, 0) => du x dv = (-dz_du, 0, dx_du).
        const s: f64 = if (back) -1.0 else 1.0;
        const n = shading.unit(.{ -s * dz_du, 0, s * dx_du });
        return .{ .pt = .{ x, y, z }, .n = n };
    }

    fn info(_: *anyopaque, _: shading.Face) shading.Surfaces.QueryError!shading.Info {
        return .{ .kind = .freeform, .u = .{ 0, 2 * std.math.pi }, .v = .{ 0, 2.0 } };
    }

    fn look(_: *anyopaque, _: std.mem.Allocator, face: shading.Face, uv: []const g.Point, out: []shading.Look) shading.Surfaces.QueryError!void {
        for (uv, out) |p, *dst| {
            const e = eval(p.x, p.y, face.back);
            dst.* = .{ .x = e.pt[0], .y = e.pt[1], .depth = e.pt[2], .normal = e.n };
        }
    }

    fn turns(_: *anyopaque, _: std.mem.Allocator, face: shading.Face, uv: []const g.Point, out: []?shading.Turn) shading.Surfaces.QueryError!void {
        const eps = 1e-6;
        for (uv, out) |p, *dst| {
            const nu0 = eval(p.x - eps, p.y, face.back).n;
            const nu1 = eval(p.x + eps, p.y, face.back).n;
            dst.* = .{
                .du = .{ (nu1[0] - nu0[0]) / (2 * eps), (nu1[1] - nu0[1]) / (2 * eps), (nu1[2] - nu0[2]) / (2 * eps) },
                .dv = .{ 0, 0, 0 },
            };
        }
    }

    fn roots(_: *anyopaque, _: std.mem.Allocator, face: shading.Face, segments: []const [2]g.Point, direction: shading.Vec3, value: f64, tol: f64, out: []?f64) shading.Surfaces.QueryError!void {
        for (segments, out) |seg, *dst| {
            var lo: f64 = 0;
            var hi: f64 = 1;
            var flo = shading.dot(eval(seg[0].x, seg[0].y, face.back).n, direction) - value;
            const fhi = shading.dot(eval(seg[1].x, seg[1].y, face.back).n, direction) - value;
            if ((flo < 0 and fhi < 0) or (flo > 0 and fhi > 0)) {
                dst.* = null;
                continue;
            }
            for (0..64) |_| {
                const mid = 0.5 * (lo + hi);
                const p = seg[0].add(seg[1].sub(seg[0]).scale(mid));
                const fm = shading.dot(eval(p.x, p.y, face.back).n, direction) - value;
                if (@abs(hi - lo) <= tol) break;
                if ((flo <= 0 and fm <= 0) or (flo >= 0 and fm >= 0)) {
                    lo = mid;
                    flo = fm;
                } else {
                    hi = mid;
                }
            }
            dst.* = 0.5 * (lo + hi);
        }
    }
};

const NormalScalar = struct {
    const vtable: shading.Sampler.VTable = .{ .values = values };

    fn sampler(self: *NormalScalar) shading.Sampler {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn values(_: *anyopaque, points: []const shading.Vec3, normals: []const shading.Vec3, out: []f64) shading.Sampler.SampleError!void {
        for (points, normals, out) |p, n, *dst| {
            dst.* = 0.2 * p[0] + 0.1 * p[1] + 0.5 * n[2] + 0.3 * n[0];
        }
    }
};

fn expectSheetsEquivalent(a: *const Sheet, b: *const Sheet) !void {
    try t.expectEqual(a.cells.len, b.cells.len);
    for (a.cells, b.cells) |ca, cb| {
        try t.expectEqual(ca.front, cb.front);
        try t.expectEqual(ca.patch_count, cb.patch_count);
        var pa = ca.patch_head;
        var pb = cb.patch_head;
        while (pa != Sheet.no_patch and pb != Sheet.no_patch) {
            const na = a.patch_nodes.items[pa];
            const nb = b.patch_nodes.items[pb];
            for (0..16) |k| {
                try t.expectApproxEqAbs(na.dp.patch.points[k].x, nb.dp.patch.points[k].x, 1e-11);
                try t.expectApproxEqAbs(na.dp.patch.points[k].y, nb.dp.patch.points[k].y, 1e-11);
                try t.expectApproxEqAbs(na.dp.pz[k], nb.dp.pz[k], 1e-11);
                try t.expectApproxEqAbs(na.dp.patch.diffuse[k], nb.dp.patch.diffuse[k], 1e-11);
                try t.expectApproxEqAbs(na.dp.patch.glint[k], nb.dp.patch.glint[k], 1e-11);
                try t.expectApproxEqAbs(na.dp.patch.values[k], nb.dp.patch.values[k], 1e-11);
            }
            try t.expectEqual(na.dp.skirt_len, nb.dp.skirt_len);
            pa = na.next;
            pb = nb.next;
        }
        try t.expectEqual(Sheet.no_patch, pa);
        try t.expectEqual(Sheet.no_patch, pb);
    }
}

test "pair.build matches independent single-sided Sheet.build with normal-dependent scalar" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var surf: WaveSurface = .{};
    var scalar_impl: NormalScalar = .{};
    const sun = shading.unit(.{ -0.4, 0.3, 0.85 });
    var sh = try Shading.init(
        a,
        surf.surfaces(),
        .{ .sun = sun, .spot = 0.35, .accuracy = 1.0 / 64.0 },
        .{ .x = .{ 1, 0, 0 }, .y = .{ 0, 1, 0 }, .eye = .{ 0, 0, 1 } },
        0.01,
        .{ .sampler = scalar_impl.sampler(), .tolerance = 0.05, .step = 1.0 },
    );
    defer sh.deinit();

    const front_face: shading.Face = .{ .source = 0, .index = 0, .back = false };
    const back_face: shading.Face = .{ .source = 0, .index = 0, .back = true };
    const info = try surf.surfaces().info(front_face);

    var pair_front: Sheet = try .init(&sh, a, front_face, info);
    var pair_back: Sheet = try pair_front.initFromGrid(back_face);
    try pair.build(&pair_front, &pair_back);

    var solo_front: Sheet = try .init(&sh, a, front_face, info);
    try solo_front.build();
    var solo_back: Sheet = try .init(&sh, a, back_face, info);
    try solo_back.build();

    try expectSheetsEquivalent(&pair_front, &solo_front);
    try expectSheetsEquivalent(&pair_back, &solo_back);
    var front_patches: usize = 0;
    var back_patches: usize = 0;
    for (pair_front.cells) |cell| front_patches += cell.patch_count;
    for (pair_back.cells) |cell| back_patches += cell.patch_count;
    try t.expect(front_patches > 0 and back_patches > 0);
}
