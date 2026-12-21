//! Lift measured planar contours without replacing the native XY curves.
//! The layout borrows immutable measures. Solutions borrow their layout
//! and own only the normalized heights in original crossing order.
const std = @import("std");
const g = @import("../geometry.zig");
const Bounds = @import("../algebra.zig").Bounds;
const Measure = @import("Measure.zig");
const Path = @import("Path.zig");
const crossings = @import("crossings.zig");
const Profile = @import("lift/Profile.zig");
const Forest = @import("../Forest.zig");
const optimizer = @import("lift/solve.zig");
const Allocator = std.mem.Allocator;
const Lift = @This();
pub const Branch = crossings.Branch;
pub const Pair = [2]Branch;
pub const Stats = optimizer.Stats;
pub const Jet = Profile.Jet;
pub const Options = struct {
    /// Cumulative visit and edge scans across all changed components.
    max_work: usize = 64 * 1024 * 1024,
};
pub const Sample = struct {
    point: g.Point,
    height: Jet,

    pub fn position(self: Sample, unit: f64) ![3]f64 {
        if (!(unit > 0 and std.math.isFinite(unit))) return error.InvalidParameter;
        const z = self.height.value * unit;
        if (!std.math.isFinite(z)) return error.ResolutionLimit;
        return .{ self.point.x, self.point.y, z };
    }
};

layout: *const Layout,
levels: []const f64,
stats: Stats,

pub fn deinit(self: *Lift) void {
    self.layout.allocator.free(self.levels);
    self.* = undefined;
}

/// Reuse lengths, sorted visits and all unchanged connected components.
/// The previous solution stays valid on success and failure alike.
pub fn reorder(self: *const Lift, first_over: []const bool, options: Options) !Lift {
    return self.layout.optimize(first_over, options, self.levels);
}

pub fn sample(self: *const Lift, where: Branch) !Sample {
    const metric = try self.layout.metric(where);
    const point = try metric.pointAtTime(where.contour, where.time);
    return .{ .point = point, .height = try self.height(metric, where) };
}

/// Derivatives are with respect to measured distance, even when the
/// consumer evaluates XY directly on the native primitive.
pub fn heightAt(self: *const Lift, where: Branch) !Jet {
    const metric = try self.layout.metric(where);
    const domain = try metric.contourRange(where.contour);
    if (!(where.time >= domain.begin and where.time <= domain.end)) return error.InvalidParameter;
    return self.height(metric, where);
}

fn height(self: *const Lift, metric: *const Measure, where: Branch) !Jet {
    const track = self.layout.find(where) orelse return .{ .value = 0 };
    const contour = metric.contours[where.contour];
    const nodes = self.layout.knots[track.first..track.end];
    if (nodes.len == 1) return .{ .value = self.levels[nodes[0].slot] };
    const distance = try metric.distanceAtTime(where.time);
    const s = if (track.closed and distance == contour.end) contour.begin else distance;
    return self.interpolate(track, nodes, s, after(nodes, s));
}

/// One non-wrapping source interval. Profile spans and the two open
/// tails are monotone. Only the end samples and enclosed knots can be
/// extrema. Keep the unwrapped end distance when enumerating knots.
pub fn heightRange(self: *const Lift, from: Branch, end: f64) !Bounds {
    return (try self.enclose(from, end, true, null)).height;
}

pub const Range = struct { height: Bounds, rate: Bounds = Bounds.point(0) };

/// Height and dh/dt use the same measured interval and knot indices.
pub fn jetRange(self: *const Lift, from: Branch, end: f64, work: *usize) !Range {
    return self.enclose(from, end, true, work);
}

