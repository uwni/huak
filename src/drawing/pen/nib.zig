//! Native circular/elliptic and convex polygon nibs. makePen follows MetaPost:
//! it takes the convex hull of the path knots, not its Bézier control points.
const std = @import("std");
const g = @import("../geometry.zig");
const Path = @import("../path/Path.zig");
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{ InvalidNib, InvalidPath, NonFinite, ZeroVector };
const square_vertices = [_]g.Point{
    .{ .x = -0.5, .y = -0.5 }, .{ .x = 0.5, .y = -0.5 },
    .{ .x = 0.5, .y = 0.5 },   .{ .x = -0.5, .y = 0.5 },
};

/// Borrowed immutable shape. Polygon vertices are counterclockwise, convex,
/// and have no repeated final vertex. One- and two-vertex nibs are permitted.
/// Store an OwnedNib, or copy vertices, when retaining this view.
pub const Nib = union(enum) {
    ellipse: g.Transform,
    polygon: []const g.Point,

    pub fn circle() Nib {
        return .{ .ellipse = .{} };
    }

    /// Centred disk, including reflections.
    pub fn diskRadius(self: Nib) Error!?f64 {
        if (self != .ellipse) return null;
        try self.validate();
        const t = self.ellipse;
        if (t.e != 0 or t.f != 0 or !((t.a == t.d and t.b == -t.c) or (t.a == -t.d and t.b == t.c))) return null;
        const radius = std.math.hypot(t.a * 0.5, t.b * 0.5);
        return if (radius > 0) radius else null;
    }

    pub fn square() Nib {
        return .{ .polygon = &square_vertices };
    }
    pub fn validate(self: Nib) Error!void {
        switch (self) {
            .ellipse => |transform| if (!transform.isFinite()) return error.NonFinite,
            .polygon => |vertices| {
                if (vertices.len == 0) return error.InvalidNib;
                for (vertices) |point| if (!point.isFinite()) return error.NonFinite;
                if (vertices.len > 2) {
                    var positive = false;
                    var wraps: usize = 0;
                    for (vertices, 0..) |point, index| {
                        const next = vertices[(index + 1) % vertices.len];
                        const last = vertices[(index + 2) % vertices.len];
                        if (point.eql(next)) return error.InvalidNib;
                        const before = upperHalf(point, next);
                        const after = upperHalf(next, last);
                        switch (g.orientation(point, next, last)) {
                            .lt => return error.InvalidNib,
                            .eq => if (before != after) return error.InvalidNib,
                            .gt => positive = true,
                        }
                        if (!before and after) wraps += 1;
                    }
                    // Positive local turns alone also admit a self-crossing
                    // star. Convex edge directions must wind exactly once.
                    if (!positive or wraps != 1) return error.InvalidNib;
                }
            },
        }
    }
    pub fn transformed(self: Nib, allocator: Allocator, transform: g.Transform) Error!OwnedNib {
        try self.validate();
        if (!transform.isFinite()) return error.NonFinite;
        return switch (self) {
            .ellipse => |ellipse| result: {
                const combined = ellipse.then(transform);
                if (!combined.isFinite()) return error.NonFinite;
                break :result .{ .allocator = allocator, .nib = .{ .ellipse = combined } };
            },
            .polygon => |vertices| result: {
                const transformed_vertices = try allocator.alloc(g.Point, vertices.len);
                defer allocator.free(transformed_vertices);
                for (vertices, transformed_vertices) |point, *destination| {
                    destination.* = transform.apply(point);
                    if (!destination.isFinite()) return error.NonFinite;
                }
                // Reflections reverse orientation; singular transforms can
                // collapse a nib to a line or point. A fresh hull handles both.
                break :result .{ .allocator = allocator, .nib = .{ .polygon = try convexHullScratch(allocator, transformed_vertices) } };
            },
        };
    }
    /// Map a centerline into this ellipse's unit-circle coordinates. The
    /// caller owns the result; polygon and singular nibs need no normalization.
    pub fn normalizePath(self: Nib, allocator: Allocator, source: Path) !?Path {
        if (self != .ellipse) return null;
        var linear = self.ellipse;
        linear.e = 0;
        linear.f = 0;
        const inverse = linear.inverse() catch return null;
        return try source.transformed(allocator, inverse);
    }
    pub fn bounds(self: Nib) Error!g.BBox {
        try self.validate();
        const result = switch (self) {
            .ellipse => |transform| result: {
                const half_width = std.math.hypot(transform.a * 0.5, transform.c * 0.5);
                const half_height = std.math.hypot(transform.b * 0.5, transform.d * 0.5);
                break :result g.BBox{ .min = .{ .x = transform.e - half_width, .y = transform.f - half_height }, .max = .{ .x = transform.e + half_width, .y = transform.f + half_height } };
            },
            .polygon => |vertices| result: {
                var box = g.BBox.fromPoint(vertices[0]);
                for (vertices[1..]) |point| box = box.include(point);
                break :result box;
            },
        };
        if (!result.min.isFinite() or !result.max.isFinite()) return error.NonFinite;
        return result;
    }
    /// Point maximizing dot(point, normal). At a flat edge the first extremal
    /// vertex is returned; the support value is independent of that choice.
    pub fn support(self: Nib, normal: g.Point) Error!g.Point {
        try self.validate();
        return switch (self) {
            .ellipse => |transform| result: {
                const direction = try normal.normalized();
                // The transform maps a diameter-one circle, so halve before
                // multiplying/adding. The full matrix norm can overflow even
                // while every coordinate of the actual nib is representable.
                const local = g.Point{ .x = (transform.a * 0.5) * direction.x + (transform.b * 0.5) * direction.y, .y = (transform.c * 0.5) * direction.x + (transform.d * 0.5) * direction.y };
                if (!local.isFinite()) return error.NonFinite;
                const unit = local.normalized() catch |err| switch (err) {
                    error.ZeroVector => break :result .{ .x = transform.e, .y = transform.f },
                    else => return err,
                };
                const point = transform.apply(unit.scale(0.5));
                if (!point.isFinite()) return error.NonFinite;
                break :result point;
            },
            .polygon => |vertices| result: {
                if (!normal.isFinite()) return error.NonFinite;
                if (normal.eql(.zero)) return error.ZeroVector;
                var best = vertices[0];
                for (vertices[1..]) |point| {
                    if (g.projectionOrder(point, best, normal) == .gt) best = point;
                }
                break :result best;
            },
        };
    }
    /// MetaPost penoffset: extremal point to the right of a path direction.
    pub fn offset(self: Nib, direction: g.Point) Error!g.Point {
        return self.support(.{ .x = direction.y, .y = -direction.x });
    }
    /// An ellipse is an affine image of four native circular spans.
    pub fn makePath(self: Nib, allocator: Allocator) !Path {
        try self.validate();
        switch (self) {
            .ellipse => |transform| {
                var result = try Path.circle(allocator, .zero, 0.5);
                errdefer result.deinit();
                try result.transform(transform);
                return result;
            },
            .polygon => |vertices| {
                var result = Path.init(allocator);
                errdefer result.deinit();
                try result.moveTo(vertices[0]);
                for (vertices[1..]) |point| try result.lineTo(point);
                try result.close();
                return result;
            },
        }
    }
};

