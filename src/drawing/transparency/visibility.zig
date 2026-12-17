//! Where a piece can show: its box, and the region of the paint it is
//! drawn within, traced by lines.
const std = @import("std");
const coord = @import("coordinates.zig");
const g = @import("../geometry.zig");
const Path = @import("../path/Path.zig");

/// Where a piece can show: within `cover`, a box in its paint's own
/// coordinates, and, when it is drawn within another paint, within that
/// paint's region, traced by `lines` in world coordinates.
pub const Where = struct {
    within: ?struct { lines: *const Path, transform: g.Transform } = null,
    cover: g.BBox,
    fill: ?Path.View = null,

    /// For an oblique linear functional, a box may cross invisible
    /// breaks. The control hull bounds a filled polynomial path; strokes
    /// and arcs retain the conservative box. Never extrapolate a plane
    /// chosen on this tighter domain to unsupported box corners.
    pub fn range(self: Where, gpa: std.mem.Allocator, f: coord.Field) !coord.Range {
        var box = try f.bounds(self.cover);
        const path = self.fill orelse return box;
        if (f.radial or f.direction.x.zero() or f.direction.y.zero()) return box;
        var extrema: ?struct { low: g.Point, high: g.Point } = null;
        // Accumulate only two source points. Big integers from comparing
        // successive control points need not survive the current iteration.
        var temp = std.heap.ArenaAllocator.init(gpa);
        defer temp.deinit();
        const a = temp.allocator();
        var it = path.iterator();
        while (it.next()) |segment| {
            const pts: []const g.Point = switch (segment) {
                .close => continue,
                .arc => return box,
                .move, .line => |p| &.{p},
                .cubic => |curve| &.{ curve.c1, curve.c2, curve.end },
            };
            for (pts) |p| {
                if (extrema) |*e| {
                    defer _ = temp.reset(.retain_capacity);
                    const d = coord.Vec{ .x = try f.direction.x.copy(a), .y = try f.direction.y.copy(a) };
                    const v = try coord.Vec.from(a, p);
                    if ((try d.dot(try v.sub(try coord.Vec.from(a, e.low)))).negative()) e.low = p else if ((try d.dot(try (try coord.Vec.from(a, e.high)).sub(v))).negative()) e.high = p;
                } else extrema = .{ .low = p, .high = p };
            }
        }
        if (extrema) |e| {
            const low = try f.parameter(try coord.Vec.from(f.origin.x.arena(), e.low));
            const high = try f.parameter(try coord.Vec.from(f.origin.x.arena(), e.high));
            if (try box.high.less(low) or try high.less(box.low)) return box;
            if (try box.low.less(low)) box.low = low;
            if (try high.less(box.high)) box.high = high;
        }
        return box;
    }

    /// Whether a patch, which lies within its control points, can show
    /// there; `slack` is how closely the lines trace their region.
    pub fn meets(self: Where, net: *const [16]g.Point, slack: f64) bool {
        if (!g.BBox.fromSlice(net).overlaps(self.cover, 0)) return false;
        const inside = self.within orelse return true;
        var world: g.BBox = .fromPoint(inside.transform.apply(net[0]));
        for (net[1..]) |point| world = world.include(inside.transform.apply(point));
        return regionMeets(inside.lines, world.expanded(slack));
    }
};

/// Whether a region traced by closed `lines`, filled by the nonzero rule,
/// meets `box`: a line crosses it, or its center lies inside.
fn regionMeets(lines: *const Path, box: g.BBox) bool {
    const center = box.min.add(box.max).scale(0.5);
    var winding: i32 = 0;
    var start: g.Point = .zero;
    var current: g.Point = .zero;
    for (0..lines.segments.len) |i| {
        const end = switch (lines.segments.tag(i)) {
            .move => {
                current = lines.segments.endPoint(i).?;
                start = current;
                continue;
            },
            .line => lines.segments.endPoint(i).?,
            .close => start,
            .arc, .cubic => unreachable,
        };
        if (crosses(current, end, box)) return true;
        const side = end.sub(current).cross(center.sub(current));
        if (current.y <= center.y) {
            if (end.y > center.y and side > 0) winding += 1;
        } else if (end.y <= center.y and side < 0) winding -= 1;
        current = end;
    }
    return winding != 0;
}

/// Whether the segment from `a` to `b` meets `box`, by Liang and Barsky's
/// clipping.
fn crosses(a: g.Point, b: g.Point, box: g.BBox) bool {
    const d = b.sub(a);
    var enter: f64 = 0;
    var leave: f64 = 1;
    for ([_][2]f64{ .{ -d.x, a.x - box.min.x }, .{ d.x, box.max.x - a.x }, .{ -d.y, a.y - box.min.y }, .{ d.y, box.max.y - a.y } }) |bound| {
        const p, const q = bound;
        if (p == 0) {
            if (q < 0) return false;
            continue;
        }
        const r = q / p;
        if (p < 0) {
            if (r > leave) return false;
            enter = @max(enter, r);
        } else {
            if (r < enter) return false;
            leave = @min(leave, r);
        }
    }
    return true;
}
