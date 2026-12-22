//! Contour chaining, certified cubic fitting, and watertight Eulerian loop assembly.
//! Guarantees negative and positive regions share bit-identical cubic control points
//! (reversed along one side) and collapses collinear grid boundary runs cleanly.
const std = @import("std");
const g = @import("../geometry.zig");
const Path = @import("../path/Path.zig");
const contour = @import("contour.zig");
const fit = @import("fit.zig");
const Context = contour.Context;
const RegionKind = contour.RegionKind;
const Point = g.Point;
const Cubic = g.Cubic;

const ChainRef = struct { id: u32, forward: bool };

const BoundaryEdge = struct {
    from: u32,
    to: u32,
    chain: ?ChainRef = null,
    used: bool = false,
};

pub const FittedChain = struct {
    start: u32,
    end: u32,
    closed: bool,
    cubics: []Cubic,
};

pub fn chainAndFit(ctx: *Context, fit_tol: f64) !std.ArrayList(FittedChain) {
    var chains: std.ArrayList(FittedChain) = .empty;
    errdefer {
        for (chains.items) |c| ctx.allocator.free(c.cubics);
        chains.deinit(ctx.allocator);
    }
    const edges = ctx.internal_edges.items;
    if (edges.len == 0) return chains;

    const nv = ctx.vertices.items.len;
    const in_deg = try ctx.allocator.alloc(u32, nv);
    defer ctx.allocator.free(in_deg);
    const out_deg = try ctx.allocator.alloc(u32, nv);
    defer ctx.allocator.free(out_deg);
    @memset(in_deg, 0);
    @memset(out_deg, 0);
    for (edges) |e| {
        out_deg[e[0]] += 1;
        in_deg[e[1]] += 1;
    }

    const head = try ctx.allocator.alloc(u32, nv);
    defer ctx.allocator.free(head);
    @memset(head, contour.none);
    const next = try ctx.allocator.alloc(u32, edges.len);
    defer ctx.allocator.free(next);
    const used = try ctx.allocator.alloc(bool, edges.len);
    defer ctx.allocator.free(used);
    @memset(used, false);
    for (edges, 0..) |e, ei| {
        next[ei] = head[e[0]];
        head[e[0]] = @intCast(ei);
    }

    var pts_buf: std.ArrayList(Point) = .empty;
    defer pts_buf.deinit(ctx.allocator);

    // Pass 1: open chains starting at boundary or junction vertices.
    for (0..nv) |v_usize| {
        const v: u32 = @intCast(v_usize);
        if (out_deg[v] == 0 or (in_deg[v] == 1 and out_deg[v] == 1)) continue;
        var ei = head[v];
        while (ei != contour.none) : (ei = next[ei]) {
            if (used[ei]) continue;
            try traceAndFit(ctx, ei, false, edges, head, next, used, in_deg, out_deg, &pts_buf, fit_tol, &chains);
        }
    }
    // Pass 2: pure closed interior loops.
    for (0..edges.len) |ei| {
        if (used[ei]) continue;
        try traceAndFit(ctx, @intCast(ei), true, edges, head, next, used, in_deg, out_deg, &pts_buf, fit_tol, &chains);
    }
    return chains;
}

