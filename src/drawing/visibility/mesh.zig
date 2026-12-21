//! Approximate the graph in (x,y,normalized depth), never a pixel grid.
//! All bands on the same patch share their time cuts. Negative Jacobians
//! are kept. Crossing a fold invalidates the convex projection shortcut.
const std = @import("std");
const g = @import("../geometry.zig");
const Path = @import("../path/Path.zig");
const Direction = @import("../path/Direction.zig");
const Lift = @import("../path/Lift.zig");
const Ribbon = @import("../pen/Ribbon.zig");
const Visibility = @import("../Visibility.zig");
const Facet = @import("Facet.zig");
const Allocator = std.mem.Allocator;
const Section = Ribbon.Section;
const Band = Ribbon.Band;

const Geometry = union(enum) {
    line,
    cubic: struct { curve: g.Cubic, direction: Direction },
    arc: Path.Arc,
    fan: f64,

    fn init(r: *const Ribbon, patch: Ribbon.Patch) !Geometry {
        if (patch.kind != .body) return .{ .fan = r.fans[patch.index].sweep };
        return switch (r.layout.measures[patch.path].curve(patch.index)) {
            .line => .line,
            .cubic => |c| .{ .cubic = .{ .curve = c, .direction = try Direction.init(c, true) } },
            .arc => |arc| .{ .arc = arc },
        };
    }

    // For a fixed u, |P''| <= |C''| + |u| (|theta''| + theta'^2).
    // Bound each chord error by the second derivative divided by eight
    // in the restricted unit parameter. The normal field is continuous
    // only where a lower speed bound or removable extension exists.
    fn chord(self: *const Geometry, l: f64, h: f64, radius: f64) f64 {
        const dt = h - l;
        const inf = std.math.inf(f64);
        switch (self.*) {
            .line => return 0,
            .fan => |s| return radius * (dt * s) * (dt * s) / 8,
            .cubic => |*v| {
                const angular = v.direction.angularBounds(l, h) orelse return inf;
                const accel = @max(v.curve.secondDerivative(l).norm(), v.curve.secondDerivative(h).norm());
                return (accel * dt * dt + radius * (angular.acceleration + angular.speed * angular.speed)) / 8;
            },
            .arc => |a| {
                const angle = @abs(a.sweep) * dt;
                if (a.radius()) |r| return (r + radius) * angle * angle / 8;
                const bound = std.math.hypot(a.u.norm(), a.v.norm());
                const mid = a.derivative(l + dt / 2).norm() / @abs(a.sweep);
                // The local Lipschitz bound and the least singular value
                // both bound speed in angle coordinates from below.
                const speed = @max(mid - bound * angle / 2, @abs(a.u.cross(a.v)) / bound);
                if (!(speed > 0)) return inf;
                const w = bound / speed;
                return (bound + 3 * radius * w * w) * angle * angle / 8;
            },
        }
    }

    fn focal(self: *const Geometry) ?f64 {
        if (self.* != .arc) return null;
        const r = self.arc.radius() orelse return null;
        return if (self.arc.circleCCW()) r else -r;
    }
};

const Strip = struct {
    low: f64,
    high: f64,
    band: Band,

    fn critical(s: Strip, sec: *const Section) ?f64 {
        if (sec.kind != .body or sec.frame.turn == 0) return null;
        const u = sec.frame.speed / sec.frame.turn;
        return if (s.low < u and u < s.high) u else null;
    }

    fn endCut(s: Strip, sec: *const Section, side: f64) f64 {
        if (sec.frame.turn * side <= 0) return if (side < 0) s.low else s.high;
        return std.math.clamp(sec.frame.speed / sec.frame.turn, s.low, s.high);
    }
};

