const std = @import("std");
const t = std.testing;
const a = t.allocator;
const Ribbon = @import("../../../pen/Ribbon.zig");
const Branches = Ribbon.Branches;
const Lift = @import("../../../path/Lift.zig");
const Path = @import("../../../path/Path.zig");
const Measure = @import("../../../path/Measure.zig");
const g = @import("../../../geometry.zig");
const vertices = @import("../../../pen/ribbon/vertices.zig");

const osculating: g.Cubic = .{
    .p0 = .{ .x = -3, .y = -3 },
    .p1 = .{ .x = 5, .y = -5 },
    .p2 = .{ .x = 5, .y = 5 },
    .p3 = .{ .x = -3, .y = 3 },
};

fn matches(b: *const Branches.Branch, sample: Ribbon.Sample) bool {
    if (!b.time().contains(sample.t) or !b.u.contains(sample.u)) return false;
    if (sample.jacobian > 0 and b.orientation == .negative) return false;
    if (sample.jacobian < 0 and b.orientation == .positive) return false;
    return b.xy.overlaps(.{ .min = sample.point, .max = sample.point }, 0);
}

fn checkCoverage(r: *const Ribbon, z: *const Lift, branches: *const Branches) !void {
    for (r.patches, 0..) |patch, i| {
        const list = branches.forPatch(i);
        try t.expectEqual(patch.t.low, list[0].begin.t.low);
        try t.expectEqual(patch.t.high, list[list.len - 1].end.t.high);
        const e = r.widths[patch.path].outer;
        for (0..65) |n| {
            const time = std.math.lerp(patch.t.low, patch.t.high, @as(f64, @floatFromInt(n)) / 64);
            const section = try r.section(z, i, time);
            for (0..17) |k| {
                const u = std.math.lerp(if (patch.kind == .body) -e else 0, e, @as(f64, @floatFromInt(k)) / 16);
                const sample = try section.at(u);
                for (list) |*b| {
                    if (matches(b, sample)) break;
                } else return error.MissingPreimage;
            }
        }
    }
}

test "ribbon branches preserve all three normals near a fifth order contact" {
    // s = 2t-1, C = (3-6s², 6s-3s³). For p=(x,0),
    // (p-C)·C_s = -12xs-27s⁵. At x=0 the radius derivative
    // has a triple zero. At x=-9/64 the three roots are 0, ±1/2.
    for ([_]g.Cubic{ osculating, osculating.reversed() }) |c| {
        var p = try Path.fromCubics(a, &.{c}, false);
        defer p.deinit();
        var m = try Measure.init(a, p, .{});
        defer m.deinit();
        var layout = try Lift.Layout.init(a, &.{m}, &.{});
        defer layout.deinit();
        var z = try layout.solve(&.{}, .{});
        defer z.deinit();
        var r = try Ribbon.init(a, &layout, &.{.{ .width = 4 }}, 2, .{});
        defer r.deinit();
        var work: usize = 100000;
        var branches = try Branches.init(a, &r, 30, 1024, &work);
        defer branches.deinit();
        try checkCoverage(&r, &z, &branches);
        var seen: [3]bool = @splat(false);
        var contacts: usize = 0;
        for (branches.forPatch(0)) |*b| {
            try t.expect(b.orientation != .unresolved);
            for ([_]vertices.Cut{ b.begin, b.end }) |cut| {
                if (cut.t.contains(0.5)) {
                    try t.expectEqual(3, cut.order);
                    try t.expectEqual(cut.t.low, cut.t.high);
                    try t.expectEqual(.fold, b.edge);
                    contacts += 1;
                }
            }
            var count: usize = 0;
            for ([_]f64{ 0.25, 0.5, 0.75 }, 0..) |time, j| {
                const section = try r.section(&z, 0, time);
                const target: g.Point = .{ .x = -9.0 / 64.0, .y = 0 };
                const offset = target.sub(section.frame.origin).dot(section.frame.ray);
                const sample = try section.at(offset);
                try t.expect(sample.point.distance(target) < 1e-14);
                if (matches(b, sample)) {
                    seen[j] = true;
                    count += 1;
                }
            }
            try t.expect(count <= 1);
        }
        try t.expectEqual(4, contacts);
        try t.expectEqual([3]bool{ true, true, true }, seen);
    }
}

