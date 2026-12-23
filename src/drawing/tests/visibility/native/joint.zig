const std = @import("std");
const expect = std.testing.expect;
const a = std.testing.allocator;
const g = @import("../../../geometry.zig");
const B = @import("../../../algebra.zig").Bounds;
const Path = @import("../../../path/Path.zig");
const Measure = @import("../../../path/Measure.zig");
const Lift = @import("../../../path/Lift.zig");
const Ribbon = @import("../../../pen/Ribbon.zig");
const Chart = @import("../../../visibility/native/Chart.zig");
const Joint = @import("../../../visibility/native/Joint.zig");
const Cell = @import("../../../visibility/native/Cell.zig");
const Arrangement = @import("../../../visibility/native/Arrangement.zig");
const Boundary = @import("../../../visibility/native/Boundary.zig");

fn line(x: f64, y: f64, dy: f64) !Path {
    var p = Path.init(a);
    errdefer p.deinit();
    try p.moveTo(.{ .x = -x, .y = y - dy });
    try p.lineTo(.{ .x = x, .y = y + dy });
    return p;
}

fn branch(path: u32, time: f64) Lift.Branch {
    return .{ .path = path, .contour = 0, .time = time };
}

fn pair(cell: *Cell, box: g.BBox) !?Joint {
    const patches = cell.ctx.ribbon.patches;
    try cell.build(box, &.{ .{ .patch = 0, .t = patches[0].t }, .{ .patch = 1, .t = patches[1].t } });
    for (cell.cuts.items, 0..) |cut, i| {
        if (cut.support == .depth) return cell.joint(i, box.min.lerp(box.max, 0.5));
    }
    return null;
}

/// A complete edge additionally requires a strictly interior bracket.
/// The caller certifies existence and uniqueness independently.
fn isolate(joint: *const Joint, c: *Chart.Context, axis: usize, fixed: f64, domain: B, tolerance: f64) !?Joint.Solution {
    return joint.enclose(c, .{ .axis = axis, .fixed = fixed }, domain, domain, tolerance);
}

test "visibility joint projection retains both clocks for parallel, reversed and oblique rulings" {
    var p = try line(4, 0, 0);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    const box = g.BBox{ .min = .{ .x = -0.25, .y = -0.25 }, .max = .{ .x = 0.25, .y = 0.25 } };
    const domain = B{ .low = box.min.x, .high = box.max.x };
    for ([_]f64{ 0, 0x1p-28, 3 }) |dy| {
        for ([_]f64{ -1, 1 }) |sign| {
            var q = try line(4 * sign, 0, dy * sign);
            defer q.deinit();
            var n = try Measure.init(a, q, .{});
            defer n.deinit();
            var l = try Lift.Layout.init(a, &.{ m, n }, &.{
                .{ branch(0, 0.25), branch(1, 0.25) }, .{ branch(0, 0.75), branch(1, 0.75) },
            });
            defer l.deinit();
            const z = Lift{ .layout = &l, .levels = &.{ -0.5, sign * 0.5, 0.5, -sign * 0.5 }, .stats = .{} };
            var r = try Ribbon.init(a, &l, &.{ .{ .width = 4, .cap = .butt }, .{ .width = 4, .cap = .butt } }, 0, .{});
            defer r.deinit();
            var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 50000, .max_depth = 30 };
            var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
            defer cell.deinit();
            const joint = (try pair(&cell, box)) orelse return error.MissingPair;
            const before = ctx.stats.initial_charts;
            const k = dy / 4;
            for ([_]f64{ box.min.y, 0, box.max.y }) |y| {
                // Orthogonal distances along the axes of the two lines
                // give opposite affine heights at exactly this point.
                const x = -k * y / (2 + k * k);
                const t = [_]f64{ 0.5 + x / 8, 0.5 + sign * (x + k * y) / (8 * (1 + k * k)) };
                const hit = (try isolate(&joint, &ctx, 0, y, domain, 1e-10)) orelse return error.NoSolution;
                try expect(hit.coordinate.contains(x) and hit.coordinate.high - hit.coordinate.low <= 1e-10);
                try expect(hit.over.contains(t[joint.over.chart.patch]));
                try expect(hit.under.?.contains(t[joint.condition.depth.under.chart.patch]));
                try expect(hit.over.high - hit.over.low < 1e-10 and hit.under.?.high - hit.under.?.low < 1e-10);
            }
            var arr: Arrangement = .{};
            defer arr.deinit(a);
            var boundary: Boundary = .{};
            defer boundary.deinit(a);
            try arr.resolve(&cell, box, .{ .tolerance = 0.001 }, &boundary);
            try std.testing.expectEqual(2, ctx.stats.joint_exits);
            try std.testing.expectEqual(before, ctx.stats.initial_charts);
            ctx.remaining = 0;
            try std.testing.expectError(error.GeometryWorkLimit, isolate(&joint, &ctx, 0, 0, domain, 1e-10));
        }
    }
}

