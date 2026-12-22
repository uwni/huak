//! Leaf boundary & crossing emission for the 2:1 balanced implicit quadtree.
//! Shared grid vertices and canonical edge crossings are cached once so adjacent
//! cells share bit-identical endpoints and interior grid half-edges cancel cleanly.
const std = @import("std");
const g = @import("../geometry.zig");
const contour = @import("contour.zig");
const Context = contour.Context;
const Cell = contour.Cell;
const LeafKind = contour.LeafKind;
const RegionKind = contour.RegionKind;
const Point = g.Point;

fn gridKey(gx: u32, gy: u32) u64 {
    return (@as(u64, gx) << contour.coord_bits) | @as(u64, gy);
}

fn edgeKey(a: [2]u32, b: [2]u32) u64 {
    const vertical = a[0] == b[0];
    const lo_x = @min(a[0], b[0]);
    const lo_y = @min(a[1], b[1]);
    const len = if (vertical) @max(a[1], b[1]) - lo_y else @max(a[0], b[0]) - lo_x;
    return (@as(u64, 1) << 63) | @as(u64, lo_x) | (@as(u64, lo_y) << contour.coord_bits) |
        (@as(u64, @ctz(len)) << (2 * contour.coord_bits)) | (@as(u64, @intFromBool(vertical)) << (2 * contour.coord_bits + 5));
}

fn getGridVertex(ctx: *Context, gp: [2]u32) !u32 {
    const key = gridKey(gp[0], gp[1]);
    const gop = try ctx.vertex_map.getOrPut(ctx.allocator, key);
    if (!gop.found_existing) {
        const id: u32 = @intCast(ctx.vertices.items.len);
        try ctx.vertices.append(ctx.allocator, .{ .x = ctx.xAt(gp[0]), .y = ctx.yAt(gp[1]) });
        gop.value_ptr.* = id;
    }
    return gop.value_ptr.*;
}

fn evalGridVal(ctx: *Context, gp: [2]u32) !f64 {
    const key = gridKey(gp[0], gp[1]);
    if (ctx.grid_vals.get(key)) |v| return v;
    const v = try ctx.evalPoint(.{ .x = ctx.xAt(gp[0]), .y = ctx.yAt(gp[1]) });
    try ctx.grid_vals.put(ctx.allocator, key, v);
    return v;
}

fn getCrossingVertex(ctx: *Context, a: [2]u32, va: f64, b: [2]u32, vb: f64) !u32 {
    const key = edgeKey(a, b);
    if (ctx.vertex_map.get(key)) |id| return id;
    const vertical = a[0] == b[0];
    var p0 = Point{ .x = ctx.xAt(a[0]), .y = ctx.yAt(a[1]) };
    var p1 = Point{ .x = ctx.xAt(b[0]), .y = ctx.yAt(b[1]) };
    var f0 = va;
    var f1 = vb;
    if ((vertical and p0.y > p1.y) or (!vertical and p0.x > p1.x)) {
        std.mem.swap(Point, &p0, &p1);
        std.mem.swap(f64, &f0, &f1);
    }
    const fixed = if (vertical) p0.x else p0.y;
    var lo = if (vertical) p0.y else p0.x;
    var hi = if (vertical) p1.y else p1.x;
    var iter: usize = 0;
    var root_pt: Point = undefined;
    var exact = false;
    while (iter < 54) : (iter += 1) {
        const span = hi - lo;
        if (span <= 1e-13 * @max(1.0, @abs(lo), @abs(hi))) break;
        const mid = lo + span * 0.5;
        if (!(lo < mid and mid < hi)) break;
        const cand = if (iter % 2 == 0 and f1 != f0) blk: {
            const s = lo + span * std.math.clamp(f0 / (f0 - f1), 0.05, 0.95);
            break :blk if (lo < s and s < hi) s else mid;
        } else mid;
        const pt: Point = if (vertical) .{ .x = fixed, .y = cand } else .{ .x = cand, .y = fixed };
        const fc = ctx.evalPoint(pt) catch break;
        if (fc == 0) {
            root_pt = pt;
            exact = true;
            break;
        }
        if ((f0 < 0) == (fc < 0)) {
            lo = cand;
            f0 = fc;
        } else {
            hi = cand;
            f1 = fc;
        }
    }
    if (!exact) {
        const c = lo + (hi - lo) * 0.5;
        root_pt = if (vertical) .{ .x = fixed, .y = c } else .{ .x = c, .y = fixed };
    }
    const id: u32 = @intCast(ctx.vertices.items.len);
    try ctx.vertices.append(ctx.allocator, root_pt);
    try ctx.vertex_map.put(ctx.allocator, key, id);
    return id;
}

