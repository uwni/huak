const std = @import("std");
const expect = std.testing.expect;
const a = std.testing.allocator;
const g = @import("../../../geometry.zig");
const Path = @import("../../../path/Path.zig");
const Measure = @import("../../../path/Measure.zig");
const Lift = @import("../../../path/Lift.zig");
const Ribbon = @import("../../../pen/Ribbon.zig");
const Pen = @import("../../../style.zig").Pen;
const Visibility = @import("../../../Visibility.zig");
const Chart = @import("../../../visibility/native/Chart.zig");
const Cell = @import("../../../visibility/native/Cell.zig");
const Frontier = @import("../../../visibility/native/Frontier.zig");
const Arrangement = @import("../../../visibility/native/Arrangement.zig");
const Boundary = @import("../../../visibility/native/Boundary.zig");

const box = g.BBox{ .min = .{ .x = -0.25, .y = -0.125 }, .max = .{ .x = 0.25, .y = 0.125 } };

fn horizontal(y: f64) !Path {
    var p = Path.init(a);
    errdefer p.deinit();
    try p.moveTo(.{ .x = -4, .y = y });
    try p.lineTo(.{ .x = 4, .y = y });
    return p;
}

test "visibility inherited sheet reuses a seam root only on its own material branch" {
    var p = try horizontal(-1);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var l = try Lift.Layout.init(a, &.{m}, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{.{ .cap = .butt, .width = 2 }}, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 5000, .max_depth = 30 };
    var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
    defer cell.deinit();
    const seed = Chart{ .patch = 0, .t = r.patches[0].t };
    try cell.build(box, &.{seed});
    const parent = cell.views.items[0];
    var left = box;
    left.max.x = 0;
    var right = box;
    right.min.x = 0;
    const before = ctx.stats.initial_charts;
    var arr: Arrangement = .{};
    defer arr.deinit(a);
    var out: Boundary = .{};
    defer out.deinit(a);
    var seam = Frontier.Seam{};
    defer arr.frontier.release(&seam);
    arr.frontier.sides[1] = &seam;
    try cell.build(left, &.{parent.child(Chart.box(left))});
    try arr.resolve(&cell, left, .{}, &out);
    arr.frontier.sides[1] = null;
    arr.frontier.sides[3] = &seam;
    try std.testing.expectEqual(before, ctx.stats.initial_charts);
    try expect(!seam.empty());
    // Independently proved sheets cannot supply signs to their neighbors.
    try cell.build(right, &.{seed});
    try expect(cell.views.items[0].chart.sheet != parent.chart.sheet);
    const j = (try cell.joint(0, .zero)).?;
    try expect(try arr.frontier.lookup(&ctx, &j, 3, .{ .low = -0.125, .high = 0.125 }, 1e-6) == null);
    const before_right = ctx.stats.initial_charts;
    try cell.build(right, &.{parent.child(Chart.box(right))});
    try arr.resolve(&cell, right, .{}, &out);
    try std.testing.expectEqual(1, ctx.stats.reused_exits);
    try std.testing.expectEqual(2, ctx.stats.transported);
    try std.testing.expectEqual(before_right, ctx.stats.initial_charts);
    const hit = arr.frontier.solution(arr.exits.items[1]).?;
    try expect(hit.coordinate.contains(0) and hit.over.contains(0.5));
    try expect(seam.empty());
    try std.testing.expectEqual(1, out.linked);
    try std.testing.expectEqual(1, ctx.stats.joins);
}

test "visibility merge compares only surviving local winners after selective clearance" {
    const n = 64;
    var p = try horizontal(0);
    defer p.deinit();
    var h = try horizontal(1.5);
    defer h.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var hm = try Measure.init(a, h, .{});
    defer hm.deinit();
    var measures: [n + 1]Measure = @splat(m);
    measures[n] = hm;
    var l = try Lift.Layout.init(a, &measures, &.{.{ .{ .path = n, .contour = 0, .time = 0.5 }, .{ .path = 0, .contour = 0, .time = 0.5 } }});
    defer l.deinit();
    const z = Lift{ .layout = &l, .levels = &.{ 2, 0 }, .stats = .{} };
    const pens: [n + 1]Pen = @splat(.{ .width = 2, .cap = .butt });
    var r = try Ribbon.init(a, &l, &pens, 1, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 100000, .max_depth = 30 };
    var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{ .grants = &.{.{ .from = n, .to = n - 1 }} } };
    defer cell.deinit();
    var seeds: [n + 1]Chart = undefined;
    for (&seeds, 0..) |*seed, i| seed.* = .{ .patch = @intCast(i), .t = r.patches[i].t };
    for (0..2) |pass| {
        if (pass == 1) std.mem.reverse(Chart, &seeds);
        try cell.build(box, &seeds);
        try std.testing.expectEqual(n, cell.inks);
        // One clearance and n-2 comparisons. The erased top layer
        // cannot suppress the next winner even if it comes first.
        try std.testing.expectEqual(n - 1, cell.rules.items.len);
        try cell.label();
        for (0..n) |i| try expect((cell.coverage(@intCast(i)) != 0) == (i == n - 2));
    }
    cell.policy.mode = .layers;
    try cell.build(box, &seeds);
    try cell.label();
    try std.testing.expectEqual(1, cell.rules.items.len);
    for (0..n) |i| try expect((cell.coverage(@intCast(i)) != 0) == (i != n - 1));
}