test "visibility ink equality swaps both clocks across a split and rejects a clearance law" {
    var p = try line(4, 0, 0);
    defer p.deinit();
    var q = Path.init(a);
    defer q.deinit();
    try q.moveTo(.{ .x = -2, .y = -3 });
    try q.lineTo(.{ .x = 6, .y = 3 });
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{
        .{ branch(0, 0.25), branch(1, 0.25) }, .{ branch(0, 0.75), branch(1, 0.75) },
    });
    defer l.deinit();
    const z = Lift{ .layout = &l, .levels = &.{ -0.5, 0, 0.5, 0 }, .stats = .{} };
    var r = try Ribbon.init(a, &l, &.{ .{ .width = 2, .cap = .butt }, .{ .width = 4, .cap = .butt } }, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 5000, .max_depth = 30 };
    var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
    defer cell.deinit();
    var arr: Arrangement = .{};
    defer arr.deinit(a);
    var out: Boundary = .{};
    defer out.deinit(a);
    var seam = @import("../../../visibility/native/Frontier.zig").Seam{};
    defer arr.frontier.release(&seam);
    const box = g.BBox{ .min = .{ .x = -0.125, .y = -0.125 }, .max = .{ .x = 0.125, .y = 0.125 } };
    _ = (try pair(&cell, box)) orelse return error.MissingPair;
    const parent = cell.views.items[0..2].*;
    const before = ctx.stats.initial_charts;
    var lower = box;
    lower.max.y = 0;
    var upper = box;
    upper.min.y = 0;
    arr.frontier.sides[2] = &seam;
    try cell.build(lower, &.{ parent[0].child(Chart.box(lower)), parent[1].child(Chart.box(lower)) });
    try arr.resolve(&cell, lower, .{}, &out);
    arr.frontier.sides[2] = null;
    arr.frontier.sides[0] = &seam;
    try cell.build(upper, &.{ parent[1].child(Chart.box(upper)), parent[0].child(Chart.box(upper)) });
    const j = (try cell.joint(0, .zero)).?;
    var directed = j;
    directed.condition.depth.law.band = .positive_halo;
    try expect(try arr.frontier.lookup(&ctx, &directed, 0, .{ .low = box.min.x, .high = box.max.x }, 1e-6) == null);
    try arr.resolve(&cell, upper, .{}, &out);
    try std.testing.expectEqual(1, ctx.stats.reused_exits);
    try std.testing.expectEqual(1, ctx.stats.native_joins);
    try std.testing.expectEqual(2, out.linked);
    try std.testing.expectEqual(before, ctx.stats.initial_charts);
    // At (0,0) the two orthogonal projections are at 1/2 and 34/100.
    const hit = arr.frontier.solution(arr.exits.items[0]).?;
    try expect(hit.over.contains(0.5) and hit.under.?.contains(0.34));
}