fn enclose(self: *const Lift, from: Branch, end: f64, comptime value: bool, work: ?*usize) !Range {
    if (!(from.time <= end)) return error.InvalidParameter;
    const metric = try self.layout.metric(from);
    const domain = try metric.contourRange(from.contour);
    if (!(from.time >= domain.begin and end <= domain.end)) return error.InvalidParameter;
    const track = self.layout.find(from) orelse return .{ .height = .point(0) };
    const nodes = self.layout.knots[track.first..track.end];
    if (nodes.len == 1) return .{ .height = .point(self.levels[nodes[0].slot]) };
    const start = try metric.locate(from.time);
    const lo = start.distance;
    const hi = if (end == from.time) lo else try metric.distanceAtTime(end);
    if (hi < lo) return error.PrecisionRange;
    const first = after(nodes, lo);
    const last = if (hi == lo) first else after(nodes, hi);
    const rate = if (work) |budget| try @import("lift/rate.zig").range(self, track, metric, from.time, end, start, hi, first, last, budget) else Bounds.point(0);
    if (!value) return .{ .height = undefined, .rate = rate };
    // Evaluating the wrapped span at c.end has exactly the same offset
    // from its left knot as c.begin. Do not wrap the interval itself.
    var result = Bounds.point((try self.interpolate(track, nodes, lo, first)).value);
    const right = if (hi == lo) result.low else (try self.interpolate(track, nodes, hi, last)).value;
    result = result.hull(Bounds.point(right));
    for (nodes[first..last]) |node| result = result.hull(Bounds.point(self.levels[node.slot]));
    // Include rounding of the normalized Hermite evaluation even near
    // a zero of the profile. Use the adjacent levels as its scale.
    const left_node = if (first == 0) nodes[if (track.closed) nodes.len - 1 else 1] else nodes[first - 1];
    const right_node = if (last == nodes.len) nodes[if (track.closed) 0 else nodes.len - 2] else nodes[last];
    const scale = @max(@abs(result.low), @abs(result.high), @abs(self.levels[left_node.slot]), @abs(self.levels[right_node.slot]));
    const guard = Profile.roundoff(scale);
    const expanded = result.add(.{ .low = -guard, .high = guard });
    if (!expanded.finite()) return error.ResolutionLimit;
    if (from.time == end) {
        if (@import("lift/rate.zig").anchor(self, track, metric, end, start, first)) |bound| {
            const tight = bound.hull(result);
            return .{ .height = .{ .low = @max(expanded.low, tight.low), .high = @min(expanded.high, tight.high) }, .rate = rate };
        }
    }
    return .{ .height = expanded, .rate = rate };
}

fn after(nodes: []const Knot, s: f64) usize {
    return std.sort.partitionPoint(Knot, nodes, s, struct {
        fn left(t: f64, k: Knot) bool {
            return k.distance <= t;
        }
    }.left);
}

/// Bound the departure from a secant in source time. A Hermite piece
/// differs from its own chord by at most max|h''| * ds² / 8. The two
/// chords differ most at a visit or a measured clock breakpoint.
pub fn chordError(self: *const Lift, from: Branch, end: f64) !f64 {
    const metric = try self.layout.metric(from);
    const domain = try metric.contourRange(from.contour);
    if (!(domain.begin <= from.time and from.time <= end and end <= domain.end)) return error.InvalidParameter;
    const track = self.layout.find(from) orelse return 0;
    const nodes = self.layout.knots[track.first..track.end];
    if (nodes.len == 1 or from.time == end) return 0;
    const lo = try metric.distanceAtTime(from.time);
    const hi = try metric.distanceAtTime(end);
    if (hi == lo) return 0;
    if (hi < lo) return error.PrecisionRange;
    const c = metric.contours[from.contour];
    const first = after(nodes, lo);
    const last = after(nodes, hi);
    const left = (try self.interpolate(track, nodes, lo, first)).value;
    const right = (try self.interpolate(track, nodes, hi, last)).value;
    var bend: f64 = 0;
    var knots: f64 = 0;
    var start = lo;
    var scale = @max(@abs(left), @abs(right));
    for (first..last + 1) |next| {
        const stop = if (next == last) hi else nodes[next].distance;
        if (next < last) {
            const level = self.levels[nodes[next].slot];
            knots = @max(knots, @abs(level - std.math.lerp(left, right, (stop - lo) / (hi - lo))));
        }
        if (track.closed or (next > 0 and next < nodes.len)) {
            const i = track.previous(nodes.len, next);
            const span = track.span(nodes, i, c.begin, c.end);
            const z0 = self.levels[nodes[i].slot];
            const z1 = self.levels[span.next.slot];
            const part = (stop - start) / span.length;
            bend = @max(bend, @abs(z1 - z0) * span.profile.curvatureBound() * part * part / 8);
            scale = @max(scale, @abs(z0), @abs(z1));
        }
        start = stop;
    }
    var clock: f64 = 0;
    if (left != right) {
        for (metric.edges[metric.firstEdgeAt(from.time)..]) |edge| {
            if (edge.start_time >= end) break;
            inline for (.{ edge.start_time, edge.end_time }, .{ edge.begin, edge.end }) |time, distance| {
                if (time > from.time and time < end)
                    clock = @max(clock, @abs((distance - lo) / (hi - lo) - (time - from.time) / (end - from.time)));
            }
        }
    }
    const bound = knots + bend + clock * @abs(left - right) + Profile.roundoff(scale);
    if (!std.math.isFinite(bound)) return error.ResolutionLimit;
    return bound;
}