pub const OwnedNib = struct {
    allocator: Allocator,
    nib: Nib,

    pub fn deinit(self: *OwnedNib) void {
        if (self.nib == .polygon) self.allocator.free(self.nib.polygon);
        self.* = undefined;
    }
};

pub fn makePen(allocator: Allocator, path: Path) Error!OwnedNib {
    var points: std.ArrayList(g.Point) = .empty;
    defer points.deinit(allocator);
    if (path.segments.len < 2 or path.segments.tag(0) != .move or path.segments.tag(path.segments.len - 1) != .close) return error.InvalidPath;
    for (0..path.segments.len) |index| switch (path.segments.get(index)) {
        .move => |point| {
            if (index != 0) return error.InvalidPath;
            try points.append(allocator, point);
        },
        .line => |point| try points.append(allocator, point),
        .arc => |arc| {
            if (!arc.isFinite()) return error.NonFinite;
            try points.append(allocator, arc.end);
        },
        .cubic => |curve| {
            if (!curve.c1.isFinite() or !curve.c2.isFinite()) return error.NonFinite;
            try points.append(allocator, curve.end);
        },
        .close => if (index + 1 != path.segments.len) return error.InvalidPath,
    };
    return .{ .allocator = allocator, .nib = .{ .polygon = try convexHullScratch(allocator, points.items) } };
}