fn addGridEdge(ctx: *Context, region: RegionKind, u: u32, v: u32) !void {
    if (u == v) return;
    const map = &ctx.region_grid_edges[@backingInt(region)];
    const key = (@as(u64, @min(u, v)) << 32) | @as(u64, @max(u, v));
    const delta: i32 = if (u < v) 1 else -1;
    const gop = try map.getOrPut(ctx.allocator, key);
    gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + delta else delta;
}

fn emitBoundaryRegion(ctx: *Context, region: RegionKind, bverts: []const [2]u32) !void {
    for (0..bverts.len) |i| {
        const u = try getGridVertex(ctx, bverts[i]);
        const v = try getGridVertex(ctx, bverts[(i + 1) % bverts.len]);
        try addGridEdge(ctx, region, u, v);
    }
}

fn into(ctx: *const Context, neighbor: u32, dx: u32, dy: u32) u32 {
    if (neighbor == contour.none) return contour.none;
    const n = ctx.nodes.items[neighbor];
    return if (n.kind == .internal) n.first_child + 2 * dy + dx else contour.none;
}

pub fn emitTree(ctx: *Context, idx: u32, cell: Cell, neighbors: [4]u32) !void {
    const n = ctx.nodes.items[idx];
    if (n.kind != .internal) return emitLeaf(ctx, n.kind, cell, neighbors);
    for (0..4) |k| {
        const dx: u32 = @intCast(k & 1);
        const dy: u32 = @intCast(k >> 1);
        const child_n = [4]u32{
            if (dy == 1) n.first_child + @as(u32, @intCast(k - 2)) else into(ctx, neighbors[0], dx, 1),
            if (dx == 0) n.first_child + @as(u32, @intCast(k + 1)) else into(ctx, neighbors[1], 0, dy),
            if (dy == 0) n.first_child + @as(u32, @intCast(k + 2)) else into(ctx, neighbors[2], dx, 0),
            if (dx == 1) n.first_child + @as(u32, @intCast(k - 1)) else into(ctx, neighbors[3], 1, dy),
        };
        try emitTree(ctx, n.first_child + @as(u32, @intCast(k)), cell.child(dx, dy), child_n);
    }
}

