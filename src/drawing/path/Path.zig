//! Allocator-owned native paths. Segment time counts drawable segments,
//! including a nonzero implicit line of a close. Moves and a zero-length close
//! are topology markers and do not consume time.
const std = @import("std");
const g = @import("../geometry.zig");
pub const Point = g.Point;
pub const Cubic = g.Cubic;
pub const Arc = @import("arc/Arc.zig");
pub const CircleInfo = arcs.CircleInfo;
pub const circleInfo = arcs.circleInfo;
pub const circle = arcs.circle;
pub const cubicCircle = arcs.cubicCircle;
pub const toCubics = arcs.toCubics;
pub const KnotTable = @import("KnotTable.zig");
pub const SegmentFrame = @import("SegmentFrame.zig");
pub const CurveReader = @import("CurveReader.zig");
pub const Source = @import("Source.zig");
pub const flattening = @import("flatten.zig");
pub const arcs = @import("arc/arcs.zig");
pub const contours = @import("contours.zig");
pub const trim = @import("trim.zig");
pub const intersect = @import("intersect.zig");
pub const cubic_intersect = @import("cubic/intersect.zig");
pub const placement = @import("placement.zig");
const segmentBounds = placement.segmentBounds;
const segmentFinite = placement.segmentFinite;
const mapSegment = placement.mapSegment;
pub const Segments = @import("Segments.zig");
pub const View = @import("SegmentView.zig");
pub const Tag = View.Tag;
pub const Segment = View.Segment;

pub const PathError = error{ InvalidPath, NonFinite, DisconnectedPath, InvalidParameter };
/// Shared work limit for native path/region/pen/transform segment expansion.
pub const max_segments: usize = 65536;
pub const Curve = @import("curve.zig").Curve;
pub const CurvePosition = @import("curve.zig").Position;

pub fn validateSegments(segments: View, closed: bool) error{ InvalidPath, NonFinite }!void {
    var current: ?Point = null;
    var drawable = false;
    var it = segments.iterator();
    while (it.next()) |segment| switch (segment) {
        .move => |p| {
            if (!p.isFinite()) return error.NonFinite;
            if (closed and current != null) return error.InvalidPath;
            current = p;
        },
        .line, .cubic, .arc => {
            const p = current orelse return error.InvalidPath;
            const curve = Curve.fromSegment(segment, p, .zero);
            try curve.validate(p);
            current = curve.end();
            drawable = true;
        },
        .close => {
            if (current == null) return error.InvalidPath;
            current = null;
        },
    };
    // A move-only path is valid editable source geometry. Clip regions still
    // require a drawable, closed contour; empty drawing commands stay invalid.
    if (segments.len == 0 or (closed and (!drawable or current != null))) return error.InvalidPath;
}

const Path = @This();

allocator: std.mem.Allocator,
segments: Segments = .empty,
knots: ?*KnotTable = null,
current: ?Point = null,
start: ?Point = null,
open: bool = false,