fn interpolate(self: *const Lift, track: Track, nodes: []const Knot, s: f64, next: usize) !Jet {
    const wrap = track.closed and (next == 0 or next == nodes.len);
    const i = track.previous(nodes.len, next);
    const c = self.layout.measures[track.path].contours[track.contour];
    const span = track.span(nodes, i, c.begin, c.end);
    const offset = if (wrap and next == 0) (c.end - nodes[i].distance) + (s - c.begin) else s - nodes[i].distance;
    const jet = span.profile.at(self.levels[nodes[i].slot], self.levels[span.next.slot], span.length, offset);
    if (!std.math.isFinite(jet.value) or !std.math.isFinite(jet.slope) or !std.math.isFinite(jet.second)) return error.ResolutionLimit;
    return jet;
}

/// Range of dh/dt on the native clock, including both one-sided
/// derivatives at every measured edge and profile boundary.
pub fn rateRange(self: *const Lift, from: Branch, end: f64, work: *usize) !Bounds {
    return (try self.enclose(from, end, false, work)).rate;
}

/// A knot retains the original pair and side after contour sorting.
pub const Knot = struct {
    distance: f64,
    slot: u32,

    pub fn pair(self: Knot) u32 {
        return self.slot / 2;
    }

    pub fn side(self: Knot) u32 {
        return self.slot % 2;
    }
};
const Span = struct { next: Knot, length: f64, profile: Profile };
pub const Track = struct {
    path: u32,
    contour: u32,
    first: u32,
    end: u32,
    closed: bool,
    pub fn previous(track: Track, count: usize, next: usize) usize {
        return if (track.closed and (next == 0 or next == count)) count - 1 else @min(next -| 1, count - 2);
    }
    fn before(b: Branch, c: Track) bool {
        return c.path < b.path or (c.path == b.path and c.contour < b.contour);
    }
    // Optimization and interpolation must agree on both sides of a seam.
    pub fn span(track: Track, nodes: []const Knot, i: usize, begin: f64, end: f64) Span {
        const wrap = i + 1 == nodes.len;
        const next = nodes[if (wrap) 0 else i + 1];
        const length = if (wrap) (end - nodes[i].distance) + (next.distance - begin) else next.distance - nodes[i].distance;
        return .{ .next = next, .length = length, .profile = Profile.between(track.closed, i, nodes.len) };
    }
};
const Visit = struct {
    where: Branch,
    slot: u32,
    fn same(a: Visit, b: Visit) bool {
        return a.where.sameContour(b.where);
    }
    fn less(_: void, a: Visit, b: Visit) bool {
        return a.where.less(b.where);
    }
};
const Component = struct {
    first: u32 = 0,
    pairs: u32 = 0,
    begin: u32 = 0,
    count: u32 = 0,
    tracks: u32 = 0,
    scale: f64 = std.math.inf(f64),

    fn changed(c: Component, members: []const optimizer.Member, over: []const bool, old: ?[]const f64) bool {
        const z = old orelse return true;
        for (members[c.first..][0..c.pairs]) |m| {
            if ((z[2 * m.pair] > z[2 * m.pair + 1]) != over[m.pair]) return true;
        }
        return false;
    }
};

