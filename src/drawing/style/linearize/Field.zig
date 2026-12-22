//! A cover by bilinear interpolants in the original parameters. Adjacent
//! leaves may have unequal sizes. Both error bounds apply on a shared edge.
const std = @import("std");
const linear = @import("../linearize.zig");
const subdivision = @import("../../subdivision.zig");
const Grid = subdivision.Grid;
const Split = subdivision.Split;
const Color = @import("../Color.zig");
const Field = @This();
const Allocator = std.mem.Allocator;

pub const Patch = @import("../color_bounds.zig").Interpolant(2);

pub const Options = struct {
    const defaults: linear.Options = .{};
    tolerance: f64 = defaults.tolerance,
    max_depth: usize = defaults.max_depth,
    max_patches: usize = 1 << 20,
    max_work: usize = defaults.max_work,
    allow_estimates: bool = false,

    pub fn proof(self: Options) !linear.Proof {
        return linear.Proof.init(.{ .tolerance = self.tolerance, .max_work = self.max_work, .allow_estimates = self.allow_estimates });
    }
};

patches: []const Patch,
max_error: f64,
estimated: bool,

pub fn deinit(self: *Field, allocator: Allocator) void {
    allocator.free(self.patches);
    self.* = undefined;
}

fn sample(proof: *linear.Proof, points: anytype, point: Patch.Point) !Color {
    try proof.charge();
    return points.evaluate(point);
}

fn root(proof: *linear.Proof, points: anytype, box: Patch.Box) !Patch {
    var patch: Patch = .{ .domain = box, .colors = undefined };
    const u = [2]f64{ box[0].lo, box[0].hi };
    const v = [2]f64{ box[1].lo, box[1].hi };
    // A collapsed axis has only one distinct coordinate.
    const du: usize = @intFromBool(u[0] != u[1]);
    const dv: usize = @intFromBool(v[0] != v[1]);
    var values: [2][2]Color = undefined;
    for (0..du + 1) |i| for (0..dv + 1) |j| {
        values[i][j] = try sample(proof, points, .{ u[i], v[j] });
    };
    inline for (subdivision.corners, &patch.colors) |p, *color| color.* = values[p[0] * du][p[1] * dv];
    return patch;
}

const Cell = struct {
    patch: Patch,
    level: usize = 0,
    depths: [2]usize = .{ 0, 0 },

    // The polynomial part alone suggests an axis when its normalized
    // second derivative bound / 8 exceeds tolerance. Inconclusive covers
    // (including guards) refine the less subdivided available direction.
    fn choose(self: *const Cell, bend: [2]f64, tolerance: f64, mid: [2]f64) !Split {
        var active: [2]bool = undefined;
        inline for (self.patch.domain, mid, &active) |span, m, *able| able.* = span.lo < m and m < span.hi;
        if (!active[0] and !active[1]) return error.PrecisionRange;
        if (!active[0] or !active[1]) return .{ .u = active[0], .v = active[1] };
        const u = bend[0] * 0.125 > tolerance;
        const v = bend[1] * 0.125 > tolerance;
        if (u or v) return .{ .u = u, .v = v };
        return .{ .u = self.depths[0] <= self.depths[1], .v = self.depths[1] < self.depths[0] };
    }
};