fn lessThan(_: void, a: g.Point, b: g.Point) bool {
    return a.x < b.x or (a.x == b.x and a.y < b.y);
}
fn upperHalf(a: g.Point, b: g.Point) bool {
    return b.y > a.y or (b.y == a.y and b.x >= a.x);
}

/// Andrew's monotone-chain hull. Use the same exact turns as Nib.validate.
/// The points are scratch: sorting may change the buffer, and the returned
/// hull is independently owned.
pub fn convexHullScratch(allocator: Allocator, points: []g.Point) Error![]const g.Point {
    if (points.len == 0) return error.InvalidNib;
    for (points) |point| if (!point.isFinite()) return error.NonFinite;
    // A point or a segment has no interior turns. Test against the
    // first nonzero direction before sorting or allocating a chain.
    var second: usize = 1;
    while (second < points.len and points[0].eql(points[second])) second += 1;
    if (second == points.len) return allocator.dupe(g.Point, points[0..1]);
    var ends = [_]g.Point{ points[0], points[second] };
    if (lessThan({}, ends[1], ends[0])) std.mem.swap(g.Point, &ends[0], &ends[1]);
    for (points[second + 1 ..]) |p| {
        if (g.orientation(points[0], points[second], p) != .eq) break;
        if (lessThan({}, p, ends[0])) ends[0] = p;
        if (lessThan({}, ends[1], p)) ends[1] = p;
    } else return allocator.dupe(g.Point, &ends);

    std.mem.sort(g.Point, points, {}, lessThan);
    var unique: usize = 0;
    for (points) |point| {
        if (unique == 0 or !points[unique - 1].eql(point)) {
            points[unique] = point;
            unique += 1;
        }
    }
    const knots = points[0..unique];
    const capacity = std.math.mul(usize, knots.len, 2) catch return error.OutOfMemory;
    const hull = try allocator.alloc(g.Point, capacity);
    errdefer allocator.free(hull);
    var count: usize = 0;
    for (knots) |point| {
        while (count >= 2 and g.orientation(hull[count - 2], hull[count - 1], point) != .gt) count -= 1;
        hull[count] = point;
        count += 1;
    }
    const lower_count = count;
    var index = knots.len - 1;
    while (index != 0) {
        index -= 1;
        const point = knots[index];
        while (count > lower_count and g.orientation(hull[count - 2], hull[count - 1], point) != .gt) count -= 1;
        hull[count] = point;
        count += 1;
    }
    return allocator.realloc(hull, count - 1);
}

test "makepen convexifies knots and ignores cubic handles" {
    var path = Path.init(std.testing.allocator);
    defer path.deinit();
    try path.moveTo(.{ .x = 0, .y = 0 });
    try path.lineTo(.{ .x = 4, .y = 0 });
    try path.lineTo(.{ .x = 1, .y = 1 });
    try path.cubicTo(.{ .x = 100, .y = -100 }, .{ .x = -100, .y = 100 }, .{ .x = 0, .y = 4 });
    try path.close();
    var nib = try makePen(std.testing.allocator, path);
    defer nib.deinit();
    try std.testing.expectEqual(@as(usize, 3), nib.nib.polygon.len);
    try std.testing.expectEqual(g.Point{ .x = 4, .y = 0 }, try nib.nib.support(.{ .x = 1, .y = 0 }));
    try std.testing.expectEqual(@as(f64, 4), (try nib.nib.bounds()).height());
}

