//! Exact boundaries of disks and concentric rings. Traverse from
//! infinity inwards. All crossings of the same radius change winding together.
const std = @import("std");
const Path = @import("../../path/Path.zig");
const api = @import("../root.zig");
const regions = @import("regions.zig");
const checkPrecision = @import("path.zig").checkPrecision;

/// Consume one closed contour without allocating a subpath.
fn take(remaining: *[]const Path.Segment) ?Path.CircleInfo {
    for (remaining.*, 0..) |s, i| {
        if (s != .close) continue;
        const circle = Path.arcs.circleFromSegments(remaining.*[0 .. i + 1]) orelse return null;
        remaining.* = remaining.*[i + 1 ..];
        return circle;
    }
    return null;
}

const Boundary = struct {
    circle: Path.CircleInfo,
    operand: usize,
    fn descending(_: void, a: Boundary, b: Boundary) bool {
        return a.circle.radius > b.circle.radius;
    }
};

fn appendBoundary(result: *Path, circle: Path.CircleInfo, radius: f64, outer: bool) !void {
    var ring = try circle.path(result.allocator, radius);
    defer ring.deinit();
    if (outer) return result.append(ring);
    var hole = try ring.reverse(result.allocator);
    defer hole.deinit();
    try result.append(hole);
}

pub fn combine(allocator: std.mem.Allocator, a: Path, b: Path, operation: api.Operation, options: api.Options) !?Path {
    var events: std.ArrayList(Boundary) = .empty;
    defer events.deinit(allocator);
    for ([_]Path{ a, b }, 0..) |input, operand| {
        var remaining: []const Path.Segment = input.segments.items;
        while (remaining.len > 0) {
            const circle = take(&remaining) orelse return null;
            try checkPrecision(@max(@abs(circle.center.x), @abs(circle.center.y)) + circle.radius, options.tolerance);
            if (events.items.len != 0 and !circle.center.eql(events.items[0].circle.center)) return null;
            try events.append(allocator, .{ .circle = circle, .operand = operand });
        }
    }
    std.mem.sort(Boundary, events.items, {}, Boundary.descending);
    var result = Path.init(allocator);
    errdefer result.deinit();
    var w = [2]i32{ 0, 0 };
    var inside = false;
    var index: usize = 0;
    while (index < events.items.len) {
        const disk = events.items[index].circle;
        while (index < events.items.len and events.items[index].circle.radius == disk.radius) : (index += 1) {
            const event = events.items[index];
            w[event.operand] += event.circle.orientation;
        }
        const next = regions.inside(w, options.fill_rule, operation);
        if (next == inside) continue;
        try appendBoundary(&result, disk, disk.radius, next);
        inside = next;
    }
    return result;
}

fn shifted(radius: f64, delta: f64) !f64 {
    const r = radius + delta;
    if (!std.math.isFinite(r) or r == radius) return error.PrecisionRange;
    return @max(0, r);
}

/// Normalization above emits alternating outer and inner circles in descending
/// order. Expand the occupied radial intervals, dropping eroded rings and
/// merging neighbors that meet. The center of a disk is never a boundary.
pub fn offset(allocator: std.mem.Allocator, base: Path, distance: f64) !Path {
    var result = Path.init(allocator);
    errdefer result.deinit();
    var remaining: []const Path.Segment = base.segments.items;
    var pending: ?Path.CircleInfo = null;
    while (remaining.len > 0) {
        const outer = take(&remaining) orelse return error.InvalidPath;
        const hole = take(&remaining);
        const high = try shifted(outer.radius, distance);
        const low = if (hole) |h| try shifted(h.radius, -distance) else 0;
        if (high <= low) continue;
        if (pending) |inner| {
            if (high < inner.radius) {
                try appendBoundary(&result, inner, inner.radius, false);
                try appendBoundary(&result, outer, high, true);
            }
        } else try appendBoundary(&result, outer, high, true);
        if (low == 0) return result;
        pending = hole;
        pending.?.radius = low;
    }
    if (pending) |inner| try appendBoundary(&result, inner, inner.radius, false);
    return result;
}