/// All new points of one split fit in a 3 by 3 stencil. Child patches
/// inherit its values, including both copies of every interior edge.
const Stencil = struct {
    grid: Grid,
    split: Split,
    values: [3][3]Color = undefined,

    fn fill(self: *Stencil, proof: *linear.Proof, points: anytype, patch: *const Patch) !bool {
        const last_u: usize = if (self.split.u) 2 else 1;
        const last_v: usize = if (self.split.v) 2 else 1;
        inline for (subdivision.corners, patch.colors) |p, c| self.values[p[0] * last_u][p[1] * last_v] = c;
        var violates = false;
        for (0..last_u + 1) |i| for (0..last_v + 1) |j| {
            if ((i == 0 or i == last_u) and (j == 0 or j == last_v)) continue;
            const p: Patch.Point = .{ self.grid.u[i], self.grid.v[j] };
            const c = if (i > 0 and p[0] == self.grid.u[0])
                self.values[0][j]
            else if (j > 0 and p[1] == self.grid.v[0])
                self.values[i][0]
            else
                try sample(proof, points, p);
            self.values[i][j] = c;
            if (c.maxDiff(patch.at(p)) > proof.tolerance) violates = true;
        };
        return violates;
    }

    fn domain(self: *const Stencil, at: [2]u1) Patch.Box {
        const u, const v = self.grid.child(at);
        return .{ .{ .lo = u[0], .hi = u[1] }, .{ .lo = v[0], .hi = v[1] } };
    }

    fn child(self: *const Stencil, parent: *const Cell, at: [2]u1) Cell {
        var colors: Patch.Corners = undefined;
        inline for (&colors, subdivision.corners) |*c, p| c.* = self.values[@as(usize, at[0]) + p[0]][@as(usize, at[1]) + p[1]];
        return .{
            .patch = .{ .domain = self.domain(at), .colors = colors },
            .level = parent.level + 1,
            .depths = .{ parent.depths[0] + @as(usize, @intFromBool(self.split.u)), parent.depths[1] + @as(usize, @intFromBool(self.split.v)) },
        };
    }

    fn certifyParent(self: *const Stencil, proof: *linear.Proof, boxes: anytype, patch: *const Patch) !?f64 {
        var worst: f64 = 0;
        for (self.split.children()) |at| {
            const bound = try proof.prove(2, boxes, patch, self.domain(at), @intFromBool(self.split.u), 1) orelse return null;
            worst = @max(worst, bound);
        }
        return worst;
    }
};

/// One pair of queries and one work counter serve the whole traversal.
/// Only pending siblings survive a descent. No topology or DAG values
/// are attached to a result patch.
pub fn build(allocator: Allocator, options: Options, proof: *linear.Proof, points: anytype, boxes: anytype, box: Patch.Box) !Field {
    if (options.max_patches == 0) return error.PatchLimit;
    var patches: std.ArrayList(Patch) = .empty;
    defer patches.deinit(allocator);
    var pending: std.ArrayList(Cell) = .empty;
    defer pending.deinit(allocator);
    var current: Cell = .{ .patch = try root(proof, points, box) };
    var worst: f64 = 0;
    while (true) {
        const patch = &current.patch;
        var bend: [2]f64 = @splat(0);
        var bound = try proof.check(2, boxes, patch, patch.domain, &bend);
        if (bound == null) {
            var mid: [2]f64 = undefined;
            inline for (patch.domain, &mid) |span, *m| m.* = subdivision.midpoint(span.lo, span.hi);
            const split = try current.choose(bend, proof.tolerance, mid);
            const u, const v = patch.domain;
            var stencil: Stencil = .{ .split = split, .grid = .{
                .u = Grid.lines(u.lo, u.hi, mid[0], split.u),
                .v = Grid.lines(v.lo, v.hi, mid[1], split.v),
            } };
            if (!try stencil.fill(proof, points, patch)) bound = try stencil.certifyParent(proof, boxes, patch);
            if (bound == null) {
                if (current.level >= options.max_depth) return error.DepthLimit;
                const children = split.children();
                if (children.len > options.max_patches - patches.items.len - pending.items.len) return error.PatchLimit;
                var k = children.len;
                try pending.ensureUnusedCapacity(allocator, k - 1);
                while (k > 1) {
                    k -= 1;
                    pending.appendAssumeCapacity(stencil.child(&current, children[k]));
                }
                current = stencil.child(&current, children[0]);
                continue;
            }
        }
        try patches.append(allocator, patch.*);
        worst = @max(worst, bound.?);
        current = pending.pop() orelse break;
    }
    return .{ .patches = try patches.toOwnedSlice(allocator), .max_error = worst, .estimated = proof.estimated };
}