pub fn init(allocator: std.mem.Allocator) Path {
    return .{ .allocator = allocator };
}
/// Read-only path over a segment bank. The bank and any assigned knots
/// remain borrowed. Use copyView before editing.
pub fn borrowed(allocator: std.mem.Allocator, source: View) Path {
    return .{ .allocator = allocator, .segments = .borrowed(source) };
}
pub fn deinit(self: *Path) void {
    if (self.segments.isBorrowed()) {
        self.* = undefined;
        return;
    }
    if (self.knots) |table| {
        table.entries.deinit(self.allocator);
        self.allocator.destroy(table);
    }
    self.segments.deinit(self.allocator);
    self.* = undefined;
}
pub fn moveTo(self: *Path, p: Point) !void {
    if (!p.isFinite()) return error.NonFinite;
    try self.segments.append(self.allocator, .{ .move = p });
    self.current = p;
    self.start = p;
    self.open = true;
}
pub fn lineTo(self: *Path, p: Point) !void {
    if (!p.isFinite()) return error.NonFinite;
    if (!self.open) return error.InvalidPath;
    try self.segments.append(self.allocator, .{ .line = p });
    self.current = p;
}
pub fn cubicTo(self: *Path, c1: Point, c2: Point, end: Point) !void {
    if (!c1.isFinite() or !c2.isFinite() or !end.isFinite()) return error.NonFinite;
    if (!self.open) return error.InvalidPath;
    try self.segments.append(self.allocator, .{ .cubic = .{ .c1 = c1, .c2 = c2, .end = end } });
    self.current = end;
}
pub fn arcTo(self: *Path, a: Arc) !void {
    if (!self.open) return error.InvalidPath;
    try (Curve{ .arc = a }).validate(self.current.?);
    try self.segments.append(self.allocator, .{ .arc = a });
    self.current = a.end;
}
pub fn hasArcs(self: Path) bool {
    return self.segments.contains(.arc);
}
pub fn knotRecords(self: *const Path) []const KnotTable.Knot {
    return if (self.knots) |table| table.entries.items else &.{};
}

pub fn reserveKnots(self: *Path, count: usize) !void {
    std.debug.assert(!self.segments.isBorrowed());
    if (count == 0) return;
    if (self.knots) |table| return table.entries.ensureTotalCapacityPrecise(self.allocator, count);
    const table = try self.allocator.create(KnotTable);
    errdefer self.allocator.destroy(table);
    table.* = .{};
    try table.entries.ensureTotalCapacityPrecise(self.allocator, count);
    self.knots = table;
}
fn growKnots(self: *Path, additional: usize) !void {
    std.debug.assert(!self.segments.isBorrowed());
    if (additional == 0) return;
    if (self.knots) |table| return table.entries.ensureUnusedCapacity(self.allocator, additional);
    try self.reserveKnots(additional);
}
fn copyKnots(self: *Path, source: *const Path) !void {
    const records = source.knotRecords();
    if (records.len == 0) return;
    try self.reserveKnots(records.len);
    self.knots.?.entries.appendSliceAssumeCapacity(records);
}
pub fn solvedCubicTo(self: *Path, c: Cubic, start: Point, end: Point) !void {
    if (start.eql(.zero) and end.eql(.zero)) return self.cubicTo(c.p1, c.p2, c.p3);
    if (self.segments.len >= std.math.maxInt(u32)) return error.InvalidPath;
    const sides = KnotTable.sides(@intCast(self.segments.len), c, start, end);
    var extra: usize = @intFromBool(sides[1] != null);
    if (sides[0]) |k| {
        if (self.knots == null or !self.knots.?.mergesStart(k)) extra += 1;
    }
    try self.growKnots(extra);
    try self.cubicTo(c.p1, c.p2, c.p3);
    for (sides) |side| if (side) |k| self.knots.?.push(k);
}
pub fn solvedAt(self: *const Path, index: usize, c: Cubic) [2]Point {
    return if (self.knots) |table| table.directions(self.segments.view(), index, c) else .{ .zero, .zero };
}

pub fn close(self: *Path) !void {
    if (!self.open) return error.InvalidPath;
    try self.segments.append(self.allocator, .close);
    if (self.knots) |table| table.close(self.segments.view());
    self.current = self.start;
    self.open = false;
}
pub fn fromCubics(allocator: std.mem.Allocator, curves: []const Cubic, closed: bool) !Path {
    var result = Path.init(allocator);
    errdefer result.deinit();
    if (curves.len == 0) {
        if (closed) return error.InvalidPath;
        return result;
    }
    try result.segments.reserveKinds(allocator, .{ .move = 1, .cubic = curves.len, .close = @intFromBool(closed) });
    try result.moveTo(curves[0].p0);
    for (curves) |curve| {
        if (!g.tolerance.points(result.current.?, curve.p0)) return error.DisconnectedPath;
        try result.cubicTo(curve.p1, curve.p2, curve.p3);
    }
    if (closed) try result.close();
    return result;
}
/// A closed rectangle from `origin` across `width` and `height`.
pub fn rectangle(allocator: std.mem.Allocator, origin: Point, width: f64, height: f64) !Path {
    var result = Path.init(allocator);
    errdefer result.deinit();
    try result.segments.reserveKinds(allocator, .{ .move = 1, .line = 3, .close = 1 });
    try result.moveTo(origin);
    try result.lineTo(origin.add(.{ .x = width, .y = 0 }));
    try result.lineTo(origin.add(.{ .x = width, .y = height }));
    try result.lineTo(origin.add(.{ .x = 0, .y = height }));
    try result.close();
    return result;
}

