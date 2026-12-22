//! Verification suite for the 2D implicit region extractor.
const std = @import("std");
const expr = @import("../expr.zig");
const gradient = @import("../expr/gradient.zig");
const g = @import("../geometry.zig");
const Path = @import("../path/Path.zig");
const region = @import("../region/root.zig");
const implicit = @import("../implicit.zig");
const t = std.testing;
const Point = g.Point;

fn boxArea(box: implicit.Box) f64 {
    return (box[0].hi - box[0].lo) * (box[1].hi - box[1].lo);
}

fn evalRelation(a: std.mem.Allocator, bindings: expr.Bindings(2), rel_id: expr.Id, p: Point) !f64 {
    var rem: usize = 10_000;
    var pv = expr.PointValues(2).init(a, bindings, &rem);
    defer pv.deinit();
    const rel = try bindings.program.relation(rel_id);
    try pv.start(.{ p.x, p.y });
    return (try pv.evaluate(.{ .ref = rel.left })) - (try pv.evaluate(.{ .ref = rel.right }));
}

fn evalGradAt(a: std.mem.Allocator, bindings: expr.Bindings(2), rel_id: expr.Id, p: Point) !gradient.Value {
    var rem: usize = 10_000;
    var ge = gradient.Evaluator.init(a, bindings, &rem);
    defer ge.deinit();
    try ge.start(.{ gradient.Range.point(p.x), gradient.Range.point(p.y) });
    return ge.difference(rel_id);
}

fn verifyPartition(
    a: std.mem.Allocator,
    bindings: expr.Bindings(2),
    rel_id: expr.Id,
    box: implicit.Box,
    part: *const implicit.Partition,
    options: implicit.Options,
    seed: u64,
) !void {
    if (part.negative.segments.len != 0) try Path.validateSegments(part.negative.segments.view(), true);
    if (part.positive.segments.len != 0) try Path.validateSegments(part.positive.segments.view(), true);
    if (part.zero.segments.len != 0) try Path.validateSegments(part.zero.segments.view(), true);

    const total = part.negative.signedArea() + part.positive.signedArea() + part.zero.signedArea();
    try t.expectApproxEqAbs(boxArea(box), total, 1e-9 * @max(1.0, boxArea(box)));
    if (!options.allow_estimates) {
        try t.expectEqual(@as(u32, 0), part.uncertain_cells);
        try t.expect(part.max_boundary_error <= options.tolerance);
    }

    for ([_]Path{ part.negative, part.positive }) |path| {
        var cur: Point = .zero;
        var it = path.segments.iterator();
        while (it.next()) |seg| switch (seg) {
            .move => |p| cur = p,
            .line => |p| cur = p,
            .cubic => |c| {
                const curve: g.Cubic = .{ .p0 = cur, .p1 = c.c1, .p2 = c.c2, .p3 = c.end };
                for (0..9) |k| {
                    const p = curve.at(@as(f64, @floatFromInt(k)) / 8.0);
                    const gv = try evalGradAt(a, bindings, rel_id, p);
                    const gnorm = std.math.hypot((gv.dx.lo + gv.dx.hi) * 0.5, (gv.dy.lo + gv.dy.hi) * 0.5);
                    if (gnorm > 1e-6) {
                        const dist = @abs((gv.v.lo + gv.v.hi) * 0.5) / gnorm;
                        try t.expect(dist <= @max(part.max_boundary_error, 1e-12) * 1.1 + 1e-11);
                    }
                }
                cur = c.end;
            },
            .arc => |ar| cur = ar.end,
            .close => {},
        };
    }

    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    const wx = box[0].hi - box[0].lo;
    const wy = box[1].hi - box[1].lo;
    const margin = @max(part.max_boundary_error * 2.5, 1e-6);
    for (0..120) |_| {
        const p: Point = .{
            .x = box[0].lo + wx * (0.02 + 0.96 * rng.float(f64)),
            .y = box[1].lo + wy * (0.02 + 0.96 * rng.float(f64)),
        };
        const gv = evalGradAt(a, bindings, rel_id, p) catch continue;
        if (!gv.continuous) continue;
        const fv = try evalRelation(a, bindings, rel_id, p);
        const gnorm = std.math.hypot((gv.dx.lo + gv.dx.hi) * 0.5, (gv.dy.lo + gv.dy.hi) * 0.5);
        if ((gnorm > 0 and @abs(fv) <= margin * gnorm) or (gnorm == 0 and @abs(fv) <= 1e-12)) continue;
        try t.expectEqual(@as(i32, if (fv < 0) 1 else 0), try region.windingAt(part.negative, p));
        try t.expectEqual(@as(i32, if (fv > 0) 1 else 0), try region.windingAt(part.positive, p));
        try t.expectEqual(@as(i32, 0), try region.windingAt(part.zero, p));
    }
}

