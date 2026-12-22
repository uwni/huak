//! Clipped-region adaptive patch filling and conservative clip/box geometry queries.
const std = @import("std");
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const region_ops = @import("../../region/root.zig");
const linear = @import("../linearize.zig");
const subdivision = @import("../../subdivision.zig");
const Grid = subdivision.Grid;
const Split = subdivision.Split;
const Color = @import("../Color.zig");
const Field = @import("Field.zig");
const Patch = Field.Patch;
const Allocator = std.mem.Allocator;

pub fn pointOnBoundary(clip: *const Path, pt: g.Point) bool {
    const eps = 1e-12;
    var cur: g.Point = .zero;
    var start: g.Point = .zero;
    var it = clip.segments.iterator();
    while (it.next()) |seg| switch (seg) {
        .move => |p| {
            cur = p;
            start = p;
        },
        .line => |p| {
            if (pointOnSegment(cur, p, pt, eps)) return true;
            cur = p;
        },
        .cubic => |c| {
            const min_x = @min(cur.x, c.c1.x, c.c2.x, c.end.x) - eps;
            const max_x = @max(cur.x, c.c1.x, c.c2.x, c.end.x) + eps;
            const min_y = @min(cur.y, c.c1.y, c.c2.y, c.end.y) - eps;
            const max_y = @max(cur.y, c.c1.y, c.c2.y, c.end.y) + eps;
            if (pt.x >= min_x and pt.x <= max_x and pt.y >= min_y and pt.y <= max_y) {
                if (cur.distance(pt) <= eps or c.end.distance(pt) <= eps) return true;
            }
            cur = c.end;
        },
        .arc => |a| {
            if (a.start.distance(pt) <= eps or a.end.distance(pt) <= eps) return true;
            cur = a.end;
        },
        .close => {
            if (!cur.eql(start) and pointOnSegment(cur, start, pt, eps)) return true;
            cur = start;
        },
    };
    return false;
}

fn pointOnSegment(a: g.Point, b: g.Point, p: g.Point, eps: f64) bool {
    if (p.x < @min(a.x, b.x) - eps or p.x > @max(a.x, b.x) + eps or p.y < @min(a.y, b.y) - eps or p.y > @max(a.y, b.y) + eps) return false;
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len = std.math.hypot(dx, dy);
    if (len == 0) return a.distance(p) <= eps;
    return @abs((p.x - a.x) * dy - (p.y - a.y) * dx) <= eps * len;
}

/// Strictly sound check: returns true only when `box` is proved completely
/// outside `clip`. Uses segment control-point convex hulls plus one center
/// winding check when no boundary hull overlaps `box`.
pub fn boxDisjointFromClip(box: Patch.Box, clip: *const Path, bbox: g.BBox) !bool {
    const u, const v = box;
    if (u.hi < bbox.min.x or u.lo > bbox.max.x or v.hi < bbox.min.y or v.lo > bbox.max.y) return true;
    var current: g.Point = .zero;
    var start: g.Point = .zero;
    var it = clip.segments.iterator();
    while (it.next()) |seg| switch (seg) {
        .move => |p| {
            current = p;
            start = p;
        },
        .line => |p| {
            if (hullOverlaps(u, v, @min(current.x, p.x), @max(current.x, p.x), @min(current.y, p.y), @max(current.y, p.y))) return false;
            current = p;
        },
        .cubic => |c| {
            const min_x = @min(current.x, c.c1.x, c.c2.x, c.end.x);
            const max_x = @max(current.x, c.c1.x, c.c2.x, c.end.x);
            const min_y = @min(current.y, c.c1.y, c.c2.y, c.end.y);
            const max_y = @max(current.y, c.c1.y, c.c2.y, c.end.y);
            if (hullOverlaps(u, v, min_x, max_x, min_y, max_y)) return false;
            current = c.end;
        },
        .arc => |a| {
            const rx = @abs(a.u.x) + @abs(a.v.x);
            const ry = @abs(a.u.y) + @abs(a.v.y);
            if (hullOverlaps(u, v, a.center.x - rx, a.center.x + rx, a.center.y - ry, a.center.y + ry)) return false;
            current = a.end;
        },
        .close => {
            if (!current.eql(start)) {
                if (hullOverlaps(u, v, @min(current.x, start.x), @max(current.x, start.x), @min(current.y, start.y), @max(current.y, start.y))) return false;
            }
            current = start;
        },
    };
    const center: g.Point = .{ .x = subdivision.midpoint(u.lo, u.hi), .y = subdivision.midpoint(v.lo, v.hi) };
    return (try region_ops.windingAt(clip.*, center)) == 0;
}

