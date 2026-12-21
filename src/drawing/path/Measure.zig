//! Owned arc-length measurements of native paths. Shared adaptive flattening
//! bounds both spatial error and total chord-length deficit by tolerance.
const std = @import("std");
const g = @import("../geometry.zig");
const Path = @import("Path.zig");
const flattening = Path.flattening;

pub const Options = struct {
    tolerance: f64 = g.curve_tolerance,
    max_segments: usize = Path.max_segments,
    max_depth: usize = 24,
};
pub const Sample = struct {
    /// Physical length along all subpaths; pen-up moves consume no length.
    distance: f64,
    /// distance / total length, or zero for a zero-length path.
    u: f64,
    /// Source drawable-segment parameter, compatible with Path.pointAt.
    time: f64,
    point: g.Point,
    /// Unit direction; zero only for a wholly stationary subpath.
    tangent: g.Point,
    contour: usize,
};
const Edge = struct {
    begin: f64,
    end: f64,
    start_time: f64,
    end_time: f64,
    from: g.Point,
    to: g.Point,
};
const Contour = struct {
    first: usize,
    count: usize,
    begin: f64,
    end: f64,
    point: g.Point,
    time: f64,
    closed: bool = false,
};

const Measure = @This();

allocator: std.mem.Allocator,
length: f64,
options: Options,
source: Path.View,
references: []Path.Curve.Ref,
edges: []Edge,
contours: []Contour,

/// Source storage may be freed or changed after this returns. No fonts,
/// typesetting, renderer or native geometry library is required.
pub fn init(allocator: std.mem.Allocator, path: Path, options: Options) !Measure {
    if (path.segments.len > options.max_segments *| 2 +| 1) return error.GeometryWorkLimit;
    var times: std.ArrayList(f64) = .empty;
    defer times.deinit(allocator);
    var flat = flattening.forMeasure(allocator, path, .{
        .tolerance = options.tolerance,
        .length_tolerance = options.tolerance,
        .parameter_tolerance = options.tolerance,
        .max_segments = options.max_segments,
        .max_depth = options.max_depth,
    }, &times) catch |err| switch (err) {
        error.StrokeWorkLimit => return error.GeometryWorkLimit,
        else => return err,
    };
    defer flat.deinit();
    const source = try path.segments.view().dupe(allocator);
    errdefer source.free(allocator);
    const references = try allocator.alloc(Path.Curve.Ref, path.segmentCount());
    errdefer allocator.free(references);
    var reader: Path.CurveReader = .{ .segments = source };
    for (references) |*ref| {
        _ = try reader.read(0);
        ref.* = reader.reference();
    }
    var edges: std.ArrayList(Edge) = .empty;
    defer edges.deinit(allocator);
    var contours: std.ArrayList(Contour) = .empty;
    defer contours.deinit(allocator);
    var current: ?g.Point = null;
    var start: ?g.Point = null;
    var length: f64 = 0;
    var previous_time: f64 = 0;
    var active: ?usize = null;
    for (times.items, 0..) |time, i| switch (flat.segments.get(i)) {
        .move => |point| {
            try contours.append(allocator, .{ .first = edges.items.len, .count = 0, .begin = length, .end = length, .point = point, .time = time });
            active = contours.items.len - 1;
            current = point;
            start = point;
            previous_time = time;
        },
        .line, .arc, .close => {
            const segment = flat.segments.get(i);
            const index = active orelse return error.InvalidPath;
            const from = current orelse return error.InvalidPath;
            const span = Path.Curve.fromSegment(segment, from, start.?);
            const to = span.end();
            const distance = if (span == .arc) span.arc.lengthBounds().upper else from.distance(to);
            const next = length + distance;
            if (!std.math.isFinite(distance) or !std.math.isFinite(next)) return error.NonFinite;
            if (distance > 0 and next == length) return error.PrecisionRange;
            if (time != previous_time) {
                try edges.append(allocator, .{ .begin = length, .end = next, .start_time = previous_time, .end_time = time, .from = from, .to = to });
                contours.items[index].count += 1;
            }
            length = next;
            contours.items[index].end = length;
            current = to;
            previous_time = time;
            if (segment == .close) {
                contours.items[index].closed = true;
                active = null;
                current = null;
                start = null;
            }
        },
        .cubic => unreachable,
    };
    const owned_edges = try edges.toOwnedSlice(allocator);
    errdefer allocator.free(owned_edges);
    return .{ .allocator = allocator, .length = length, .options = options, .source = source, .references = references, .edges = owned_edges, .contours = try contours.toOwnedSlice(allocator) };
}

