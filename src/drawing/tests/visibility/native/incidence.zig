//! Compare both consumers with analytic offset sets away from the
//! approximation band. No subdivision schedule enters the oracle.
const std = @import("std");
const a = std.testing.allocator;
const P = @import("../../../geometry.zig").Point;
const Path = @import("../../../path/Path.zig");
const Measure = @import("../../../path/Measure.zig");
const Lift = @import("../../../path/Lift.zig");
const Ribbon = @import("../../../pen/Ribbon.zig");
const Visibility = @import("../../../Visibility.zig");
const winding = @import("../../../region/root.zig").windingAt;

test "visibility preserves both sides of an isolated contact between distinct curved offsets" {
    // With u = 2t-1, x = 6u and |u| <= 1, the two centre lines
    // have y = -1-u²(3+u) and y = 1/2+u²(3+u/2). Their radius
    // 1 and 1/2 disks lie in opposite half-planes. The origin is
    // their only common point and the centres never intersect.
    const C = @import("../../../geometry.zig").Cubic;
    const lower = C{ .p0 = .{ .x = -6, .y = -3 }, .p1 = .{ .x = -2, .y = -1 }, .p2 = .{ .x = 2, .y = 1 }, .p3 = .{ .x = 6, .y = -5 } };
    const upper = C{ .p0 = .{ .x = -6, .y = 3 }, .p1 = .{ .x = -2, .y = 0 }, .p2 = .{ .x = 2, .y = -1 }, .p3 = .{ .x = 6, .y = 4 } };
    var x = try Path.fromCubics(a, &.{lower}, false);
    defer x.deinit();
    var y = try Path.fromCubics(a, &.{upper.reversed()}, false);
    defer y.deinit();
    var m = try Measure.init(a, x, .{});
    defer m.deinit();
    var n = try Measure.init(a, y, .{});
    defer n.deinit();
    var layout = try Lift.Layout.init(a, &.{ m, n }, &.{});
    defer layout.deinit();
    var z = try layout.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.fromStrokes(a, &layout, &.{ .{ .width = 2, .cap = .round }, .{ .width = 1, .cap = .round } }, 0, .{});
    defer r.deinit();
    var visible = try Visibility.certify(a, &r, &z, .{}, .{});
    defer visible.deinit();
    var clips = try Visibility.certify(a, &r, &z, .{ .output = .stroke_clips }, .{});
    defer clips.deinit();
    for ([_]C{ lower, upper }, 0..) |c, owner| {
        for ([_]P{ c.at(0.25), c.at(0.75), .{ .x = 0, .y = if (owner == 0) -0.25 else 0.25 } }) |p| {
            for (0..2) |j| try std.testing.expectEqual(j == owner, try winding(visible.paths[j], p) != 0);
            try std.testing.expect(try winding(clips.paths[owner], p) != 0);
        }
    }
}

const Stroke = struct {
    origin: P,
    span: union(enum) { segment: P, ring: f64 },
    radius: f64,

    fn path(s: Stroke, reverse: bool) !Path {
        switch (s.span) {
            .segment => |v| {
                const d = if (reverse) v.scale(-1) else v;
                var p = Path.init(a);
                errdefer p.deinit();
                try p.moveTo(s.origin.sub(d));
                try p.lineTo(s.origin.add(d));
                return p;
            },
            .ring => |r| {
                var p = try Path.circle(a, s.origin, r);
                if (!reverse) return p;
                defer p.deinit();
                return p.reverse(a);
            },
        }
    }

    fn distance(s: Stroke, p: P) f64 {
        const d = p.sub(s.origin);
        return switch (s.span) {
            .ring => |r| @abs(d.norm() - r),
            .segment => |v| d.sub(v.scale(std.math.clamp(d.dot(v) / v.dot(v), -1, 1))).norm(),
        };
    }
};

