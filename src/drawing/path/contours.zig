//! Contours: splitting, contour ranges, the axis of one straight contour, joining, and appending a transformed path.
const std = @import("std");
const g = @import("../geometry.zig");
const Point = g.Point;
const Cubic = g.Cubic;
const Path = @import("Path.zig");
const place = @import("placement.zig");
const segmentFinite = place.segmentFinite;
const mapSegment = place.mapSegment;

/// Split at every move, preserving contour order, exact geometry, winding
/// and open/closed state, including move-only contours. This does not group
/// holes with their enclosing contours or resolve intersections. The caller
/// owns each returned path and the slice, all allocated with allocator.
pub fn subpaths(self: Path, allocator: std.mem.Allocator) ![]Path {
    return split(self, allocator, .owned);
}

/// Read-only parts may share the source's immutable segment bank. Keep it
/// alive for the entire borrow. Release each part and the slice as usual.
/// Solved knot indices are relative to the original path, so those parts
/// still need their own rebased directions and seam witnesses.
pub fn sharedSubpaths(self: Path, allocator: std.mem.Allocator) ![]Path {
    if (self.knotRecords().len != 0) return subpaths(self, allocator);
    return split(self, allocator, .borrowed);
}

fn split(self: Path, allocator: std.mem.Allocator, comptime storage: enum { owned, borrowed }) ![]Path {
    const count = self.segments.count(.move);
    const result = try allocator.alloc(Path, count);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |*part| part.deinit();
        allocator.free(result);
    }
    var begin: usize = 0;
    while (begin < self.segments.len) {
        if (self.segments.tag(begin) != .move) return error.InvalidPath;
        var end = begin + 1;
        while (end < self.segments.len and self.segments.tag(end) != .move) : (end += 1) {}
        result[initialized] = if (storage == .borrowed)
            try borrowContour(allocator, self.segments.slice(begin, end))
        else
            try copyContour(self, allocator, begin, end);
        initialized += 1;
        begin = end;
    }
    return result;
}

fn borrowContour(allocator: std.mem.Allocator, span: Path.View) !Path {
    try Path.validateSegments(span, false);
    var part = Path.borrowed(allocator, span);
    part.start = span.endPoint(0);
    part.open = span.tag(span.len - 1) != .close;
    part.current = if (part.open) span.endPoint(span.len - 1) else part.start;
    return part;
}

fn copyContour(self: Path, allocator: std.mem.Allocator, begin: usize, end: usize) !Path {
    var part = Path.init(allocator);
    errdefer part.deinit();
    try part.segments.reserveFor(allocator, self.segments.slice(begin, end));
    for (begin..end) |index| switch (self.segments.get(index)) {
        .move => |point| try part.moveTo(point),
        .line => |point| try part.lineTo(point),
        .arc => |a| try part.arcTo(a),
        .cubic => |curve| {
            const c: Cubic = .{ .p0 = part.current orelse return error.InvalidPath, .p1 = curve.c1, .p2 = curve.c2, .p3 = curve.end };
            const dirs = self.solvedAt(index, c);
            try part.solvedCubicTo(c, dirs[0], dirs[1]);
        },
        .close => try part.close(),
    };
    return part;
}

/// Append another path with a transform applied to every point. This
/// avoids materializing a transformed temporary and then appending it.
pub fn appendTransformed(self: *Path, other: Path, t: g.Transform) !void {
    if (self.segments.overlaps(other.segments.view())) return error.InvalidPath;
    if (!t.isFinite()) return error.NonFinite;
    const offset = self.segments.len;
    for (other.knotRecords()) |k| _ = try k.mapped(other.segments.view(), t);
    try self.prepareKnotAppend(other, offset);
    // Validate every result before changing this path.
    var it = other.segments.iterator();
    while (it.next()) |segment| if (!segmentFinite(&segment, t)) return error.NonFinite;
    try self.segments.ensureUnusedCapacity(self.allocator, other.segments.len, other.segments.scalarCount());
    it = other.segments.iterator();
    while (it.next()) |segment| {
        var mapped = segment;
        mapSegment(&mapped, &t);
        self.segments.appendAssumeCapacity(mapped);
    }
    self.appendKnots(other, offset, t);
    if (other.current) |current| {
        self.current = t.apply(current);
        if (other.start) |start| self.start = t.apply(start);
        self.open = other.open;
    }
}