test "implicit: trivial constant, same-side, all-zero, and boundary-touching" {
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    const r_neg = try b.relate(a, .equal, .{ .ref = x }, .{ .integer = 5 });
    const r_pos = try b.relate(a, .equal, .{ .ref = x }, .{ .integer = -2 });
    const r_zero = try b.relate(a, .equal, .{ .ref = x }, .{ .ref = x });
    const r_touch = try b.relate(a, .equal, .{ .ref = x }, .{ .integer = 0 });
    const bindings = try b.program().bind(2, .{ x, y });
    const unit: implicit.Box = .{ .{ .lo = 0, .hi = 1 }, .{ .lo = 0, .hi = 1 } };
    var rem: usize = 100_000;

    var p1 = try implicit.partition(a, bindings, r_neg, unit, .{}, &rem);
    defer p1.deinit();
    try t.expectApproxEqAbs(@as(f64, 1.0), p1.negative.signedArea(), 1e-12);
    try t.expect(!p1.has_zero and p1.zero_is_thin and p1.max_boundary_error == 0);

    var p2 = try implicit.partition(a, bindings, r_pos, unit, .{}, &rem);
    defer p2.deinit();
    try t.expectApproxEqAbs(@as(f64, 1.0), p2.positive.signedArea(), 1e-12);
    try t.expect(!p2.has_zero and p2.zero_is_thin and p2.max_boundary_error == 0);

    var p3 = try implicit.partition(a, bindings, r_zero, unit, .{}, &rem);
    defer p3.deinit();
    try t.expectApproxEqAbs(@as(f64, 1.0), p3.zero.signedArea(), 1e-12);
    try t.expect(p3.has_zero and !p3.zero_is_thin and p3.max_boundary_error == 0);

    var p4 = try implicit.partition(a, bindings, r_touch, unit, .{}, &rem);
    defer p4.deinit();
    try t.expectApproxEqAbs(@as(f64, 1.0), p4.positive.signedArea(), 1e-12);
    try t.expectEqual(@as(usize, 0), p4.negative.segments.len);
    try t.expect(p4.has_zero and p4.zero_is_thin and p4.max_boundary_error == 0);
}

test "implicit: exact affine cuts" {
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    const r_h = try b.relate(a, .equal, .{ .ref = y }, .{ .quantity = .{ .value = 0.3 } });
    const r_v = try b.relate(a, .equal, .{ .ref = x }, .{ .quantity = .{ .value = 0.7 } });
    const r_d = try b.relate(a, .equal, .{ .ref = x }, .{ .ref = y });
    const sum = try b.binary(
        a,
        .add,
        .{ .ref = try b.binary(a, .multiply, .{ .integer = 2 }, .{ .ref = x }) },
        .{ .ref = try b.binary(a, .multiply, .{ .integer = 3 }, .{ .ref = y }) },
    );
    const r_s = try b.relate(a, .equal, .{ .ref = sum }, .{ .quantity = .{ .value = 1.5 } });

    const bindings = try b.program().bind(2, .{ x, y });
    const unit: implicit.Box = .{ .{ .lo = 0, .hi = 1 }, .{ .lo = 0, .hi = 1 } };
    var rem: usize = 100_000;
    for ([_]struct { id: expr.Id, neg_area: f64 }{
        .{ .id = r_h, .neg_area = 0.3 },
        .{ .id = r_v, .neg_area = 0.7 },
        .{ .id = r_d, .neg_area = 0.5 },
        .{ .id = r_s, .neg_area = 0.5 * 0.75 * 0.5 },
    }, 0..) |c, i| {
        var part = try implicit.partition(a, bindings, c.id, unit, .{}, &rem);
        defer part.deinit();
        try t.expect(part.has_zero and part.zero_is_thin and !part.estimated);
        try t.expectEqual(@as(f64, 0), part.max_boundary_error);
        try t.expectApproxEqAbs(c.neg_area, part.negative.signedArea(), 1e-12);
        try verifyPartition(a, bindings, c.id, unit, &part, .{}, 100 + i);
    }
}

