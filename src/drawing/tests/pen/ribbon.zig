const std = @import("std");
const t = std.testing;
const a = t.allocator;
const Ribbon = @import("../../pen/Ribbon.zig");
const Lift = @import("../../path/Lift.zig");
const Path = @import("../../path/Path.zig");
const Measure = @import("../../path/Measure.zig");
const Pen = @import("../../style.zig").Pen;
const g = @import("../../geometry.zig");
const loop = @import("../path/crossings/testing.zig").loop;

fn branch(time: f64) Lift.Branch {
    return .{ .path = 0, .contour = 0, .time = time };
}

test "ribbon and disk preserve incoming material before a short butt end" {
    const pen = @import("../../pen/root.zig");
    const region = @import("../../region/root.zig");
    for ([_]f64{ -1, 1 }) |sign| {
        var p = Path.init(a);
        defer p.deinit();
        try p.moveTo(.zero);
        try p.lineTo(.{ .x = 5, .y = 0 });
        try p.lineTo(.{ .x = 5, .y = sign / 8 });
        var m = try Measure.init(a, p, .{});
        defer m.deinit();
        var layout = try Lift.Layout.init(a, &.{m}, &.{});
        defer layout.deinit();
        var z = try layout.solve(&.{}, .{});
        defer z.deinit();
        for ([_]pen.Join{ .miter, .round, .bevel }) |join| {
            const style: Pen = .{ .width = 2, .join = join, .cap = .butt };
            var r = try Ribbon.init(a, &layout, &.{style}, 0, .{});
            defer r.deinit();
            const q = try r.sample(&z, 0, 0.95, sign / 4);
            var stroke = try pen.footprint(a, p, &style, null);
            defer stroke.deinit();
            try t.expect(try region.windingAt(stroke, q.point) != 0);
            try t.expectEqual(0, try region.windingAt(stroke, .{ .x = 5.25, .y = sign / 4 }));
        }
    }
}

test "ribbon native preimages survive a self crossing and reordered heights" {
    var p = try Path.fromCubics(a, &.{loop}, false);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{m}, &.{.{ branch(0.25), branch(0.75) }});
    defer layout.deinit();
    var z = try layout.solve(&.{true}, .{});
    defer z.deinit();
    var other = try z.reorder(&.{false}, .{});
    defer other.deinit();
    var r = try Ribbon.init(a, &layout, &.{.{ .width = 2 }}, 0.5, .{});
    defer r.deinit();
    try t.expectEqual(1, r.patches.len);
    try t.expect(m.edges.len > r.patches.len);
    const over = try r.sample(&z, 0, 0.25, 0);
    const under = try r.sample(&z, 0, 0.75, 0);
    try t.expectEqual(over.point, under.point);
    try t.expect(over.t != under.t and over.depth > under.depth);
    try t.expectEqual(try (try z.sample(over.source)).position(3), try over.position(3));
    var slice = (try r.tile(0, .ink)).?;
    slice.t = B.point(0.25);
    const image = try r.projection(slice);
    try t.expect(image.xy.contains(over.point));
    try t.expect((try r.bounds(&z, slice)).depth.low > (try r.bounds(&other, slice)).depth.high);
    const sec = try r.section(&other, 0, 0.25);
    try t.expectEqual(over.point, (try sec.at(0)).point);
    try t.expectApproxEqAbs(under.depth, sec.height.value, 1e-12);
    try t.expectEqual(Ribbon.Band.ink, (try sec.at(-1)).band);
    try t.expectEqual(Ribbon.Band.ink, (try sec.at(1)).band);
    try t.expectEqual(Ribbon.Band.negative_halo, (try sec.at(-1.5)).band);
    try t.expectEqual(Ribbon.Band.positive_halo, (try sec.at(std.math.nextAfter(f64, 1, 2))).band);
    try t.expectEqual(sec.height.value - 1, (try sec.at(1.5)).depth);
    try t.expectError(error.InvalidParameter, sec.at(1.6));
    try t.expectError(error.InvalidParameter, sec.at(std.math.nan(f64)));
    try t.expectError(error.InvalidParameter, r.section(&z, 0, -0.01));
    try checkTiles(&r, &z);
}