pub fn clone(self: Path, allocator: std.mem.Allocator) !Path {
    if (self.segments.isBorrowed()) return self.copyView(allocator);
    var result = Path.init(allocator);
    errdefer result.deinit();
    try result.copyKnots(&self);
    result.segments = try self.segments.clone(allocator);
    result.current = self.current;
    result.start = self.start;
    result.open = self.open;
    return result;
}

/// Materialize a borrowed segment bank with validated topology and current
/// point, retaining the construction directions under the new owner.
pub fn copyView(self: *const Path, a: std.mem.Allocator) !Path {
    var out = Path.init(a);
    errdefer out.deinit();
    try out.segments.reserveFor(a, self.segments.view());
    var it = self.segments.iterator();
    while (it.next()) |seg| try out.appendSegment(seg);
    try out.copyKnots(self);
    return out;
}

/// Replay one decoded command, validating it against the open contour.
pub inline fn appendSegment(self: *Path, segment: Segment) !void {
    switch (segment) {
        .move => |p| try self.moveTo(p),
        .line => |p| try self.lineTo(p),
        .cubic => |c| try self.cubicTo(c.c1, c.c2, c.end),
        .arc => |span| try self.arcTo(span),
        .close => try self.close(),
    }
}

pub fn bounds(self: Path) ?g.BBox {
    return segmentBounds(self.segments.view(), .{}, .geometry) catch unreachable;
}

/// Bounds of drawable segments after placement. A move alone has no ink.
pub fn paintedBounds(segments: View, matrix: g.Transform) error{NonFinite}!?g.BBox {
    return segmentBounds(segments, matrix, .ink);
}