test "visibility merges a coarse side with two finer sides and shared layer boundaries" {
    // Two paths share y=0. The other upper edge is y=3x/4+1/8.
    // They are disjoint on the box, with different owners and different
    // levels of subdivision on the two sides of x=0.
    var p = try horizontal(-1);
    defer p.deinit();
    var q = Path.init(a);
    defer q.deinit();
    try q.moveTo(.{ .x = -4, .y = -4.125 });
    try q.lineTo(.{ .x = 4, .y = 1.875 });
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var layout = try Lift.Layout.init(a, &.{ m, n, m }, &.{});
    defer layout.deinit();
    var z = try layout.solve(&.{}, .{});
    defer z.deinit();
    const pens: [3]Pen = @splat(.{ .cap = .butt, .width = 2 });
    var r = try Ribbon.init(a, &layout, &pens, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 5000, .max_depth = 30 };
    var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{ .mode = .layers } };
    defer cell.deinit();
    var arr: Arrangement = .{};
    defer arr.deinit(a);
    var out: Boundary = .{};
    defer out.deinit(a);
    var seam = Frontier.Seam{};
    defer arr.frontier.release(&seam);
    const whole = g.BBox{ .min = .{ .x = -0.03125, .y = -0.0625 }, .max = .{ .x = 0.03125, .y = 0.1875 } };
    var seeds: [3]Chart = undefined;
    for (&seeds, r.patches, 0..) |*s, patch, i| s.* = .{ .patch = @intCast(i), .t = patch.t };
    try cell.build(whole, &seeds);
    const parent = cell.views.items[0..3].*;
    var left = whole;
    left.max.x = 0;
    var bottom = whole;
    bottom.min.x = 0;
    var top = bottom;
    bottom.max.y = 0.0625;
    top.min.y = bottom.max.y;
    for ([_]g.BBox{ left, bottom, top }, 0..) |b, i| {
        arr.frontier.sides[1] = if (i == 0) &seam else null;
        arr.frontier.sides[3] = if (i == 0) null else &seam;
        for (&seeds, &parent) |*s, *v| s.* = v.child(Chart.box(b));
        if (i != 0) std.mem.reverse(Chart, &seeds);
        try cell.build(b, &seeds);
        try arr.resolve(&cell, b, .{}, &out);
        try std.testing.expectEqual(i == 2, seam.empty());
    }
    try std.testing.expectEqual(2, ctx.stats.joins);
    try std.testing.expectEqual(2, ctx.stats.native_joins);
    try std.testing.expectEqual(3, out.linked);
    try std.testing.expectEqual(6, out.edges.items.len);
}

test "visibility clipping is inherited only at real stops for either sign of the Jacobian" {
    var p = try Path.circle(a, .zero, 2);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var l = try Lift.Layout.init(a, &.{m}, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{.{ .width = 8 }}, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 50000, .max_depth = 30 };
    var views: std.ArrayList(Chart.View) = .empty;
    defer views.deinit(a);
    const seed = Chart{ .patch = 0, .t = .{ .low = 0, .high = 0.0625 } };
    for ([_]f64{ 1, -1 }) |sign| {
        const b = g.BBox{ .min = .{ .x = sign - 0.01, .y = -0.05 }, .max = .{ .x = sign + 0.01, .y = 0.05 } };
        views.clearRetainingCapacity();
        try seed.collect(&ctx, a, &views, Chart.box(b));
        try std.testing.expectEqual(1, views.items.len);
        const v = views.items[0];
        try expect(v.gates()[0] != null and v.gates()[1] == null);
        try std.testing.expectEqual(sign < 0, v.motion().?.det.high < 0);
        for (0..65) |i| {
            const y = (@as(f64, @floatFromInt(i)) - 32) / 1024;
            const xy = Chart.Vec.point(.{ .x = sign, .y = y });
            // Opposite half-planes choose a true normal or the flat
            // endpoint extension. The negative sheet reverses them.
            const angle = @max(0, std.math.atan2(sign * y, @as(f64, 1)));
            const expected = 2 - sign * (if (angle == 0) @as(f64, 1) else @sqrt(1 + y * y));
            const sub = v.child(xy);
            try expect(sub.t.contains(angle / Path.Arc.quarter));
            const bound = try v.sample(&ctx, xy, false, .bound);
            try expect(bound.lateral.value.contains(expected));
            const diff = try v.sample(&ctx, xy, false, .differential);
            try expect(diff.lateral.value.contains(expected));
            views.clearRetainingCapacity();
            try sub.collect(&ctx, a, &views, xy);
            if (sign * y < 0) {
                try std.testing.expectEqual(0, views.items.len);
            } else {
                try std.testing.expectEqual(1, views.items.len);
                try std.testing.expectEqual(v.chart.sheet, views.items[0].chart.sheet);
                try std.testing.expectEqual(y == 0, views.items[0].chart.clipped());
                try expect(views.items[0].gates()[1] == null);
            }
        }
    }
}