const B = @import("../../algebra.zig").Bounds;
fn checkTiles(r: *const Ribbon, z: *const Lift) !void {
    for (r.patches, 0..) |p, i| {
        for ([_]Ribbon.Band{ .ink, .negative_halo, .positive_halo }) |band| {
            const full = try r.tile(i, band) orelse continue;
            for ([_][2]f64{ .{ 0, 1 }, .{ 0, 0.375 }, .{ 0.37, 0.42 }, .{ 0.6, 1 } }) |interval| {
                var part = full;
                part.t = .{ .low = at(p.t, interval[0]), .high = at(p.t, interval[1]) };
                const box = try r.bounds(z, part);
                for (0..21) |j| {
                    const section = try r.section(z, i, at(part.t, @as(f64, @floatFromInt(j)) / 20));
                    for ([_]f64{ 0, 0.125, 0.5, 0.875, 1 }) |v| {
                        const sample = try section.at(at(part.u, v));
                        if (sample.band != band) {
                            try t.expect(band != .ink and @abs(sample.u) == section.width.radius);
                            continue;
                        }
                        try t.expect(box.xy.contains(sample.point));
                        try t.expect(box.depth.contains(sample.depth));
                        if (box.jacobian) |jacobian| try t.expect(jacobian.contains(sample.jacobian));
                    }
                }
            }
        }
    }
}
fn at(interval: B, t0: f64) f64 {
    if (t0 == 0) return interval.low;
    if (t0 == 1) return interval.high;
    return std.math.lerp(interval.low, interval.high, t0);
}

test "ribbon keeps both sheets of a circular fold and canonicalizes its seam" {
    var p = try Path.circle(a, .zero, 2);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{m}, &.{});
    defer layout.deinit();
    var z = try layout.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &layout, &.{.{ .width = 6, .cap = .round }}, 0, .{});
    defer r.deinit();
    try t.expectEqual(4, r.patches.len);
    try t.expectEqual(0, r.fans.len);
    try t.expect(try r.tile(0, .negative_halo) == null);
    const front = try r.sample(&z, 0, 0, 1);
    const fold = try r.sample(&z, 0, 0, 2);
    const back = try r.sample(&z, 2, 0, 3);
    try t.expectEqual(front.point, back.point);
    try t.expect(front.jacobian > 0 and back.jacobian < 0);
    try t.expectEqual(0, fold.jacobian);
    const seam = try r.sample(&z, 3, 1, 1);
    try t.expectEqual(front.source, seam.source);
    try t.expectEqual(front.point, seam.point);
    var part = (try r.tile(0, .ink)).?;
    try t.expect((try r.bounds(&z, part)).jacobian.?.contains(0));
    part.u.low = 2.1;
    try t.expect((try r.bounds(&z, part)).jacobian.?.high < 0);
    try checkTiles(&r, &z);
}

test "ribbon depth encloses interior visits and open halo limits" {
    var p = try Path.circle(a, .zero, 2);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{m}, &.{.{ branch(0.25), branch(0.75) }});
    defer layout.deinit();
    var z = try layout.solve(&.{true}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &layout, &.{.{ .width = 2 }}, 1, .{});
    defer r.deinit();
    const ink = (try r.tile(0, .ink)).?;
    const box = try r.bounds(&z, ink);
    try t.expect(box.depth.contains(0.5) and box.depth.contains(-0.5));
    var halo = (try r.tile(0, .negative_halo)).?;
    const edge = try r.bounds(&z, halo);
    try t.expectApproxEqAbs(-1.5, edge.depth.low, 1e-12);
    try t.expectApproxEqAbs(0, edge.depth.high, 1e-12);
    halo.u.low = -1;
    try t.expectError(error.InvalidParameter, r.bounds(&z, halo));
    halo.u.low = -3;
    try t.expectError(error.InvalidParameter, r.bounds(&z, halo));
    try checkTiles(&r, &z);
}