pub fn curveCount(self: *const Measure) usize {
    return self.references.len;
}

pub fn curve(self: *const Measure, index: usize) Path.Curve {
    return self.references[index].resolve(self.source);
}

/// Source segment times are global. A pen lift can give distinct points
/// the same time and distance, so keep the caller's contour identity.
pub fn contourRange(self: *const Measure, index: usize) !Path.contours.ContourRange {
    if (index >= self.contours.len) return error.InvalidParameter;
    const c = self.contours[index];
    return .{ .begin = c.time, .end = if (index + 1 < self.contours.len) self.contours[index + 1].time else @floatFromInt(self.curveCount()), .closed = c.closed };
}

pub fn pointAtTime(self: *const Measure, contour: usize, time: f64) !g.Point {
    const range = try self.contourRange(contour);
    if (!(time >= range.begin and time <= range.end)) return error.InvalidParameter;
    if (range.end == range.begin) return self.contours[contour].point;
    const i: usize = @intFromFloat(if (time == range.end) time - 1 else time);
    const point = self.curve(i).at(time - @as(f64, @floatFromInt(i)));
    if (!point.isFinite()) return error.NonFinite;
    return point;
}

pub fn deinit(self: *Measure) void {
    self.source.free(self.allocator);
    self.allocator.free(self.references);
    self.allocator.free(self.edges);
    self.allocator.free(self.contours);
    self.* = undefined;
}

/// Inverse of sample's time lookup on the same piecewise-linear metric.
/// A stationary interval, including either side of a pen lift, has a
/// single distance. No extra index is needed: edges are in time order.
pub fn distanceAtTime(self: *const Measure, time: f64) !f64 {
    return (try self.locate(time)).distance;
}

/// The active clock edge and its value share one ordered lookup.
/// At the end of the table index equals edges.len.
pub const Location = struct { index: usize, distance: f64 };

pub fn locate(self: *const Measure, time: f64) !Location {
    if (!std.math.isFinite(time) or time < 0 or time > @as(f64, @floatFromInt(self.curveCount()))) return error.InvalidParameter;
    if (self.contours.len == 0) return error.EmptyPath;
    const index = self.firstEdgeAt(time);
    if (index == self.edges.len) return .{ .index = index, .distance = self.length };
    const edge = self.edges[index];
    if (time == edge.end_time) return .{ .index = index, .distance = edge.end };
    const u = (time - edge.start_time) / (edge.end_time - edge.start_time);
    return .{ .index = index, .distance = std.math.lerp(edge.begin, edge.end, u) };
}

/// First edge whose end time reaches the requested parameter, or edges.len.
pub fn firstEdgeAt(self: *const Measure, time: f64) usize {
    return std.sort.partitionPoint(Edge, self.edges, time, struct {
        fn below(target: f64, edge: Edge) bool {
            return edge.end_time < target;
        }
    }.below);
}

/// A distance exactly at a pen-up boundary selects the following subpath.
/// The final endpoint selects the last subpath. A move-only subpath has
/// zero length and a zero tangent, while an empty path returns EmptyPath.
pub fn sample(self: Measure, distance: f64) !Sample {
    if (!std.math.isFinite(distance) or distance < 0 or distance > self.length) return error.InvalidParameter;
    if (self.contours.len == 0) return error.EmptyPath;
    const low = std.sort.partitionPoint(@TypeOf(self.contours[0]), self.contours, distance, struct {
        fn below(target: f64, contour: @TypeOf(self.contours[0])) bool {
            return contour.end <= target;
        }
    }.below);
    return self.sampleContour(@min(low, self.contours.len - 1), distance);
}

pub fn sampleNormalized(self: Measure, u: f64) !Sample {
    if (!std.math.isFinite(u) or u < 0 or u > 1) return error.InvalidParameter;
    return self.sample(u * self.length);
}

/// Return count equal-distance samples for EACH subpath, including both
/// endpoints. This preserves pen-up boundaries even when they do not fall
/// on a global distance grid. The caller owns the returned slice.
pub fn samples(self: Measure, allocator: std.mem.Allocator, count: usize) ![]Sample {
    if (count < 2) return error.InvalidParameter;
    if (self.contours.len == 0) return error.EmptyPath;
    const total = std.math.mul(usize, count, self.contours.len) catch return error.GeometryWorkLimit;
    if (total > self.options.max_segments) return error.GeometryWorkLimit;
    const result = try allocator.alloc(Sample, total);
    errdefer allocator.free(result);
    for (self.contours, 0..) |contour, index| {
        for (0..count) |i| {
            const u = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(count - 1));
            const distance = if (i == count - 1) contour.end else contour.begin + (contour.end - contour.begin) * u;
            result[index * count + i] = try self.sampleContour(index, distance);
        }
    }
    return result;
}

