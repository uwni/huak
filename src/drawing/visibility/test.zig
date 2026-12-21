const std = @import("std");
const t = std.testing;
const a = t.allocator;
const Visibility = @import("../Visibility.zig");
const Lift = @import("../path/Lift.zig");
const Path = @import("../path/Path.zig");
const Measure = @import("../path/Measure.zig");
const Ribbon = @import("../pen/Ribbon.zig");
const g = @import("../geometry.zig");
const region = @import("../region/root.zig");

fn line(p: g.Point, q: g.Point) !Path {
    var curve = Path.init(a);
    errdefer curve.deinit();
    try curve.moveTo(p);
    try curve.lineTo(q);
    return curve;
}

fn branch(index: usize, s: f64) Lift.Branch {
    return .{ .path = index, .contour = 0, .time = s };
}

test "visibility affine bands are exact, fold sheets stay distinct and budgets stop refinement" {
    var p = try line(.zero, .{ .x = 10, .y = 0 });
    defer p.deinit();
    var c = try Path.circle(a, .zero, 2);
    defer c.deinit();
    var l = try Measure.init(a, p, .{});
    defer l.deinit();
    var m = try Measure.init(a, c, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{ l, m }, &.{});
    defer layout.deinit();
    var z = try layout.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &layout, &.{ .{ .width = 2 }, .{ .width = 6 } }, 1, .{});
    defer r.deinit();
    var v = try Visibility.init(a, &r, &z, .{ .tolerance = 0.02 });
    defer v.deinit();
    var ink: usize = 0;
    var line_count: usize = 0;
    for (v.facets) |*f| {
        if (f.path == 0) line_count += 1;
        if (f.path == 1 and f.band == .ink and f.contains(.{ .x = 0.3, .y = 0.4 })) ink += 1;
    }
    try t.expectEqual(6, line_count);
    try t.expectEqual(2, ink);
    try t.expectError(error.ResolutionLimit, Visibility.init(a, &r, &z, .{ .max_depth = 0 }));
    try t.expectError(error.GeometryWorkLimit, Visibility.init(a, &r, &z, .{ .max_facets = 5 }));
    try t.expectError(error.UnresolvedTopology, Visibility.certify(a, &r, &z, .{ .max_depth = 0 }, .{}));
    try t.expectError(error.GeometryWorkLimit, Visibility.certify(a, &r, &z, .{ .max_work = 1 }, .{}));
}

fn inside(p: Path, x: f64, y: f64) !bool {
    return try region.windingAt(p, .{ .x = x, .y = y }) != 0;
}

test "visibility orthogonal ink, strict halo ownership and selective clearance" {
    var p = try line(.{ .x = -5, .y = 0 }, .{ .x = 5, .y = 0 });
    defer p.deinit();
    var q = try line(.{ .x = 0, .y = -5 }, .{ .x = 0, .y = 5 });
    defer q.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{.{ branch(0, 0.5), branch(1, 0.5) }});
    defer l.deinit();
    var z = try l.solve(&.{true}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{ .{ .width = 2 }, .{ .width = 2 } }, 1, .{});
    defer r.deinit();
    var v = try Visibility.init(a, &r, &z, .{});
    defer v.deinit();
    try t.expectEqual(0, (try v.front(.zero, .{})).?.path);
    try t.expect(try v.front(.{ .x = 0, .y = 1.5 }, .{}) == null);
    try t.expectEqual(1, (try v.front(.{ .x = 0, .y = 2 }, .{})).?.path);
    var regions = try v.solve(a, .{});
    defer regions.deinit();
    try t.expectApproxEqAbs(20, @abs(regions.paths[0].signedArea()), 1e-10);
    try t.expectApproxEqAbs(12, @abs(regions.paths[1].signedArea()), 1e-10);
    try t.expect(!try inside(regions.paths[1], 0, 1.5));
    try t.expect(try inside(regions.paths[1], 0, 2.1));
    var native = try Visibility.certify(a, &r, &z, .{}, .{});
    defer native.deinit();
    try t.expectEqual(0, native.stats.facets);
    try t.expectError(error.GeometryWorkLimit, Visibility.certify(a, &r, &z, .{ .max_vertices = 1 }, .{}));
    try t.expectApproxEqAbs(20, @abs(native.paths[0].signedArea()), 0.02);
    try t.expectApproxEqAbs(12, @abs(native.paths[1].signedArea()), 0.02);
    try compare(&v, native.paths, .{ .min = .{ .x = -6, .y = -6 }, .max = .{ .x = 6, .y = 6 } }, 16, .{});
    var layers = try v.solve(a, .{ .mode = .layers, .grants = &.{} });
    defer layers.deinit();
    try t.expectApproxEqAbs(20, @abs(layers.paths[1].signedArea()), 1e-10);
}