inline fn hullOverlaps(u: std.meta.Child(Patch.Box), v: std.meta.Child(Patch.Box), min_x: f64, max_x: f64, min_y: f64, max_y: f64) bool {
    return !(u.hi < min_x or u.lo > max_x or v.hi < min_y or v.lo > max_y);
}

fn trySample(proof: *linear.Proof, points: anytype, point: Patch.Point) !?Color {
    try proof.charge();
    return points.evaluate(point) catch |err| switch (err) {
        error.InvalidColor, error.DivisionByZero, error.NonFinite => null,
        else => return err,
    };
}

const RegionCell = struct {
    domain: Patch.Box,
    colors: [4]?Color,
    level: usize = 0,
    depths: [2]usize = .{ 0, 0 },

    fn choose(self: *const RegionCell, bend: [2]f64, tolerance: f64, mid: [2]f64, use_bend: bool) !Split {
        var active: [2]bool = undefined;
        inline for (self.domain, mid, &active) |span, m, *able| able.* = span.lo < m and m < span.hi;
        if (!active[0] and !active[1]) return error.PrecisionRange;
        if (!active[0] or !active[1]) return .{ .u = active[0], .v = active[1] };
        if (!use_bend) return .{ .u = true, .v = true };
        const u = bend[0] * 0.125 > tolerance;
        const v = bend[1] * 0.125 > tolerance;
        if (u or v) return .{ .u = u, .v = v };
        return .{ .u = self.depths[0] <= self.depths[1], .v = self.depths[1] < self.depths[0] };
    }
};

