const std = @import("std");
const t = std.testing;
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const intersect = Path.cubic_intersect.intersectCubics;
const Arc = Path.Arc;

fn curve(x: [4]f64, y: [4]f64) g.Cubic {
    return .{ .p0 = .{ .x = x[0], .y = y[0] }, .p1 = .{ .x = x[1], .y = y[1] }, .p2 = .{ .x = x[2], .y = y[2] }, .p3 = .{ .x = x[3], .y = y[3] } };
}

test "polynomial coincidence verifies both coordinates under a reversed subwindow" {
    const elimination = @import("../../path/cubic/eliminate.zig");
    const Q = @import("../../algebra.zig").Rational;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]g.Cubic{
        curve(.{ 0, 2, -2, 4 }, .{ -1, 2, 3, 0 }),
        curve(.{ 0, 1, 2, 3 }, .{ 1, -1, 2, 1 }),
        curve(.{ 0, 1, 2, 3 }, .{ 0, 0, 1, 3 }),
    }) |c| {
        const full = try elimination.coefficients(a, c);
        var part = try elimination.coefficients(a, c.split(0.5).right.reversed());
        const forward = (try elimination.correspondence(part, full)).?;
        try t.expect(forward.start.equal(try Q.from(a, 1)));
        try t.expect(forward.slope.equal(try Q.from(a, -0.5)));
        const back = (try elimination.correspondence(full, part)).?;
        try t.expect(back.start.equal(try Q.from(a, 2)));
        try t.expect(back.slope.equal(try Q.from(a, -2)));
        // Projection onto the graph's x axis cannot see this translation.
        part[0].y = try part[0].y.add(try Q.from(a, 0x1p-80));
        try t.expect(try elimination.correspondence(part, full) == null);
    }
}

test "pair topology resolves independent cubic parameters across a near tangency" {
    // A(t)=(3t-1,(3t-1)^2(3t+1)). B(v) has strictly increasing
    // x=3v+3v²+v³-1 and y=e(1+v³). Only e>0 gives two roots.
    const a = curve(.{ -1, 0, 1, 2 }, .{ 1, 0, -4, 16 });
    for ([_]f64{ 0x1p-58, 0, -0x1p-58 }, [_]usize{ 2, 1, 0 }) |e, n| {
        const b = curve(.{ -1, 0, 2, 6 }, .{ e, e, e, 2 * e });
        for ([_]bool{ false, true }) |swap| {
            const hits = try intersect(t.allocator, if (swap) b else a, if (swap) a else b, 1e-6);
            defer t.allocator.free(hits);
            try t.expectEqual(n, hits.len);
            for (hits) |h| {
                const u = if (swap) h.b else h.a;
                const v = if (swap) h.a else h.b;
                try t.expect(a.at(u).distance(b.at(v)) < 1e-14);
                try t.expectEqual(if (n == 1) @as(u8, 2) else 1, h.multiplicity.?);
            }
        }
    }
}

test "pair topology rejects an overlapping strict subspan" {
    const a = curve(.{ 0, 1, 3, 4 }, .{ 0, 4, 0, 2 });
    const first = a.split(0.5).left;
    try t.expectError(error.CoincidentCurves, intersect(t.allocator, a, first.reversed(), 1e-7));
}

test "angular precision keeps distinct visits very near a seam" {
    const tiny = 0x1p-54;
    var arc = try Path.arcs.arc(t.allocator, .zero, 1, 0, Arc.quarter);
    defer arc.deinit();
    var line = Path.init(t.allocator);
    defer line.deinit();
    try line.moveTo(.{ .x = 0, .y = tiny });
    try line.lineTo(.{ .x = 2, .y = tiny });
    const hits = try Path.intersect.intersectionDetails(arc, t.allocator, line, 1e-12);
    defer t.allocator.free(hits);
    try t.expectEqual(1, hits.len);
    try t.expectApproxEqRel(@as(f64, tiny / Arc.quarter), hits[0].a, 1e-14);
    try line.transform(.translation(0, -2 * tiny));
    const none = try Path.intersect.intersectionDetails(arc, t.allocator, line, 1e-12);
    defer t.allocator.free(none);
    try t.expectEqual(0, none.len);
}

const native = Path.cubic_intersect.nonlinear;
const loop = @import("crossings/testing.zig").loop;

test "pair topology separates both preimages of a node and their contact orders" {
    // At v=1/4 the tangent direction is (5,4); at v=3/4 it is (7,4).
    const a = curve(.{ -9.625, -9.3125, -8.6875, -8.375 }, .{ -9.5, -9.25, -8.75, -8.5 });
    for ([_]bool{ false, true }) |swap| {
        const hits = try native(t.allocator, if (swap) loop else a, if (swap) a else loop, 1e-12);
        defer t.allocator.free(hits);
        try t.expectEqual(2, hits.len);
        for (hits, [_]f64{ 0.25, 0.75 }, [_]u8{ 2, 1 }) |h, v, m| {
            try t.expectEqual(v, if (swap) h.a else h.b);
            try t.expectEqual(0.5, if (swap) h.b else h.a);
            try t.expectEqual(m, h.multiplicity.?);
        }
    }
}

