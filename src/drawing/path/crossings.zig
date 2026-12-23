//! Source-parameter crossing events, independent of drawing order and paint.
const std = @import("std");
const algebra = @import("../algebra.zig");
const g = @import("../geometry.zig");
const Path = @import("Path.zig");
const Allocator = std.mem.Allocator;
const Sources = @import("crossings/Sources.zig");
const self_intersection = @import("crossings/self_intersection.zig");
const arc_intersect = @import("arc/intersect.zig");

pub const Branch = struct {
    path: usize,
    contour: usize,
    time: f64,

    pub fn sameContour(a: Branch, b: Branch) bool {
        return a.path == b.path and a.contour == b.contour;
    }

    pub fn less(a: Branch, b: Branch) bool {
        if (a.path != b.path) return a.path < b.path;
        if (a.contour != b.contour) return a.contour < b.contour;
        return a.time < b.time;
    }
};
pub const Crossing = struct { point: g.Point, first: Branch, second: Branch };
pub const Options = struct {
    tolerance: f64 = 1e-8,
    /// Aggregate path headers and source segments, including MOVE/CLOSE.
    max_source_items: usize = 131073,
    /// Source segment-pair candidates, cubic self queries and event identity
    /// comparisons across the batch, rather than internal solver iterations.
    max_comparisons: usize = 1000000,
    max_events: usize = 65536,
};

pub fn consume(remaining: *usize, count: usize) error{GeometryWorkLimit}!void {
    if (!algebra.takeWork(remaining, count)) return error.GeometryWorkLimit;
}

/// The caller owns the result, sorted by first then second source branch.
/// Only transverse double crossings are returned. Ordinary adjacent nodes and
/// closed seams are excluded. Tangency/stationary contacts, overlapping curves
/// and three-or-more branches indistinguishable at tolerance are diagnosed as
/// NonTransverseCrossing, CoincidentCurves and MultipleCrossing respectively.
/// options.tolerance is spatial; source parameter identity is never merged by
/// it. Open terminal contacts are not ordinary double crossings. All limits
/// apply to the whole batch and report GeometryWorkLimit when exhausted.
pub fn find(allocator: Allocator, input: []const Path, options: Options) ![]Crossing {
    if (!std.math.isFinite(options.tolerance) or options.tolerance <= 0) return error.InvalidTolerance;
    if (options.max_source_items == 0 or options.max_comparisons == 0 or options.max_events == 0) return error.GeometryWorkLimit;
    var source = try Sources.init(allocator, input, options.max_source_items);
    defer source.deinit(allocator);
    var result: std.ArrayList(Crossing) = .empty;
    errdefer result.deinit(allocator);
    var remaining = options.max_comparisons;
    for (source.segments.items, 0..) |first_ref, index| {
        const first = source.resolve(first_ref);
        if (first == .arc and arc_intersect.retraces(first.arc)) return error.CoincidentCurves;
        if (first == .cubic) {
            try consume(&remaining, 1);
            if (try self_intersection.selfIntersection(allocator, first.cubic, options.tolerance)) |hit| {
                try Path.intersect.checkTimes(&.{hit}, first_ref.time, first_ref.time);
                if (hit.a + first_ref.time == hit.b + first_ref.time) return error.ResolutionLimit;
                try append(allocator, &result, &source, index, index, hit, options, &remaining);
            }
        }
        for (source.segments.items[index + 1 ..], index + 1..) |second_ref, second_index| {
            const second = source.resolve(second_ref);
            try consume(&remaining, 1);
            const events = try Path.intersect.spans(allocator, first, second, options.tolerance);
            defer allocator.free(events);
            try Path.intersect.checkTimes(events, first_ref.time, second_ref.time);
            for (events) |event| try append(allocator, &result, &source, index, second_index, event, options, &remaining);
        }
    }
    std.mem.sort(Crossing, result.items, {}, struct {
        fn less(_: void, first: Crossing, second: Crossing) bool {
            return first.first.less(second.first) or
                (sameBranch(first.first, second.first) and first.second.less(second.second));
        }
    }.less);
    return result.toOwnedSlice(allocator);
}

fn sameBranch(first: Branch, second: Branch) bool {
    return first.sameContour(second) and first.time == second.time;
}

fn append(allocator: Allocator, result: *std.ArrayList(Crossing), source: *const Sources, first_index: usize, second_index: usize, hit: Path.cubic_intersect.Intersection, options: Options, remaining: *usize) !void {
    if (!source.owns(first_index, hit.a) or !source.owns(second_index, hit.b)) return;
    const first = source.segments.items[first_index];
    const second = source.segments.items[second_index];
    var event: Crossing = .{ .point = hit.point, .first = source.branch(first, hit.a), .second = source.branch(second, hit.b) };
    if (sameBranch(event.first, event.second)) return; // Ordinary node/seam.
    if (hit.multiplicity) |m| {
        if (m != 1) return error.NonTransverseCrossing;
    } else try transverse(try source.rays(first_index, hit.a), try source.rays(second_index, hit.b));
    if (event.second.less(event.first)) std.mem.swap(Branch, &event.first, &event.second);
    for (result.items) |old| {
        try consume(remaining, 1);
        if (sameBranch(old.first, event.first) and sameBranch(old.second, event.second)) {
            if (old.point.distance(event.point) > options.tolerance) return error.ResolutionLimit;
            return;
        }
        if (old.point.distance(event.point) <= options.tolerance) return error.MultipleCrossing;
    }
    if (result.items.len >= options.max_events) return error.GeometryWorkLimit;
    try result.append(allocator, event);
}

fn angleLess(first: g.Point, second: g.Point) bool {
    const a = first.y > 0 or (first.y == 0 and first.x >= 0);
    const b = second.y > 0 or (second.y == 0 and second.x >= 0);
    return if (a != b) a else first.cross(second) > 0;
}

fn transverse(first: [2]g.Point, second: [2]g.Point) !void {
    const uncertainty = 16 * std.math.floatEps(f64);
    for ([_][2]g.Point{ first, second }) |rays| {
        if (@abs(rays[0].cross(rays[1])) <= uncertainty and rays[0].dot(rays[1]) > 0) return error.NonTransverseCrossing;
    }
    // Four incident rays must alternate around the point. Checking only one
    // derivative per segment would misclassify a contact at a sharp corner.
    for (first) |a| for (second) |b| {
        if (@abs(a.cross(b)) <= uncertainty) return error.NonTransverseCrossing;
    };
    const wraps = angleLess(first[1], first[0]);
    var between: [2]bool = undefined;
    for (second, &between) |ray, *inside| {
        const after = angleLess(first[0], ray);
        const before = angleLess(ray, first[1]);
        inside.* = if (wraps) after or before else after and before;
    }
    if (between[0] == between[1]) return error.NonTransverseCrossing;
}

test {
    _ = @import("../tests/path/crossings/self_intersection.zig");
    _ = @import("../tests/path/crossings/events.zig");
}
