const std = @import("std");
const t = std.testing;
const Lift = @import("../Lift.zig");
const Path = @import("../Path.zig");
const Measure = @import("../Measure.zig");
fn branch(path: usize, time: f64) Lift.Branch {
    return .{ .path = path, .contour = 0, .time = time };
}
fn line() !Path {
    var p = Path.init(t.allocator);
    errdefer p.deinit();
    try p.moveTo(.zero);
    try p.lineTo(.{ .x = 10, .y = 0 });
    return p;
}

test "lift open two visits extend linearly in arc length" {
    var p = try line();
    defer p.deinit();
    var m = try Measure.init(t.allocator, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(t.allocator, &.{m}, &.{.{ branch(0, 0.25), branch(0, 0.75) }});
    defer layout.deinit();
    var lift = try layout.solve(&.{false}, .{});
    defer lift.deinit();
    const sample = try lift.sample(branch(0, 1));
    try t.expectEqual(1, sample.height.value);
    try t.expectEqual(0.2, sample.height.slope);
    try t.expectEqual([3]f64{ 10, 0, 3 }, try sample.position(3));
    const range = try lift.heightRange(branch(0, 0.5), 1);
    try t.expect(range.contains(0) and range.contains(1) and range.low > -1e-12 and range.high < 1 + 1e-12);
    try t.expectError(error.InvalidParameter, lift.heightRange(branch(0, 0.5), 0.4));
    try t.expect(try lift.chordError(branch(0, 0), 1) < 1e-12);
}

const crossings = @import("../crossings.zig");
const loop = @import("../crossings/testing.zig").loop;

test "lift point enclosures remain local at both ends of an affine span" {
    var p = try line();
    defer p.deinit();
    var m = try Measure.init(t.allocator, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(t.allocator, &.{m}, &.{.{ branch(0, 0.25), branch(0, 0.75) }});
    defer layout.deinit();
    for ([_]bool{ false, true }) |back| {
        const levels = if (back) [2]f64{ -1, 0 } else [2]f64{ 0, 1 };
        const lift = Lift{ .layout = &layout, .levels = &levels, .stats = .{} };
        const base: f64 = if (back) 0.75 else 0.25;
        for ([_]f64{ -0x1p-24, -0x1p-36, 0x1p-36, 0x1p-24 }) |offset| {
            const b = branch(0, base + offset);
            const r = try lift.heightRange(b, b.time);
            try t.expect(r.contains(2 * offset) and r.contains((try lift.heightAt(b)).value));
            try t.expect(r.high - r.low < @import("Profile.zig").roundoff(1));
        }
    }
}

test "lift native self intersection separates visits without changing XY" {
    var p = try Path.fromCubics(t.allocator, &.{loop}, false);
    defer p.deinit();
    const hits = try crossings.find(t.allocator, &.{p}, .{});
    defer t.allocator.free(hits);
    try t.expectEqual(1, hits.len);
    const h = hits[0];
    var m = try Measure.init(t.allocator, p, .{ .tolerance = 1e-5 });
    defer m.deinit();
    var layout = try Lift.Layout.init(t.allocator, &.{m}, &.{.{ h.first, h.second }});
    defer layout.deinit();
    var lifted = try layout.solve(&.{true}, .{});
    defer lifted.deinit();
    const a = try lifted.sample(h.first);
    const b = try lifted.sample(h.second);
    try t.expect(a.point.distance(b.point) < 1e-12);
    try t.expectEqual(1, a.height.value - b.height.value);
    const sample = try lifted.sample(branch(0, 0.42));
    const err = try lifted.chordError(branch(0, 0.25), 0.75);
    try t.expect(err > 0 and @abs(sample.height.value - std.math.lerp(a.height.value, b.height.value, 0.34)) <= err);
    try t.expect(sample.point.distance(loop.at(0.42)) < 1e-13);
    const d0 = try m.distanceAtTime(h.first.time);
    const d1 = try m.distanceAtTime(h.second.time);
    try t.expectApproxEqAbs(0.5 - ((try m.distanceAtTime(0.42)) - d0) / (d1 - d0), sample.height.value, 1e-13);
    var work: usize = 5000;
    const rates = try lifted.rateRange(branch(0, 0.25), 0.75, &work);
    try t.expect(rates.high < 0);
    for (m.edges) |edge| {
        const mid = (edge.start_time + edge.end_time) * 0.5;
        if (mid < 0.25 or mid > 0.75) continue;
        const jet = try lifted.heightAt(branch(0, mid));
        try t.expect(rates.contains(jet.slope * ((edge.end - edge.begin) / (edge.end_time - edge.start_time))));
    }
    try t.expectError(error.InvalidParameter, sample.position(0));
}

const chain = [_]Lift.Pair{
    .{ branch(0, 0.25), branch(1, 0.25) },
    .{ branch(1, 0.75), branch(2, 0.75) },
    .{ branch(0, 0.75), branch(2, 0.25) },
};

test "lift minimum energy leaves room for slack, cyclic orders and minimum norm" {
    var p = try line();
    defer p.deinit();
    var m = try Measure.init(t.allocator, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(t.allocator, &.{ m, m, m }, &chain);
    defer layout.deinit();
    var lifted = try layout.solve(&.{ true, true, true }, .{});
    defer lifted.deinit();
    // A > B > C implies A - C >= 2. Forcing every gap to one
    // would give a positive energy even though all tracks can be flat.
    for (lifted.levels, [_]f64{ 1, 0, 0, -1, 1, -1 }) |z, want| try t.expectApproxEqAbs(want, z, 1e-12);
    var cycle = try lifted.reorder(&.{ true, true, false }, .{});
    defer cycle.deinit();
    for (cycle.levels, [_]f64{ 0.5, -0.5, 0.5, -0.5, -0.5, 0.5 }) |z, want| try t.expectApproxEqAbs(want, z, 1e-12);

    // A/B and B/C have equal offsets; the secondary objective weights
    // the shared middle contour twice, once for each visit.
    var fork = try Lift.Layout.init(t.allocator, &.{ m, m, m }, chain[0..2]);
    defer fork.deinit();
    var root = try fork.solve(&.{ false, true }, .{});
    defer root.deinit();
    for (root.levels, [_]f64{ -0.5, 0.5, 0.5, -0.5 }) |z, want| try t.expectApproxEqAbs(want, z, 1e-12);
}

test "lift closed contour is periodic, invariant under a seam shift, reversal and pair permutation" {
    var p = try Path.circle(t.allocator, .zero, 2);
    defer p.deinit();
    var m = try Measure.init(t.allocator, p, .{});
    defer m.deinit();
    const domain = try m.contourRange(0);
    try t.expect(domain.closed);
    try t.expectEqual(4, domain.end);
    const pairs = [_]Lift.Pair{ .{ branch(0, 0.125), branch(0, 1.25) }, .{ branch(0, 1), branch(0, 3) } };
    var a = try Lift.Layout.init(t.allocator, &.{m}, &pairs);
    defer a.deinit();
    var x = try a.solve(&.{ true, false }, .{});
    defer x.deinit();
    // New parameter 1-t modulo 4. Move one visit onto the seam and
    // describe that visit using the upper endpoint of the domain.
    var b = try Lift.Layout.init(t.allocator, &.{m}, &.{
        .{ branch(0, 4), branch(0, 2) }, .{ branch(0, 0.875), branch(0, 3.75) },
    });
    defer b.deinit();
    var y = try b.solve(&.{ false, true }, .{});
    defer y.deinit();
    var work: usize = 100000;
    for (m.edges) |edge| {
        const rates = try x.rateRange(branch(0, edge.start_time), edge.end_time, &work);
        const jet = try x.jetRange(branch(0, edge.start_time), edge.end_time, &work);
        try t.expectEqual(rates, jet.rate);
        try t.expectEqual(try x.heightRange(branch(0, edge.start_time), edge.end_time), jet.height);
        const h = try x.heightAt(branch(0, (edge.start_time + edge.end_time) / 2));
        try t.expect(rates.contains(h.slope * ((edge.end - edge.begin) / (edge.end_time - edge.start_time))));
    }
    for (0..257) |i| {
        const time = @as(f64, @floatFromInt(i)) / 64;
        const l = (try x.sample(branch(0, time))).height;
        const r = (try y.sample(branch(0, @mod(1 - time, 4)))).height;
        try t.expectApproxEqAbs(l.value, r.value, 1e-12);
        try t.expectApproxEqAbs(l.slope, -r.slope, 1e-12);
        try t.expectApproxEqAbs(l.second, r.second, 1e-12);
    }
    try t.expectEqual((try x.sample(branch(0, 0))).height, (try x.sample(branch(0, 4))).height);
    for (pairs) |pair| for (pair) |visit| {
        const jet = (try x.sample(visit)).height;
        try t.expectEqual(0, jet.slope);
        try t.expectEqual(0, jet.second);
    };
    try t.expectError(error.MultipleCrossing, Lift.Layout.init(t.allocator, &.{m}, &.{.{ branch(0, 0), branch(0, 4) }}));
}

test "lift independent components reuse solved levels and account work only on edits" {
    var p = try line();
    defer p.deinit();
    var m = try Measure.init(t.allocator, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(t.allocator, &.{ m, m, m, m }, &(chain ++ [_]Lift.Pair{.{ branch(3, 0), branch(3, 1) }}));
    defer layout.deinit();
    const signs = [_]bool{ true, true, true, false };
    try t.expectError(error.InvalidParameter, layout.solve(&.{}, .{}));
    try t.expectError(error.GeometryWorkLimit, layout.solve(&signs, .{ .max_work = 0 }));
    var before = try layout.solve(&signs, .{});
    defer before.deinit();
    try t.expectEqual(2, before.stats.components);
    var same = try before.reorder(&signs, .{ .max_work = 0 });
    defer same.deinit();
    try t.expectEqual(0, same.stats.work);
    const edit = [_]bool{ true, true, true, true };
    try t.expectError(error.GeometryWorkLimit, before.reorder(&edit, .{ .max_work = 0 }));
    var after = try before.reorder(&edit, .{});
    defer after.deinit();
    try t.expectEqual(1, after.stats.components);
    try t.expectEqualSlices(f64, before.levels[0..6], after.levels[0..6]);
    try t.expectEqual(-0.5, before.levels[6]);
    try t.expectEqual(0.5, after.levels[6]);
    var cold = try layout.solve(&edit, .{});
    defer cold.deinit();
    try t.expectEqualSlices(f64, cold.levels, after.levels);
}

test "lift zero visits and pen-up boundaries retain the selected subpath" {
    var p = try line();
    defer p.deinit();
    try p.moveTo(.{ .x = 20, .y = 5 });
    try p.lineTo(.{ .x = 30, .y = 5 });
    try p.moveTo(.{ .x = 40, .y = 9 });
    var m = try Measure.init(t.allocator, p, .{});
    defer m.deinit();
    var layout = try Lift.Layout.init(t.allocator, &.{m}, &.{});
    defer layout.deinit();
    var lifted = try layout.solve(&.{}, .{ .max_work = 0 });
    defer lifted.deinit();
    for ([_]f64{ 10, 20, 40 }, 0..) |want, contour| {
        const sample = try lifted.sample(.{ .path = 0, .contour = contour, .time = if (contour == 2) 2 else 1 });
        try t.expectEqual(want, sample.point.x);
        try t.expectEqual(0, sample.height.value);
    }
    try t.expectError(error.InvalidParameter, lifted.sample(branch(1, 0)));
    try t.expectError(error.InvalidParameter, lifted.sample(branch(0, 1.5)));
    try t.expectError(error.InvalidParameter, lifted.sample(branch(0, std.math.nan(f64))));
    try t.expectError(error.InvalidParameter, Lift.Layout.init(t.allocator, &.{m}, &.{.{ branch(0, 0), branch(0, -1) }}));
}

fn allocationTest(a: std.mem.Allocator, m: Measure) !void {
    var layout = try Lift.Layout.init(a, &.{ m, m, m }, &chain);
    defer layout.deinit();
    var x = try layout.solve(&.{ true, true, true }, .{});
    defer x.deinit();
    var y = try x.reorder(&.{ false, true, true }, .{});
    defer y.deinit();
}
test "lift temporary and persistent storage release on allocation failure" {
    var p = try line();
    defer p.deinit();
    var m = try Measure.init(t.allocator, p, .{});
    defer m.deinit();
    try t.checkAllAllocationFailures(t.allocator, allocationTest, .{m});
}

test "lift resolves weak edges at higher precision and refuses unsupported ratios" {
    var p = try line();
    defer p.deinit();
    var m = try Measure.init(t.allocator, p, .{});
    defer m.deinit();
    const metrics = [_]Measure{ m, m, m };
    for ([_]f64{ 0x1p-40, 0x1p-64, 0x1p-300 }) |d| {
        for (1..7) |short| {
            // The energy lower bound of zero is attainable for every
            // distance ratio. Losing a weak edge can move a level by O(1).
            const pairs = [_]Lift.Pair{
                .{ branch(0, 0), branch(1, 0) },
                .{ branch(1, if (short & 1 != 0) d else 1), branch(2, if (short & 2 != 0) d else 1) },
                .{ branch(0, if (short & 4 != 0) d else 1), branch(2, 0) },
            };
            var layout = try Lift.Layout.init(t.allocator, &metrics, &pairs);
            defer layout.deinit();
            if (d == 0x1p-300) {
                try t.expectError(error.ResolutionLimit, layout.solve(&.{ true, true, true }, .{}));
                continue;
            }
            var result = try layout.solve(&.{ true, true, true }, .{});
            defer result.deinit();
            try t.expectEqual(1, result.stats.upgrades);
            for (result.levels, [_]f64{ 1, 0, 0, -1, 1, -1 }) |z, want| try t.expectApproxEqAbs(want, z, 1e-12);
        }
    }
}

test "lift a source split preserves physical positions and heights on an open subpath" {
    var a = try line();
    defer a.deinit();
    var b = Path.init(t.allocator);
    defer b.deinit();
    try b.moveTo(.zero);
    try b.lineTo(.{ .x = 4, .y = 0 });
    try b.lineTo(.{ .x = 10, .y = 0 });
    var m = try Measure.init(t.allocator, a, .{});
    defer m.deinit();
    var n = try Measure.init(t.allocator, b, .{});
    defer n.deinit();
    var first = try Lift.Layout.init(t.allocator, &.{m}, &.{ .{ branch(0, 0.2), branch(0, 0.7) }, .{ branch(0, 0.4), branch(0, 0.9) } });
    defer first.deinit();
    var second = try Lift.Layout.init(t.allocator, &.{n}, &.{ .{ branch(0, 0.5), branch(0, 1.5) }, .{ branch(0, 1), branch(0, 1 + 5.0 / 6.0) } });
    defer second.deinit();
    var x = try first.solve(&.{ false, true }, .{});
    defer x.deinit();
    var y = try second.solve(&.{ false, true }, .{});
    defer y.deinit();
    for (0..101) |i| {
        const s = @as(f64, @floatFromInt(i)) / 10;
        const u = try x.sample(branch(0, s / 10));
        const v = try y.sample(branch(0, if (s < 4) s / 4 else 1 + (s - 4) / 6));
        try t.expect(u.point.distance(v.point) < 1e-13);
        try t.expectApproxEqAbs(u.height.value, v.height.value, 1e-12);
        try t.expectApproxEqAbs(u.height.slope, v.height.slope, 1e-12);
        try t.expectApproxEqAbs(u.height.second, v.height.second, 1e-12);
    }
}