test "pair topology rejects an isolated complex fiber and retains a cusp" {
    const vertical = curve(@splat(0), .{ -1, -0.25, 0.25, 1 });
    const cusp = curve(.{ 3, -1, -1, 3 }, .{ -1, 1, -1, 1 });
    const hits = try native(t.allocator, vertical, cusp, 1e-10);
    defer t.allocator.free(hits);
    try t.expectEqual(1, hits.len);
    try t.expectEqual(2, hits[0].multiplicity.?);
    // (3w²,w³+3w/16) has an isolated point at x=-9/16 on
    // its real implicit curve. No real parameter maps there.
    const acnode = curve(.{ 3, -1, -1, 3 }, .{ -1.1875, 0.9375, -0.9375, 1.1875 });
    const none = try native(t.allocator, vertical.transformed(.translation(-0.5625, 0)), acnode, 1e-10);
    defer t.allocator.free(none);
    try t.expectEqual(0, none.len);
}

test "pair topology keeps a crossing of disjoint subarcs of the same support" {
    const a = loop.split(0.375).left;
    const b = loop.split(0.625).right;
    const hits = try native(t.allocator, a, b, 1e-12);
    defer t.allocator.free(hits);
    try t.expectEqual(1, hits.len);
    try t.expectApproxEqAbs(@as(f64, 2.0 / 3.0), hits[0].a, 2e-16);
    try t.expectApproxEqAbs(@as(f64, 1.0 / 3.0), hits[0].b, 2e-16);
}

test "pair topology preserves point fibers, retracings and extrema on a common line" {
    const p = curve(@splat(-9), @splat(-9));
    const hits = try native(t.allocator, p, loop, 1e-9);
    defer t.allocator.free(hits);
    try t.expectEqual(2, hits.len);
    const x = [4]f64{ -9, 13, -13, 9 };
    const grid = try native(t.allocator, curve(x, @splat(0)), curve(@splat(0), x), 1e-9);
    defer t.allocator.free(grid);
    try t.expectEqual(9, grid.len);
    const a = curve(.{ -3, 1, 1, -3 }, @splat(0));
    for ([_]f64{ 0, 0x1p-51, -0x1p-51 }, 0..) |d, i| {
        const b = curve(.{ 3, -1 + d, -1 + d, 3 }, @splat(0));
        if (i == 2) {
            try t.expectError(error.CoincidentCurves, native(t.allocator, a, b, 1e-6));
        } else {
            const touching = try native(t.allocator, a, b, 1e-6);
            defer t.allocator.free(touching);
            try t.expectEqual(1 - i, touching.len);
        }
    }
}

test "angular precision resolves the end of a short signed sweep" {
    const s: f64 = 0x1p-60;
    for ([_]f64{ s, -s }) |sweep| {
        var path = try Path.arcs.arc(t.allocator, .zero, 1, 0, sweep);
        defer path.deinit();
        const arc = path.segments.get(1).arc;
        // sin(s)<s although both round to the same binary64 value.
        for ([_]f64{ sweep * 0.25, std.math.nextAfter(f64, sweep, 0), sweep }, 0..) |y, i| {
            const line: Path.Curve = .{ .line = .{ .{ .x = 0, .y = y }, .{ .x = 2, .y = y } } };
            const hits = try Path.intersect.spans(t.allocator, .{ .arc = arc }, line, 1e-12);
            defer t.allocator.free(hits);
            if (i == 2) {
                try t.expectEqual(0, hits.len);
            } else {
                try t.expectEqual(1, hits.len);
                try t.expectEqual(y / sweep, hits[0].a);
            }
            var cuts: [2]f64 = undefined;
            if (i == 0) {
                try t.expectEqual(1, arc.axisTimes("y", y, &cuts));
                try t.expectEqual(0.25, cuts[0]);
            }
        }
    }
}

test "angular precision computes times before translating and narrowing an image" {
    const offset = 0x1p+54;
    var path = try Path.arcs.arc(t.allocator, .{ .x = offset, .y = offset }, 1, 0, Arc.quarter);
    defer path.deinit();
    const a = path.segments.get(1).arc;
    try t.expect(a.start.eql(a.end));
    const line: Path.Curve = .{ .line = .{ .{ .x = offset - 4, .y = offset - 4 }, .{ .x = offset + 4, .y = offset + 4 } } };
    const hits = try Path.intersect.spans(t.allocator, .{ .arc = a }, line, 1e-9);
    defer t.allocator.free(hits);
    try t.expectEqual(1, hits.len);
    try t.expectApproxEqAbs(@as(f64, 0.5), hits[0].a, 5e-16);
    try t.expect(hits[0].point.eql(a.start));
}