fn compare(x: Stroke, y: Stroke, gap: f64, reverse: bool) !void {
    var p = try x.path(false);
    defer p.deinit();
    var q = try y.path(reverse);
    defer q.deinit();
    var u = try Measure.init(a, p, .{});
    defer u.deinit();
    var v = try Measure.init(a, q, .{});
    defer v.deinit();
    var l = try Lift.Layout.init(a, &.{ u, v }, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.fromStrokes(a, &l, &.{
        .{ .width = 2 * x.radius, .cap = .round }, .{ .width = 2 * y.radius, .cap = .round },
    }, gap, .{});
    defer r.deinit();
    const opts = Visibility.Options{};
    var regions = try Visibility.certify(a, &r, &z, opts, .{});
    defer regions.deinit();
    var clips = try Visibility.certify(a, &r, &z, .{ .output = .stroke_clips }, .{});
    defer clips.deinit();
    // No crossing constraints. Both sheets have height zero, so
    // the later stroke owns the overlap and neither halo wins.
    var covered = [_]usize{ 0, 0 };
    for (0..31) |i| for (0..31) |j| {
        const point = P{ .x = @as(f64, @floatFromInt(i)) - 15.25, .y = @as(f64, @floatFromInt(j)) - 14.625 };
        const dx = x.distance(point) - x.radius;
        const dy = y.distance(point) - y.radius;
        if (@min(@abs(dx), @abs(dy)) <= opts.tolerance) continue;
        for ([_]bool{ dx < 0, dy < 0 }, 0..) |ink, k| {
            const want = ink and (k == 1 or dy > 0);
            covered[k] += @intFromBool(want);
            try std.testing.expectEqual(want, try winding(regions.paths[k], point) != 0);
            try std.testing.expectEqual(want, ink and try winding(clips.paths[k], point) != 0);
        }
    };
    try std.testing.expect(covered[0] > 0 and covered[1] > 0);
}

test "visibility projected offsets share a carrier across separate chart origins and opposite orientations" {
    const center = P{ .x = 1, .y = -2 };
    const x = Stroke{ .origin = center, .span = .{ .ring = 7 }, .radius = 1 };
    const gap = 0.5;
    for ([_]f64{ 1, 2, 3 }) |r| {
        for ([_]f64{ -gap, 0, gap }) |shift| {
            const y = Stroke{ .origin = center, .span = .{ .ring = x.span.ring + x.radius + r + shift }, .radius = r };
            try compare(x, y, gap, false);
            try compare(y, x, gap, true);
        }
    }
}

test "visibility shared subarcs can end at a tangent or continue through a trim" {
    for ([_]P{ .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 1 }, .{ .x = -2, .y = 3 } }) |t| {
        const x = Stroke{ .origin = .zero, .span = .{ .segment = t.scale(4) }, .radius = 1 };
        var y = x;
        y.origin = t.scale(2);
        try compare(x, y, 0, false);
        try compare(y, x, 0.5, true);
    }
    const u = P{ .x = 3, .y = 4 };
    const x = Stroke{ .origin = .zero, .span = .{ .segment = u.scale(2) }, .radius = 3 };
    const y = Stroke{ .origin = u.add(.{ .x = -4, .y = 3 }), .span = x.span, .radius = 2 };
    try compare(x, y, 1, true);
    try compare(y, x, 1, false);
}