test "visibility joint clearance respects signed bands, saturation and patch grants" {
    var p = try line(4, 0, 0);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    for ([_]f64{ -1, 1 }) |sign| {
        var q = try line(-4, sign * 1.75, 0);
        defer q.deinit();
        var n = try Measure.init(a, q, .{});
        defer n.deinit();
        var l = try Lift.Layout.init(a, &.{ m, n }, &.{.{ branch(0, 0.5), branch(1, 0.5) }});
        defer l.deinit();
        var r = try Ribbon.init(a, &l, &.{ .{ .width = 2, .cap = .butt }, .{ .width = 2, .cap = .butt } }, 1, .{});
        defer r.deinit();
        for ([_]f64{ 0.75, 1, 1.25 }) |level| {
            const z = Lift{ .layout = &l, .levels = &.{ level, 0 }, .stats = .{} };
            var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 50000, .max_depth = 30 };
            var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{ .mode = .layers, .grants = &.{.{ .from = 0, .to = 1, .from_patch = 0, .to_patch = 1 }} } };
            defer cell.deinit();
            const y = sign * 2 * @min(1, level);
            const box = g.BBox{ .min = .{ .x = -0.25, .y = y - 0.125 }, .max = .{ .x = 0.25, .y = y + 0.125 } };
            const joint = (try pair(&cell, box)) orelse return error.MissingPair;
            const hit = (try isolate(&joint, &ctx, 1, 0, .{ .low = box.min.y, .high = box.max.y }, 1e-10)) orelse return error.NoSolution;
            try expect(hit.coordinate.contains(y));
            try expect(hit.over.contains(0.5) and hit.under.?.contains(0.5));
            cell.policy.grants = &.{.{ .from = 0, .to = 1, .to_patch = 0 }};
            try expect(try pair(&cell, box) == null);
            try expect(cell.rules.items.len == 0);
        }
    }
}

test "visibility clamped material times bound the halo equation beyond either end" {
    var q = try line(1, 0, 0);
    defer q.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    for ([_]f64{ 1, -1 }) |sign| {
        var p = try line(3 * sign, 0, 4 * sign);
        defer p.deinit();
        var m = try Measure.init(a, p, .{});
        defer m.deinit();
        var l = try Lift.Layout.init(a, &.{ m, n }, &.{
            .{ branch(0, 0.25), branch(1, 0.25) }, .{ branch(0, 0.75), branch(1, 0.75) },
        });
        defer l.deinit();
        var r = try Ribbon.init(a, &l, &.{ .{ .width = 0.5, .cap = .butt }, .{ .width = 0.5, .cap = .butt } }, 1.75, .{});
        defer r.deinit();
        for ([_]f64{ 0.25, 1, 4 }) |rate| {
            // At (3.5,5.5) the displacement from (3,4) is 1.5
            // tangentially and 0.5 normally. Both clocks have reached
            // their end stops. Reversal changes the signed band.
            const z = Lift{ .layout = &l, .levels = &.{
                0.25 + rate * (0.5 + sign * 0.25), 0, 0.25 + rate * (0.5 - sign * 0.25), 0,
            }, .stats = .{} };
            var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 50000, .max_depth = 30 };
            const box = g.BBox{ .min = .{ .x = -6, .y = -7 }, .max = .{ .x = 6, .y = 7 } };
            var views: [2]Chart.View = undefined;
            for (&views, 0..) |*v, i| {
                const chart = Chart{ .patch = @intCast(i), .t = r.patches[i].t, .stops = .{ true, true } };
                v.* = try chart.fields(&ctx, Chart.box(box), .anchored);
            }
            const law = Joint.Depth{ .band = if (sign > 0) .positive_halo else .negative_halo, .outer = 2 };
            const joint = try Joint.init(&ctx, &views[0], .{ .depth = .{ .law = law, .under = &views[1] } }, .zero) orelse return error.MissingPair;
            const hit = try isolate(&joint, &ctx, 1, 3.5, .{ .low = -7, .high = 7 }, 1e-9) orelse return error.NoSolution;
            try expect(hit.coordinate.contains(5.5) and hit.coordinate.high - hit.coordinate.low <= 1e-9);
            try expect(hit.over.contains(if (sign > 0) 1 else 0) and hit.under.?.contains(1));
        }
    }
}

test "visibility joint negative Jacobian preserves the curved source behind the evolute" {
    var p = try Path.circle(a, .zero, 2);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var l = try Lift.Layout.init(a, &.{m}, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{.{ .width = 6 }}, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 50000, .max_depth = 30 };
    var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
    defer cell.deinit();
    // Radius 2, inward offset 3. The projected circle has radius 1
    // on the opposite side of the origin with negative determinant.
    const box = g.BBox{ .min = .{ .x = -0.61, .y = -0.81 }, .max = .{ .x = -0.59, .y = -0.79 } };
    try cell.build(box, &.{.{ .patch = 0, .t = .{ .low = 0.55, .high = 0.63 } }});
    try std.testing.expectEqual(1, cell.cuts.items.len);
    const joint = (try cell.joint(0, box.min.lerp(box.max, 0.5))) orelse return error.MissingPair;
    try expect(joint.over.domain.regular.det.high < 0);
    const hit = (try isolate(&joint, &ctx, 0, -0.8, .{ .low = box.min.x, .high = box.max.x }, 1e-9)) orelse return error.NoSolution;
    try expect(hit.coordinate.contains(-0.6));
    try expect(hit.over.contains(std.math.atan2(@as(f64, 0.8), 0.6) / Path.Arc.quarter));
    try expect(hit.under == null);
}

