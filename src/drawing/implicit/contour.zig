//! Adaptive 2:1 balanced quadtree implicit contour & watertight region extractor.
//! Uses Lin-Yap Cxy monotonicity + edge monotonicity + quadratic chord-error bounds
//! to certify topology and geometry, delegating leaf emission to `emit.zig` and
//! cubic fitting + loop assembly to `assemble.zig`.
const std = @import("std");
const algebra = @import("../algebra.zig");
const expr = @import("../expr.zig");
const gradient = @import("../expr/gradient.zig");
const g = @import("../geometry.zig");
const implicit = @import("../implicit.zig");
const emit_mod = @import("emit.zig");
const assemble_mod = @import("assemble.zig");
const Allocator = std.mem.Allocator;
const B = algebra.Bounds;
const Point = g.Point;

pub const none: u32 = std.math.maxInt(u32);
pub const coord_bits: u6 = 21;

pub const LeafKind = enum(u4) { internal, neg, pos, zero_plateau, empty_domain, monotone, uncertain_smooth, uncertain_jump };
pub const Node = struct { first_child: u32 = 0, kind: LeafKind = .internal };
pub const RegionKind = enum(u2) { neg = 0, pos = 1, zero = 2 };

pub const Cell = struct {
    x: u32,
    y: u32,
    size: u32,

    pub fn child(self: Cell, dx: u32, dy: u32) Cell {
        const half = self.size >> 1;
        return .{ .x = self.x + half * dx, .y = self.y + half * dy, .size = half };
    }

    pub fn corner(self: Cell, idx: u2) [2]u32 {
        return switch (idx) {
            0 => .{ self.x, self.y },
            1 => .{ self.x + self.size, self.y },
            2 => .{ self.x + self.size, self.y + self.size },
            3 => .{ self.x, self.y + self.size },
        };
    }
};

const ClassifyResult = struct { kind: LeafKind, chord_err: f64 = 0, must_split: bool = false };

pub fn extract(
    allocator: Allocator,
    bindings: expr.Bindings(2),
    relation_id: expr.Id,
    box: implicit.Box,
    options: implicit.Options,
    remaining: *usize,
) !implicit.Partition {
    const p = bindings.program;
    const rel = try p.relation(relation_id);
    const l_lit = try p.nodes[rel.left.index].comparisonLiteral();
    const r_lit = try p.nodes[rel.right.index].comparisonLiteral();
    const max_depth: u5 = @min(options.max_depth, @as(u5, coord_bits - 1));

    var ctx = Context.init(allocator, bindings, relation_id, rel, l_lit, r_lit, box, options, max_depth, remaining);
    defer ctx.deinit();

    try ctx.nodes.append(allocator, .{ .kind = .internal });
    const root: Cell = .{ .x = 0, .y = 0, .size = ctx.span };
    try ctx.subdivide(0, root, try ctx.classify(root), 0);
    try ctx.balance();
    try emit_mod.emitTree(&ctx, 0, root, .{ none, none, none, none });

    var chains = try assemble_mod.chainAndFit(&ctx, @max(0.0, options.tolerance - ctx.max_poly_err));
    defer {
        for (chains.items) |c| allocator.free(c.cubics);
        chains.deinit(allocator);
    }

    var neg = try assemble_mod.assembleRegion(&ctx, .neg, chains.items);
    errdefer neg.deinit();
    var pos = try assemble_mod.assembleRegion(&ctx, .pos, chains.items);
    errdefer pos.deinit();
    var zero = try assemble_mod.assembleRegion(&ctx, .zero, chains.items);
    errdefer zero.deinit();

    const total_err = ctx.max_poly_err + ctx.max_fit_err;
    if (!options.allow_estimates and total_err > options.tolerance) return error.UncertifiedBoundary;

    return .{
        .negative = neg,
        .positive = pos,
        .zero = zero,
        .zero_is_thin = !ctx.has_zero_plateau,
        .has_zero = ctx.has_zero,
        .max_boundary_error = total_err,
        .estimated = ctx.estimated,
        .uncertain_cells = ctx.uncertain_cells,
    };
}