fn compare(v: *const Visibility, paths: []const Path, interval: g.BBox, n: usize, policy: Visibility.Policy) !void {
    for (0..n) |i| for (0..n) |j| {
        const x = std.math.lerp(interval.min.x, interval.max.x, (@as(f64, @floatFromInt(i)) + 0.317) / @as(f64, @floatFromInt(n)));
        const y = std.math.lerp(interval.min.y, interval.max.y, (@as(f64, @floatFromInt(j)) + 0.563) / @as(f64, @floatFromInt(n)));
        const hit = try v.front(.{ .x = x, .y = y }, policy);
        for (paths, 0..) |path, k| {
            const covered = try inside(path, x, y);
            if (covered != (hit != null and hit.?.path == k)) {
                std.debug.print("coverage mismatch at ({d}, {d}) layer {d} hit={any}\n", .{ x, y, k, hit });
                return error.Mismatch;
            }
        }
    };
}

test "visibility slanted equal-depth cut uses actual travel and not center depth" {
    var p = try line(.{ .x = -5, .y = 0 }, .{ .x = 10, .y = 0 });
    defer p.deinit();
    const y0 = 7.5 - 5 * std.math.pi / 4.0;
    var q = try line(.{ .x = 0, .y = -5 }, .{ .x = 0, .y = y0 });
    defer q.deinit();
    try Path.arcs.appendArc(&q, .{ .x = 2.5, .y = y0 }, 2.5, std.math.pi, -std.math.pi);
    try q.lineTo(.{ .x = 5, .y = -5 });
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    const hits = try @import("../path/crossings.zig").find(a, &.{ p, q }, .{});
    defer a.free(hits);
    try t.expectEqual(2, hits.len);
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{ .{ hits[0].first, hits[0].second }, .{ hits[1].first, hits[1].second } });
    defer l.deinit();
    var z = try l.solve(&.{ true, false }, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{ .{ .width = 2 }, .{ .width = 2 } }, 1, .{});
    defer r.deinit();
    var v = try Visibility.init(a, &r, &z, .{ .tolerance = 0.02, .depth_tolerance = 0.01 });
    defer v.deinit();
    var result = try v.solve(a, .{});
    defer result.deinit();
    try t.expect(result.stats.comparisons > 0);
    var native = try Visibility.certify(a, &r, &z, .{ .tolerance = 0.001 }, .{});
    defer native.deinit();
    for ([_]f64{ -0.75, 0, 0.75 }) |x| {
        const cut = (10 - x) / 6;
        try t.expect(!try inside(native.paths[1], x, cut - 0.002));
        try t.expect(try inside(native.paths[1], x, cut + 0.002));
        try t.expect(!try inside(result.paths[1], x, cut - 0.00001));
        try t.expect(try inside(result.paths[1], x, cut + 0.00001));
    }
    try compare(&v, result.paths, .{ .min = .{ .x = -2, .y = -3 }, .max = .{ .x = 7, .y = 8 } }, 13, .{});
}

test "visibility self crossing returns a single vector region with depth clearance" {
    var p = try Path.fromCubics(a, &.{@import("../path/crossings/testing.zig").loop}, false);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var l = try Lift.Layout.init(a, &.{m}, &.{.{ branch(0, 0.25), branch(0, 0.75) }});
    defer l.deinit();
    var z = try l.solve(&.{true}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{.{ .width = 0.8, .cap = .round }}, 0.25, .{});
    defer r.deinit();
    var v = try Visibility.init(a, &r, &z, .{ .tolerance = 0.02, .depth_tolerance = 0.01 });
    defer v.deinit();
    var result = try v.solve(a, .{});
    defer result.deinit();
    try t.expect(result.stats.cuts > 0);
    try t.expect(try inside(result.paths[0], -9, -9));
    try compare(&v, result.paths, .{ .min = .{ .x = -13, .y = -13 }, .max = .{ .x = 8, .y = 1 } }, 15, .{});
}