fn sampleContour(self: Measure, index: usize, distance: f64) !Sample {
    const contour = self.contours[index];
    var result: Sample = .{ .distance = distance, .u = if (self.length == 0) 0 else distance / self.length, .time = contour.time, .point = contour.point, .tangent = .zero, .contour = index };
    if (contour.count == 0) return result;
    const candidates = self.edges[contour.first..][0..contour.count];
    const low = std.sort.partitionPoint(@TypeOf(candidates[0]), candidates, distance, struct {
        fn below(target: f64, item: @TypeOf(candidates[0])) bool {
            return item.end <= target;
        }
    }.below);
    const edge = candidates[@min(low, candidates.len - 1)];
    const fraction = if (edge.end == edge.begin) 1 else std.math.clamp((distance - edge.begin) / (edge.end - edge.begin), 0, 1);
    result.time = edge.start_time * (1 - fraction) + edge.end_time * fraction;
    const curve_index: usize = @intFromFloat(@floor(edge.start_time));
    const span = self.curve(curve_index);
    const t = std.math.clamp(result.time - @as(f64, @floatFromInt(curve_index)), 0, 1);
    result.point = span.at(t);
    if (!result.point.isFinite()) return error.NonFinite;
    result.tangent = span.derivative(t).normalized() catch |err| switch (err) {
        error.NonFinite => return err,
        error.ZeroVector => edge.to.sub(edge.from).normalized() catch .zero,
    };
    if (result.tangent.x == 0 and result.tangent.y == 0) {
        for (candidates) |candidate| {
            result.tangent = candidate.to.sub(candidate.from).normalized() catch continue;
            break;
        }
    }
    return result;
}

test "arc metrics follow physical length and preserve source curve parameters" {
    const t = std.testing;
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.cubicTo(.zero, .zero, .{ .x = 100, .y = 0 });
    var measured = try Measure.init(t.allocator, path, .{ .tolerance = 1e-5 });
    defer measured.deinit();
    try t.expectApproxEqAbs(@as(f64, 100), measured.length, 1e-5);
    const middle = try measured.sample(50);
    try t.expectApproxEqAbs(@as(f64, 50), middle.point.x, 1e-3);
    try t.expectApproxEqAbs(@as(f64, 0.5), middle.u, 1e-12);
    try t.expect(middle.time > 0.79 and middle.time < 0.80);
    try t.expectApproxEqAbs(50, try measured.distanceAtTime(middle.time), 1e-12);
    try t.expectApproxEqAbs(12.5, try measured.distanceAtTime(0.5), 1e-5);
    try t.expectError(error.InvalidParameter, measured.distanceAtTime(std.math.nan(f64)));
    try t.expectError(error.InvalidParameter, measured.distanceAtTime(1.1));
    try t.expectApproxEqAbs(@as(f64, 1), middle.tangent.x, 1e-12);
    try t.expect(g.tolerance.points(middle.point, try path.pointAt(middle.time)));
}

test "arc sampling includes every contour endpoint without counting pen-up motion" {
    const t = std.testing;
    var path = Path.init(t.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 10, .y = 0 });
    try path.moveTo(.{ .x = 100, .y = 20 });
    try path.lineTo(.{ .x = 100, .y = 50 });
    var measured = try Measure.init(t.allocator, path, .{});
    defer measured.deinit();
    try t.expectEqual(@as(f64, 40), measured.length);
    const points = try measured.samples(t.allocator, 3);
    defer t.allocator.free(points);
    try t.expectEqual(@as(usize, 6), points.len);
    try t.expectEqual(@as(usize, 0), points[2].contour);
    try t.expectEqual(@as(usize, 1), points[3].contour);
    try t.expectEqual(@as(f64, 10), points[2].distance);
    try t.expectEqual(@as(f64, 10), points[3].distance);
    try t.expectEqual(10, try measured.distanceAtTime(1));
    try t.expectEqual(@as(f64, 1), points[5].u);
    try t.expectEqual(@as(usize, 1), (try measured.sample(10)).contour);
}