test "ellipse support and independent transforms include nib offsets" {
    var ellipse = try Nib.circle().transformed(std.testing.allocator, g.Transform.scaling(8, 2).then(g.Transform.rotation(std.math.pi / 2.0)).then(g.Transform.translation(3, 4)));
    defer ellipse.deinit();
    const box = try ellipse.nib.bounds();
    try std.testing.expectApproxEqAbs(@as(f64, 2), box.width(), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 8), box.height(), 1e-12);
    const right = try ellipse.nib.support(.{ .x = 1, .y = 0 });
    try std.testing.expectApproxEqAbs(@as(f64, 4), right.x, 1e-12);
    const down = try ellipse.nib.offset(.{ .x = 1, .y = 0 });
    try std.testing.expectApproxEqAbs(@as(f64, 0), down.y, 1e-12);
}

test "polygon reflection and singular transforms retain valid convex nibs" {
    var reflected = try Nib.square().transformed(std.testing.allocator, g.Transform.scaling(-4, 2));
    defer reflected.deinit();
    try reflected.nib.validate();
    var line = try reflected.nib.transformed(std.testing.allocator, g.Transform.scaling(1, 0));
    defer line.deinit();
    try std.testing.expectEqual(@as(usize, 2), line.nib.polygon.len);
    try std.testing.expectEqual(@as(f64, 0), (try line.nib.bounds()).height());
    var point = try line.nib.transformed(std.testing.allocator, g.Transform.scaling(0, 0));
    defer point.deinit();
    try std.testing.expectEqual(@as(usize, 1), point.nib.polygon.len);
}

test "nib makepath snapshots shape and rejects malformed source paths" {
    var polygon = try Nib.square().makePath(std.testing.allocator);
    defer polygon.deinit();
    var owned = try makePen(std.testing.allocator, polygon);
    defer owned.deinit();
    try polygon.transform(g.Transform.scaling(20, 20));
    try std.testing.expectEqual(@as(f64, 1), (try owned.nib.bounds()).width());
    try std.testing.expectError(error.ZeroVector, owned.nib.support(.zero));
    var open = Path.init(std.testing.allocator);
    defer open.deinit();
    try open.moveTo(.zero);
    try std.testing.expectError(error.InvalidPath, makePen(std.testing.allocator, open));
}

test "nib validation rejects self-crossing positive-turn stars and duplicate edges" {
    const star = [_]g.Point{ .{ .x = 0, .y = 3 }, .{ .x = -2, .y = -3 }, .{ .x = 3, .y = 1 }, .{ .x = -3, .y = 1 }, .{ .x = 2, .y = -3 } };
    try std.testing.expectError(error.InvalidNib, (Nib{ .polygon = &star }).validate());
    const duplicate = [_]g.Point{ .zero, .zero, .{ .x = 1, .y = 0 }, .{ .x = 0, .y = 1 } };
    try std.testing.expectError(error.InvalidNib, (Nib{ .polygon = &duplicate }).validate());
}

test "diameter transforms do not overflow when the physical ellipse is finite" {
    const ellipse: Nib = .{ .ellipse = .{ .a = 1.7e308, .b = 1.7e308, .c = 1.7e308, .d = 1.7e308 } };
    const box = try ellipse.bounds();
    try std.testing.expect(box.min.isFinite() and box.max.isFinite());
    const point = try ellipse.support(.{ .x = 1, .y = 1 });
    try std.testing.expect(point.isFinite());
    try std.testing.expectApproxEqRel(@as(f64, 1.2020815280171308e308), point.x, 1e-14);
}

test "hull results and transformed nibs are owned independently of their input" {
    var scratch = [_]g.Point{
        .{ .x = 2, .y = 2 }, .{ .x = -0.0, .y = 0.0 }, .{ .x = 2, .y = 0 },
        .{ .x = 1, .y = 1 }, .{ .x = 0, .y = 2 },      .{ .x = -0.0, .y = 0.0 },
    };
    const hull = try convexHullScratch(std.testing.allocator, &scratch);
    defer std.testing.allocator.free(hull);
    scratch[0] = .{ .x = 99, .y = 99 };
    try std.testing.expectEqual(@as(f64, 0), hull[0].x);

    var square = [_]g.Point{ .{ .x = -1, .y = -1 }, .{ .x = 1, .y = -1 }, .{ .x = 1, .y = 1 }, .{ .x = -1, .y = 1 } };
    const square_snapshot = square;
    var reflected = try (Nib{ .polygon = &square }).transformed(std.testing.allocator, .{ .a = -2, .d = 3 });
    defer reflected.deinit();
    try reflected.nib.validate();
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&square_snapshot), std.mem.asBytes(&square));
}