test "ribbon branches keep a non-dyadic triple root and charge exact isolation to the caller" {
    // Same polynomial curve as above, now s = 3t-1. A subdivision at
    // binary64 t never lands on the vertex. The fast filter must defer.
    const c: g.Cubic = .{
        .p0 = .{ .x = -3, .y = -3 },
        .p1 = .{ .x = 9, .y = -6 },
        .p2 = .{ .x = 3, .y = 18 },
        .p3 = .{ .x = -21, .y = -12 },
    };
    var work: usize = 1;
    try t.expectError(error.GeometryWorkLimit, vertices.cubic(a, c, &work));
    try t.expectEqual(0, work);
    work = 100000;
    const list = try vertices.cubic(a, c, &work);
    try t.expectEqual(1, list.count);
    const root = list.cuts[0];
    try t.expectEqual(3, root.order);
    const third: f64 = 1.0 / 3.0;
    try t.expectEqual(third, root.t.low);
    try t.expectEqual(std.math.nextAfter(f64, third, 1), root.t.high);
    var p = try Path.fromCubics(a, &.{c}, false);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{m}, &.{});
    defer layout.deinit();
    var r = try Ribbon.init(a, &layout, &.{.{ .width = 8 }}, 0, .{});
    defer r.deinit();
    try t.expectError(error.GeometryWorkLimit, Branches.init(a, &r, 30, 1, &work));
    var index = try Branches.init(a, &r, 30, 1024, &work);
    defer index.deinit();
    var count: usize = 0;
    for (index.forPatch(0)) |b| {
        if (b.end.order != 0) {
            try t.expectEqual(root, b.end);
            count += 1;
        }
        if (b.begin.order != 0) {
            try t.expectEqual(root, b.begin);
            count += 1;
        }
    }
    try t.expectEqual(4, count);
}

test "ribbon branches distinguish affine arc vertices and circular collapse in both directions" {
    var p = try Path.circle(a, .zero, 2);
    defer p.deinit();
    try p.moveTo(.{ .x = 4, .y = 0 });
    try p.arcTo(.{ .center = .zero, .u = p.current.?, .v = .{ .x = 1, .y = 2 }, .start = p.current.?, .end = .{ .x = 1, .y = 2 }, .sweep = Path.Arc.quarter });
    var q = try p.reverse(a);
    defer q.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var layout = try Lift.Layout.init(a, &.{ m, n }, &.{});
    defer layout.deinit();
    var z = try layout.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &layout, &.{ .{ .width = 4 }, .{ .width = 4 } }, 1, .{});
    defer r.deinit();
    var work: usize = 100000;
    var branches = try Branches.init(a, &r, 30, 1024, &work);
    defer branches.deinit();
    var ellipses: usize = 0;
    var circles: usize = 0;
    for (r.patches, 0..) |patch, i| {
        const arc = layout.measures[patch.path].curve(patch.index).arc;
        const list = branches.forPatch(i);
        if (arc.radius() != null) {
            try t.expectEqual(2, list.len);
            try t.expectEqual(.positive, list[0].orientation);
            try t.expectEqual(.negative, list[1].orientation);
            for (list) |b| {
                try t.expectEqual(.collapse, b.edge);
                try t.expect(b.u.contains(if (arc.circleCCW()) 2 else -2));
            }
            circles += 1;
        } else {
            // 4 cos(2θ) - 11/2 sin(2θ) = 0.
            const time = std.math.atan2(@as(f64, 8), 11) / std.math.pi;
            const root = if (patch.path == 0) time else 1 - time;
            var ends: usize = 0;
            for (list) |b| {
                try t.expect(b.orientation != .unresolved);
                if (b.end.order != 0) {
                    try t.expectEqual(1, b.end.order);
                    try t.expect(b.end.t.contains(root));
                    try t.expect(b.end.t.high - b.end.t.low < 1e-12);
                    ends += 1;
                }
            }
            try t.expectEqual(2, ends);
            ellipses += 1;
        }
    }
    try t.expectEqual(8, circles);
    try t.expectEqual(2, ellipses);
    try checkCoverage(&r, &z, &branches);
    var edge = try Ribbon.init(a, &layout, &.{ .{ .width = 4 }, .{ .width = 4 } }, 0, .{});
    defer edge.deinit();
    var touching = try Branches.init(a, &edge, 30, 1024, &work);
    defer touching.deinit();
    for (edge.patches, 0..) |patch, i| {
        if (layout.measures[patch.path].curve(patch.index).arc.radius() == null) continue;
        const list = touching.forPatch(i);
        try t.expectEqual(1, list.len);
        try t.expectEqual(.collapse, list[0].edge);
    }
}