test "angular precision refuses an interior root which would round to the end" {
    var path = try Path.arcs.arc(t.allocator, .zero, 1, 0, Arc.quarter);
    defer path.deinit();
    const a = path.segments.get(1).arc;
    const line: Path.Curve = .{ .line = .{ .{ .x = 0x1p-60, .y = 0 }, .{ .x = 0x1p-60, .y = 2 } } };
    try t.expectError(error.ResolutionLimit, Path.intersect.spans(t.allocator, .{ .arc = a }, line, 1e-12));
}

fn checkFilter(a: g.Cubic, b: g.Cubic) !bool {
    const Pair = @import("../../path/cubic/Pair.zig");
    const equation = @import("../../path/equation.zig");
    var filtered: Pair = .{ .a = a, .b = b, .tolerance = 1e-11 };
    if (!@import("../../path/cubic/filter.zig").certify(&filtered)) return false;
    var proof: equation.Proof = undefined;
    proof.init(t.allocator);
    defer proof.deinit();
    var exact: Pair = .{ .a = a, .b = b, .tolerance = filtered.tolerance };
    try @import("../../path/cubic/eliminate.zig").solve(&exact, &proof);
    try t.expectEqual(exact.len, filtered.len);
    var used: [9]bool = @splat(false);
    for (filtered.hits[0..filtered.len]) |p| {
        for (exact.hits[0..exact.len], 0..) |q, i| {
            if (!used[i] and @abs(p.a - q.a) < 1e-13 and @abs(p.b - q.b) < 1e-13) {
                try t.expectEqual(q.multiplicity, p.multiplicity);
                used[i] = true;
                break;
            }
        } else return error.MissingRoot;
    }
    return true;
}

test "pair topology checks the rectangle proof against elimination including all nine branches" {
    const a = curve(.{ -3, -1, 1, 3 }, .{ -6, 30, -30, 6 });
    const b = curve(.{ -6, 30, -30, 6 }, .{ -3, -1, 1, 3 });
    const hits = try native(t.allocator, a, b, 1e-10);
    defer t.allocator.free(hits);
    try t.expectEqual(9, hits.len);
    try t.expect(try checkFilter(a, b));
    var random = std.Random.DefaultPrng.init(0x1ca11);
    var accepted: usize = 0;
    for (0..32) |_| {
        var c: [4][4]f64 = undefined;
        for (&c) |*row| for (row) |*v| {
            v.* = @floatFromInt(random.random().intRangeAtMost(i32, -12, 12));
        };
        if (try checkFilter(curve(c[0], c[1]), curve(c[2], c[3]))) accepted += 1;
    }
    try t.expect(accepted >= 24);
}

test "pair topology retains two events in one parameter cell" {
    // x=3t-1, y=x² on A, and y=r² on a nonlinearly traced line.
    const a = curve(.{ -1, 0, 1, 2 }, .{ 1, -1, 0, 4 });
    const r = 0x1p-60;
    const b = curve(.{ -2 * r, -r, r, 2 * r }, @splat(r * r));
    const hits = try native(t.allocator, a, b, 1e-12);
    defer t.allocator.free(hits);
    try t.expectEqual(2, hits.len);
    try t.expectEqual(hits[0].a, hits[1].a);
    try t.expect(hits[0].b < hits[1].b);
    try t.expectApproxEqRel(@as(f64, -r), hits[0].point.x, 1e-14);
    try t.expectApproxEqRel(@as(f64, r), hits[1].point.x, 1e-14);
}

test "angular precision proves a circle seam even for a non-dyadic chord foot" {
    for ([_]f64{ 2, 3, 5, 9, 31, 47 }) |r| {
        var a = try Path.circle(t.allocator, .zero, r);
        defer a.deinit();
        var b = try Path.circle(t.allocator, .{ .x = r + 4, .y = 3 }, 5);
        defer b.deinit();
        const hits = try Path.intersect.intersectionDetails(a, t.allocator, b, 1e-11);
        defer t.allocator.free(hits);
        try t.expectEqual(3, hits.len);
        try t.expectEqual(0, hits[0].a);
        try t.expectEqual(4, hits[2].a);
        try t.expectEqual(hits[0].b, hits[2].b);
    }
}

test "angular precision retains a second axis root hidden in the squared shear" {
    var p = try Path.arcs.arc(t.allocator, .zero, 1, 0, Arc.quarter);
    defer p.deinit();
    const h = 0x1p-60;
    const arc = p.segments.get(1).arc.transformed(.{ .c = h });
    var out: [2]f64 = undefined;
    // cos(theta)+h sin(theta)=1 has z=0 and z=h.
    try t.expectEqual(2, arc.axisTimes("x", 1, &out));
    try t.expectEqual(0, out[0]);
    try t.expectApproxEqRel(@as(f64, 2 * h / Arc.quarter), out[1], 2e-15);
}