test "arc metrics own data handle stationary contours and enforce work limits" {
    const t = std.testing;
    var path = Path.init(t.allocator);
    try path.moveTo(.{ .x = 3, .y = 4 });
    try path.lineTo(.{ .x = 3, .y = 4 });
    var measured = try Measure.init(t.allocator, path, .{ .max_segments = 10 });
    defer measured.deinit();
    path.deinit();
    try t.expectEqual(0, try measured.distanceAtTime(0.25));
    const sample_result = try measured.sample(0);
    try t.expectEqual(@as(f64, 3), sample_result.point.x);
    try t.expectEqual(g.Point.zero, sample_result.tangent);
    try t.expectError(error.InvalidParameter, measured.sample(-1));
    try t.expectError(error.InvalidParameter, measured.sampleNormalized(2));
    try t.expectError(error.InvalidParameter, measured.samples(t.allocator, 1));
    try t.expectError(error.GeometryWorkLimit, measured.samples(t.allocator, 11));
    var empty = Path.init(t.allocator);
    defer empty.deinit();
    var empty_measure = try Measure.init(t.allocator, empty, .{});
    defer empty_measure.deinit();
    try t.expectEqual(@as(f64, 0), empty_measure.length);
    try t.expectError(error.EmptyPath, empty_measure.sample(0));
    try t.expectError(error.InvalidTolerance, Measure.init(t.allocator, empty, .{ .tolerance = 0 }));
}

fn allocationExercise(allocator: std.mem.Allocator) !void {
    var path = Path.init(allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.cubicTo(.{ .x = 0, .y = 10 }, .{ .x = 10, .y = 10 }, .{ .x = 10, .y = 0 });
    try path.close();
    var measured = try Measure.init(allocator, path, .{ .tolerance = 0.05 });
    defer measured.deinit();
    const sample_results = try measured.samples(allocator, 4);
    defer allocator.free(sample_results);
}
test "arc metric allocations release every partial result" {
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), allocationExercise, .{});
}

test "native arc measure retains exact signed orientation and constant speed without subdivision" {
    const t = std.testing;
    const center = g.Point{ .x = -3, .y = 8 };
    const radius = 100.0;
    var path = try Path.arcs.arc(t.allocator, center, radius, 0, -std.math.pi);
    defer path.deinit();
    var measure = try Measure.init(t.allocator, path, .{ .tolerance = 1e-12, .max_depth = 0 });
    defer measure.deinit();
    try t.expectEqual(@as(usize, 2), measure.edges.len);
    try t.expectApproxEqAbs(@as(f64, std.math.pi * radius), measure.length, 1e-12);
    const sample_ = try measure.sampleNormalized(1.0 / 6.0);
    try t.expectApproxEqAbs(@as(f64, 1.0 / 3.0), sample_.time, 1e-14);
    try t.expectApproxEqAbs(@as(f64, -0.5), sample_.tangent.x, 1e-14);
    try t.expectApproxEqAbs(@as(f64, -@sqrt(3.0) / 2.0), sample_.tangent.y, 1e-14);
    try t.expectApproxEqAbs(@as(f64, radius), sample_.point.distance(center), 1e-12);
    try t.expectApproxEqAbs(@as(f64, -42), sample_.point.y, 1e-12);
    try t.expect(g.tolerance.points(sample_.point, try path.pointAt(sample_.time)));
}

test "native arc ellipse measurement preserves the original angular time" {
    const t = std.testing;
    var ellipse = try Path.circle(t.allocator, .zero, 1);
    defer ellipse.deinit();
    try ellipse.transform(.scaling(3, 2));
    const budget: f64 = 1e-5;
    var measure = try Measure.init(t.allocator, ellipse, .{ .tolerance = budget });
    defer measure.deinit();
    // 12 E(5/9), with E the complete elliptic integral of the second kind.
    try t.expectApproxEqAbs(@as(f64, 15.86543958929059), measure.length, budget);
    const s = try measure.sampleNormalized(0.125);
    try t.expect(s.time > 0.5);
    try t.expectApproxEqAbs(@as(f64, 1), s.point.x * s.point.x / 9 + s.point.y * s.point.y / 4, 1e-14);
    try t.expect(g.tolerance.points(s.point, try ellipse.pointAt(s.time)));
    var still = try Path.trim.trimmed(ellipse, t.allocator, 0.3, 0.3);
    defer still.deinit();
    var point_measure = try Measure.init(t.allocator, still, .{ .max_depth = 0 });
    defer point_measure.deinit();
    try t.expectEqual(@as(f64, 0), point_measure.length);
    try t.expectEqual(try ellipse.pointAt(0.3), (try point_measure.sample(0)).point);
}