/// Connect a single open subpath whose first point matches this endpoint.
/// A mismatch is diagnosed instead of silently inserting a connector.
pub fn join(self: *Path, other: Path) !void {
    if (!self.open or !other.open or other.segments.len == 0) return error.InvalidPath;
    if (self.segments.overlaps(other.segments.view())) return error.InvalidPath;
    const first = switch (other.segments.get(0)) {
        .move => |p| p,
        else => return error.InvalidPath,
    };
    if (!g.tolerance.points(self.current.?, first)) return error.DisconnectedPath;
    const rest = other.segments.slice(1, other.segments.len);
    if (rest.contains(.move)) return error.InvalidPath;
    const offset = self.segments.len - 1;
    try self.prepareKnotAppend(other, offset);
    try self.segments.appendView(self.allocator, rest);
    self.appendKnots(other, offset, null);
    if (first.eql(self.current.?)) {
        self.current = other.current;
        return;
    }
    // Welding the MOVE also welds every stationary copy of that knot.
    // Test identity in the source, never proximity to the destination.
    const knot = self.current.?;
    for (offset + 1..self.segments.len) |i| switch (self.segments.get(i)) {
        .line => |p| {
            if (!p.eql(first)) break;
            self.segments.set(i, .{ .line = knot });
        },
        .cubic => |c| {
            if (!c.c1.eql(first) or !c.c2.eql(first) or !c.end.eql(first)) break;
            self.segments.set(i, .{ .cubic = .{ .c1 = knot, .c2 = knot, .end = knot } });
        },
        .arc => |source| {
            var a = source;
            defer self.segments.set(i, .{ .arc = a });
            a.start = knot;
            if (a.sweep != 0 and (!a.u.eql(.zero) or !a.v.eql(.zero))) break;
            a.end = knot;
            a.center = knot.sub(a.u);
        },
        .move, .close => unreachable,
    } else return;
    self.current = other.current;
}

pub const ContourRange = struct { begin: f64, end: f64, closed: bool = false };

/// Global drawable-segment times for each contour, including move-only contours.
/// Closure records the explicit CLOSE command. The caller owns the result.
pub fn contourRanges(self: Path, allocator: std.mem.Allocator) ![]ContourRange {
    var contours: std.ArrayList(ContourRange) = .empty;
    errdefer contours.deinit(allocator);
    var time: f64 = 0;
    var current: ?Point = null;
    var start: ?Point = null;
    var it = self.segments.iterator();
    while (it.next()) |segment| {
        switch (segment) {
            .move => |point| {
                if (!point.isFinite()) return error.NonFinite;
                try contours.append(allocator, .{ .begin = time, .end = time });
                current = point;
                start = point;
            },
            .line, .cubic, .arc => {
                if (current == null) return error.InvalidPath;
                if (segment == .line) {
                    if (!segment.line.isFinite()) return error.NonFinite;
                    current = segment.line;
                } else if (segment == .arc) {
                    if (!segment.arc.isFinite()) return error.NonFinite;
                    current = segment.arc.end;
                } else {
                    const controls = segment.cubic;
                    if (!controls.c1.isFinite() or !controls.c2.isFinite() or !controls.end.isFinite()) return error.NonFinite;
                    current = controls.end;
                }
                time += 1;
                contours.items[contours.items.len - 1].end = time;
            },
            .close => {
                if (current == null or start == null) return error.InvalidPath;
                if (!current.?.eql(start.?)) time += 1;
                contours.items[contours.items.len - 1].end = time;
                contours.items[contours.items.len - 1].closed = true;
                current = null;
                start = null;
            },
        }
    }
    return contours.toOwnedSlice(allocator);
}

/// A spatial linear gradient equals an arc-length gradient on a single
/// straight contour traversed in one direction. Retracing it breaks equality.
pub fn linearAxis(self: Path) ?[2]Point {
    const segments = self.segments.view();
    if (segments.len < 2 or segments.tag(0) != .move) return null;
    const first = segments.get(0).move;
    const last = switch (segments.get(segments.len - 1)) {
        .line => |p| p,
        .cubic => |c| c.end,
        else => return null,
    };
    if (first.eql(last)) return null;
    const dx = @as(f128, last.x) - first.x;
    const dy = @as(f128, last.y) - first.y;
    const horizontal = @abs(dx) >= @abs(dy);
    const sign: f128 = if ((if (horizontal) dx else dy) > 0) 1 else -1;
    var previous: f128 = if (horizontal) first.x else first.y;
    for (1..segments.len) |i| {
        const segment = segments.get(i);
        const control: [3]Point = switch (segment) {
            .line => |p| @splat(p),
            .cubic => |c| .{ c.c1, c.c2, c.end },
            else => return null,
        };
        var delta: [3]f128 = undefined;
        for (control, &delta) |p, *d| {
            if (dx * (@as(f128, p.y) - first.y) != dy * (@as(f128, p.x) - first.x)) return null;
            const coordinate: f128 = if (horizontal) p.x else p.y;
            d.* = (coordinate - previous) * sign;
            previous = coordinate;
        }
        // The derivative is a quadratic in Bernstein form. Its middle
        // coefficient may be negative even when the whole curve is monotone.
        if (delta[0] < 0 or delta[2] < 0 or
            (delta[1] < 0 and delta[1] * delta[1] > delta[0] * delta[2])) return null;
    }
    return .{ first, last };
}