fn traceAndFit(
    ctx: *Context,
    start_edge: u32,
    is_closed_pass: bool,
    edges: []const [2]u32,
    head: []const u32,
    next: []const u32,
    used: []bool,
    in_deg: []const u32,
    out_deg: []const u32,
    pts_buf: *std.ArrayList(Point),
    fit_tol: f64,
    chains: *std.ArrayList(FittedChain),
) !void {
    pts_buf.clearRetainingCapacity();
    const start_v = edges[start_edge][0];
    var cur_e = start_edge;
    var cur_v = start_v;
    try pts_buf.append(ctx.allocator, ctx.vertices.items[cur_v]);

    while (true) {
        used[cur_e] = true;
        cur_v = edges[cur_e][1];
        try pts_buf.append(ctx.allocator, ctx.vertices.items[cur_v]);
        if (cur_v == start_v) break;
        if (!is_closed_pass and (in_deg[cur_v] != 1 or out_deg[cur_v] != 1)) break;
        var found: u32 = contour.none;
        var ei = head[cur_v];
        while (ei != contour.none) : (ei = next[ei]) {
            if (!used[ei]) {
                found = ei;
                break;
            }
        }
        if (found == contour.none) break;
        cur_e = found;
    }

    const res = try fit.fitPolyline(ctx.allocator, pts_buf.items, fit_tol, ctx.clip_bbox);
    errdefer ctx.allocator.free(res.cubics);
    ctx.max_fit_err = @max(ctx.max_fit_err, res.max_error);
    try chains.append(ctx.allocator, .{
        .start = start_v,
        .end = cur_v,
        .closed = cur_v == start_v,
        .cubics = res.cubics,
    });
}

pub fn assembleRegion(ctx: *Context, region: RegionKind, chains: []const FittedChain) !Path {
    var path = Path.init(ctx.allocator);
    errdefer path.deinit();

    var edges: std.ArrayList(BoundaryEdge) = .empty;
    defer edges.deinit(ctx.allocator);

    if (region == .neg or region == .pos) {
        const forward = region == .neg;
        for (chains, 0..) |c, ci| {
            if (c.cubics.len == 0) continue;
            if (c.closed) {
                try emitClosedCubics(&path, c.cubics, forward);
            } else {
                try edges.append(ctx.allocator, .{
                    .from = if (forward) c.start else c.end,
                    .to = if (forward) c.end else c.start,
                    .chain = .{ .id = @intCast(ci), .forward = forward },
                });
            }
        }
    }

    var it = ctx.region_grid_edges[@backingInt(region)].iterator();
    while (it.next()) |entry| {
        const cnt = entry.value_ptr.*;
        if (cnt == 0) continue;
        const lo: u32 = @intCast(entry.key_ptr.* >> 32);
        const hi: u32 = @intCast(entry.key_ptr.* & 0xFFFF_FFFF);
        const from = if (cnt > 0) lo else hi;
        const to = if (cnt > 0) hi else lo;
        for (0..@as(usize, @intCast(@abs(cnt)))) |_| {
            try edges.append(ctx.allocator, .{ .from = from, .to = to });
        }
    }
    if (edges.items.len == 0) return path;

    const nv = ctx.vertices.items.len;
    const head = try ctx.allocator.alloc(u32, nv);
    defer ctx.allocator.free(head);
    @memset(head, contour.none);
    const next = try ctx.allocator.alloc(u32, edges.items.len);
    defer ctx.allocator.free(next);
    for (edges.items, 0..) |e, ei| {
        next[ei] = head[e.from];
        head[e.from] = @intCast(ei);
    }

    const CycleSeg = union(enum) { line: [2]Point, chain: ChainRef };
    var segs: std.ArrayList(CycleSeg) = .empty;
    defer segs.deinit(ctx.allocator);

    for (0..edges.items.len) |start_i| {
        if (edges.items[start_i].used) continue;
        segs.clearRetainingCapacity();

        var cur_e: u32 = @intCast(start_i);
        const start_v = edges.items[cur_e].from;
        while (true) {
            edges.items[cur_e].used = true;
            const e = edges.items[cur_e];
            if (e.chain) |ch| {
                try segs.append(ctx.allocator, .{ .chain = ch });
            } else {
                const p0 = ctx.vertices.items[e.from];
                const p1 = ctx.vertices.items[e.to];
                if (segs.items.len > 0 and segs.items[segs.items.len - 1] == .line and
                    canMergeAxisLine(segs.items[segs.items.len - 1].line[0], segs.items[segs.items.len - 1].line[1], p1))
                {
                    segs.items[segs.items.len - 1].line[1] = p1;
                } else {
                    try segs.append(ctx.allocator, .{ .line = .{ p0, p1 } });
                }
            }
            if (e.to == start_v) break;

            const in_dir = edgeEndDir(ctx, e, chains);
            var best: u32 = contour.none;
            var best_angle: f64 = std.math.inf(f64);
            var cand = head[e.to];
            while (cand != contour.none) : (cand = next[cand]) {
                if (edges.items[cand].used) continue;
                if (best == contour.none) {
                    best = cand;
                    if (next[cand] == contour.none) break;
                    best_angle = cwTurnFromBack(in_dir, edgeStartDir(ctx, edges.items[cand], chains));
                } else {
                    const ang = cwTurnFromBack(in_dir, edgeStartDir(ctx, edges.items[cand], chains));
                    if (ang < best_angle) {
                        best = cand;
                        best_angle = ang;
                    }
                }
            }
            if (best == contour.none) break;
            cur_e = best;
        }

        if (segs.items.len == 0) continue;
        if (segs.items.len >= 2 and segs.items[0] == .line and segs.items[segs.items.len - 1] == .line) {
            const last = segs.items[segs.items.len - 1].line;
            const first = segs.items[0].line;
            if (canMergeAxisLine(last[0], last[1], first[1])) {
                segs.items[0].line[0] = last[0];
                _ = segs.pop();
            }
        }

        const first_pt = switch (segs.items[0]) {
            .line => |l| l[0],
            .chain => |ch| if (ch.forward) chains[ch.id].cubics[0].p0 else chains[ch.id].cubics[chains[ch.id].cubics.len - 1].p3,
        };
        try path.moveTo(first_pt);
        for (segs.items, 0..) |seg, si| {
            const is_last = si + 1 == segs.items.len;
            switch (seg) {
                .line => |l| if (!(is_last and l[1].eql(first_pt))) try path.lineTo(l[1]),
                .chain => |ch| try emitCubics(&path, chains[ch.id].cubics, ch.forward),
            }
        }
        try path.close();
    }
    return path;
}