test "visibility restricts a third halo before selecting the winner over coincident ink" {
    var p = try line(.{ .x = -3, .y = 0 }, .{ .x = 3, .y = 0 });
    defer p.deinit();
    var q = try p.transformed(a, .translation(0, -0.75));
    defer q.deinit();
    var h = try line(.{ .x = 2, .y = -4 }, .{ .x = 2, .y = 3 });
    defer h.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var k = try Measure.init(a, h, .{});
    defer k.deinit();
    var l = try Lift.Layout.init(a, &.{ m, m, n, k }, &.{.{ branch(2, 5.0 / 6.0), branch(3, 3.25 / 7.0) }});
    defer l.deinit();
    var z = try l.solve(&.{true}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{ .{}, .{}, .{}, .{} }, 1.5, .{});
    defer r.deinit();
    var v = try Visibility.init(a, &r, &z, .{});
    defer v.deinit();
    const policy: Visibility.Policy = .{ .grants = &.{.{ .from = 2, .to = 1 }} };
    try t.expect(try v.front(.zero, .{}) == null);
    try t.expectEqual(1, (try v.front(.zero, .{ .grants = &.{} })).?.path);
    try t.expectEqual(0, (try v.front(.zero, policy)).?.path);
    var result = try v.solve(a, policy);
    defer result.deinit();
    try t.expect(try inside(result.paths[0], 0, 0));
    try t.expect(!try inside(result.paths[1], 0, 0));
    try t.expect(try inside(result.paths[1], 0, 0.3));
    var native = try Visibility.certify(a, &r, &z, .{}, policy);
    defer native.deinit();
    try compare(&v, native.paths, .{ .min = .{ .x = -3, .y = -1.3 }, .max = .{ .x = 3, .y = 0.55 } }, 9, policy);
    try compare(&v, result.paths, .{ .min = .{ .x = -3, .y = -1.3 }, .max = .{ .x = 3, .y = 0.55 } }, 9, policy);
    try t.expectError(error.InvalidParameter, v.solve(a, .{ .grants = &.{.{ .from = 5, .to = 1 }} }));
}

test "visibility disjoint cyclic orders can be reordered on one geometry" {
    var p = try Path.circle(a, .zero, 4);
    defer p.deinit();
    var q = try p.transformed(a, .translation(5, 0));
    defer q.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    const hits = try @import("../path/crossings.zig").find(a, &.{ p, q }, .{});
    defer a.free(hits);
    try t.expectEqual(2, hits.len);
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{ .{ hits[0].first, hits[0].second }, .{ hits[1].first, hits[1].second } });
    defer l.deinit();
    var z = try l.solve(&.{ true, false }, .{});
    defer z.deinit();
    var reverse = try z.reorder(&.{ false, true }, .{});
    defer reverse.deinit();
    var r = try Ribbon.init(a, &l, &.{ .{}, .{} }, 0.2, .{});
    defer r.deinit();
    for ([_]*const Lift{ &z, &reverse }, 0..) |sol, i| {
        var v = try Visibility.init(a, &r, sol, .{ .tolerance = 0.025, .depth_tolerance = 0.01 });
        defer v.deinit();
        var result = try v.solve(a, .{});
        defer result.deinit();
        var native = try Visibility.certify(a, &r, sol, .{ .tolerance = 0.02 }, .{});
        defer native.deinit();
        for (hits, 0..) |hit, j| {
            const q0 = (try sol.sample(hit.first)).point;
            try t.expect(try inside(native.paths[i ^ j], q0.x, q0.y));
            try t.expect(!try inside(native.paths[1 ^ i ^ j], q0.x, q0.y));
            try t.expectEqual(i ^ j, (try v.front(q0, .{})).?.path);
            try t.expect(try inside(result.paths[i ^ j], q0.x, q0.y));
            try t.expect(!try inside(result.paths[1 ^ i ^ j], q0.x, q0.y));
        }
        try compare(&v, result.paths, .{ .min = .{ .x = -5, .y = -5 }, .max = .{ .x = 10, .y = 5 } }, 11, .{});
    }
}

fn exercise(allocator: std.mem.Allocator, ribbon: *const Ribbon, lift: *const Lift) !void {
    var v = try Visibility.init(allocator, ribbon, lift, .{});
    defer v.deinit();
    var result = try v.solve(allocator, .{});
    defer result.deinit();
}