/// Algebraic area with every subpath implicitly closed. Counterclockwise
/// contours contribute positively in y-up coordinates; holes and self
/// intersections contribute according to their winding.
pub fn signedArea(self: Path) f64 {
    var sum: f64 = 0;
    var origin: Point = .zero;
    var current: Point = .zero;
    var it = self.segments.iterator();
    while (it.next()) |segment| switch (segment) {
        .move => |point| {
            origin = point;
            current = .zero;
        },
        .line => |point| {
            const local = point.sub(origin);
            sum += current.cross(local);
            current = local;
        },
        .arc => |a| {
            const local = a.end.sub(origin);
            sum += current.cross(local) + a.twiceSegmentArea();
            current = local;
        },
        .cubic => |curve| {
            const local: Cubic = .{
                .p0 = current,
                .p1 = curve.c1.sub(origin),
                .p2 = curve.c2.sub(origin),
                .p3 = curve.end.sub(origin),
            };
            // The integrand x*y'-y*x' has degree at most five. Three-point
            // Gauss-Legendre integrates it exactly before f64 rounding.
            const offset = @sqrt(@as(f64, 3.0 / 5.0)) * 0.5;
            for ([_]f64{ 0.5 - offset, 0.5, 0.5 + offset }, [_]f64{ 5.0 / 18.0, 4.0 / 9.0, 5.0 / 18.0 }) |time, weight| {
                sum += local.at(time).cross(local.derivative(time)) * weight;
            }
            current = local.p3;
        },
        // A closing line to this contour's local origin contributes zero.
        .close => current = .zero,
    };
    return sum * 0.5;
}
pub fn transform(self: *Path, t: g.Transform) !void {
    std.debug.assert(!self.segments.isBorrowed());
    if (!t.isFinite()) return error.NonFinite;
    // Validate every resulting coordinate before changing the path.
    var iter = self.segments.iterator();
    while (iter.next()) |segment| {
        if (!segmentFinite(&segment, t)) return error.NonFinite;
    }
    for (self.knotRecords()) |k| _ = try k.mapped(self.segments.view(), t);
    if (self.knots) |table| {
        const original = table.entries.items;
        table.entries.items.len = 0;
        for (original) |k| {
            const mapped = k.mapped(self.segments.view(), t) catch unreachable;
            if (mapped.incoming != 0 or mapped.outgoing != 0) table.entries.appendAssumeCapacity(mapped);
        }
    }
    for (0..self.segments.len) |i| {
        var s = self.segments.get(i);
        mapSegment(&s, &t);
        self.segments.set(i, s);
    }
    if (self.current) |p| self.current = t.apply(p);
    if (self.start) |p| self.start = t.apply(p);
}
pub fn transformed(self: Path, allocator: std.mem.Allocator, t: g.Transform) !Path {
    var result = Path.init(allocator);
    errdefer result.deinit();
    try result.segments.reserveFor(allocator, self.segments.view());
    if (!t.isFinite()) return error.NonFinite;
    try result.reserveKnots(self.knotRecords().len);
    for (self.knotRecords()) |k| {
        const mapped = try k.mapped(self.segments.view(), t);
        if (mapped.incoming != 0 or mapped.outgoing != 0) result.knots.?.entries.appendAssumeCapacity(mapped);
    }
    // A fresh result can discard partial work instead of recomputing each
    // coordinate to keep an existing path unchanged on failure.
    var iter = self.segments.iterator();
    while (iter.next()) |segment| {
        var mapped = segment;
        mapSegment(&mapped, &t);
        if (!segmentFinite(&mapped, null)) return error.NonFinite;
        result.segments.appendAssumeCapacity(mapped);
    }
    result.current = if (self.current) |point| t.apply(point) else null;
    result.start = if (self.start) |point| t.apply(point) else null;
    result.open = self.open;
    return result;
}
pub fn prepareKnotAppend(self: *Path, other: Path, offset: usize) !void {
    const records = other.knotRecords();
    if (records.len == 0) return;
    if (offset > std.math.maxInt(u32) - records[records.len - 1].index) return error.InvalidPath;
    try self.growKnots(records.len);
}
pub fn appendKnots(self: *Path, other: Path, offset: usize, matrix: ?g.Transform) void {
    std.debug.assert(!self.segments.isBorrowed());
    for (other.knotRecords()) |k| {
        var placed = if (matrix) |t| k.mapped(other.segments.view(), t) catch unreachable else k;
        if (placed.incoming == 0 and placed.outgoing == 0) continue;
        placed.index += @intCast(offset);
        self.knots.?.push(placed);
    }
}
/// Append subpaths, preserving moves and drawing order.
pub fn append(self: *Path, other: Path) !void {
    if (self.segments.overlaps(other.segments.view())) return error.InvalidPath;
    const offset = self.segments.len;
    try self.prepareKnotAppend(other, offset);
    try self.segments.appendView(self.allocator, other.segments.view());
    self.appendKnots(other, offset, null);
    if (other.current != null) {
        self.current = other.current;
        self.start = other.start;
        self.open = other.open;
    }
}
pub fn reverse(self: Path, allocator: std.mem.Allocator) !Path {
    var result = Path.init(allocator);
    errdefer result.deinit();
    var subpath_end = self.segments.len;
    while (subpath_end != 0) {
        var subpath_begin = subpath_end - 1;
        while (self.segments.tag(subpath_begin) != .move) {
            if (subpath_begin == 0) return error.InvalidPath;
            subpath_begin -= 1;
        }
        const first = switch (self.segments.get(subpath_begin)) {
            .move => |p| p,
            else => return error.InvalidPath,
        };
        var last = first;
        for (subpath_begin + 1..subpath_end) |index| {
            const segment = self.segments.get(index);
            switch (segment) {
                .move => return error.InvalidPath,
                .line => |p| last = p,
                .cubic => |c| last = c.end,
                .arc => |a| last = a.end,
                .close => {
                    if (index + 1 != subpath_end) return error.InvalidPath;
                },
            }
        }
        const closed = subpath_end > subpath_begin + 1 and self.segments.tag(subpath_end - 1) == .close;
        try result.moveTo(if (closed) first else last);
        // Reverse the implicit closing edge first, retaining the original
        // final point as time zero. A final zero-length CLOSE below marks
        // topology without adding another drawable segment time.
        if (closed and !last.eql(first)) try result.lineTo(last);
        var i = if (closed) subpath_end - 1 else subpath_end;
        while (i > subpath_begin + 1) {
            i -= 1;
            const previous = switch (self.segments.get(i - 1)) {
                .move, .line => |p| p,
                .cubic => |c| c.end,
                .arc => |a| a.end,
                .close => return error.InvalidPath,
            };
            switch (self.segments.get(i)) {
                .line => try result.lineTo(previous),
                .arc => |a| try result.arcTo(a.reversed()),
                .cubic => |c| {
                    const src: Cubic = .{ .p0 = previous, .p1 = c.c1, .p2 = c.c2, .p3 = c.end };
                    const dirs = self.solvedAt(i, src);
                    try result.solvedCubicTo(src.reversed(), dirs[1].scale(-1), dirs[0].scale(-1));
                },
                else => return error.InvalidPath,
            }
        }
        if (closed) try result.close();
        subpath_end = subpath_begin;
    }
    return result;
}