test "ribbon affine arc and endpoint stops use the differential of the native curve" {
    var p = Path.init(a);
    defer p.deinit();
    try p.moveTo(.{ .x = 4, .y = 0 });
    try p.arcTo(.{ .center = .zero, .u = p.current.?, .v = .{ .x = 1, .y = 2 }, .start = p.current.?, .end = .{ .x = -1, .y = -2 }, .sweep = -Path.Arc.quarter });
    try p.moveTo(.zero);
    try p.cubicTo(.zero, .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 2 });
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{m}, &.{});
    defer layout.deinit();
    var z = try layout.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &layout, &.{.{ .width = 2 }}, 0.75, .{});
    defer r.deinit();
    try t.expectEqual(2, r.patches.len);
    const stop = try r.sample(&z, 1, 0, 1);
    try t.expectEqual(1, stop.source.contour);
    try t.expectEqual(1, stop.source.time);
    try t.expectEqual(0, (try r.sample(&z, 0, 1, 0)).source.contour);
    try t.expectEqual(g.Point{ .x = 0, .y = 1 }, stop.point);
    try t.expectEqual(-1, stop.jacobian);
    try t.expect((try r.bounds(&z, (try r.tile(1, .ink)).?)).jacobian == null);
    for (0..2) |i| {
        const s = try r.sample(&z, i, 0.42, 0.7);
        const c = m.curve(i);
        try t.expectApproxEqAbs(0.7, c.at(0.42).distance(s.point), 1e-13);
        try t.expectApproxEqAbs(0, c.derivative(0.42).dot(s.point.sub(c.at(0.42))), 1e-13);
        const h = 1e-5;
        const dt = (try r.sample(&z, i, 0.42 + h, 0.7)).point.sub((try r.sample(&z, i, 0.42 - h, 0.7)).point);
        const du = (try r.sample(&z, i, 0.42, 0.7 + h)).point.sub((try r.sample(&z, i, 0.42, 0.7 - h)).point);
        try t.expectApproxEqAbs(s.jacobian, dt.cross(du) / (4 * h * h), 1e-8);
    }
    try checkTiles(&r, &z);
}

fn angle() !Path {
    var p = Path.init(a);
    errdefer p.deinit();
    try p.moveTo(.zero);
    try p.lineTo(.{ .x = 10, .y = 0 });
    try p.lineTo(.{ .x = 10, .y = 10 });
    return p;
}

test "ribbon round, square, bevel, miter and its limit use unit pen geometry" {
    var p = try angle();
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{m}, &.{});
    defer layout.deinit();
    var z = try layout.solve(&.{}, .{});
    defer z.deinit();
    const cases = [_]Pen{
        .{ .width = 2, .join = .round, .cap = .round },
        .{ .width = 2, .join = .miter, .cap = .square },
        .{ .width = 2, .join = .bevel, .cap = .butt },
        .{ .width = 2, .join = .miter, .miter_limit = 1 },
    };
    for (cases, [_]usize{ 5, 10, 3, 3 }, 0..) |pen, count, i| {
        var r = try Ribbon.init(a, &layout, &.{pen}, 0.5, .{});
        defer r.deinit();
        try t.expectEqual(count, r.patches.len);
        try t.expectEqual(Ribbon.Kind.join, r.patches[1].kind);
        const s = try r.sample(&z, 1, if (i == 1) 1 else 0.5, 1);
        const d: f64 = if (i == 0) @sqrt(0.5) else if (i == 1) 1 else 0.5;
        try t.expectApproxEqAbs(10 + d, s.point.x, 1e-13);
        try t.expectApproxEqAbs(-d, s.point.y, 1e-13);
        try t.expectEqual(1, s.source.time);
        try t.expect(try r.tile(1, .negative_halo) == null);
        try t.expectError(error.InvalidParameter, r.sample(&z, 1, 0, -0.5));
        if (i < 2) {
            const start = try r.sample(&z, if (i == 0) 3 else 5, 0.5, 1);
            try t.expectApproxEqAbs(-1, start.point.x, 1e-13);
            try t.expectApproxEqAbs(0, start.point.y, 1e-13);
        }
        try checkTiles(&r, &z);
    }
}