test "visibility coincident opposite traversals preserve literal orientation in any candidate order" {
    var p = try horizontal(-1);
    defer p.deinit();
    var q = try p.reverse(a);
    defer q.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n, m }, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    const pens: [3]Pen = @splat(.{ .cap = .butt, .width = 2 });
    var r = try Ribbon.init(a, &l, &pens, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 50000, .max_depth = 30 };
    var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
    defer cell.deinit();
    var seeds: [3]Chart = undefined;
    for (&seeds, r.patches, 0..) |*s, patch, i| s.* = .{ .patch = @intCast(i), .t = patch.t };
    try cell.build(box, &seeds);
    for (&seeds, cell.views.items) |*s, *v| s.* = v.child(Chart.box(box));
    for ([_][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } }) |order| {
        inline for (.{ .layers, .front }) |mode| {
            cell.policy.mode = mode;
            try cell.build(box, &.{ seeds[order[0]], seeds[order[1]], seeds[order[2]] });
            try std.testing.expectEqual(1, cell.cuts.items.len);
            const j = (try cell.joint(0, .zero)).?;
            try std.testing.expectEqual(seeds[0].sheet, j.over.chart.sheet);
            for ([_]f64{ -0.03125, 0.03125 }) |y| {
                const value = (try cell.fieldAt(0, .point(.{ .x = 0, .y = y }), .differential)).value;
                try expect(!value.contains(0));
                cell.cuts.items[0].positive = if (value.low > 0) std.math.maxInt(u64) else 0;
                try cell.label();
                for (0..3) |i| try std.testing.expectEqual(y < 0 and (mode == .layers or i == 2), cell.coverage(@intCast(i)) != 0);
            }
        }
    }
}

test "visibility merge retains comparisons after exhausting the local truth table" {
    const n = 10;
    var p = try horizontal(0);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    const measures: [n]Measure = @splat(m);
    var pairs: [n]Lift.Pair = undefined;
    var levels: [2 * n]f64 = undefined;
    // At x, heights are 2*c*x-c². The nearest c wins, so every
    // candidate owns one interval and all pairwise ties lie in the box.
    for (0..n) |i| {
        const path: u32 = @intCast(i);
        pairs[i] = .{ .{ .path = path, .contour = 0, .time = 0.25 }, .{ .path = path, .contour = 0, .time = 0.75 } };
        const c = (@as(f64, @floatFromInt(i)) - 4.5) / 32;
        levels[2 * i] = -4 * c - c * c;
        levels[2 * i + 1] = 4 * c - c * c;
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
    var seeds: [n]Chart = undefined;
    for (&seeds, 0..) |*seed, i| seed.* = .{ .patch = @intCast(i), .t = r.patches[i].t };
    for (0..2) |pass| {
        if (pass == 1) std.mem.reverse(Chart, &seeds);
        try cell.build(box, &seeds);
        try expect(cell.cuts.items.len > 6);
        for (0..n) |winner| {
            const x = (@as(f64, @floatFromInt(winner)) - 4.375) / 32;
            for (cell.cuts.items, 0..) |*cut, id| {
                const sign = (try cell.fieldAt(id, .point(.{ .x = x, .y = 0 }), .differential)).value;
                try expect(!sign.contains(0));
                cut.positive = if (sign.low > 0) std.math.maxInt(u64) else 0;
            }
            try cell.label();
            for (0..n) |i| try expect((cell.coverage(@intCast(i)) != 0) == (winner == i));
        }
    }
}

test "visibility native offset graph bounds circular chords at both output resolutions" {
    var p = try Path.circle(a, .zero, 4);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var l = try Lift.Layout.init(a, &.{m}, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{.{ .width = 2 }}, 0, .{});
    defer r.deinit();
    for ([_]f64{ 0.01, 0.0002 }) |tol| {
        var result = try Visibility.certify(a, &r, &z, .{ .tolerance = tol }, .{});
        defer result.deinit();
        try expect(result.stats.reused_exits > 0 and result.stats.native_arcs > 0 and result.stats.arc_splits > 0);
        var it = result.paths[0].segments.iterator();
        var first: g.Point = undefined;
        var prev: g.Point = undefined;
        var radius: f64 = undefined;
        var count: usize = 0;
        while (it.next()) |s| {
            const q = switch (s) {
                .move => |point| {
                    first = point;
                    prev = point;
                    radius = if (point.norm() < 4) 3 else 5;
                    count += 1;
                    continue;
                },
                .line => |point| point,
                .close => first,
                else => return error.UnexpectedSegment,
            };
            const diff = q.sub(prev);
            const t = std.math.clamp(-prev.dot(diff) / diff.dot(diff), 0, 1);
            try expect(@abs(q.norm() - radius) <= tol);
            try expect(@abs(prev.lerp(q, t).norm() - radius) <= tol);
            prev = q;
        }
        try std.testing.expectEqual(2, count);
    }
    try std.testing.expectError(error.GeometryWorkLimit, Visibility.certify(a, &r, &z, .{ .max_vertices = 4 }, .{}));
}