pub fn segmentCount(self: Path) usize {
    const segments = self.segments.view();
    var count = segments.len;
    var start: Point = .zero;
    for (0..segments.len) |i| switch (segments.tag(i)) {
        .move => {
            start = segments.endPoint(i).?;
            count -= 1;
        },
        .line, .cubic, .arc => {},
        .close => {
            const last = if (i != 0) segments.endPoint(i - 1) orelse start else start;
            if (last.eql(start)) count -= 1;
        },
    };
    return count;
}
/// Select a drawable segment and its local parameter. An integer
/// boundary selects the following segment, including after a pen-up move;
/// the final endpoint selects the last segment at t=1. Zero-length CLOSE
/// markers do not consume time. A path without drawable segments has no
/// valid segment parameter.
pub fn curveAt(self: Path, time: f64) PathError!CurvePosition {
    const count = self.segmentCount();
    if (count == 0 or !std.math.isFinite(time) or time < 0 or time > @as(f64, @floatFromInt(count))) return error.InvalidParameter;
    const index = @min(@as(usize, @intFromFloat(time)), count - 1);
    var reader: CurveReader = .{ .segments = self.segments.view() };
    var selected = try reader.read(index);
    selected.t = time - @as(f64, @floatFromInt(index));
    return selected;
}

pub fn pointAt(self: Path, time: f64) PathError!Point {
    const selected = try self.curveAt(time);
    const point = selected.at(selected.t);
    if (!point.isFinite()) return error.NonFinite;
    return point;
}

test {
    _ = @import("../tests/path/segments.zig");
    _ = @import("../tests/path/source.zig");
    _ = @import("SegmentFrame.zig");
    _ = @import("arc/arcs.zig");
    _ = @import("../tests/path/arc.zig");
    _ = @import("../tests/path/trim.zig");
    _ = @import("../tests/path/cubic/intersect.zig");
    _ = @import("../tests/path/topology.zig");
    _ = @import("../tests/path/intersect.zig");
    _ = @import("../tests/path/contours.zig");
    _ = @import("../tests/path/edit.zig");
    _ = @import("../tests/path/knots.zig");
    _ = @import("../tests/path/queries.zig");
}