test "visibility common supports preserve separate trims, normals and owners" {
    const C = @import("../../../geometry.zig").Cubic;
    // Two different parameter windows on one non-linear source. A
    // round end intersects the continuation tangentially at each trim.
    // All control data and splits are exact binary rationals.
    const c = C{ .p0 = .{ .x = 1, .y = 2 }, .p1 = .{ .x = 9, .y = -4 }, .p2 = .{ .x = 23, .y = 17 }, .p3 = .{ .x = 36, .y = 0 } };
    const low = 0.25;
    const high = 0.75;
    var x = try Path.fromCubics(a, &.{c.split(high).left}, false);
    defer x.deinit();
    var y = try Path.fromCubics(a, &.{c.split(low).right.reversed()}, false);
    defer y.deinit();
    var m = try Measure.init(a, x, .{});
    defer m.deinit();
    var n = try Measure.init(a, y, .{});
    defer n.deinit();
    for ([_]bool{ false, true }) |swap| {
        var l = try Lift.Layout.init(a, if (swap) &.{ n, m } else &.{ m, n }, &.{});
        defer l.deinit();
        var z = try l.solve(&.{}, .{});
        defer z.deinit();
        const pen = @import("../../../style.zig").Pen{ .width = 2, .cap = .round };
        var r = try Ribbon.fromStrokes(a, &l, &.{ pen, pen }, 1, .{});
        defer r.deinit();
        var regions = try Visibility.certify(a, &r, &z, .{}, .{});
        defer regions.deinit();
        var clips = try Visibility.certify(a, &r, &z, .{ .output = .stroke_clips }, .{});
        defer clips.deinit();
        // On these interior rulings both endpoint disks are disjoint
        // from all probes. Evaluate points in the forward map only.
        for ([_]f64{ 0.125, 0.375, 0.625, 0.875 }) |t| {
            const v = try c.derivative(t).normalized();
            const normal = P{ .x = -v.y, .y = v.x };
            for ([_]f64{ -1.1, -0.9, 0, 0.9, 1.1 }) |u| {
                const pt = c.at(t).add(normal.scale(u));
                const left = t < high and @abs(u) < 1;
                const right = t > low and @abs(u) < 1;
                const ink = if (swap) [_]bool{ right, left } else [_]bool{ left, right };
                for (ink, 0..) |present, j| {
                    const expected = present and (j == 1 or !ink[1]);
                    try std.testing.expectEqual(expected, try winding(regions.paths[j], pt) != 0);
                    try std.testing.expectEqual(expected, present and try winding(clips.paths[j], pt) != 0);
                }
            }
        }
    }
}

test "visibility fixed nib boundaries use the original vertices across support and cap" {
    // On a coordinatewise increasing graph the upper supporting
    // vertex of the lower stroke and the lower vertex of the upper
    // stroke trace exactly the same curve, including at both ends.
    const C = @import("../../../geometry.zig").Cubic;
    const curve = C{ .p0 = .{ .x = 0, .y = 0 }, .p1 = .{ .x = 24, .y = 16 }, .p2 = .{ .x = 48, .y = 16 }, .p3 = .{ .x = 72, .y = 32 } };
    const edge = P{ .x = -2, .y = 4 };
    const nib = [_]P{ .{ .x = -2, .y = -4 }, edge.scale(-1), .{ .x = 2, .y = 4 }, edge };
    const pen = @import("../../../style.zig").Pen{ .nib = .{ .polygon = &nib }, .cap = .round };
    var next = curve;
    inline for (.{ "p0", "p1", "p2", "p3" }) |k| @field(next, k) = @field(curve, k).add(edge.scale(2));
    var x = try Path.fromCubics(a, &.{curve}, false);
    defer x.deinit();
    var y = try Path.fromCubics(a, &.{next.reversed()}, false);
    defer y.deinit();
    var m = try Measure.init(a, x, .{});
    defer m.deinit();
    var n = try Measure.init(a, y, .{});
    defer n.deinit();
    var layout = try Lift.Layout.init(a, &.{ m, n }, &.{});
    defer layout.deinit();
    var z = try layout.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.fromStrokes(a, &layout, &.{ pen, pen }, 0, .{});
    defer r.deinit();
    var visible = try Visibility.certify(a, &r, &z, .{}, .{});
    defer visible.deinit();
    var clips = try Visibility.certify(a, &r, &z, .{ .output = .stroke_clips }, .{});
    defer clips.deinit();
    for ([_]f64{ 0, 0.25, 0.5, 0.75, 1 }) |t| {
        for ([_]f64{ 0.875, 1.125 }, 0..) |u, owner| {
            const point = curve.at(t).add(edge.scale(u));
            for (0..2) |j| try std.testing.expectEqual(j == owner, try winding(visible.paths[j], point) != 0);
            try std.testing.expect(try winding(clips.paths[owner], point) != 0);
        }
    }
}