const Builder = struct {
    allocator: Allocator,
    ribbon: *const Ribbon,
    lift: *const Lift,
    options: Visibility.Options,
    stats: *Visibility.Stats,
    facets: std.ArrayList(Facet) = .empty,

    fn patch(b: *Builder, index: usize) !void {
        const p = b.ribbon.patches[index];
        const geo = try Geometry.init(b.ribbon, p);
        var strips: [4]Strip = undefined;
        var n: usize = 0;
        for ([_]Band{ .ink, .positive_halo, .negative_halo }) |band| {
            const tile = try b.ribbon.tile(index, band) orelse continue;
            var u = tile.u.low;
            if (geo.focal()) |f| if (u < f and f < tile.u.high) {
                strips[n] = .{ .low = u, .high = f, .band = band };
                u = f;
                n += 1;
            };
            strips[n] = .{ .low = u, .high = tile.u.high, .band = band };
            n += 1;
        }
        const start = try b.ribbon.section(b.lift, index, p.t.low);
        const stop = try b.ribbon.section(b.lift, index, p.t.high);
        try b.subdivide(&geo, strips[0..n], &start, &stop, 0);
    }

    fn subdivide(b: *Builder, geo: *const Geometry, strips: []const Strip, lo: *const Section, hi: *const Section, depth: usize) !void {
        if (b.stats.intervals >= b.options.max_work) return error.GeometryWorkLimit;
        b.stats.intervals += 1;
        const xy = geo.chord(lo.t, hi.t, lo.width.outer);
        if (xy <= b.options.tolerance) {
            var dz: f64 = 0;
            if (lo.kind == .body) {
                const p = b.ribbon.patches[lo.patch];
                // A closed terminal sample is canonicalized to time zero.
                // Use the original clock for the non-wrapping interval.
                dz = try b.lift.chordError(lo.source, @as(f64, @floatFromInt(p.index)) + hi.t);
            }
            if (dz <= b.options.depth_tolerance) {
                var batch: [16]Facet = undefined;
                var count: usize = 0;
                for (strips) |strip| {
                    // A diagonal across a fold artificially superposes
                    // two long triangles. Split each shared ruling at its
                    // own critical point. The interpolant error for either
                    // triangle is bounded by the parent mixed term.
                    const turn = if (strip.critical(lo) != null) lo.frame.turn else if (strip.critical(hi) != null) hi.frame.turn else 0;
                    if (turn != 0 and geo.focal() == null) {
                        const x = strip.endCut(lo, turn);
                        const y = strip.endCut(hi, turn);
                        const first = try Approximation.make(geo, lo, hi, strip, .{ strip.low, strip.low, y, x });
                        const second = try Approximation.make(geo, lo, hi, strip, .{ x, y, strip.high, strip.high });
                        if (@max(first.mixed, second.mixed) > b.options.tolerance - xy) break;
                        first.append(&batch, &count);
                        second.append(&batch, &count);
                    } else {
                        const piece = try Approximation.make(geo, lo, hi, strip, .{ strip.low, strip.low, strip.high, strip.high });
                        if (!piece.fits(b.options.tolerance - xy, b.options.depth_tolerance - dz)) break;
                        piece.append(&batch, &count);
                    }
                } else {
                    if (count > b.options.max_facets - b.facets.items.len) return error.GeometryWorkLimit;
                    try b.facets.appendSlice(b.allocator, batch[0..count]);
                    return;
                }
            }
        }
        if (depth >= b.options.max_depth) return error.ResolutionLimit;
        const middle = lo.t + (hi.t - lo.t) * 0.5;
        if (!(lo.t < middle and middle < hi.t)) return error.PrecisionRange;
        const mid = try b.ribbon.section(b.lift, lo.patch, middle);
        try b.subdivide(geo, strips, lo, &mid, depth + 1);
        try b.subdivide(geo, strips, &mid, hi, depth + 1);
    }
};