test "ribbon branches isolate the vertex of a nearly circular partial ellipse" {
    const delta = 0x1p-50;
    var work: usize = 1000;
    for ([_]f64{ -1, 1 }) |sign| {
        const arc: Path.Arc = .{
            .center = .zero,
            .u = .{ .x = 1, .y = 0 },
            .v = .{ .x = delta, .y = 1 },
            .sweep = sign * 0.75 * Path.Arc.quarter,
            .start = .{ .x = 1, .y = 0 },
            .end = .zero,
        };
        const list = try vertices.ellipse(arc, &work);
        try t.expectEqual(1, list.count);
        const root = list.cuts[0].t;
        const expected = std.math.atan2(@as(f64, 2), -sign * delta) / (2 * @abs(arc.sweep));
        try t.expect(root.contains(expected));
        try t.expect(root.high - root.low < 1e-13);
    }
}

test "ribbon branches bound a near reversal with correlated derivatives" {
    // C = 3(s², s²+δs), s = 2t-1. Its curvature numerator
    // is the constant -144δ even as both velocity components turn.
    const delta = 0x1p-14;
    const c: g.Cubic = .{
        .p0 = .{ .x = 3, .y = 3 - 3 * delta },
        .p1 = .{ .x = -1, .y = -1 - delta },
        .p2 = .{ .x = -1, .y = -1 + delta },
        .p3 = .{ .x = 3, .y = 3 + 3 * delta },
    };
    var p = try Path.fromCubics(a, &.{c}, false);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{m}, &.{});
    defer layout.deinit();
    var r = try Ribbon.init(a, &layout, &.{.{ .width = 2 }}, 0, .{});
    defer r.deinit();
    var work: usize = 100000;
    var index = try Branches.init(a, &r, 30, 256, &work);
    defer index.deinit();
    var found = false;
    for (index.forPatch(0)) |b| {
        try t.expect(b.orientation != .unresolved);
        if (b.end.order == 1 and b.end.t.contains(0.5 - delta / 8.0)) found = true;
    }
    try t.expect(found);
}

fn build(a1: std.mem.Allocator, r: *const Ribbon) !void {
    var work: usize = 100000;
    var branches = try Branches.init(a1, r, 30, 1024, &work);
    defer branches.deinit();
}

test "ribbon branches retain dash trims, caps, joins and ambiguous stops under bounded work" {
    var p = Path.init(a);
    defer p.deinit();
    try p.moveTo(.zero);
    try p.lineTo(.{ .x = 5, .y = 0 });
    try p.lineTo(.{ .x = 5, .y = 8 });
    try p.moveTo(.zero);
    try p.cubicTo(.zero, .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 2 });
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(a, &.{m}, &.{});
    defer layout.deinit();
    var z = try layout.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &layout, &.{.{ .width = 2, .dash = &.{ 7, 2 }, .join = .bevel, .cap = .round }}, 0.25, .{});
    defer r.deinit();
    var work: usize = 0;
    try t.expectError(error.GeometryWorkLimit, Branches.init(a, &r, 20, 1024, &work));
    work = 100000;
    var branches = try Branches.init(a, &r, 10, 1024, &work);
    defer branches.deinit();
    var stop = false;
    var trim = false;
    for (r.patches, 0..) |patch, i| {
        const list = branches.forPatch(i);
        if (patch.kind != .body) {
            try t.expectEqual(1, list.len);
            try t.expectEqual(.collapse, list[0].edge);
        } else {
            if (patch.t.low != 0 or patch.t.high != 1) trim = true;
            if (list[0].orientation == .unresolved) stop = true;
        }
    }
    try t.expect(stop and trim);
    try checkCoverage(&r, &z, &branches);
    try t.checkAllAllocationFailures(a, build, .{&r});
}