fn exerciseNative(allocator: std.mem.Allocator, ribbon: *const Ribbon, lift: *const Lift) !void {
    var result = try Visibility.certify(allocator, ribbon, lift, .{ .tolerance = 0.05 }, .{});
    defer result.deinit();
}

test "visibility short butt end does not clip the incoming strip" {
    var p = try line(.zero, .{ .x = 5, .y = 0 });
    defer p.deinit();
    try p.lineTo(.{ .x = 5, .y = 0.125 });
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var l = try Lift.Layout.init(a, &.{m}, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{.{ .width = 2, .join = .bevel, .cap = .butt }}, 0.25, .{});
    defer r.deinit();
    var v = try Visibility.init(a, &r, &z, .{});
    defer v.deinit();
    var result = try v.solve(a, .{});
    defer result.deinit();
    try t.expect(try inside(result.paths[0], 4.75, 0.25));
    try t.expect(!try inside(result.paths[0], 5.25, 0.25));
    try compare(&v, result.paths, .{ .min = .{ .x = 4, .y = -1 }, .max = .{ .x = 6, .y = 1 } }, 11, .{});
    v.options.max_work = 0;
    try t.expectError(error.GeometryWorkLimit, v.solve(a, .{}));
    try t.checkAllAllocationFailures(a, exercise, .{ &r, &z });
    try t.checkAllAllocationFailures(a, exerciseNative, .{ &r, &z });
}

test "visibility opposite endpoint orders switch the winner inside a connected overlap" {
    var p = try line(.{ .x = -2, .y = 0 }, .{ .x = 6, .y = 0 });
    defer p.deinit();
    const quarter = Path.Arc.quarter;
    var q = try Path.arcs.arc(a, .{ .x = 2, .y = -63.0 / 8.0 }, 65.0 / 8.0, 1.5 * quarter, -quarter);
    defer q.deinit();
    const hits = try @import("../path/crossings.zig").find(a, &.{ p, q }, .{});
    defer a.free(hits);
    try t.expectEqual(2, hits.len);
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{ .{ hits[0].first, hits[0].second }, .{ hits[1].first, hits[1].second } });
    defer l.deinit();
    var z = try l.solve(&.{ true, false }, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{ .{ .width = 2 }, .{ .width = 2 } }, 0, .{});
    defer r.deinit();
    var v = try Visibility.init(a, &r, &z, .{});
    defer v.deinit();
    var result = try v.solve(a, .{});
    defer result.deinit();
    // Both centerlines are symmetric about x=2. The true equal-depth
    // segment spans the full common width [-0.75,1] at that x.
    var native = try Visibility.certify(a, &r, &z, .{ .tolerance = 0.00005 }, .{});
    defer native.deinit();
    for ([_]f64{ -0.74, -0.3, 0.25, 0.99 }) |y| {
        for ([_]f64{ 1.9999, 2.0001 }, 0..) |x, winner| {
            try t.expect(try inside(native.paths[winner], x, y));
            try t.expect(!try inside(native.paths[1 - winner], x, y));
            try t.expectEqual(winner, (try v.front(.{ .x = x, .y = y }, .{})).?.path);
            try t.expect(try inside(result.paths[winner], x, y));
            try t.expect(!try inside(result.paths[1 - winner], x, y));
        }
    }
}

