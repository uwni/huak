const std = @import("std");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const a = std.testing.allocator;
const g = @import("../../../geometry.zig");
const Path = @import("../../../path/Path.zig");
const Measure = @import("../../../path/Measure.zig");
const Lift = @import("../../../path/Lift.zig");
const Ribbon = @import("../../../pen/Ribbon.zig");
const Pen = @import("../../../style.zig").Pen;
const Chart = @import("../../../visibility/native/Chart.zig");
const Cell = @import("../../../visibility/native/Cell.zig");
const Frontier = @import("../../../visibility/native/Frontier.zig");
const Arrangement = @import("../../../visibility/native/Arrangement.zig");
const Boundary = @import("../../../visibility/native/Boundary.zig");

test "visibility preserves the transverse coordinate under homogeneous section changes" {
    const origin = g.Point{ .x = 7, .y = -2 };
    for ([_]g.Point{ .{ .x = 2, .y = -3 }, .{ .x = -1, .y = 8 }, .{ .x = 5, .y = 0 } }) |axis| {
        const plane = Chart.Plane.init(origin, axis, 3, false);
        try expect(plane.direction().eql(axis));
        for ([_]f64{ 0.25, 1, 5 }) |k| {
            const other = Chart.Plane.init(origin, axis.scale(k), 3 * k, true);
            const flipped = Chart.Plane.init(origin, axis.scale(-k), 3 * k, false);
            try expect(plane.sameLine(other));
            try equal(@as(?f64, 1), plane.transition(other));
            try equal(@as(?f64, -1), plane.transition(flipped));
            try expect(plane.transition(Chart.Plane.init(origin, axis.scale(k), k, true)) == null);
            try expect(plane.transition(Chart.Plane.init(origin, axis.scale(k), 3 * k, false)) == null);
        }
    }
}

test "visibility a displacement along the ruling is independent of shear" {
    const B = @import("../../../algebra.zig").Bounds;
    const d = Chart.Vec.point(.{ .x = 3, .y = -4 });
    const m = Chart.View.Motion{
        .det = .point(1),
        .turn = .point(0),
        .rate = .point(0),
        .origin = .point(.zero),
        .ray = d,
        .shear = .{ .value = .{ .low = -1, .high = 2 }, .scale = .{ .value = .point(1), .rate = .point(0) } },
    };
    for ([_]f64{ -2, 0, 0.5, 1 }) |u| {
        const delta = d.scale(B.point(u));
        const f = delta.dot(d.right());
        const range = m.transverseValue(delta, f);
        try expect(range.contains(u));
        if (u == 0) continue;
        try expect(!range.contains(0));
        const expanded = delta.dot(m.transverseGradient());
        try expect(range.low > expanded.low and range.high < expanded.high);
    }
}

test "visibility nested circular boundaries can share a single contact vertex" {
    // The rightmost point of each cap is (0,0). All pairs touch
    // there, with nested rather than alternating boundary exits.
    const radii = [_]f64{ 1, 2, 4 };
    var measures: [radii.len]Measure = undefined;
    var pens: [radii.len]Pen = undefined;
    var paths: [radii.len]Path = undefined;
    var count: usize = 0;
    defer for (paths[0..count], measures[0..count]) |*p, *m| {
        m.deinit();
        p.deinit();
    };
    for (radii, &paths, &measures, &pens) |r, *p, *m, *pen| {
        p.* = Path.init(a);
        errdefer p.deinit();
        try p.moveTo(.{ .x = -2 * r, .y = 0 });
        try p.lineTo(.{ .x = -r, .y = 0 });
        m.* = try Measure.init(a, p.*, .{});
        pen.* = .{ .width = 2 * r, .cap = .round };
        count += 1;
    }
    var l = try Lift.Layout.init(a, &measures, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &pens, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 100000, .max_depth = 30 };
    var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{ .mode = .layers } };
    defer cell.deinit();
    const seeds = try a.alloc(Chart, r.patches.len);
    defer a.free(seeds);
    for (seeds, r.patches, 0..) |*s, patch, i| s.* = .{ .patch = @intCast(i), .t = patch.t };
    const box = g.BBox.fromPoints(.{ .x = -0.125, .y = -0.25 }, .{ .x = 0.125, .y = 0.25 });
    for (0..radii.len) |_| {
        std.mem.rotate(Chart, seeds, 1);
        try cell.build(box, seeds);
        var arr: Arrangement = .{};
        defer arr.deinit(a);
        var out: Boundary = .{};
        defer out.deinit(a);
        try arr.resolve(&cell, box, .{ .tolerance = 1 }, &out);
        try equal(2 * radii.len, arr.exits.items.len);
        try equal(1, out.interior.items.len);
        try equal(g.Point.zero, out.interior.items[0]);
    }
}