const Approximation = struct {
    v: [4]Facet.Vertex,
    pair: [2]?Facet,
    mixed: f64,

    fn vertex(geo: *const Geometry, section: *const Section, u: f64, band: Band) !Facet.Vertex {
        const s = try section.limit(band, u);
        // On a circular focal line every parameter projects to the same
        // point. Use the native center to avoid cancellation-sized slivers.
        const focal = if (geo.focal()) |f| f == u else false;
        return .{ .p = if (focal) geo.arc.center else s.point, .z = s.depth, .inner = band != .ink and @abs(u) == section.width.radius };
    }

    fn append(self: *const Approximation, batch: []Facet, count: *usize) void {
        for (self.pair) |maybe| if (maybe) |face| {
            batch[count.*] = face;
            count.* += 1;
        };
    }

    fn chooseDiagonal(v: *[4]Facet.Vertex) void {
        if (g.orientation(v[0].p, v[1].p, v[2].p) != g.orientation(v[0].p, v[2].p, v[3].p) and
            g.orientation(v[1].p, v[2].p, v[3].p) == g.orientation(v[1].p, v[3].p, v[0].p))
        {
            std.mem.rotate(Facet.Vertex, v, 1);
        }
    }

    fn make(geo: *const Geometry, a: *const Section, b: *const Section, strip: Strip, u: [4]f64) !Approximation {
        const band = strip.band;
        var v = [4]Facet.Vertex{ try vertex(geo, a, u[0], band), try vertex(geo, b, u[1], band), try vertex(geo, b, u[2], band), try vertex(geo, a, u[3], band) };
        chooseDiagonal(&v);
        const id: u32 = @intCast(a.patch);
        const path: u32 = @intCast(a.source.path);
        return .{ .v = v, .pair = .{ Facet.init(id, path, band, .{ v[0], v[1], v[2] }), Facet.init(id, path, band, .{ v[0], v[2], v[3] }) }, .mixed = (@max(u[2], u[3]) - @min(u[0], u[1])) * a.frame.ray.distance(b.frame.ray) / 4 };
    }

    // The bilinear interpolant and its diagonal triangulation differ
    // by at most |du * delta(ray)|/4, with identical parameter depths.
    // A convex quad also covers exactly the bilinear XY image. Each
    // triangle plane composed with that map is bilinear, so checking
    // the remaining corner bounds its depth residual on the whole quad.
    fn fits(self: *const Approximation, xy: f64, z: f64) bool {
        if (self.mixed <= xy) return true;
        var order: std.math.Order = .eq;
        for (0..4) |i| {
            const s = g.orientation(self.v[i].p, self.v[(i + 1) % 4].p, self.v[(i + 2) % 4].p);
            if (s == .eq) continue;
            if (order != .eq and order != s) return false;
            order = s;
        }
        if (order == .eq) return false;
        for (self.pair, [_]usize{ 3, 1 }) |optional, i| if (optional) |face| {
            const expected = face.depth(self.v[i].p) catch return false;
            if (@abs(self.v[i].z - expected) > z) return false;
        };
        return true;
    }
};

pub fn compile(a: Allocator, r: *const Ribbon, lift: *const Lift, options: Visibility.Options, stats: *Visibility.Stats) ![]Facet {
    var builder: Builder = .{ .allocator = a, .ribbon = r, .lift = lift, .options = options, .stats = stats };
    defer builder.facets.deinit(a);
    for (0..r.patches.len) |i| try builder.patch(i);
    stats.facets = builder.facets.items.len;
    return builder.facets.toOwnedSlice(a);
}

test "visibility diagonal change preserves every ruling endpoint and its depth" {
    const points = [_]g.Point{ .zero, .{ .x = 2, .y = 0 }, .{ .x = 2, .y = 2 }, .{ .x = 1, .y = 0.5 } };
    var v: [4]Facet.Vertex = undefined;
    for (&v, points, 0..) |*vertex, p, i| vertex.* = .{ .p = p, .z = @floatFromInt(i), .inner = i < 2 };
    const old = v;
    Approximation.chooseDiagonal(&v);
    for (v, 0..) |vertex, i| try std.testing.expectEqual(old[(i + 1) % 4], vertex);
}