fn edgeStartDir(ctx: *const Context, e: BoundaryEdge, chains: []const FittedChain) Point {
    if (e.chain) |ch| {
        const cs = chains[ch.id].cubics;
        return if (ch.forward) cs[0].startTangent() else cs[cs.len - 1].endTangent().scale(-1);
    }
    return ctx.vertices.items[e.to].sub(ctx.vertices.items[e.from]);
}

fn edgeEndDir(ctx: *const Context, e: BoundaryEdge, chains: []const FittedChain) Point {
    if (e.chain) |ch| {
        const cs = chains[ch.id].cubics;
        return if (ch.forward) cs[cs.len - 1].endTangent() else cs[0].startTangent().scale(-1);
    }
    return ctx.vertices.items[e.to].sub(ctx.vertices.items[e.from]);
}

fn canMergeAxisLine(a: Point, b: Point, c: Point) bool {
    if (a.y == b.y and b.y == c.y) return (b.x - a.x) * (c.x - b.x) > 0;
    if (a.x == b.x and b.x == c.x) return (b.y - a.y) * (c.y - b.y) > 0;
    return false;
}

fn cwTurnFromBack(in_dir: Point, out_dir: Point) f64 {
    const back = in_dir.scale(-1);
    const ang = std.math.atan2(-back.cross(out_dir), back.dot(out_dir));
    return if (ang <= 0) ang + std.math.tau else ang;
}

fn emitCubics(path: *Path, cubics: []const Cubic, forward: bool) !void {
    if (forward) {
        for (cubics) |c| try path.cubicTo(c.p1, c.p2, c.p3);
    } else {
        var i = cubics.len;
        while (i > 0) {
            i -= 1;
            const r = cubics[i].reversed();
            try path.cubicTo(r.p1, r.p2, r.p3);
        }
    }
}

fn emitClosedCubics(path: *Path, cubics: []const Cubic, forward: bool) !void {
    try path.moveTo(if (forward) cubics[0].p0 else cubics[cubics.len - 1].p3);
    try emitCubics(path, cubics, forward);
    try path.close();
}