const dash_pen: Pen = .{ .join = .round, .cap = .round, .dash = &.{ 15, 10 } };
test "ribbon wraps a measured dash without artificial caps on the source seam" {
    var p = try angle();
    defer p.deinit();
    try p.lineTo(.{ .x = 0, .y = 10 });
    try p.close();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{m}, &.{.{ branch(0), branch(2) }});
    defer layout.deinit();
    var z = try layout.solve(&.{true}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &layout, &.{dash_pen}, 0.25, .{});
    defer r.deinit();
    var caps: usize = 0;
    var joins: usize = 0;
    var bodies: usize = 0;
    for (r.patches, 0..) |patch, index| {
        const sample = try r.sample(&z, index, patch.t.low, 0);
        try t.expectEqual((try z.sample(sample.source)).point, sample.point);
        switch (patch.kind) {
            .dot => return error.UnexpectedDot,
            .cap => {
                try t.expect(sample.source.time == 1.5 or sample.source.time == 2.5);
                caps += 1;
            },
            .join => {
                try t.expectEqual(([_]f64{ 3, 0, 1 })[joins], sample.source.time);
                joins += 1;
            },
            .body => {
                try t.expectEqual(([_]u32{ 2, 3, 0, 1 })[bodies], patch.index);
                bodies += 1;
            },
        }
    }
    try t.expectEqual(2, caps);
    try t.expectEqual(3, joins);
    try t.expectEqual(4, bodies);
    try t.expectEqual(0.5, r.patches[0].t.low);
    try checkTiles(&r, &z);
}

test "ribbon round dots preserve source times and an explicit disk overrides width" {
    var p = Path.init(a);
    defer p.deinit();
    try p.moveTo(.zero);
    try p.lineTo(.{ .x = 9, .y = 0 });
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{m}, &.{});
    defer layout.deinit();
    var z = try layout.solve(&.{}, .{});
    defer z.deinit();
    const pen: Pen = .{ .cap = .round, .nib = .{ .ellipse = .scaling(2, -2) }, .dash = &.{ 0, 4 } };
    var r = try Ribbon.init(a, &layout, &.{pen}, 0.25, .{});
    defer r.deinit();
    try t.expectEqual(6, r.patches.len);
    for (r.patches, 0..) |patch, i| {
        try t.expectEqual(Ribbon.Kind.dot, patch.kind);
        const s = try r.sample(&z, i, 0.5, 1);
        try t.expectApproxEqAbs(@as(f64, @floatFromInt(4 * (i / 2))), s.point.x, 1e-13);
        try t.expectEqual(@as(f64, 1), @abs(s.point.y));
    }
    try checkTiles(&r, &z);
}

fn buildWithFailures(allocator: std.mem.Allocator, layout: *const Lift.Layout) !void {
    var r = try Ribbon.init(allocator, layout, &.{dash_pen}, 0.3, .{});
    defer r.deinit();
}