fn exerciseHullScratch(allocator: Allocator) !void {
    var points = [_]g.Point{ .{ .x = 1, .y = 1 }, .zero, .{ .x = 1, .y = 0 }, .{ .x = 0, .y = 1 } };
    const hull = try convexHullScratch(allocator, &points);
    defer allocator.free(hull);
    var transformed = try Nib.square().transformed(allocator, .{ .a = -2, .d = 3 });
    defer transformed.deinit();
    try transformed.nib.validate();
    var path = Path.init(std.testing.allocator);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 1, .y = 0 });
    try path.lineTo(.{ .x = 0, .y = 1 });
    try path.close();
    var made = try makePen(allocator, path);
    defer made.deinit();
    try made.nib.validate();
    try std.testing.expectEqual(@as(usize, 4), path.segments.len);
}

test "mutable hull callers release every partial allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseHullScratch, .{});
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), exerciseHullScratch, .{});
}

test "hull and nib validation agree on exact turns across unrelated axis scales" {
    const t = std.testing;
    for ([_]g.Point{ .{ .x = 0x1p700, .y = 0x1p-700 }, .{ .x = 0x1p-700, .y = 0x1p700 } }) |p| {
        var points = [_]g.Point{ .zero, .{ .x = p.x, .y = 0 }, p };
        const hull = try convexHullScratch(t.allocator, &points);
        defer t.allocator.free(hull);
        try t.expectEqual(3, hull.len);
        try (Nib{ .polygon = hull }).validate();
    }
}

test "hull keeps the unit determinant of nearly parallel integer vectors" {
    const t = std.testing;
    const n: f64 = 0x1p40;
    var points = [_]g.Point{ .zero, .{ .x = n, .y = n - 1 }, .{ .x = n + 1, .y = n } };
    const hull = try convexHullScratch(t.allocator, &points);
    defer t.allocator.free(hull);
    try t.expectEqual(3, hull.len);
    try (Nib{ .polygon = hull }).validate();
    std.mem.reverse(g.Point, &points);
    try t.expectError(error.InvalidNib, (Nib{ .polygon = &points }).validate());
}

test "polygon support distinguishes equal rounded projections and preserves real ties" {
    const t = std.testing;
    const pair = [_]g.Point{ .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 0x1p-60 } };
    const nib: Nib = .{ .polygon = &pair };
    try t.expectEqual(pair[1], try nib.support(.{ .x = 1, .y = 1 }));
    try t.expectEqual(pair[0], try nib.support(.{ .x = 1, .y = 0 }));
    try t.expectEqual(pair[1], try nib.support(.{ .x = 0x1p1000, .y = 0x1p-1000 }));
    try t.expectError(error.NonFinite, nib.support(.{ .x = std.math.inf(f64), .y = 1 }));
}

test "a straight nib keeps sorted extremes even with duplicate leading knots" {
    const t = std.testing;
    const a: g.Point = .{ .x = 2, .y = 9 };
    const b: g.Point = .{ .x = 2, .y = 3 };
    const c: g.Point = .{ .x = 2, .y = 12 };
    var pts = [_]g.Point{ a, a, b, c, a };
    const hull = try convexHullScratch(t.allocator, &pts);
    defer t.allocator.free(hull);
    try t.expectEqualSlices(g.Point, &.{ b, c }, hull);
    var repeated = [_]g.Point{ a, a };
    const p = try convexHullScratch(t.allocator, &repeated);
    defer t.allocator.free(p);
    try t.expectEqualSlices(g.Point, &.{a}, p);
}