test "visibility seam restrictions overlap at a nonrepresentable ruling on either axis" {
    for ([_]bool{ false, true }) |vertical| for ([_]f64{ -1, 1 }) |sign| {
        const n = if (vertical) g.Point{ .x = 1, .y = 3 } else g.Point{ .x = 3, .y = 1 };
        const plane = Chart.Plane{ .normal = n.scale(sign), .scale = sign, .origin = .zero };
        const box = g.BBox.fromPoints(.{ .x = -1, .y = -1 }, if (vertical) .{ .x = -1, .y = 1 } else .{ .x = 1, .y = -1 });
        const halves = plane.split(Chart.box(box));
        const low = if (sign > 0) halves.negative else halves.positive;
        const high = if (sign > 0) halves.positive else halves.negative;
        const left = if (vertical) low.y else low.x;
        const right = if (vertical) high.y else high.x;
        try expect(left.low == -1 and right.high == 1);
        try expect(left.high < 1 and right.low > 0);
        try expect(@as(f128, left.high) * 3 >= 1 and @as(f128, right.low) * 3 <= 1);
    };
}

test "visibility traces a common ruling and both sides of a radial seam in either order" {
    const Trace = @import("../../../visibility/native/Trace.zig");
    var path = Path.init(a);
    defer path.deinit();
    try path.moveTo(.zero);
    try path.lineTo(.{ .x = 4, .y = 0 });
    var m = try Measure.init(a, path, .{});
    defer m.deinit();
    var l = try Lift.Layout.init(a, &.{m}, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{.{ .width = 2, .cap = .round }}, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 100000, .max_depth = 30 };
    var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
    defer cell.deinit();
    var arr = Arrangement{};
    defer arr.deinit(a);
    const seeds = try a.alloc(Chart, r.patches.len);
    defer a.free(seeds);
    for (r.patches, seeds, 0..) |p, *seed, i| seed.* = .{ .patch = @intCast(i), .t = p.t };
    for (0..2) |_| {
        std.mem.reverse(Chart, seeds);
        for ([_]f64{ -1, 1 }) |y| for ([_]f64{ 3.875, 4 }) |left| {
            const box = g.BBox{ .min = .{ .x = left, .y = y - 0.125 }, .max = .{ .x = 4.125, .y = y + 0.125 } };
            try cell.build(box, seeds);
            const id = for (cell.cuts.items, 0..) |cut, i| {
                if (cut.support == .lateral and cut.divided(&cell)) break i;
            } else return error.MissingSeam;
            arr.exits.clearRetainingCapacity();
            arr.frontier.begin();
            try Trace.collect(&cell, id, box, 1e-8, &arr.exits, &arr.frontier);
            try equal(2, arr.exits.items.len);
            for (arr.exits.items) |e| {
                const x: f128 = Boundary.Exit.fixedCoordinate(box, e.side);
                const expected = y * if (x <= 4) @as(f128, 1) else @sqrt(1 - (x - 4) * (x - 4));
                try expect(e.root.low <= expected and expected <= e.root.high);
                if (x == 4) try expect(e.witness == null);
            }
        };
    }
}

