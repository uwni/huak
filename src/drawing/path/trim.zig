//! Cutting by segment time or a rectangle, retaining arcs and solved cubics.
const std = @import("std");
const g = @import("../geometry.zig");
const Point = g.Point;
const Path = @import("Path.zig");
const cubic_roots = @import("cubic/roots.zig");
const cubicRootsUnit = cubic_roots.cubicRootsUnit;
const bezierPolynomial = cubic_roots.bezierPolynomial;

/// Native pieces share their source event endpoints exactly. A retained
/// arc carries its rephased frame, even after a non-uniform placement.
fn keep(source: Path, index: usize, result: *Path, curve: Path.Curve, lo: f64, hi: f64, need_move: *bool, comptime fragments: bool) !void {
    const piece = curve.subsegment(lo, hi);
    // Drop stationary fragments before writing either column or assigning
    // knot indices. A subsequent compaction would shift solved directions.
    if (fragments) switch (piece) {
        .line => |line| if (line[0].eql(line[1])) return,
        .cubic => |c| if (c.startTangent().eql(.zero)) return,
        .arc => |a| if (a.sweep == 0 or (a.u.eql(.zero) and a.v.eql(.zero))) return,
    };
    if (need_move.*) try result.moveTo(piece.start());
    switch (piece) {
        .arc => |arc| try result.arcTo(arc),
        .cubic => |cut| {
            const dirs = source.solvedAt(index, curve.cubic);
            try result.solvedCubicTo(cut, if (lo == 0) dirs[0] else .zero, if (hi == 1) dirs[1] else .zero);
        },
        .line => |line| try result.lineTo(line[1]),
    }
    need_move.* = false;
}

/// Cut by drawable-segment parameter, preserving exact cubic geometry and
/// pen-up discontinuities. A reversed interval returns the reversed cut.
/// A zero-width cut selects the same segment boundary as curveAt.
pub fn trimmed(self: Path, allocator: std.mem.Allocator, begin: f64, end: f64) anyerror!Path {
    const count: f64 = @floatFromInt(self.segmentCount());
    if (!std.math.isFinite(begin) or !std.math.isFinite(end) or begin < 0 or end < 0 or begin > count or end > count) return error.InvalidParameter;
    if (begin > end) {
        var forward = try trimmed(self, allocator, end, begin);
        defer forward.deinit();
        return forward.reverse(allocator);
    }
    if (begin == 0 and end == count) return self.clone(allocator);
    var result = Path.init(allocator);
    errdefer result.deinit();
    if (begin == end) {
        const selected = try self.curveAt(begin);
        const point = selected.at(selected.t);
        try result.moveTo(point);
        switch (selected.curve) {
            .arc => |a| try result.arcTo(a.subsegment(selected.t, selected.t)),
            .cubic => try result.cubicTo(point, point, point),
            .line => try result.lineTo(point),
        }
        return result;
    }
    var time: f64 = 0;
    var current: Point = .zero;
    var start: Point = .zero;
    var need_move = true;
    var subpath_time: f64 = 0;
    for (0..self.segments.len) |index| {
        const segment = self.segments.get(index);
        if (segment == .move) {
            current = segment.move;
            start = current;
            need_move = true;
            subpath_time = time;
            continue;
        }
        if (segment == .close and current.eql(start)) {
            if (begin <= subpath_time and end >= time and result.open) try result.close();
            current = start;
            continue;
        }
        const curve = Path.Curve.fromSegment(segment, current, start);
        const lo = @max(0, begin - time);
        const hi = @min(1, end - time);
        if (hi > lo) {
            if (segment == .close and begin <= subpath_time and hi == 1) {
                try result.close();
            } else try keep(self, index, &result, curve, lo, hi, &need_move, false);
        }
        current = curve.end();
        time += 1;
    }
    return result;
}

/// Exact centerline clipping to a rectangle. Intersections split native
/// cubics using de Casteljau; retained fragments keep their controls.
/// This operation clips drawn paths. Filled pictures use a scene clip group
/// so the renderer can preserve the fill rule and boundary edges.
pub fn clippedToRect(self: Path, allocator: std.mem.Allocator, rect: g.BBox) !Path {
    return clip(self, allocator, rect, true);
}

/// Return nonstationary open runs, including any visible part of a closing edge.
pub fn clippedFragments(self: Path, allocator: std.mem.Allocator, rect: g.BBox) !Path {
    return clip(self, allocator, rect, false);
}

fn clip(self: Path, allocator: std.mem.Allocator, rect: g.BBox, comptime close_contours: bool) !Path {
    if (!rect.min.isFinite() or !rect.max.isFinite() or rect.min.x > rect.max.x or rect.min.y > rect.max.y) return error.InvalidParameter;
    var result = Path.init(allocator);
    errdefer result.deinit();
    var current: Point = .zero;
    var start: Point = .zero;
    var need_move = true;
    var contour_kept = true;
    for (0..self.segments.len) |index| {
        const segment = self.segments.get(index);
        if (segment == .move) {
            current = segment.move;
            start = current;
            need_move = true;
            contour_kept = true;
            continue;
        }
        const curve = Path.Curve.fromSegment(segment, current, start);
        var cuts: std.ArrayList(f64) = .empty;
        defer cuts.deinit(allocator);
        try cuts.appendSlice(allocator, &.{ 0, 1 });
        inline for (.{ "x", "y" }) |axis| {
            for ([_]f64{ @field(rect.min, axis), @field(rect.max, axis) }) |boundary| {
                if (curve == .arc) {
                    var roots: [2]f64 = undefined;
                    const count = curve.arc.axisTimes(axis, boundary, &roots);
                    try cuts.appendSlice(allocator, roots[0..count]);
                    continue;
                }
                if (curve == .line) {
                    const a = @field(curve.line[0], axis);
                    const b = @field(curve.line[1], axis);
                    if (a != b and boundary > @min(a, b) and boundary < @max(a, b))
                        try cuts.append(allocator, @floatCast((@as(f128, boundary) - a) / (@as(f128, b) - a)));
                    continue;
                }
                const c = curve.cubic;
                const roots = cubicRootsUnit(allocator, bezierPolynomial(@field(c.p0, axis), @field(c.p1, axis), @field(c.p2, axis), @field(c.p3, axis), boundary)) catch |err| switch (err) {
                    error.CoincidentCurves => continue,
                    else => return err,
                };
                defer allocator.free(roots);
                // Distinct rectangle crossings may be very close in
                // parameter space while far apart in path coordinates.
                // Keep their event identities; exact duplicates are
                // discarded by the interval loop below.
                try cuts.appendSlice(allocator, roots);
            }
        }
        std.mem.sort(f64, cuts.items, {}, std.sort.asc(f64));
        for (0..cuts.items.len - 1) |i| {
            const lo = cuts.items[i];
            const hi = cuts.items[i + 1];
            if (hi <= lo) continue;
            const mid = (lo + hi) * 0.5;
            if (!rect.contains(curve.at(mid))) {
                need_move = true;
                contour_kept = false;
                continue;
            }
            try keep(self, index, &result, curve, lo, hi, &need_move, !close_contours);
        }
        // A fully retained contour must keep its closed stroke join. Only
        // the final retained line is replaced; partially cut contours stay
        // open and retain their clipping endpoints and cap semantics.
        if (close_contours and segment == .close and contour_kept and result.open and result.segments.len != 0 and result.segments.tag(result.segments.len - 1) == .line) {
            _ = result.segments.pop();
            try result.close();
        }
        current = curve.end();
    }
    return result;
}