pub const Layout = struct {
    allocator: Allocator,
    measures: []const Measure,
    tracks: []const Track,
    knots: []const Knot,
    components: []const Component,
    members: []const optimizer.Member,
    edges: []const optimizer.Edge,

    /// Pairs contain source visits in either order. Crossing policy is
    /// supplied separately at solve time. No point matching or re-intersection.
    pub fn init(allocator: Allocator, measures: []const Measure, pairs: []const Pair) !Layout {
        if (pairs.len > Path.max_segments or measures.len > Path.max_segments) return error.GeometryWorkLimit;
        var pool = std.heap.ArenaAllocator.init(allocator);
        defer pool.deinit();
        const a = pool.allocator();
        const visits = try a.alloc(Visit, 2 * pairs.len);
        for (pairs, 0..) |pair, i| for (pair, 0..) |b, j| {
            if (b.path >= measures.len) return error.InvalidParameter;
            const domain = try measures[b.path].contourRange(b.contour);
            if (!(b.time >= domain.begin and b.time <= domain.end) or domain.begin == domain.end) return error.InvalidParameter;
            var branch = b;
            if (domain.closed and b.time == domain.end) branch.time = domain.begin;
            visits[2 * i + j] = .{ .where = branch, .slot = @intCast(2 * i + j) };
        };
        std.mem.sort(Visit, visits, {}, Visit.less);
        var ntracks: usize = 0;
        var ncomponents = pairs.len;
        const sets = Forest.init(try a.alloc(i32, pairs.len));
        for (visits, 0..) |v, i| {
            if (i == 0 or !v.same(visits[i - 1])) {
                ntracks += 1;
            } else {
                if (v.where.time == visits[i - 1].where.time) return error.MultipleCrossing;
                if (sets.join(v.slot / 2, visits[i - 1].slot / 2)) ncomponents -= 1;
            }
        }

        const components = try allocator.alloc(Component, ncomponents);
        errdefer allocator.free(components);
        @memset(components, .{});
        const ids = try a.alloc(u32, pairs.len);
        var groups: u32 = 0;
        for (ids, 0..) |*id, i| if (sets.root(@intCast(i)) == i) {
            id.* = groups;
            groups += 1;
        };
        for (ids, 0..) |*id, i| {
            id.* = ids[sets.root(@intCast(i))];
            components[id.*].pairs += 1;
        }
        const tracks = try allocator.alloc(Track, ntracks);
        errdefer allocator.free(tracks);
        const knots = try allocator.alloc(Knot, visits.len);
        errdefer allocator.free(knots);
        var cursor: u32 = 0;
        for (tracks) |*track| {
            const start = cursor;
            const b = visits[start].where;
            const m = &measures[b.path];
            const c = m.contours[b.contour];
            while (cursor < visits.len and visits[start].same(visits[cursor])) : (cursor += 1) {
                const v = visits[cursor];
                const distance = try m.distanceAtTime(v.where.time);
                if (cursor > start and distance <= knots[cursor - 1].distance) return error.ResolutionLimit;
                knots[cursor] = .{ .distance = distance, .slot = v.slot };
            }
            track.* = .{ .path = @intCast(b.path), .contour = @intCast(b.contour), .first = start, .end = cursor, .closed = c.closed };
            const count = cursor - start;
            if (count > 1) components[ids[knots[start].pair()]].count += count - @as(u32, @intFromBool(!c.closed));
        }
        var offset: u32 = 0;
        var nedges: u32 = 0;
        for (components) |*c| {
            c.first = offset;
            c.begin = nedges;
            offset += c.pairs;
            nedges += c.count;
            c.pairs = 0;
            c.count = 0;
        }
        const members = try allocator.alloc(optimizer.Member, pairs.len);
        errdefer allocator.free(members);
        const edges = try allocator.alloc(optimizer.Edge, nedges);
        errdefer allocator.free(edges);
        const local = try a.alloc(u32, pairs.len);
        for (ids, 0..) |id, i| {
            const c = &components[id];
            local[i] = c.pairs;
            members[c.first + c.pairs] = .{ .pair = @intCast(i) };
            c.pairs += 1;
        }
        for (tracks) |track| {
            const nodes = knots[track.first..track.end];
            const c = &components[ids[nodes[0].pair()]];
            const range = measures[track.path].contours[track.contour];
            for (nodes, 0..) |v, i| {
                const j = local[v.pair()];
                members[c.first + j].contour[v.side()] = c.tracks;
                if (nodes.len == 1 or (i + 1 == nodes.len and !track.closed)) continue;
                const span = track.span(nodes, i, range.begin, range.end);
                const next = span.next;
                const length = span.length / span.profile.cost();
                if (!(length > 0 and std.math.isFinite(length))) return error.ResolutionLimit;
                c.scale = @min(c.scale, length);
                edges[c.begin + c.count] = .{ .from = 2 * j + v.side(), .to = 2 * local[next.pair()] + next.side(), .weight = length };
                c.count += 1;
            }
            c.tracks += 1;
        }
        // Rescale the whole component, preserving its minimizers and
        // avoiding reciprocal overflow at very short physical distances.
        for (components) |c| for (edges[c.begin..][0..c.count]) |*edge| {
            edge.weight = c.scale / edge.weight;
            if (!(edge.weight > 0)) return error.ResolutionLimit;
        };
        return .{ .allocator = allocator, .measures = measures, .tracks = tracks, .knots = knots, .components = components, .members = members, .edges = edges };
    }

    pub fn deinit(self: *Layout) void {
        const a = self.allocator;
        a.free(self.edges);
        a.free(self.members);
        a.free(self.knots);
        a.free(self.tracks);
        a.free(self.components);
        self.* = undefined;
    }

    fn metric(self: *const Layout, where: Branch) !*const Measure {
        if (where.path >= self.measures.len) return error.InvalidParameter;
        return &self.measures[where.path];
    }

    pub fn find(self: *const Layout, where: Branch) ?Track {
        const i = std.sort.partitionPoint(Track, self.tracks, where, Track.before);
        if (i == self.tracks.len) return null;
        const track = self.tracks[i];
        return if (track.path == where.path and track.contour == where.contour) track else null;
    }

    pub fn solve(self: *const Layout, first_over: []const bool, options: Options) !Lift {
        return self.optimize(first_over, options, null);
    }

    fn optimize(self: *const Layout, first_over: []const bool, options: Options, old: ?[]const f64) !Lift {
        if (first_over.len != self.members.len) return error.InvalidParameter;
        const z = try self.allocator.alloc(f64, self.knots.len);
        errdefer self.allocator.free(z);
        if (old) |previous| @memcpy(z, previous);
        var pool = std.heap.ArenaAllocator.init(self.allocator);
        defer pool.deinit();
        var max_pairs: usize = 0;
        var max_tracks: usize = 0;
        for (self.components) |c| if (c.changed(self.members, first_over, old)) {
            max_pairs = @max(max_pairs, c.pairs);
            max_tracks = @max(max_tracks, c.tracks);
        };
        var work = try optimizer.Workspace.init(pool.allocator(), max_pairs, max_tracks, options.max_work);
        for (self.components) |c| {
            if (!c.changed(self.members, first_over, old)) continue;
            try work.solve(self.members[c.first..][0..c.pairs], self.edges[c.begin..][0..c.count], c.tracks, first_over, z);
        }
        return .{ .layout = self, .levels = z, .stats = work.stats };
    }
};

test {
    _ = @import("lift/test.zig");
}