pub fn emitLeaf(ctx: *Context, kind: LeafKind, cell: Cell, neighbors: [4]u32) !void {
    if (kind == .empty_domain) return;
    var bverts: [8][2]u32 = undefined;
    var bcount: usize = 0;
    for (0..4) |s| {
        const side: u2 = @intCast(s);
        const a = cell.corner(side);
        const b = cell.corner(side +% 1);
        bverts[bcount] = a;
        bcount += 1;
        if (neighbors[s] != contour.none and ctx.nodes.items[neighbors[s]].kind == .internal) {
            bverts[bcount] = .{ (a[0] + b[0]) >> 1, (a[1] + b[1]) >> 1 };
            bcount += 1;
        }
    }
    const bv = bverts[0..bcount];

    switch (kind) {
        .neg => return emitBoundaryRegion(ctx, .neg, bv),
        .pos => return emitBoundaryRegion(ctx, .pos, bv),
        .zero_plateau => {
            ctx.has_zero = true;
            ctx.has_zero_plateau = true;
            return emitBoundaryRegion(ctx, .zero, bv);
        },
        .uncertain_jump => {
            // Never fabricate a zero crossing across a pole; classify finite jumps by midpoint.
            const x0 = ctx.xAt(cell.x);
            const x1 = ctx.xAt(cell.x + cell.size);
            const y0 = ctx.yAt(cell.y);
            const y1 = ctx.yAt(cell.y + cell.size);
            const gv = (try ctx.evalGrad(.{ .{ .lo = x0, .hi = x1 }, .{ .lo = y0, .hi = y1 } })) orelse return;
            if (!std.math.isFinite(gv.v.lo) or !std.math.isFinite(gv.v.hi)) return;
            const mv = ctx.evalPoint(.{ .x = (x0 + x1) * 0.5, .y = (y0 + y1) * 0.5 }) catch return;
            if (mv < 0) return emitBoundaryRegion(ctx, .neg, bv);
            if (mv > 0) return emitBoundaryRegion(ctx, .pos, bv);
            ctx.has_zero = true;
            ctx.has_zero_plateau = true;
            return emitBoundaryRegion(ctx, .zero, bv);
        },
        .monotone, .uncertain_smooth => {},
        .internal, .empty_domain => unreachable,
    }

    var vals: [8]f64 = undefined;
    var has_neg = false;
    var has_pos = false;
    var has_z = false;
    for (bv, 0..) |gp, i| {
        vals[i] = evalGridVal(ctx, gp) catch |err| switch (err) {
            error.DivisionByZero, error.NonFinite => return,
            else => return err,
        };
        if (vals[i] < 0) has_neg = true else if (vals[i] > 0) has_pos = true else has_z = true;
    }
    if (has_z) ctx.has_zero = true;

    const cx = (ctx.xAt(cell.x) + ctx.xAt(cell.x + cell.size)) * 0.5;
    const cy = (ctx.yAt(cell.y) + ctx.yAt(cell.y + cell.size)) * 0.5;
    if (!has_neg and !has_pos) {
        const mv = ctx.evalPoint(.{ .x = cx, .y = cy }) catch 0;
        if (mv < 0) return emitBoundaryRegion(ctx, .neg, bv);
        if (mv > 0) return emitBoundaryRegion(ctx, .pos, bv);
        ctx.has_zero_plateau = true;
        return emitBoundaryRegion(ctx, .zero, bv);
    }
    if (!has_neg) return emitBoundaryRegion(ctx, .pos, bv);
    if (!has_pos) return emitBoundaryRegion(ctx, .neg, bv);

    ctx.has_zero = true;
    const RingVert = struct { vid: u32, sign: i8 };
    var ring: [16]RingVert = undefined;
    var rlen: usize = 0;
    for (0..bcount) |i| {
        const j = (i + 1) % bcount;
        const s_i: i8 = if (vals[i] < 0) -1 else if (vals[i] > 0) 1 else 0;
        ring[rlen] = .{ .vid = try getGridVertex(ctx, bv[i]), .sign = s_i };
        rlen += 1;
        if ((vals[i] < 0 and vals[j] > 0) or (vals[i] > 0 and vals[j] < 0)) {
            ring[rlen] = .{ .vid = try getCrossingVertex(ctx, bv[i], vals[i], bv[j], vals[j]), .sign = 0 };
            rlen += 1;
        }
    }

    var center_neg_cached: ?bool = null;
    var edge_neg: [16]bool = undefined;
    for (0..rlen) |i| {
        const j = (i + 1) % rlen;
        const is_neg = if (ring[i].sign < 0 or ring[j].sign < 0) true else if (ring[i].sign > 0 or ring[j].sign > 0) false else blk: {
            if (center_neg_cached == null) center_neg_cached = (ctx.evalPoint(.{ .x = cx, .y = cy }) catch 0) <= 0;
            break :blk center_neg_cached.?;
        };
        edge_neg[i] = is_neg;
        try addGridEdge(ctx, if (is_neg) .neg else .pos, ring[i].vid, ring[j].vid);
    }

    var as: [8]u32 = undefined;
    var bs: [8]u32 = undefined;
    var na: usize = 0;
    var nb: usize = 0;
    var first_a_before_b = true;
    for (0..rlen) |i| {
        const prev = (i + rlen - 1) % rlen;
        if (edge_neg[prev] and !edge_neg[i]) {
            if (na == 0 and nb == 0) first_a_before_b = true;
            as[na] = ring[i].vid;
            na += 1;
        } else if (!edge_neg[prev] and edge_neg[i]) {
            if (na == 0 and nb == 0) first_a_before_b = false;
            bs[nb] = ring[i].vid;
            nb += 1;
        }
    }
    std.debug.assert(na == nb);
    if (na == 1) {
        try ctx.internal_edges.append(ctx.allocator, .{ as[0], bs[0] });
    } else if (na == 2) {
        const center_neg = center_neg_cached orelse ((ctx.evalPoint(.{ .x = cx, .y = cy }) catch 0) <= 0);
        const cross = (first_a_before_b == center_neg);
        try ctx.internal_edges.append(ctx.allocator, .{ as[0], if (cross) bs[1] else bs[0] });
        try ctx.internal_edges.append(ctx.allocator, .{ as[1], if (cross) bs[0] else bs[1] });
    } else {
        for (0..na) |k| try ctx.internal_edges.append(ctx.allocator, .{ as[k], bs[k] });
    }
}