/// Adaptively cover one clipped region, appending patches into `out` and
/// skipping subboxes proved completely disjoint from `clip`. Corners outside
/// `clip` that fail evaluation (e.g. poles outside the region) force further
/// refinement or get filled with valid-corner means under guarded proofs.
pub fn buildInRegion(
    allocator: Allocator,
    options: Field.Options,
    proof: *linear.Proof,
    points: anytype,
    boxes: anytype,
    clip: *const Path,
    bbox: g.BBox,
    out: *std.ArrayList(Patch),
    worst_error: *f64,
) !Field.Fill {
    const start_index: u32 = @intCast(out.items.len);
    const root_box: Patch.Box = .{
        .{ .lo = bbox.min.x, .hi = bbox.max.x },
        .{ .lo = bbox.min.y, .hi = bbox.max.y },
    };

    const center: Patch.Point = .{ subdivision.midpoint(root_box[0].lo, root_box[0].hi), subdivision.midpoint(root_box[1].lo, root_box[1].hi) };
    if (try trySample(proof, points, center)) |c| {
        const solid_patch: Patch = .{ .domain = root_box, .colors = @splat(c) };
        if (try proof.testBox(2, boxes, &solid_patch, root_box)) |bound| {
            worst_error.* = @max(worst_error.*, bound);
            return .{ .solid = c };
        }
    }

    var root_colors: [4]?Color = undefined;
    const ru = [2]f64{ root_box[0].lo, root_box[0].hi };
    const rv = [2]f64{ root_box[1].lo, root_box[1].hi };
    inline for (subdivision.corners, &root_colors) |p, *slot| {
        slot.* = try trySample(proof, points, .{ ru[p[0]], rv[p[1]] });
    }

    var pending: std.ArrayList(RegionCell) = .empty;
    defer pending.deinit(allocator);
    try pending.append(allocator, .{ .domain = root_box, .colors = root_colors });

    while (pending.pop()) |cell| {
        if (try boxDisjointFromClip(cell.domain, clip, bbox)) continue;
        var valid_count: usize = 0;
        var sum_r: f64 = 0;
        var sum_g: f64 = 0;
        var sum_b: f64 = 0;
        var sum_a: f64 = 0;
        var colors: Patch.Corners = undefined;
        for (cell.colors, &colors) |maybe, *dest| {
            if (maybe) |c| {
                dest.* = c;
                valid_count += 1;
                sum_r += c.r;
                sum_g += c.g;
                sum_b += c.b;
                sum_a += c.a;
            }
        }
        const all_valid = valid_count == 4;
        if (valid_count == 0) {
            const RawBoxes = @TypeOf(boxes);
            const BoxesType = if (@typeInfo(RawBoxes) == .pointer) std.meta.Child(RawBoxes) else RawBoxes;
            if (@hasDecl(BoxesType, "isEmpty") and try boxes.isEmpty(cell.domain)) continue;
        }
        var bend: [2]f64 = @splat(0);
        if (valid_count > 0) {
            if (!all_valid) {
                const inv = 1.0 / @as(f64, @floatFromInt(valid_count));
                const fill_c: Color = .{ .r = sum_r * inv, .g = sum_g * inv, .b = sum_b * inv, .a = sum_a * inv };
                for (cell.colors, &colors) |maybe, *dest| {
                    if (maybe == null) dest.* = fill_c;
                }
            }
            const patch: Patch = .{ .domain = cell.domain, .colors = colors };
            if (try proof.check(2, boxes, &patch, patch.domain, &bend)) |bound| {
                if (out.items.len >= options.max_patches) return error.PatchLimit;
                try out.append(allocator, patch);
                worst_error.* = @max(worst_error.*, bound);
                continue;
            }
        }
        if (cell.level >= options.max_depth) return error.DepthLimit;
        var mid: [2]f64 = undefined;
        inline for (cell.domain, &mid) |span, *m| m.* = subdivision.midpoint(span.lo, span.hi);
        const split = try cell.choose(bend, proof.tolerance, mid, all_valid);
        const u, const v = cell.domain;
        const grid: Grid = .{
            .u = Grid.lines(u.lo, u.hi, mid[0], split.u),
            .v = Grid.lines(v.lo, v.hi, mid[1], split.v),
        };
        const last_u: usize = if (split.u) 2 else 1;
        const last_v: usize = if (split.v) 2 else 1;
        var vals: [3][3]?Color = undefined;
        inline for (subdivision.corners, cell.colors) |p, c| vals[p[0] * last_u][p[1] * last_v] = c;
        for (0..last_u + 1) |i| for (0..last_v + 1) |j| {
            if ((i == 0 or i == last_u) and (j == 0 or j == last_v)) continue;
            const pt: Patch.Point = .{ grid.u[i], grid.v[j] };
            vals[i][j] = if (i > 0 and pt[0] == grid.u[0])
                vals[0][j]
            else if (j > 0 and pt[1] == grid.v[0])
                vals[i][0]
            else
                try trySample(proof, points, pt);
        };
        const children = split.children();
        if (children.len > options.max_patches -| (out.items.len + pending.items.len)) return error.PatchLimit;
        var k = children.len;
        try pending.ensureUnusedCapacity(allocator, k);
        while (k > 0) {
            k -= 1;
            const at = children[k];
            const cu, const cv = grid.child(at);
            var child_colors: [4]?Color = undefined;
            inline for (&child_colors, subdivision.corners) |*c, p| c.* = vals[@as(usize, at[0]) + p[0]][@as(usize, at[1]) + p[1]];
            pending.appendAssumeCapacity(.{
                .domain = .{ .{ .lo = cu[0], .hi = cu[1] }, .{ .lo = cv[0], .hi = cv[1] } },
                .colors = child_colors,
                .level = cell.level + 1,
                .depths = .{ cell.depths[0] + @as(usize, @intFromBool(split.u)), cell.depths[1] + @as(usize, @intFromBool(split.v)) },
            });
        }
    }

    const added: u32 = @intCast(out.items.len - start_index);
    return .{ .patches = .{ .start = start_index, .len = added } };
}
