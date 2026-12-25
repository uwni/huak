//! Shared two-sided `Sheet` construction: front (`back = false`) and back
//! (`back = true`) of the same parametric face share one curvature grid, one
//! coarse `look` evaluation, one contour `roots` + `look` pass, one contour
//! third projection, and one coarse sample `look` pass, then refine highlights
//! and scalar deviations independently.
const std = @import("std");
const g = @import("../../geometry.zig");
const space_shading = @import("../shading.zig");
const Sheet = @import("Sheet.zig");
const lattice_nodes = @import("nodes.zig");
const contour = @import("contour.zig");
const patches = @import("patches.zig");
const Error = space_shading.Error;
const Look = space_shading.Look;
const Placed = Sheet.Placed;
const DepthPatch = patches.DepthPatch;

/// Builds both `front` (`face.back == false`) and `back` (`face.back == true`)
/// initialized over the same curvature grid (`Sheet.initFromGrid`).
pub fn build(front: *Sheet, back: *Sheet) Error!void {
    std.debug.assert(!front.face.back and back.face.back);
    std.debug.assert(front.face.source == back.face.source and front.face.index == back.face.index);
    const a = front.allocator;
    const quads = try front.makeCoarseQuads();
    try lattice_nodes.flushLook(front);
    try contour.cutSides(front, quads, true);

    // Mirror coarse lattice + contour-cut nodes and tables from front to back.
    // All nodes are non-singular (`flushLook` rejects singular normals).
    const shared_len = front.nodes.items.len;
    try back.nodes.ensureTotalCapacity(a, shared_len);
    for (front.nodes.items) |n| {
        const flipped = flipLook(.{ .x = n.x, .y = n.y, .depth = n.depth, .normal = n.normal });
        back.nodes.appendAssumeCapacity(back.shading.node(n.uv, flipped, n.place));
    }
    back.pending = shared_len;
    back.lattice = try front.lattice.clone(a);
    back.cuts = try front.cuts.clone(a);

    var front_pieces: std.ArrayList(Placed) = .empty;
    try contour.extractPieces(front, quads, &front_pieces);
    var back_pieces: std.ArrayList(Placed) = .empty;
    try contour.extractPieces(back, quads, &back_pieces);

    const front_ids = try a.alloc([16]u32, front_pieces.items.len);
    var front_contours: std.ArrayList(patches.ContourThird) = .empty;
    for (front_pieces.items, front_ids) |p, *id| id.* = try front.samples(p.piece, p.cell, &front_contours);

    const back_ids = try a.alloc([16]u32, back_pieces.items.len);
    var back_contours: std.ArrayList(patches.ContourThird) = .empty;
    for (back_pieces.items, back_ids) |p, *id| id.* = try back.samples(p.piece, p.cell, &back_contours);

    // Project contour thirds once on `front`, copy shared contour edges to
    // `back` (both sheets share identical node IDs `< shared_len` for all
    // coarse lattice and contour-cut endpoints), and project any unmatched
    // edges on `back`.
    try patches.projectContourThirds(front, front_contours.items);
    var extra_back: std.ArrayList(patches.ContourThird) = .empty;
    for (back_contours.items) |bc| {
        std.debug.assert(bc.key[0] < shared_len and bc.key[1] < shared_len);
        if (front.thirds.get(bc.key)) |fnodes| {
            back.nodes.items[bc.nodes[0]].uv = front.nodes.items[fnodes[0]].uv;
            back.nodes.items[bc.nodes[1]].uv = front.nodes.items[fnodes[1]].uv;
        } else {
            try extra_back.append(a, bc);
        }
    }
    try patches.projectContourThirds(back, extra_back.items);

    try patches.fillInteriorSamples(front, front_pieces.items, front_ids);
    try patches.fillInteriorSamples(back, back_pieces.items, back_ids);

    // Flush both sides' pending `look` evaluations in one single OCCT batch.
    try flushLookPair(front, back);
    try lattice_nodes.flushSample(front);
    try lattice_nodes.flushSample(back);

    const front_coarse = try a.alloc(DepthPatch, front_pieces.items.len);
    const front_offs = try a.alloc(f64, front_pieces.items.len);
    patches.assembleDepthPatches(front, front_pieces.items, front_ids, false, front_coarse, front_offs);

    const back_coarse = try a.alloc(DepthPatch, back_pieces.items.len);
    const back_offs = try a.alloc(f64, back_pieces.items.len);
    patches.assembleDepthPatches(back, back_pieces.items, back_ids, false, back_coarse, back_offs);

    try front.finishCoarseAndRefine(quads, front_pieces.items, front_coarse, front_offs);
    try back.finishCoarseAndRefine(quads, back_pieces.items, back_coarse, back_offs);
}

fn flushLookPair(front: *Sheet, back: *Sheet) Error!void {
    const f_fresh = front.nodes.items[front.pending..];
    const b_fresh = back.nodes.items[back.pending..];
    const total = f_fresh.len + b_fresh.len;
    if (total == 0) return;
    front.pending = front.nodes.items.len;
    back.pending = back.nodes.items.len;
    const tmp = front.shading.allocator;
    const uv = try tmp.alloc(g.Point, total);
    defer tmp.free(uv);
    for (uv[0..f_fresh.len], f_fresh) |*dst, n| dst.* = n.uv;
    for (uv[f_fresh.len..], b_fresh) |*dst, n| dst.* = n.uv;
    const points = try tmp.alloc(Look, total);
    defer tmp.free(points);
    try front.shading.surfaces.look(tmp, front.face, uv, points);
    for (f_fresh, points[0..f_fresh.len]) |*n, point| {
        n.* = front.shading.node(n.uv, point, n.place);
        if (n.singular) return error.UndefinedNormal;
    }
    for (b_fresh, points[f_fresh.len..]) |*n, point| {
        n.* = back.shading.node(n.uv, flipLook(point), n.place);
        if (n.singular) return error.UndefinedNormal;
    }
}

fn flipLook(point: Look) Look {
    return .{
        .x = point.x,
        .y = point.y,
        .depth = point.depth,
        .normal = if (point.normal) |nv| .{ -nv[0], -nv[1], -nv[2] } else null,
    };
}