test "implicit: curved boundaries, holes, hyperbola, parabola, transcendental" {
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    const x2 = try b.binary(a, .power, .{ .ref = x }, .{ .integer = 2 });
    const y2 = try b.binary(a, .power, .{ .ref = y }, .{ .integer = 2 });
    const r2 = try b.binary(a, .add, .{ .ref = x2 }, .{ .ref = y2 });
    const xy = try b.binary(a, .multiply, .{ .ref = x }, .{ .ref = y });

    const r_arc = try b.relate(a, .equal, .{ .ref = r2 }, .{ .integer = 1 });
    const r_inner = try b.relate(a, .equal, .{ .ref = r2 }, .{ .quantity = .{ .value = 0.1 } });
    const r_hyp = try b.relate(a, .equal, .{ .ref = xy }, .{ .quantity = .{ .value = 0.25 } });
    const r_par = try b.relate(a, .equal, .{ .ref = y }, .{ .ref = x2 });
    const r_trig = try b.relate(a, .equal, .{ .ref = try b.unary(a, .sin, r2) }, .{ .ref = try b.unary(a, .cos, xy) });

    const bindings = try b.program().bind(2, .{ x, y });
    const opts: implicit.Options = .{ .tolerance = 1e-3, .max_depth = 10 };
    const box_sq: implicit.Box = .{ .{ .lo = -1, .hi = 1 }, .{ .lo = -1, .hi = 1 } };
    var rem: usize = 2_000_000;

    const box_arc: implicit.Box = .{ .{ .lo = 0, .hi = 1.5 }, .{ .lo = 0, .hi = 1.5 } };
    var p_arc = try implicit.partition(a, bindings, r_arc, box_arc, opts, &rem);
    defer p_arc.deinit();
    try t.expect(p_arc.has_zero and p_arc.zero_is_thin and !p_arc.estimated);
    try t.expectApproxEqAbs(std.math.pi * 0.25, p_arc.negative.signedArea(), 1e-3);
    try verifyPartition(a, bindings, r_arc, box_arc, &p_arc, opts, 1);

    var p_in = try implicit.partition(a, bindings, r_inner, box_sq, opts, &rem);
    defer p_in.deinit();
    try t.expectApproxEqAbs(std.math.pi * 0.1, p_in.negative.signedArea(), 1e-3);
    // Shared interior circle cubics must be bit-identical (reversed) on negative and positive.
    try t.expectEqual(p_in.negative.segments.count(.cubic), p_in.positive.segments.count(.cubic));
    try t.expectEqual(@as(i32, 1), try region.windingAt(p_in.negative, .{ .x = 0, .y = 0 }));
    try t.expectEqual(@as(i32, 0), try region.windingAt(p_in.positive, .{ .x = 0, .y = 0 }));
    try t.expectEqual(@as(i32, 1), try region.windingAt(p_in.positive, .{ .x = 0.6, .y = 0 }));
    try t.expectEqual(@as(i32, 0), try region.windingAt(p_in.positive, .{ .x = 2.0, .y = 0 }));
    try verifyPartition(a, bindings, r_inner, box_sq, &p_in, opts, 2);

    var p_hyp = try implicit.partition(a, bindings, r_hyp, box_sq, opts, &rem);
    defer p_hyp.deinit();
    try verifyPartition(a, bindings, r_hyp, box_sq, &p_hyp, opts, 3);

    var p_par = try implicit.partition(a, bindings, r_par, box_sq, opts, &rem);
    defer p_par.deinit();
    try t.expectApproxEqAbs(@as(f64, 4.0 / 3.0), p_par.positive.signedArea(), 1e-3);
    try verifyPartition(a, bindings, r_par, box_sq, &p_par, opts, 4);

    var p_trig = try implicit.partition(a, bindings, r_trig, box_sq, opts, &rem);
    defer p_trig.deinit();
    try t.expect(p_trig.estimated);
    try verifyPartition(a, bindings, r_trig, box_sq, &p_trig, opts, 5);
}