pub const Context = struct {
    allocator: Allocator,
    bindings: expr.Bindings(2),
    relation_id: expr.Id,
    rel: expr.Relation,
    left_lit: ?f64,
    right_lit: ?f64,
    box: implicit.Box,
    clip_bbox: g.BBox,
    options: implicit.Options,
    max_depth: u5,
    span: u32,
    poly_tol: f64,
    remaining: *usize,

    grad: gradient.Evaluator,
    pts: expr.PointValues(2),

    nodes: std.ArrayList(Node) = .empty,
    vertices: std.ArrayList(Point) = .empty,
    vertex_map: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    grid_vals: std.AutoHashMapUnmanaged(u64, f64) = .empty,
    region_grid_edges: [3]std.AutoHashMapUnmanaged(u64, i32) = .{ .empty, .empty, .empty },
    internal_edges: std.ArrayList([2]u32) = .empty,

    max_poly_err: f64 = 0,
    max_fit_err: f64 = 0,
    estimated: bool = false,
    has_zero: bool = false,
    has_zero_plateau: bool = false,
    uncertain_cells: u32 = 0,

    fn init(a: Allocator, b: expr.Bindings(2), rel_id: expr.Id, rel: expr.Relation, l_lit: ?f64, r_lit: ?f64, box: implicit.Box, opts: implicit.Options, max_d: u5, rem: *usize) Context {
        return .{
            .allocator = a,
            .bindings = b,
            .relation_id = rel_id,
            .rel = rel,
            .left_lit = l_lit,
            .right_lit = r_lit,
            .box = box,
            .clip_bbox = .{ .min = .{ .x = box[0].lo, .y = box[1].lo }, .max = .{ .x = box[0].hi, .y = box[1].hi } },
            .options = opts,
            .max_depth = max_d,
            .span = @as(u32, 1) << max_d,
            .poly_tol = opts.tolerance * 0.5,
            .remaining = rem,
            .grad = gradient.Evaluator.init(a, b, rem),
            .pts = expr.PointValues(2).init(a, b, rem),
        };
    }

    fn deinit(self: *Context) void {
        self.grad.deinit();
        self.pts.deinit();
        self.nodes.deinit(self.allocator);
        self.vertices.deinit(self.allocator);
        self.vertex_map.deinit(self.allocator);
        self.grid_vals.deinit(self.allocator);
        for (&self.region_grid_edges) |*m| m.deinit(self.allocator);
        self.internal_edges.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn xAt(self: *const Context, i: u32) f64 {
        return self.axisAt(0, i);
    }
    pub fn yAt(self: *const Context, j: u32) f64 {
        return self.axisAt(1, j);
    }
    fn axisAt(self: *const Context, comptime axis: usize, idx: u32) f64 {
        if (idx == 0) return self.box[axis].lo;
        if (idx == self.span) return self.box[axis].hi;
        return self.box[axis].lo + (self.box[axis].hi - self.box[axis].lo) * (@as(f64, @floatFromInt(idx)) / @as(f64, @floatFromInt(self.span)));
    }

    pub fn charge(self: *Context, amount: usize) error{WorkLimit}!void {
        if (!algebra.takeWork(self.remaining, amount)) return error.WorkLimit;
    }

    pub fn evalGrad(self: *Context, box: [2]gradient.Range) !?gradient.Value {
        try self.grad.start(box);
        return self.grad.difference(self.relation_id) catch |err| switch (err) {
            error.InvalidDomain => return null,
            error.ExpressionLimit => return error.WorkLimit,
            else => return err,
        };
    }

    pub fn evalPoint(self: *Context, p: Point) !f64 {
        try self.pts.start(.{ p.x, p.y });
        const lv = if (self.left_lit) |x| x else try self.evalScalar(self.rel.left);
        const rv = if (self.right_lit) |x| x else try self.evalScalar(self.rel.right);
        const d = lv - rv;
        return if (std.math.isFinite(d)) d else error.NonFinite;
    }

    fn evalScalar(self: *Context, id: expr.Id) !f64 {
        return self.pts.evaluate(.{ .ref = id }) catch |err| switch (err) {
            error.ExpressionLimit => error.WorkLimit,
            else => err,
        };
    }

    fn edgeSafe(self: *Context, edge_box: [2]gradient.Range, axis: u1) !bool {
        const v = (try self.evalGrad(edge_box)) orelse return false;
        if (!v.continuous) return false;
        if (v.v.hi < 0 or v.v.lo > 0 or (v.v.lo == 0 and v.v.hi == 0)) return true;
        const d = if (axis == 0) v.dx else v.dy;
        return d.lo > 0 or d.hi < 0;
    }

    fn classify(self: *Context, cell: Cell) !ClassifyResult {
        try self.charge(1);
        const x0 = self.xAt(cell.x);
        const x1 = self.xAt(cell.x + cell.size);
        const y0 = self.yAt(cell.y);
        const y1 = self.yAt(cell.y + cell.size);
        const val = (try self.evalGrad(.{ .{ .lo = x0, .hi = x1 }, .{ .lo = y0, .hi = y1 } })) orelse return .{ .kind = .empty_domain };
        if (val.estimated) self.estimated = true;

        if (val.continuous) {
            if (val.v.hi < 0) return .{ .kind = .neg };
            if (val.v.lo > 0) return .{ .kind = .pos };
            if (val.v.lo == 0 and val.v.hi == 0) return .{ .kind = .zero_plateau };

            const mx = if (val.dx.lo > 0) val.dx.lo else if (val.dx.hi < 0) -val.dx.hi else 0.0;
            const my = if (val.dy.lo > 0) val.dy.lo else if (val.dy.hi < 0) -val.dy.hi else 0.0;
            const m = @max(mx, my);
            if (m == 0) return .{ .kind = .uncertain_smooth, .must_split = true };

            const wx = x1 - x0;
            const wy = y1 - y0;
            const v_abs = @max(@abs(val.v.lo), @abs(val.v.hi));
            const g_var = (val.dx.hi - val.dx.lo) * wx + (val.dy.hi - val.dy.lo) * wy;
            const chord_err = (if (std.math.isFinite(g_var)) @min(v_abs, 0.25 * g_var) else v_abs) / m + 2e-12 * @max(1.0, wx, wy);
            if (!std.math.isFinite(chord_err) or chord_err > self.poly_tol) {
                return .{ .kind = .monotone, .chord_err = chord_err, .must_split = true };
            }
            if (mx == 0 and (!try self.edgeSafe(.{ .{ .lo = x0, .hi = x1 }, .{ .lo = y0, .hi = y0 } }, 0) or
                !try self.edgeSafe(.{ .{ .lo = x0, .hi = x1 }, .{ .lo = y1, .hi = y1 } }, 0)))
                return .{ .kind = .monotone, .chord_err = chord_err, .must_split = true };
            if (my == 0 and (!try self.edgeSafe(.{ .{ .lo = x0, .hi = x0 }, .{ .lo = y0, .hi = y1 } }, 1) or
                !try self.edgeSafe(.{ .{ .lo = x1, .hi = x1 }, .{ .lo = y0, .hi = y1 } }, 1)))
                return .{ .kind = .monotone, .chord_err = chord_err, .must_split = true };
            return .{ .kind = .monotone, .chord_err = chord_err };
        }

        // Finite step jump (floor/ceil/round): shrink open interior by 4 ULPs.
        if (std.math.isFinite(val.v.lo) and std.math.isFinite(val.v.hi)) {
            const ix0 = step4(x0, true);
            const ix1 = step4(x1, false);
            const iy0 = step4(y0, true);
            const iy1 = step4(y1, false);
            if (ix0 <= ix1 and iy0 <= iy1) if (try self.evalGrad(.{ .{ .lo = ix0, .hi = ix1 }, .{ .lo = iy0, .hi = iy1 } })) |iv| {
                if (iv.estimated) self.estimated = true;
                if (iv.continuous) {
                    if (iv.v.hi < 0) return .{ .kind = .neg };
                    if (iv.v.lo > 0) return .{ .kind = .pos };
                    if (iv.v.lo == 0 and iv.v.hi == 0) return .{ .kind = .zero_plateau };
                }
            };
        }
        return .{ .kind = .uncertain_jump, .must_split = true };
    }

    fn subdivide(self: *Context, idx: u32, cell: Cell, cls: ClassifyResult, depth: u5) !void {
        if (!cls.must_split) {
            self.nodes.items[idx] = .{ .kind = cls.kind };
            if (cls.kind == .monotone) self.max_poly_err = @max(self.max_poly_err, cls.chord_err);
            return;
        }
        if (depth >= self.max_depth or cell.size <= 1) {
            if (cls.kind == .monotone and std.math.isFinite(cls.chord_err) and cls.chord_err <= self.options.tolerance) {
                self.nodes.items[idx] = .{ .kind = .monotone };
                self.max_poly_err = @max(self.max_poly_err, cls.chord_err);
                return;
            }
            if (!self.options.allow_estimates) return error.UncertifiedBoundary;
            self.uncertain_cells += 1;
            self.estimated = true;
            self.max_poly_err = @max(self.max_poly_err, std.math.hypot(self.xAt(cell.x + cell.size) - self.xAt(cell.x), self.yAt(cell.y + cell.size) - self.yAt(cell.y)));
            self.nodes.items[idx] = .{ .kind = if (cls.kind == .uncertain_jump) .uncertain_jump else .uncertain_smooth };
            return;
        }
        const first: u32 = @intCast(self.nodes.items.len);
        try self.nodes.appendNTimes(self.allocator, .{}, 4);
        self.nodes.items[idx] = .{ .first_child = first, .kind = .internal };
        for (0..4) |k| {
            const kid = cell.child(@intCast(k & 1), @intCast(k >> 1));
            try self.subdivide(first + @as(u32, @intCast(k)), kid, try self.classify(kid), depth + 1);
        }
    }

    fn nodeAt(self: *const Context, x: u32, y: u32, size: u32) ?u32 {
        if (x >= self.span or y >= self.span) return null;
        var idx: u32 = 0;
        var cell: Cell = .{ .x = 0, .y = 0, .size = self.span };
        while (cell.size > size) {
            const n = self.nodes.items[idx];
            if (n.kind != .internal) return null;
            const half = cell.size >> 1;
            const dx: u32 = @intFromBool(x >= cell.x + half);
            const dy: u32 = @intFromBool(y >= cell.y + half);
            idx = n.first_child + 2 * dy + dx;
            cell = cell.child(dx, dy);
        }
        return idx;
    }

    fn hasFinerNeighbor(self: *const Context, cell: Cell) bool {
        const half = cell.size >> 1;
        if (half == 0) return false;
        const s: i64 = cell.size;
        const h: i64 = half;
        const x: i64 = cell.x;
        const y: i64 = cell.y;
        for ([8][2]i64{
            .{ x - h, y }, .{ x - h, y + h }, .{ x + s, y }, .{ x + s, y + h },
            .{ x, y - h }, .{ x + h, y - h }, .{ x, y + s }, .{ x + h, y + s },
        }) |pr| {
            if (pr[0] < 0 or pr[1] < 0) continue;
            const ni = self.nodeAt(@intCast(pr[0]), @intCast(pr[1]), half) orelse continue;
            if (self.nodes.items[ni].kind == .internal) return true;
        }
        return false;
    }

    fn balance(self: *Context) !void {
        var q: std.ArrayList(Cell) = .empty;
        defer q.deinit(self.allocator);
        try self.collectLeaves(0, .{ .x = 0, .y = 0, .size = self.span }, &q);
        var head: usize = 0;
        while (head < q.items.len) : (head += 1) {
            const c = q.items[head];
            if (c.size <= 1) continue;
            const idx = self.nodeAt(c.x, c.y, c.size) orelse continue;
            const kind = self.nodes.items[idx].kind;
            if (kind == .internal or !self.hasFinerNeighbor(c)) continue;
            try self.charge(1);
            const first: u32 = @intCast(self.nodes.items.len);
            try self.nodes.appendNTimes(self.allocator, .{}, 4);
            self.nodes.items[idx] = .{ .first_child = first, .kind = .internal };
            const depth: u5 = @intCast(@ctz(self.span) - @ctz(c.size));
            if (kind == .neg or kind == .pos or kind == .zero_plateau or kind == .empty_domain) {
                for (0..4) |k| self.nodes.items[first + k] = .{ .kind = kind };
            } else for (0..4) |k| {
                const kid = c.child(@intCast(k & 1), @intCast(k >> 1));
                try self.subdivide(first + @as(u32, @intCast(k)), kid, try self.classify(kid), depth + 1);
            }
            const s: i64 = c.size;
            for ([4][2]i64{ .{ 0, -s }, .{ s, 0 }, .{ 0, s }, .{ -s, 0 } }) |d| {
                const nx = @as(i64, c.x) + d[0];
                const ny = @as(i64, c.y) + d[1];
                if (nx >= 0 and ny >= 0 and nx < self.span and ny < self.span)
                    try q.append(self.allocator, .{ .x = @intCast(nx), .y = @intCast(ny), .size = c.size });
            }
        }
    }

    fn collectLeaves(self: *const Context, idx: u32, cell: Cell, out: *std.ArrayList(Cell)) !void {
        if (cell.size <= 1) return;
        const n = self.nodes.items[idx];
        if (n.kind != .internal) return out.append(self.allocator, cell);
        for (0..4) |k| try self.collectLeaves(n.first_child + @as(u32, @intCast(k)), cell.child(@intCast(k & 1), @intCast(k >> 1)), out);
    }
};

fn step4(x: f64, comptime up: bool) f64 {
    var v = x;
    inline for (0..4) |_| v = if (up) B.up(v) else B.down(v);
    return v;
}