test "visibility continues a folded sheet across a split and emits its evolute in either orientation" {
    const c = g.Cubic{ .p0 = .zero, .p1 = .{ .x = 1, .y = 0 }, .p2 = .{ .x = 2, .y = 1 }, .p3 = .{ .x = 3, .y = 3 } };
    for ([_]bool{ false, true }) |reverse| {
        var path = try Path.fromCubics(a, &.{if (reverse) c.reversed() else c}, false);
        defer path.deinit();
        var m = try Measure.init(a, path, .{});
        defer m.deinit();
        var l = try Lift.Layout.init(a, &.{m}, &.{});
        defer l.deinit();
        var z = try l.solve(&.{}, .{});
        defer z.deinit();
        var r = try Ribbon.init(a, &l, &.{.{ .width = 32, .cap = .butt }}, 0, .{});
        defer r.deinit();
        var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 100000, .max_depth = 30 };
        var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
        defer cell.deinit();
        for ([_]f64{ 0.4375, 0.5625 }) |t| {
            const x = -12 * t * t * t;
            const y = 1.5 + 9 * t * t;
            const box = g.BBox{ .min = .{ .x = x - 0.016, .y = y - 0.006 }, .max = .{ .x = x + 0.016, .y = y + 0.006 } };
            try cell.build(box, &.{.{ .patch = 0, .t = r.patches[0].t }});
            const parent = cell.views.items[0];
            try expect(parent.domain == .fold);
            try expect(parent.domain.fold.t.high - parent.domain.fold.t.low < parent.chart.t.high - parent.chart.t.low);
            var arr = Arrangement{};
            defer arr.deinit(a);
            var out = Boundary{};
            defer out.deinit(a);
            var seam = Frontier.Seam{};
            defer arr.frontier.release(&seam);
            const prior = ctx.stats.reused_exits;
            for ([_]u2{ 2, 0 }) |side| {
                var part = box;
                if (side == 2) part.max.y = y else part.min.y = y;
                arr.frontier.sides[side] = &seam;
                try cell.build(part, &.{parent.child(Chart.box(part))});
                try arr.resolve(&cell, part, .{ .tolerance = 1e-7 }, &out);
                const e = arr.exits.items[side / 2];
                const hit = arr.frontier.solution(e) orelse return error.LostStationaryTime;
                try expect(hit.coordinate.contains(x) and hit.over.contains(if (reverse) 1 - t else t));
                arr.frontier.sides[side] = null;
            }
            try equal(prior + 1, ctx.stats.reused_exits);
            try equal(1, out.linked);
            try expect(seam.empty() and out.interior.items.len != 0);
            for (out.interior.items) |p| {
                const s = @sqrt((p.y - 1.5) / 9);
                try std.testing.expectApproxEqAbs(-12 * s * s * s, p.x, 1e-10);
            }
        }
        try equal(0, ctx.stats.initial_charts);
        try expect(ctx.stats.joint_steps > 0);
        try equal(ctx.stats.fold_exits, ctx.stats.joint_fold_exits);
    }
}

test "visibility nested disjoint depth graphs retain only adjacent winners across sector words" {
    const n = 9;
    var p = Path.init(a);
    defer p.deinit();
    try p.moveTo(.{ .x = -4, .y = 0 });
    try p.lineTo(.{ .x = 4, .y = 0 });
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    const measures: [n]Measure = @splat(m);
    var pairs: [n]Lift.Pair = undefined;
    var levels: [2 * n]f64 = undefined;
    var centers: [n]f64 = undefined;
    // h_i(x) = 2 c_i x - c_i². All pairwise midpoints are
    // distinct, but only nearest-neighbor ties appear on top.
    for (&centers, 0..) |*c, i| {
        c.* = @as(f64, @floatFromInt(@as(u32, 1) << @intCast(i))) / 1024;
        const id: u32 = @intCast(i);
        pairs[i] = .{ .{ .path = id, .contour = 0, .time = 0.25 }, .{ .path = id, .contour = 0, .time = 0.75 } };
        levels[2 * i] = -4 * c.* - c.* * c.*;
        levels[2 * i + 1] = 4 * c.* - c.* * c.*;
    }
    var l = try Lift.Layout.init(a, &measures, &pairs);
    defer l.deinit();
    const z = Lift{ .layout = &l, .levels = &levels, .stats = .{} };
    const pens: [n]Pen = @splat(.{ .width = 2, .cap = .butt });
    var r = try Ribbon.init(a, &l, &pens, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 500000, .max_depth = 30 };
    var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
    defer cell.deinit();
    const box = g.BBox{ .min = .{ .x = -0.125, .y = -0.125 }, .max = .{ .x = 0.375, .y = 0.125 } };
    var seeds: [n]Chart = undefined;
    for (&seeds, 0..) |*s, i| s.* = .{ .patch = @intCast(i), .t = r.patches[i].t };
    for (0..2) |_| {
        std.mem.reverse(Chart, &seeds);
        try cell.build(box, &seeds);
        var arr = Arrangement{};
        defer arr.deinit(a);
        var out = Boundary{};
        defer out.deinit(a);
        try arr.resolve(&cell, box, .{ .tolerance = 1e-7 }, &out);
        try expect(arr.exits.items.len > 64);
        try equal(2 * (n - 1), out.edges.items.len);
        var seen: usize = 0;
        for (arr.exits.items) |e| {
            if (e.side != 0 or e.ports.empty()) continue;
            try expect(e.root.contains((centers[seen] + centers[seen + 1]) * 0.5));
            try equal(seen, out.edges.items[e.ports.outgoing].path);
            try equal(seen + 1, out.edges.items[e.ports.incoming].path);
            seen += 1;
        }
        try equal(n - 1, seen);
        try equal(ctx.stats.depth_exits, ctx.stats.joint_exits);
        try expect(ctx.stats.joint_steps > 0);
    }
}