test "visibility joint equality of curved periodic tracks keeps both local times" {
    var p = try Path.circle(a, .{ .x = -2, .y = -2 }, 3);
    defer p.deinit();
    var q = try Path.circle(a, .{ .x = 2, .y = -2 }, 3);
    defer q.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{
        .{ branch(0, 0.25), branch(1, 1.25) }, .{ branch(0, 0.75), branch(1, 1.75) },
    });
    defer l.deinit();
    const z = Lift{ .layout = &l, .levels = &.{ -0.5, -0.5, 0.5, 0.5 }, .stats = .{} };
    var r = try Ribbon.init(a, &l, &.{ .{}, .{} }, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 50000, .max_depth = 30 };
    var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
    defer cell.deinit();
    // Reflection about x=0 exchanges the two arcs and reverses
    // their parameter directions. At the origin both heights vanish.
    const box = g.BBox{ .min = .{ .x = -0.01, .y = -0.013 }, .max = .{ .x = 0.01, .y = 0.017 } };
    const interval = B{ .low = 0.42, .high = 0.58 };
    const second: u32 = for (r.patches, 0..) |patch, i| {
        if (patch.path == 1 and patch.index == 1) break @intCast(i);
    } else return error.MissingArc;
    try cell.build(box, &.{ .{ .patch = 0, .t = interval }, .{ .patch = second, .t = interval } });
    try std.testing.expectEqual(1, cell.cuts.items.len);
    const joint = (try cell.joint(0, box.min.lerp(box.max, 0.5))) orelse return error.MissingPair;
    const count = ctx.stats.initial_charts;
    const hit = (try isolate(&joint, &ctx, 1, 0, .{ .low = box.min.y, .high = box.max.y }, 1e-9)) orelse return error.NoSolution;
    try expect(hit.coordinate.contains(0));
    try expect(hit.over.contains(0.5) and hit.under.?.contains(0.5));
    try std.testing.expectEqual(count, ctx.stats.initial_charts);
    try std.testing.expectError(error.Refine, isolate(&joint, &ctx, 0, 0, .{ .low = box.min.x, .high = box.max.x }, 1e-9));

    // The corresponding radius vectors differ by a quarter turn.
    // Orthogonality gives x²+(y+2)²=4, independently of the solver.
    const tol = 1e-6;
    var arr: Arrangement = .{};
    defer arr.deinit(a);
    var result: Boundary = .{};
    defer result.deinit(a);
    try arr.resolve(&cell, box, .{ .tolerance = tol }, &result);
    try std.testing.expectEqual(2, result.edges.items.len);
    try expect(result.interior.items.len > 0);
    try std.testing.expectEqual(result.edges.items[0].span.reversed(), result.edges.items[1].span);
    for (result.interior.items) |v| try expect(@abs(v.distance(.{ .x = 0, .y = -2 }) - 2) < tol);
    try std.testing.expectEqual(count, ctx.stats.initial_charts);
    try std.testing.expectEqual(1, ctx.stats.native_arcs);
}

test "ribbon interval clocks include rounded command offsets" {
    const r: Ribbon = undefined;
    const p = Ribbon.Patch{ .path = 0, .contour = 0, .index = 1 << 30, .kind = .body, .t = .{ .low = 0, .high = 1 } };
    const base: f64 = @floatFromInt(p.index);
    const start = p.clockRange(&r, B.point(0x1p-26));
    const end = p.clockRange(&r, B.point(1 - 0x1p-26));
    try expect(start.from.time == base and start.end == B.up(base));
    try expect(end.from.time == B.down(base + 1) and end.end == base + 1);
    try std.testing.expectError(error.PrecisionRange, p.branch(&r, 0x1p-26));
}