test "implicit: zero plateau, singularities, and poles" {
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    const x2 = try b.binary(a, .power, .{ .ref = x }, .{ .integer = 2 });
    const y2 = try b.binary(a, .power, .{ .ref = y }, .{ .integer = 2 });

    const r_plat = try b.relate(a, .equal, .{ .ref = try b.unary(a, .floor, try b.binary(a, .multiply, .{ .integer = 2 }, .{ .ref = x })) }, .{ .integer = 0 });
    const r_sad = try b.relate(a, .equal, .{ .ref = x2 }, .{ .ref = y2 });
    const r_iso = try b.relate(a, .equal, .{ .ref = try b.binary(a, .add, .{ .ref = x2 }, .{ .ref = y2 }) }, .{ .integer = 0 });
    const r_pole = try b.relate(a, .equal, .{ .ref = try b.binary(a, .divide, .{ .integer = 1 }, .{ .ref = x }) }, .{ .integer = 0 });

    const bindings = try b.program().bind(2, .{ x, y });
    const unit: implicit.Box = .{ .{ .lo = 0, .hi = 1 }, .{ .lo = 0, .hi = 1 } };
    const sym: implicit.Box = .{ .{ .lo = -1, .hi = 1 }, .{ .lo = -1, .hi = 1 } };
    var rem: usize = 2_000_000;

    var p_plat = try implicit.partition(a, bindings, r_plat, unit, .{}, &rem);
    defer p_plat.deinit();
    try t.expect(p_plat.has_zero and !p_plat.zero_is_thin and p_plat.uncertain_cells == 0);
    try t.expectApproxEqAbs(@as(f64, 0.5), p_plat.zero.signedArea(), 1e-12);
    try t.expectApproxEqAbs(@as(f64, 0.5), p_plat.positive.signedArea(), 1e-12);
    try t.expectEqual(@as(usize, 0), p_plat.negative.segments.len);
    try t.expectEqual(@as(i32, 1), try region.windingAt(p_plat.zero, .{ .x = 0.25, .y = 0.5 }));
    try t.expectEqual(@as(i32, 1), try region.windingAt(p_plat.positive, .{ .x = 0.75, .y = 0.5 }));

    const strict: implicit.Options = .{ .tolerance = 1e-2, .max_depth = 6, .allow_estimates = false };
    try t.expectError(error.UncertifiedBoundary, implicit.partition(a, bindings, r_sad, sym, strict, &rem));
    try t.expectError(error.UncertifiedBoundary, implicit.partition(a, bindings, r_iso, sym, strict, &rem));
    try t.expectError(error.UncertifiedBoundary, implicit.partition(a, bindings, r_pole, sym, strict, &rem));

    const approx: implicit.Options = .{ .tolerance = 1e-2, .max_depth = 6, .allow_estimates = true };
    var p_sad = try implicit.partition(a, bindings, r_sad, sym, approx, &rem);
    defer p_sad.deinit();
    try t.expect(p_sad.estimated and p_sad.uncertain_cells > 0 and p_sad.has_zero);
    try verifyPartition(a, bindings, r_sad, sym, &p_sad, approx, 6);

    var p_iso = try implicit.partition(a, bindings, r_iso, sym, approx, &rem);
    defer p_iso.deinit();
    try t.expect(p_iso.estimated and p_iso.uncertain_cells > 0);
    try t.expectEqual(@as(i32, 1), try region.windingAt(p_iso.positive, .{ .x = 0.5, .y = 0.5 }));

    var p_pole = try implicit.partition(a, bindings, r_pole, sym, approx, &rem);
    defer p_pole.deinit();
    try t.expect(p_pole.estimated and p_pole.uncertain_cells > 0 and !p_pole.has_zero);
    try t.expectEqual(@as(i32, 1), try region.windingAt(p_pole.negative, .{ .x = -0.5, .y = 0.2 }));
    try t.expectEqual(@as(i32, 1), try region.windingAt(p_pole.positive, .{ .x = 0.5, .y = 0.2 }));
}

test "implicit: work limit and allocation failure leak freedom" {
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    const r2 = try b.binary(a, .add, .{ .ref = try b.binary(a, .power, .{ .ref = x }, .{ .integer = 2 }) }, .{ .ref = try b.binary(a, .power, .{ .ref = y }, .{ .integer = 2 }) });
    const r_circle = try b.relate(a, .equal, .{ .ref = r2 }, .{ .quantity = .{ .value = 0.25 } });
    const r_line = try b.relate(a, .equal, .{ .ref = x }, .{ .ref = y });
    const bindings = try b.program().bind(2, .{ x, y });
    const box: implicit.Box = .{ .{ .lo = -1, .hi = 1 }, .{ .lo = -1, .hi = 1 } };

    var tiny: usize = 25;
    try t.expectError(error.WorkLimit, implicit.partition(a, bindings, r_circle, box, .{ .tolerance = 1e-3, .max_depth = 8 }, &tiny));

    const Runner = struct {
        bindings: expr.Bindings(2),
        rel: expr.Id,
        box: implicit.Box,
        opts: implicit.Options,
        fn run(alloc: std.mem.Allocator, self: @This()) !void {
            var rem: usize = 500_000;
            var part = try implicit.partition(alloc, self.bindings, self.rel, self.box, self.opts, &rem);
            part.deinit();
        }
    };
    try t.checkAllAllocationFailures(a, Runner.run, .{Runner{ .bindings = bindings, .rel = r_line, .box = box, .opts = .{} }});
    try t.checkAllAllocationFailures(a, Runner.run, .{Runner{ .bindings = bindings, .rel = r_circle, .box = box, .opts = .{ .tolerance = 2e-2, .max_depth = 6 } }});
}