test "ribbon validates domains, lift identity, unsupported pens and storage on failure" {
    var p = try angle();
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{m}, &.{});
    defer layout.deinit();
    try t.checkAllAllocationFailures(a, buildWithFailures, .{&layout});
    try t.expectError(error.InvalidParameter, Ribbon.init(a, &layout, &.{}, 0, .{}));
    try t.expectError(error.InvalidParameter, Ribbon.init(a, &layout, &.{.{}}, -0.5, .{}));
    try t.expectError(error.InvalidParameter, Ribbon.init(a, &layout, &.{.{}}, std.math.nan(f64), .{}));
    try t.expectError(error.PrecisionRange, Ribbon.init(a, &layout, &.{.{}}, 1e-32, .{}));
    try t.expectError(error.UnsupportedRibbonNib, Ribbon.init(a, &layout, &.{.{ .nib = .{ .ellipse = .scaling(1, 2) } }}, 0, .{}));
    try t.expectError(error.StrokeWorkLimit, Ribbon.init(a, &layout, &.{.{}}, 0, .{ .max_segments = 2 }));
    var other = try Lift.Layout.init(a, &.{m}, &.{});
    defer other.deinit();
    var z = try other.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &layout, &.{.{}}, 0, .{});
    defer r.deinit();
    try t.expectError(error.InvalidParameter, r.sample(&z, 0, 0.5, 0));
    try t.expectError(error.InvalidParameter, r.bounds(&z, (try r.tile(0, .ink)).?));
    try t.expectError(error.InvalidParameter, r.tile(r.patches.len, .ink));
}

test "ribbon accepts a change of depth order inside a finite overlap" {
    var line = Path.init(a);
    defer line.deinit();
    try line.moveTo(.{ .x = -2, .y = 0 });
    try line.lineTo(.{ .x = 6, .y = 0 });
    const quarter = Path.Arc.quarter;
    var arc = try Path.arcs.arc(a, .{ .x = 2, .y = -63.0 / 8.0 }, 65.0 / 8.0, 1.5 * quarter, -quarter);
    defer arc.deinit();
    const hits = try @import("../../path/crossings.zig").find(a, &.{ line, arc }, .{});
    defer a.free(hits);
    try t.expectEqual(2, hits.len);
    var l = try Measure.init(a, line, .{});
    defer l.deinit();
    var c = try Measure.init(a, arc, .{});
    defer c.deinit();
    var layout = try Lift.Layout.init(a, &.{ l, c }, &.{ .{ hits[0].first, hits[0].second }, .{ hits[1].first, hits[1].second } });
    defer layout.deinit();
    var z = try layout.solve(&.{ true, false }, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &layout, &.{ .{ .width = 2 }, .{ .width = 2 } }, 0, .{});
    defer r.deinit();
    try t.expectEqual(2, r.patches.len);
    for ([_]f64{ -0.75, 0, 0.25, 1 }) |y| {
        const x0 = try r.sample(&z, 0, 0.5, y);
        const x1 = try r.sample(&z, 1, 0.5, y - 0.25);
        try t.expect(x0.point.distance(x1.point) < 1e-13);
        try t.expectApproxEqAbs(x0.depth, x1.depth, 1e-12);
        try t.expect(x0.source.path != x1.source.path);
    }
    try checkTiles(&r, &z);
}

test "ribbon near cancellation refines the frame and a true reversal is unresolved" {
    const body = @import("../../pen/ribbon/frame.zig").body;
    const e = 0x1p-54;
    const c: g.Cubic = .{
        .p0 = .{ .x = -1, .y = 0 },
        .p1 = .{ .x = e, .y = e },
        .p2 = .{ .x = -1, .y = 2 * e },
        .p3 = .{ .x = 2 * e, .y = 3 * e },
    };
    const f = try body(.{ .cubic = c }, 0.5);
    try t.expectApproxEqAbs(-4.0 / @sqrt(17.0), f.ray.x, 1e-15);
    try t.expectApproxEqAbs(1.0 / @sqrt(17.0), f.ray.y, 1e-15);
    const one = g.Point{ .x = 1, .y = 0 };
    try t.expectError(error.UndefinedPathFrame, body(.{ .cubic = .{ .p0 = .zero, .p1 = one, .p2 = one, .p3 = .zero } }, 0.5));
}