test "visibility a parameter seam or path reversal preserves folded cubic coverage" {
    const c = @import("../path/crossings/testing.zig").loop;
    const halves = c.split(0.5);
    var p = try Path.fromCubics(a, &.{c}, false);
    defer p.deinit();
    var q = try Path.fromCubics(a, &.{ halves.left, halves.right }, false);
    defer q.deinit();
    var back = try p.reverse(a);
    defer back.deinit();
    var reference: ?Path = null;
    defer if (reference) |*path| path.deinit();
    for ([_]Path{ p, q, back }, 0..) |path, i| {
        const hits = try @import("../path/crossings.zig").find(a, &.{path}, .{});
        defer a.free(hits);
        try t.expectEqual(1, hits.len);
        var m = try Measure.init(a, path, .{});
        defer m.deinit();
        var l = try Lift.Layout.init(a, &.{m}, &.{.{ hits[0].first, hits[0].second }});
        defer l.deinit();
        var z = try l.solve(&.{i == 2}, .{});
        defer z.deinit();
        var r = try Ribbon.init(a, &l, &.{.{ .width = 0.8, .cap = .round }}, 0.25, .{});
        defer r.deinit();
        var v = try Visibility.init(a, &r, &z, .{ .tolerance = 0.003 });
        defer v.deinit();
        var result = try v.solve(a, .{});
        defer result.deinit();
        const area = @abs(result.paths[0].signedArea());
        var native = try Visibility.certify(a, &r, &z, .{ .tolerance = 0.005 }, .{});
        defer native.deinit();
        try compare(&v, native.paths, .{ .min = .{ .x = -14, .y = -12.5 }, .max = .{ .x = -8, .y = -8 } }, 8, .{});
        if (reference) |ref| {
            try t.expectApproxEqAbs(@abs(ref.signedArea()), area, 1e-7);
            try compare(&v, &.{ref}, .{ .min = .{ .x = -14, .y = -12.5 }, .max = .{ .x = -8, .y = -8 } }, 8, .{});
        } else {
            // At this section the focal value lies inside the stroke.
            // Probe the projections of material on both sides of it.
            const sec = try r.section(&z, 0, 0.515);
            const u = sec.frame.speed / sec.frame.turn;
            try t.expect(@abs(u) < 0.2);
            for ([_]f64{ u - 0.2, u + 0.2 }) |s| {
                const point = (try sec.at(s)).point;
                try t.expect(try inside(result.paths[0], point.x, point.y));
            }
            reference = try result.paths[0].clone(a);
        }
    }
}

test "visibility three independent sheets share one projected vertex" {
    // Equal length tracks. Heights decrease linearly from +1/2 to -1/2
    // between the two visits. At the origin all three are zero.
    const directions = [_]g.Point{ .{ .x = 5, .y = 0 }, .{ .x = 0, .y = 5 }, .{ .x = -3, .y = -4 } };
    var tracks: [3]Measure = undefined;
    var paths: [3]Path = undefined;
    var n: usize = 0;
    defer for (tracks[0..n], paths[0..n]) |*m, *p| {
        m.deinit();
        p.deinit();
    };
    var pairs: [3]Lift.Pair = undefined;
    for (directions, 0..) |d, i| {
        paths[i] = try line(d.scale(-1), d);
        errdefer paths[i].deinit();
        tracks[i] = try Measure.init(a, paths[i], .{});
        n += 1;
        pairs[i] = .{ branch(i, 0.25), branch((i + 1) % 3, 0.75) };
    }
    var layout = try Lift.Layout.init(a, &tracks, &pairs);
    defer layout.deinit();
    const z = Lift{ .layout = &layout, .levels = &.{ 0.5, -0.5, 0.5, -0.5, 0.5, -0.5 }, .stats = .{} };
    var ribbon = try Ribbon.init(a, &layout, &.{ .{}, .{}, .{} }, 0, .{});
    defer ribbon.deinit();
    var result = try Visibility.certify(a, &ribbon, &z, .{ .tolerance = 0.002 }, .{});
    defer result.deinit();
    for (directions, 0..) |d, i| {
        const p = d.scale(-0.05);
        for (result.paths, 0..) |mask, j| try t.expectEqual(i == j, try inside(mask, p.x, p.y));
    }
}

test "visibility exact touch and shared round boundary keep their separate sources" {
    var p = try line(.{ .x = -4, .y = 0 }, .{ .x = -1, .y = 0 });
    defer p.deinit();
    var q = try line(.{ .x = 1, .y = 0 }, .{ .x = 4, .y = 0 });
    defer q.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, m, n }, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    const pen = @import("../style.zig").Pen{ .width = 2, .cap = .round };
    var r = try Ribbon.init(a, &l, &.{ pen, pen, pen }, 0, .{});
    defer r.deinit();
    var v = try Visibility.certify(a, &r, &z, .{ .tolerance = 0.005 }, .{});
    defer v.deinit();
    try t.expectEqual(0, v.paths[0].segments.len);
    for (v.paths[1..], 1..) |mask, i| {
        try t.expectApproxEqAbs(6 + std.math.pi, @abs(mask.signedArea()), 0.03);
        try t.expectEqual(i == 1, try inside(mask, -0.01, 0));
        try t.expectEqual(i == 2, try inside(mask, 0.01, 0));
    }
}
